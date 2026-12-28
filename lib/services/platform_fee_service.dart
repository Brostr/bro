import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:bro_app/services/log_utils.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../config.dart';
import '../models/order.dart';
import 'api_service.dart';
import 'lnaddress_service.dart';
import 'coordinator_service.dart';
import 'fee_attempt.dart';
import 'receipt_evidence.dart';

typedef _RecordPart = Future<void> Function(
    ReceiptPart, String?, [Map<String, dynamic>?]);

/// v857: resultado do split da taxa da plataforma.
///
/// Regra comercial (Carol, 26/11): coordinator fica com 80% do que recebe,
/// fundação com 20%. Sem coordinator escolhido, 100% vai para a plataforma.
class FeeSplit {
  /// Endereço que recebe a maior fatia (coordinator, ou plataforma se Automático).
  final String primaryAddress;
  final int primarySats;

  /// Endereço da fundação. Vazio quando não há split.
  final String foundationAddress;
  final int foundationSats;

  /// Nome do coordinator (para log/recibo). Vazio quando Automático.
  final String coordinatorName;

  const FeeSplit({
    required this.primaryAddress,
    required this.primarySats,
    required this.foundationAddress,
    required this.foundationSats,
    this.coordinatorName = '',
  });

  bool get hasSplit => foundationSats > 0 && foundationAddress.isNotEmpty;
  int get totalSats => primarySats + foundationSats;

  factory FeeSplit.automatic(int sats) => FeeSplit(
        primaryAddress: AppConfig.platformLightningAddress,
        primarySats: sats,
        foundationAddress: '',
        foundationSats: 0,
      );

  factory FeeSplit.forCard(CoordinatorCard card, int sats) {
    // Mesma regra para ambos os caminhos. A fundação não vem do cartão.
    final foundation = (sats * CoordinatorCard.foundationShare).floor();
    return FeeSplit(
      primaryAddress: card.lnAddress,
      primarySats: sats - foundation,
      foundationAddress: AppConfig.platformLightningAddress,
      foundationSats: foundation,
      coordinatorName: card.name,
    );
  }
}

/// Serviço para rastrear taxas da plataforma
///
/// MODO ATUAL: TRACKING ONLY
/// - Taxas vão 100% para provedores
/// - Este serviço apenas REGISTRA as taxas para análise futura
/// - Quando tivermos servidor próprio ou Breez Spark permitir split,
///   ativaremos a coleta automática via [enableAutoCollection]
///
/// MODO FUTURO: AUTO COLLECTION (quando disponível)
/// - Pagamentos passam pela carteira master (PlatformWalletService)
/// - Split automático: 98% provedor / 2% plataforma
/// v983 [R4]: estado da taxa da plataforma na carteira.
enum FeeWalletState {
  /// Nada na janela, ou so envios que falharam. Pode pagar.
  naoPaga,

  /// Envio PENDENTE na janela. Nao paga de novo e nao marca como paga.
  emVoo,

  /// Envio LIQUIDADO na janela. Marca como paga.
  paga,
}

class PlatformFeeService {
  static const String _feeRecordsKey = 'platform_fee_records';
  static const String _totalCollectedKey = 'platform_total_collected';
  static const String _autoCollectionKey = 'platform_auto_collection_enabled';
  static const String _paidOrderIdsKey = 'platform_fee_paid_order_ids';
  static const String _feePaymentHashesKey = 'platform_fee_payment_hashes';

  /// v2: fila local por ordem, conta e referência. Entradas antigas ou
  /// sem comprovação ficam preservadas, sem repetição automática.
  static const String _pendingFoundationKey = 'platform_fee_pending_foundation';

  /// Taxa da plataforma — centralizada em AppConfig
  static const double platformFeePercent = AppConfig.platformFeePercent;

  // ── Anti re-pagamento (definitivo) ───────────────────────────────────
  // O registro local _paidOrderIds se PERDE quando o app é reinstalado. A
  // descrição "Bro Platform Fee" NÃO chega ao histórico do Spark (o comentário
  // LNURL vai para o servidor do destinatário, não vira description do payment).
  // Então o identificador confiável é o paymentHash, que o Spark guarda.
  // A referência local da ordem só permite conferir uma saída na carteira.
  // Não presumir que ela estará disponível após reinstalação.
  static Future<List<dynamic>> Function()? _walletHistoryFetcher;

  // Callback local do OrderProvider. Nunca republicar a ordem por causa da taxa.
  static Future<void> Function(String orderId, String paymentHash)?
      _onFeePaidPersist;

  // Observação só para o recibo local. Não confirma cobrança nem autoriza
  // nova tentativa. O extrato ainda precisa comprovar uma saída liquidada.
  static void Function(String)? Function(String)? _prepareReceipt;
  static int _receiptRevision = 0;
  static String? Function(String)? _receiptOwnerFor;
  static void setReceiptObserver(
      void Function(String)? Function(String)? prepare,
      {String? Function(String)? ownerFor}) {
    _receiptRevision++;
    _prepareReceipt = prepare;
    _receiptOwnerFor = ownerFor;
  }

  // Evidência só para exibição: fatura ANTES do envio e UUID nativo depois.
  // A tentativa por si só nunca prova liquidação.
  static _RecordPart? _writerFor(String id) {
    if (id.isEmpty || id.startsWith('brix_') ||
        id.startsWith('mkt_') || id.startsWith('test_')) return null;
    try {
      final revision = _receiptRevision;
      final owner = _receiptOwnerFor?.call(id);
      if (owner == null || owner.isEmpty) return null;
      return (part, invoice, [result]) async {
        try {
          final refs = <Object?>[];
          if (result == null) {
            refs.add(invoice);
          } else {
            if (result['success'] != true && result['mayStillSucceed'] != true) return;
            final p = result['payment'];
            if (p is! Map) return;
            final hash = Order.validReceiptLink(p['paymentHash']);
            final uuid = Order.validReceiptLink(p['id']);
            final issued = Order.validReceiptLink(invoice);
            if (hash != null && issued != null && hash != issued &&
                !(hash.length == 36 && hash == uuid)) return;
            if (p['paymentHash'] != null && p['paymentHash'] != '' && hash == null) return;
            // Repetir também a referência emitida. Uma falha de disco antes
            // da chamada não pode deixar uma saída Lightning sem vínculo.
            refs.add(issued);
            if (hash != issued) refs.add(hash);
            if (uuid?.length == 36) refs.add(uuid);
          }
          if (!refs.any((r) => Order.validReceiptLink(r) != null)) return;
          final book = await ReceiptEvidence.open(owner);
          if (_receiptRevision != revision || _receiptOwnerFor?.call(id) != owner) return;
          await book?.record(id, part, refs);
        } catch (_) {
          // Jamais cair no catch de pagamento por falha de apresentação.
        }
      };
    } catch (_) {
      return null;
    }
  }

  static void Function(String?, Map<String, dynamic>?)? _captureReceipt(
      String orderId) {
    final prepare = _prepareReceipt;
    if (prepare == null || orderId.isEmpty || orderId.startsWith('brix_') ||
        orderId.startsWith('mkt_') || orderId.startsWith('test_')) return null;
    try {
      final revision = _receiptRevision;
      final record = prepare(orderId);
      if (record == null) return null;
      return (invoiceHash, result) {
        try {
          if (_receiptRevision != revision || result == null) return;
          if (result['success'] != true && result['mayStillSucceed'] != true) return;
          final payment = result['payment'];
          if (payment != null && payment is! Map) return;
          final reported = payment?['paymentHash'];
          final id = payment?['id'];
          final issued = Order.validReceiptLink(invoiceHash);
          final returned = Order.validReceiptLink(reported);
          // Em Spark nativo, paymentHash pode ser o próprio ID da transferência.
          // Dois hashes diferentes nunca são intercambiáveis.
          if (issued != null && returned != null && issued != returned &&
              !(issued.length == 64 && returned.length == 36 && reported == id)) return;
          if (invoiceHash != null && invoiceHash.isNotEmpty && issued == null) return;
          if (reported != null && reported != '' && returned == null) return;
          final nativeId = Order.validReceiptLink(id);
          final key = returned ?? issued ?? (nativeId?.length == 36 ? nativeId : null);
          if (key != null) record(key);
        } catch (_) {
          // O recibo não pode interferir no resultado do envio.
        }
      };
    } catch (_) {
      return null;
    }
  }



  /// Registra a função que busca o histórico de pagamentos da carteira.
  static void setWalletHistoryFetcher(
      Future<List<dynamic>> Function() fetcher) {
    _walletHistoryFetcher = fetcher;
    broLog(
        '💼 PlatformFeeService: wallet-history fetcher registrado (anti re-pagamento ativo)');
  }

  /// v983 [R4]: injeta (ou remove, com `null`) o fetcher em teste.
  @visibleForTesting
  static void setWalletHistoryFetcherForTest(
      Future<List<dynamic>> Function()? fetcher) {
    _walletHistoryFetcher = fetcher;
  }

  /// Registra o callback que persiste o paymentHash da taxa na ordem (Nostr).
  static void setOnFeePaidPersist(
      Future<void> Function(String orderId, String paymentHash) cb) {
    _onFeePaidPersist = cb;
  }

  // v994: decodifica com a carteira JA iniciada. Um BreezProvider novo nao
  // tem SDK: o hash da taxa nunca era gravado antes de pagar (FEE-TRACE hash=?).
  static Future<Map<String, dynamic>?> Function(String bolt11)? _invoiceDecoder;

  static void setInvoiceDecoder(
      Future<Map<String, dynamic>?> Function(String bolt11) decoder) {
    _invoiceDecoder = decoder;
  }

  static Future<String?> _hashDaFatura(String bolt11) async {
    final decoder = _invoiceDecoder;
    if (decoder == null) return null;
    try {
      final decoded = await decoder(bolt11);
      final hash = decoded?['invoice']?['paymentHash'] as String?;
      return (hash == null || hash.isEmpty) ? null : hash;
    } catch (_) {
      return null;
    }
  }

  @visibleForTesting
  static Future<String?> hashDaFaturaForTest(String bolt11) =>
      _hashDaFatura(bolt11);

  // v996 [DINHEIRO]: o coinos (endereço da taxa) bloqueia o Tor com 403 do

  // a fatura ao bro-api — que só atende endereços da lista dele — e confere
  // o valor antes de pagar. Sem decodificador, não paga (o reconcile tenta
  // de novo depois).
  @visibleForTesting
  static Future<Map<String, dynamic>?> Function(String path)? apiGetOverride;
  @visibleForTesting
  static Future<Map<String, dynamic>> Function(String address, int sats)?
      faturaDiretaOverride;

  // Validar a fatura devolvida, não o valor pedido nem campos do emissor.
  // A resposta do SDK contém o inteiro decimal original, antes do ~/ 1000.
  static Future<Map<String, dynamic>?> _validarFaturaDaTaxa(
      Map<String, dynamic> result, String address, int sats) async {
    if (result['success'] != true || sats <= 0) return null;
    final pr = result['invoice'];
    if (pr is! String || pr.isEmpty) return null;
    final decoder = _invoiceDecoder;
    if (decoder == null) return null;
    try {
      final decoded = await decoder(pr);
      if (decoded?['success'] != true) return null;
      final invoice = decoded?['invoice'];
      if (invoice is! Map) return null;
      final msatRaw = invoice['amountMsat'];
      if (msatRaw is! String ||
          msatRaw != (BigInt.from(sats) * BigInt.from(1000)).toString()) {
        return null;
      }
      final hash = Order.validReceiptLink(invoice['paymentHash']);
      if (hash == null || hash.length != 64) return null;
      return {
        'success': true,
        'invoice': pr,
        'paymentHash': hash,
        'amountMsat': msatRaw,
        'amountSats': sats,
        'lnAddress': address,
      };
    } catch (_) {
      return null;
    }
  }

  static Future<Map<String, dynamic>> _faturaDaTaxa({
    required String address,
    required int sats,
    required String comment,
  }) async {
    Map<String, dynamic> direta;
    try {
      direta = faturaDiretaOverride != null
          ? await faturaDiretaOverride!(address, sats)
          : await LnAddressService()
              .getInvoice(lnAddress: address, amountSats: sats, comment: comment);
    } catch (_) {
      direta = {'success': false, 'error': 'direta_excecao'};
    }
    final diretaValida = await _validarFaturaDaTaxa(direta, address, sats);
    if (diretaValida != null) return diretaValida;
    // Resultado direto com fatura mas inválido: rejeitar sem nova consulta.
    if (direta['success'] != false || direta['invoice'] != null) {
      return {'success': false, 'error': 'fatura_direta_invalida'};
    }
    broLog('💼 [v996] fatura direta indisponível — tentando pelo bro-api');
    try {
      final path = '/platform-fee/invoice'
          '?address=${Uri.encodeQueryComponent(address)}'
          '&sats=$sats'
          '&comment=${Uri.encodeQueryComponent(comment)}';
      final resp = apiGetOverride != null
          ? await apiGetOverride!(path)
          : await ApiService().get(path);
      if (resp == null || resp['success'] != true) return direta;
      final valida = await _validarFaturaDaTaxa(resp, address, sats);
      if (valida == null) {
        broLog('🚫 [v996] fatura do bro-api inválida — não paga');
        return {'success': false, 'error': 'fatura_backend_invalida'};
      }
      return valida;
    } catch (_) {
      broLog('⚠️ [v996] fatura pelo bro-api falhou');
      return direta;
    }
  }

  @visibleForTesting
  static Future<Map<String, dynamic>> faturaDaTaxaForTest(
          String address, int sats) =>
      _faturaDaTaxa(address: address, sats: sats, comment: 'teste');

  /// Indica se o acesso ao histórico da carteira já foi registrado (carteira pronta).
  static bool get hasWalletHistoryFetcher => _walletHistoryFetcher != null;

  /// Verifica se um paymentHash consta como pago no histórico REAL da carteira.
  static Future<bool> _hashConfirmedInWallet(String paymentHash) async {
    if (_walletHistoryFetcher == null || paymentHash.isEmpty) return false;
    try {
      final payments = await _walletHistoryFetcher!();
      for (final p in payments) {
        final hash = (p is Map ? (p['paymentHash'] ?? '') : '').toString();
        final type = (p is Map ? (p['type'] ?? p['direction'] ?? '') : '')
            .toString()
            .toLowerCase();
        final isSent = type == 'sent' ||
            type.contains('send') ||
            type.contains('enviado') ||
            type.contains('outgoing');
        final status =
            (p is Map ? (p['status'] ?? '') : '').toString().toLowerCase();
        final isCompleted = status == 'complete' ||
            status == 'completed' ||
            status == 'paymentstatus.completed';
        if (isSent && isCompleted && hash == paymentHash) return true;
      }
      return false;
    } catch (e) {
      broLog('⚠️ _hashConfirmedInWallet: $e');
      return false;
    }
  }

  /// v747: marca a ordem como taxa-paga LOCALMENTE (quando a carteira provou
  /// que o valor saiu mas a ordem não tinha hash gravado).
  static Future<void> markFeePaidLocal(String orderId) async {
    _paidOrderIds.add(orderId);
    await _savePaidOrderIds();
  }

  /// v747: procura no histórico REAL da carteira um ENVIO do valor exato da
  /// taxa dentro da janela [referência − 2h, + 48h]. Usado pelo FeeReconcile
  /// para ordens da era-hash que ficaram sem feePaymentHash (a taxa FALHOU na
  /// conclusão — caso real 07/11: eb547393/c705cc55, ~768/~393 sats órfãos).
  /// A descrição LNURL não chega ao histórico, então a prova é valor exato +
  /// janela. Dúvida (sem timestamp, fetch falhou) → false → NÃO paga.
  static Future<bool> feeFoundInWallet(
      {required int feeSats, required DateTime reference}) async {
    final estado =
        await feeStateInWallet(feeSats: feeSats, reference: reference);
    return estado == FeeWalletState.paga;
  }

  /// v983 [R4 - DINHEIRO]: estado da taxa na carteira. TRES estados.
  ///
  /// ## O furo que isto fecha
  ///
  /// O corte anterior tratava `pending` como "nao paga". Cenario de risco:
  ///
  /// 1. a taxa sai e o pagamento fica PENDENTE;
  /// 2. o app e fechado nesse meio (o hash ainda nao foi gravado, e a trava
  ///    `_paidOrderIds` era so de memoria);
  /// 3. na volta, o pendente nao conta como encontrado e o app PAGA DE NOVO;
  /// 4. se o primeiro liquidar, a taxa foi cobrada DUAS VEZES do usuario.
  ///
  /// Agora:
  ///
  /// | Estado | Significado | FeeReconcile |
  /// |---|---|---|
  /// | `paga` | `completed` na janela | marca como paga, nao paga de novo |
  /// | `emVoo` | `pending` na janela | NAO paga e NAO marca; reavalia depois |
  /// | `naoPaga` | nada, ou so `failed`/`error` | pode pagar |
  static Future<FeeWalletState> feeStateInWallet({
    required int feeSats,
    required DateTime reference,
  }) async {
    if (_walletHistoryFetcher == null || feeSats <= 0) {
      return FeeWalletState.naoPaga;
    }
    try {
      final payments = await _walletHistoryFetcher!();
      final refMs = reference.millisecondsSinceEpoch;
      var viuEmVoo = false;
      for (final p in payments) {
        if (p is! Map) continue;
        final dir =
            (p['direction'] ?? p['type'] ?? '').toString().toUpperCase();
        final isSent = dir.contains('ENVIADO') ||
            dir.contains('SEND') ||
            dir.contains('OUTGOING');
        if (!isSent) continue;

        final rawAmt = p['amount'] ?? p['amountSats'];
        final amt =
            rawAmt is num ? rawAmt.toInt() : int.tryParse('$rawAmt') ?? 0;
        if (amt != feeSats) continue;
        final rawTs = p['timestamp'];
        var ts = rawTs is num ? rawTs.toInt() : int.tryParse('$rawTs') ?? 0;
        if (ts <= 0) continue;
        if (ts > 9999999999) ts = ts ~/ 1000; // ms -> s
        final payMs = ts * 1000;
        if (payMs < refMs - 2 * 3600 * 1000 ||
            payMs > refMs + 48 * 3600 * 1000) {
          continue;
        }

        final statusStr = (p['status'] ?? '').toString().toLowerCase();
        if (statusStr.contains('failed') || statusStr.contains('error')) {
          // Nao saiu dinheiro: nao conta como paga nem como em voo.
          continue;
        }
        if (statusStr.contains('pending')) {
          // Em transito: nem paga de novo, nem marca como paga.
          viuEmVoo = true;
          continue;
        }
        broLog('feeStateInWallet: envio de $feeSats sats LIQUIDADO '
            'na janela da ordem');
        return FeeWalletState.paga;
      }
      if (viuEmVoo) {
        broLog('feeStateInWallet: envio de $feeSats sats EM VOO '
            '(pending) - nao paga de novo, reavalia depois');
        return FeeWalletState.emVoo;
      }
      return FeeWalletState.naoPaga;
    } catch (e) {
      broLog('feeStateInWallet: $e');
      return FeeWalletState.naoPaga;
    }
  }

  /// Consulta única, somente para referências já vinculadas ao comprador.
  /// Uma página incompleta ou uma falha nunca autoriza um novo envio.
  static Future<Set<String>> settledFeeReferences(Set<String> wanted) async {
    final fetch = _walletHistoryFetcher;
    if (fetch == null || wanted.isEmpty) return {};
    final rows = await fetch();
    if (!identical(fetch, _walletHistoryFetcher)) return {};
    return _settledFromRows(rows, wanted);
  }

  static bool _outgoingFee(Map p) {
    const outgoing = {'sent', 'send', 'enviado', 'outgoing', 'paymenttype.send'};
    final directions = [p['type'], p['direction']].where((v) => v != null && v != '');
    return directions.isNotEmpty &&
        directions.every((v) => v is String && outgoing.contains(v.toLowerCase())) &&
        p['internalConversion'] != true;
  }

  static Set<String> _settledFromRows(List<dynamic> rows, Set<String> wanted) {
    final confirmed = <String>{};
    final ambiguous = <String>{};
    final aliases = <String, String>{};
    final conflicts = <String>{};
    const settled = {'complete', 'completed', 'paymentstatus.completed'};
    for (final p in rows) {
      if (p is! Map) continue;
      final hash = Order.validReceiptLink(p['paymentHash'])?.toLowerCase();
      final id = Order.validReceiptLink(p['id'])?.toLowerCase();
      // Detecta colisões mesmo se só uma das duas linhas for candidata.
      if (hash != null && id != null && hash != id) {
        void bind(String a, String b) {
          final previous = aliases.putIfAbsent(a, () => b);
          if (previous != b) conflicts.addAll([a, b, previous]);
        }
        bind(hash, id);
        bind(id, hash);
      }
      // Uma saída Spark pode trazer UUID no lugar de hash. Os dois campos
      // de uma única saída não podem comprovar duas ordens distintas.
      final refs = <String>{
        if (hash != null && wanted.contains(hash)) hash,
        if (id != null && id.length == 36 && wanted.contains(id)) id,
      };
      if (refs.isEmpty) continue;
      if (refs.length > 1) {
        ambiguous.addAll(refs);
        continue;
      }
      final ref = refs.single;
      final status = (p['status'] ?? '').toString().toLowerCase();
      if (_outgoingFee(p) && settled.contains(status)) {
        confirmed.add(ref);
      } else {
        ambiguous.add(ref);
      }
    }
    return confirmed.difference(ambiguous).difference(conflicts);
  }

  /// Grava só a trava antirrepetição. Não altera recibos ou saldos.
  static Future<void> rememberConfirmedFees(Iterable<String> orderIds) async {
    final count = _paidOrderIds.length;
    _paidOrderIds.addAll(orderIds);
    if (_paidOrderIds.length != count) await _savePaidOrderIds();
  }

  /// Chamado pelo OrderProvider: verifica se a taxa da ordem já foi paga,
  /// usando o paymentHash salvo na ordem (se houver) confirmado na carteira.
  static Future<bool> isFeePaidVerified(
      String orderId, String? orderFeeHash) async {
    if (_paidOrderIds.contains(orderId)) return true;
    if (orderFeeHash != null && orderFeeHash.isNotEmpty) {
      if (await _hashConfirmedInWallet(orderFeeHash)) {
        _paidOrderIds.add(orderId);
        await _savePaidOrderIds();
        return true;
      }
    }
    return false;
  }

  // Fila de uma única parcela por ordem. Só o trecho de leitura/gravação
  // é serializado; uma consulta de rede não prende as outras ordens.
  static Future<void> _queueTail = Future.value();
  static final _foundationBusy = <String>{};
  static bool _retryingFoundation = false;

  static String? _ownerOf(String id) {
    try {
      final owner = _receiptOwnerFor?.call(id);
      return owner == null || owner.trim().isEmpty ? null : owner;
    } catch (_) {
      return null;
    }
  }

  static Future<T> _withQueue<T>(
      Future<T> Function(SharedPreferences, List<Map<String, dynamic>>) task) {
    final op = _queueTail.then((_) async {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_pendingFoundationKey) ?? '[]';
      final entries = (jsonDecode(raw) as List).cast<Map<String, dynamic>>();
      return task(prefs, entries);
    });
    _queueTail = op.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return op;
  }

  static Future<bool> _hasFoundationRecord(String id) async {
    try {
      return await _withQueue((_, entries) async =>
          entries.any((entry) => entry['orderId'] == id));
    } catch (_) {
      // Fila ilegível não equivale a fila vazia.
      return true;
    }
  }

  // Compare-and-set local: um instantâneo antigo ou duplicado nunca autoriza
  // envio, nem pode apagar uma pendência mais recente de outra tentativa.
  static Future<bool> _replaceFoundation(
      String id, Map<String, dynamic>? expected, Map<String, dynamic>? next) =>
      _withQueue((prefs, entries) async {
        final matches = entries.where((e) => e['orderId'] == id).toList();
        if (expected == null) {
          if (matches.isNotEmpty || next == null) return false;
          entries.add(next);
        } else {
          if (matches.length != 1 || !mapEquals(matches.single, expected)) {
            return false;
          }
          final index = entries.indexOf(matches.single);
          if (next == null) {
            entries.removeAt(index);
          } else {
            entries[index] = next;
          }
        }
        return prefs.setString(_pendingFoundationKey, jsonEncode(entries));
      });

  static Future<bool> _payFoundationShare(FeeSplit split, String id,
      {required String? owner, required int revision, required Object? transport,
      _RecordPart? writer, Map<String, dynamic>? previous}) async {
    if (!split.hasSplit) return true;
    if (id.isEmpty || !_foundationBusy.add(id)) return false;
    final pay = _payInvoiceCallback;
    bool sameSession() => revision == _receiptRevision &&
        owner == _ownerOf(id) && identical(transport, _payInvoiceCallback);
    try {
      final attempts = previous?['attempts'] as int? ?? 0;
      if (attempts < 0 || attempts >= 5) return false;
      final entry = <String, dynamic>{
        'version': 2, 'orderId': id, 'owner': owner,
        'address': split.foundationAddress, 'sats': split.foundationSats,
        'attempts': attempts + 1, 'state': 'unissued',
        'createdAt': previous?['createdAt'] ?? DateTime.now().toIso8601String(),
      };
      if (previous != null && !sameSession()) return false;
      if (!await _replaceFoundation(id, previous, entry)) return false;
      if (pay == null || !sameSession()) return false;
      final result = await _faturaDaTaxa(
        address: split.foundationAddress,
        sats: split.foundationSats,
        comment: 'Bro Foundation Fee - ${id.length > 8 ? id.substring(0, 8) : id}',
      );
      final invoice = result['invoice'];
      if (result['success'] != true || invoice is! String ||
          invoice.isEmpty || !sameSession()) return false;
      final hash = Order.validReceiptLink(result['paymentHash']);
      if (hash == null || hash.length != 64 || !sameSession()) return false;
      // Barreira durável ANTES do transporte. Queda, exceção ou timeout
      // deixam "inFlight"; isso nunca se transforma em autorização de envio.
      final inFlight = {...entry, 'state': 'inFlight', 'hash': hash};
      if (!await _replaceFoundation(id, entry, inFlight)) return false;
      await _registrarHashParaHistorico(hash);
      await writer?.call(ReceiptPart.foundation, hash);
      if (!sameSession()) return false;
      final response = await pay(invoice);
      if (response == null || !sameSession()) return false;
      final payment = response['payment'];
      if (payment is! Map || Order.validReceiptLink(payment['paymentHash']) != hash) {
        return false; // keep the reservation until the wallet can prove the outcome
      }
      final status = payment['status']?.toString().toLowerCase();
      final conclusive = response['pending'] != true &&
          response['mayStillSucceed'] != true;
      final ok = conclusive && response['success'] == true &&
          const {'paymentstatus.completed','completed','complete'}.contains(status);
      final failed = conclusive && response['success'] == false &&
          response['mayStillSucceed'] == false &&
          const {'paymentstatus.failed','failed'}.contains(status);
      if (ok || failed) {
        await _replaceFoundation(id, inFlight,
            ok ? null : {...inFlight, 'state': 'failed'});
      }
      if (sameSession()) {
        await writer?.call(ReceiptPart.foundation, hash, response);
        await _registrarIdDoEnvio(response);
        await _registrarHashParaHistorico(hash);
      }
      return ok;
    } catch (_) {
      // Nunca desfazer a trava nem declarar falha definitiva por exceção.
      return false;
    } finally {
      _foundationBusy.remove(id);
    }
  }

  /// Só repete se não houve envio ou se a carteira confirmou falha definitiva.
  /// Uma baixa posterior remove a pendência sem criar fatura.
  static Future<int> retryPendingFoundationShares() async {
    if (_retryingFoundation) return 0;
    _retryingFoundation = true;
    var paid = 0;
    final revision = _receiptRevision;
    final transport = _payInvoiceCallback;
    final fetch = _walletHistoryFetcher;
    try {
      final entries = await _withQueue((_, list) async => list.toList());
      final ids = <String>{}, hashes = <String>{};
      final duplicates = <String>{};
      for (final entry in entries) {
        final id = entry['orderId'];
        final hash = entry['hash'];
        if (id is String && !ids.add(id)) duplicates.add(id);
        if (hash is String && !hashes.add(hash)) duplicates.add(hash);
      }
      List<dynamic>? rows;
      for (final entry in entries) {
        final id = entry['orderId'], owner = entry['owner'];
        final sats = entry['sats'], attempts = entry['attempts'];
        final state = entry['state'], hash = entry['hash'];
        if (entry['version'] != 2 || id is! String || id.isEmpty ||
            duplicates.contains(id) || duplicates.contains(hash) ||
            owner is! String || owner.isEmpty || _ownerOf(id) != owner ||
            _activeFees.contains(id) || _foundationBusy.contains(id) ||
            revision != _receiptRevision ||
            !identical(transport, _payInvoiceCallback) ||
            entry['address'] != AppConfig.platformLightningAddress ||
            !AppConfig.isPlatformLightningAddressValid ||
            sats is! int || sats <= 0 || attempts is! int || attempts < 0) continue;
        // Zero não é uma tentativa. Uma reserva incerta fica retida.
        if (attempts == 0) {
          final proof = entry['primaryRef'];
          if (state != 'ready' || hash != null || proof is! String ||
              proof.length != 64 || Order.validReceiptLink(proof) != proof ||
              !_paidOrderIds.contains(id)) continue;
        } else if (state == 'ready') {
          continue;
        }
        if (state == 'inFlight' || state == 'failed') {
          if (hash is! String || hash.length != 64 ||
              Order.validReceiptLink(hash) != hash || fetch == null) continue;
          rows ??= await fetch();
          if (!identical(fetch, _walletHistoryFetcher) ||
              revision != _receiptRevision || _ownerOf(id) != owner) break;
          final matching = rows.whereType<Map>().where((p) =>
              Order.validReceiptLink(p['paymentHash']) == hash).toList();
          if (matching.isNotEmpty) {
            if (_settledFromRows(rows, {hash}).contains(hash)) {
              await _replaceFoundation(id, entry, null);
              continue;
            }
            // Um estado conflitante prevalece sobre o retorno anterior.
            if (!matching.every((p) => _outgoingFee(p) &&
                const {'paymentstatus.failed', 'failed'}.contains(
                    p['status']?.toString().toLowerCase()))) continue;
          }
          if (state != 'failed') continue;
        } else if ((state != 'unissued' && state != 'ready') || hash != null) {
          continue;
        }
        if (attempts >= 5 || transport == null) continue;
        final split = FeeSplit(primaryAddress: '', primarySats: 0,
            foundationAddress: AppConfig.platformLightningAddress,
            foundationSats: sats);
        if (await _payFoundationShare(split, id, previous: entry,
            owner: owner, revision: revision, transport: transport,
            writer: _writerFor(id))) paid++;
      }
    } catch (_) {
      // Sem leitura confiável, conservar a fila.
    } finally {
      _retryingFoundation = false;
    }
    return paid;
  }

  /// ETAPA 2 (roteamento de taxa p/ coordinator): resolve para qual endereço
  /// Lightning a taxa vai.
  /// - Se o usuário escolheu um coordinator específico (não "Automático") e ele
  ///   tem endereço Lightning válido, a taxa vai para ELE.
  /// - Senão (Automático), usa o endereço fixo atual (Bro original) — mesmo
  ///   comportamento de sempre.
  ///
  /// v857: quando há coordinator, a taxa é DIVIDIDA — 80% para o coordinator e
  /// 20% para a fundação (decisão da Carol, 26/11). Ver [resolveFeeSplit].
  static Future<String> _resolveFeeDestination() async {
    final split = await resolveFeeSplit();
    return split.primaryAddress;
  }

  /// v857: resolve o split da taxa da plataforma.
  ///
  /// Regra comercial (Carol, 26/11): o coordinator fica com **80%** de tudo o
  /// que recebe; **20%** vai para a fundação (desenvolvimento do código).
  ///
  /// Sem coordinator escolhido (Automático), 100% vai para o endereço da
  /// plataforma — comportamento idêntico ao anterior.
  ///
  /// Retorna um [FeeSplit] com os dois destinos e os valores em sats. Quando
  /// `foundationSats == 0` (sem coordinator, ou taxa de 1 sat), só há um envio.
  static Future<FeeSplit> resolveFeeSplit({int totalFeeSats = 0}) async {
    try {
      final svc = CoordinatorService();
      await svc.loadSelection();
      if (!svc.isAutomatic) {
        // Tenta o cache (rápido). Se estiver vazio (ex.: usuário escolheu mas a
        // tela fechou antes de gravar o cache), busca da rede para não cair no
        // padrão por um detalhe de timing.
        var cards = await svc.loadCachedCards();
        var card = svc.selectedCard(cards);
        if (card == null) {
          cards = await svc.fetchCoordinatorCards();
          card = svc.selectedCard(cards);
        }
        if (card != null && card.lnAddress.isNotEmpty) {
          // v876 [SEGURANÇA — anti self-dealing]: a fatia da fundação vai
          // SEMPRE para o endereço da plataforma, NUNCA para a tag
          // `foundation` do cartão.
          //
          // O cartão é um evento Nostr público (kind 30082) que qualquer um
          // publica. Antes, um coordinator malicioso anunciava `ln`=ele e
          // `foundation`=ele e capturava 100% da taxa — os 20% da fundação
          // eram inexigíveis. A tag continua no cartão como informação, mas
          // não decide o destino do dinheiro.
          final foundationAddr = AppConfig.platformLightningAddress;
          if (card.foundationLnAddress.isNotEmpty &&
              card.foundationLnAddress != foundationAddr) {
            broLog('🛡️ v876: cartão ${card.name} anuncia fundação '
                '${card.foundationLnAddress} — IGNORADO (destino fixo: '
                '$foundationAddr)');
          }

          return FeeSplit.forCard(card, totalFeeSats);
        }
      }
    } catch (e) {
      broLog('⚠️ resolveFeeSplit: fallback p/ padrão ($e)');
    }
    return FeeSplit.automatic(totalFeeSats);
  }

  // A seleção global só vale para a PRÓXIMA ordem. Nenhum endereço
  // recebido na ordem serve como destino. Na dúvida, não pedir fatura.
  static Future<FeeSplit?> resolveOrderFeeSplit(Order order, int sats) async {
    final key = order.localCoordinatorPubkey;
    if (key == null || order.id.isEmpty || sats <= 0) return null;
    final metadata = order.metadata;
    if (metadata != null && metadata.containsKey('coordinatorPubkey') &&
        metadata['coordinatorPubkey'] != key) {
      return null;
    }
    if (key.isEmpty) return FeeSplit.automatic(sats);
    if (!CoordinatorService.isApproved(key)) return null;
    final cards = await CoordinatorService().loadCachedCards();
    final matching = cards.where((card) => card.pubkey == key);
    if (matching.length != 1) return null;
    final card = matching.single;
    if (!RegExp(r'^[^@\s]+@[^@\s]+$').hasMatch(card.lnAddress)) return null;
    return FeeSplit.forCard(card, sats);
  }

  /// Inicializa o serviço carregando ordens já pagas do storage
  static Future<void> initialize() async {
    final prefs = await SharedPreferences.getInstance();
    final paidIds = prefs.getStringList(_paidOrderIdsKey) ?? [];
    _paidOrderIds.clear();
    _paidOrderIds.addAll(paidIds);
    final hashes = prefs.getStringList(_feePaymentHashesKey) ?? [];
    _feePaymentHashes.clear();
    _feePaymentHashes.addAll(hashes);
    broLog(
        '💼 PlatformFeeService inicializado com ${_paidOrderIds.length} ordens já pagas, ${_feePaymentHashes.length} hashes');

    // MIGRAÇÃO ÚNICA (remover depois de rodar 1x): marca as 3 ordens de teste que
    // foram re-pagas durante o debug do FeeReconcile, para o teste da correção
    // começar limpo SEM re-pagar. Essas ordens já tiveram a taxa paga várias
    // vezes; não podem ser pagas de novo. Roda uma vez (guardada por flag).
    const migrationFlag = 'fee_reconcile_migration_20260824_done';
    final alreadyMigrated = prefs.getBool(migrationFlag) ?? false;
    if (!alreadyMigrated) {
      const legacyOrders = [
        '7553fb25-29f8-4cd4-ae1d-5b49e7bdef99',
        'b620259f',
        '9a656378-1366-49a4-abdd-4b6ba04e297a',
      ];
      for (final id in legacyOrders) {
        _paidOrderIds.add(id);
      }
      await _savePaidOrderIds();
      await prefs.setBool(migrationFlag, true);
      broLog(
          '💼 [migração] ordens de teste marcadas como pagas (não re-pagar): ${legacyOrders.length}');
    }
  }

  /// Verifica se uma ordem é uma das ordens de teste legadas (por prefixo).
  /// Usado no filtro do FeeReconcile para pular mesmo se o ID tiver variação.
  static bool isLegacyTestOrder(String orderId) {
    return orderId.startsWith('7553fb25') ||
        orderId.startsWith('b620259f') ||
        orderId.startsWith('9a656378');
  }

  /// Salva o registro de ordens pagas no storage
  static Future<void> _savePaidOrderIds() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_paidOrderIdsKey, _paidOrderIds.toList());
  }

  /// Verifica se a coleta automática está habilitada
  /// DESABILITADO até termos infraestrutura própria
  static Future<bool> isAutoCollectionEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_autoCollectionKey) ?? false;
  }

  /// Habilita/desabilita coleta automática
  /// USE APENAS quando tivermos servidor próprio ou Breez permitir
  static Future<void> setAutoCollection(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_autoCollectionKey, enabled);
  }

  /// Registra uma taxa de transação (TRACKING ONLY)
  /// Chamado quando um pagamento é confirmado
  /// A taxa é registrada mas NÃO cobrada do provedor
  ///
  /// v856: IDEMPOTENTE por orderId. Antes cada chamada fazia `records.add()`
  /// sem checar — e há vários call sites que chamam sem guarda
  /// (payment_screen, lightning_payment_screen, escrow_split_service,
  /// order_status_screen). A mesma ordem podia gerar 2-3 registros e inflar
  /// "Total Histórico"/"Taxas Pendentes" no admin. Agora o primeiro registro
  /// vence e os seguintes são ignorados.
  static Future<void> recordFee({
    required String orderId,
    required double transactionBrl,
    required int transactionSats,
    required String providerPubkey,
    required String clientPubkey,
  }) async {
    final prefs = await SharedPreferences.getInstance();

    // Carregar registros existentes
    final existingJson = prefs.getString(_feeRecordsKey);
    List<Map<String, dynamic>> records = [];
    if (existingJson != null) {
      records = List<Map<String, dynamic>>.from(jsonDecode(existingJson));
    }

    if (orderId.isNotEmpty && records.any((r) => r['orderId'] == orderId)) {
      broLog('💼 Taxa da ordem ${orderId.length > 8 ? orderId.substring(0, 8) : orderId} já registrada — ignorando duplicata');
      return;
    }

    // Calcular taxa
    final feeBrl = transactionBrl * platformFeePercent;
    final feeSats = (transactionSats * platformFeePercent).round();

    // Criar registro
    final record = {
      'orderId': orderId,
      'timestamp': DateTime.now().toIso8601String(),
      'transactionBrl': transactionBrl,
      'transactionSats': transactionSats,
      'feeBrl': feeBrl,
      'feeSats': feeSats,
      'providerPubkey': providerPubkey,
      'clientPubkey': clientPubkey,
      'collected': false, // Marca se a taxa foi efetivamente transferida
    };

    // Adicionar novo registro
    records.add(record);

    // Salvar
    await prefs.setString(_feeRecordsKey, jsonEncode(records));
  }

  /// Obtém todos os registros de taxas
  static Future<List<Map<String, dynamic>>> getAllFeeRecords() async {
    final prefs = await SharedPreferences.getInstance();
    final json = prefs.getString(_feeRecordsKey);
    if (json == null) return [];
    return List<Map<String, dynamic>>.from(jsonDecode(json));
  }

  /// Obtém taxas pendentes (não coletadas)
  static Future<List<Map<String, dynamic>>> getPendingFees() async {
    final records = await getAllFeeRecords();
    return records.where((r) => r['collected'] != true).toList();
  }

  /// Calcula total de taxas pendentes
  static Future<Map<String, dynamic>> getPendingTotals() async {
    final pending = await getPendingFees();

    double totalBrl = 0;
    int totalSats = 0;

    for (final record in pending) {
      totalBrl += (record['feeBrl'] as num?)?.toDouble() ?? 0;
      totalSats += (record['feeSats'] as num?)?.toInt() ?? 0;
    }

    return {
      'totalBrl': totalBrl,
      'totalSats': totalSats,
      'count': pending.length,
      'records': pending,
    };
  }

  /// Calcula total histórico (todas as taxas)
  static Future<Map<String, dynamic>> getHistoricalTotals() async {
    final records = await getAllFeeRecords();

    double totalBrl = 0;
    int totalSats = 0;
    double collectedBrl = 0;
    int collectedSats = 0;

    for (final record in records) {
      final feeBrl = (record['feeBrl'] as num?)?.toDouble() ?? 0;
      final feeSats = (record['feeSats'] as num?)?.toInt() ?? 0;

      totalBrl += feeBrl;
      totalSats += feeSats;

      if (record['collected'] == true) {
        collectedBrl += feeBrl;
        collectedSats += feeSats;
      }
    }

    return {
      'totalBrl': totalBrl,
      'totalSats': totalSats,
      'collectedBrl': collectedBrl,
      'collectedSats': collectedSats,
      'pendingBrl': totalBrl - collectedBrl,
      'pendingSats': totalSats - collectedSats,
      'totalTransactions': records.length,
    };
  }

  /// Marca taxas como coletadas
  static Future<void> markAsCollected(List<String> orderIds) async {
    final prefs = await SharedPreferences.getInstance();
    final records = await getAllFeeRecords();

    for (var record in records) {
      if (orderIds.contains(record['orderId'])) {
        record['collected'] = true;
        record['collectedAt'] = DateTime.now().toIso8601String();
      }
    }

    await prefs.setString(_feeRecordsKey, jsonEncode(records));
  }

  /// Marca todas as taxas pendentes como coletadas
  static Future<int> markAllAsCollected() async {
    final pending = await getPendingFees();
    final orderIds = pending.map((r) => r['orderId'] as String).toList();
    await markAsCollected(orderIds);
    return orderIds.length;
  }

  /// Limpa todos os registros (use com cuidado!)
  static Future<void> clearAllRecords() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_feeRecordsKey);
    await prefs.remove(_totalCollectedKey);
  }

  /// Exporta registros para JSON (backup)
  static Future<String> exportToJson() async {
    final records = await getAllFeeRecords();
    final totals = await getHistoricalTotals();

    return jsonEncode({
      'exportDate': DateTime.now().toIso8601String(),
      'totals': totals,
      'records': records,
    });
  }

  // ========== ENVIO REAL DA TAXA ==========

  // Callback para efetuar o pagamento (será injetado pelo LightningProvider)
  static Future<Map<String, dynamic>?> Function(String invoice)?
      _payInvoiceCallback;
  static String _currentBackend = 'unknown';

  // IMPORTANTE: Registro de ordens que já tiveram a taxa paga para evitar duplicação
  static final Set<String> _paidOrderIds = {};
  static final Set<String> _feePaymentHashes = {};

  /// Configura o callback de pagamento (chamar na inicialização do app)
  static void setPaymentCallback(
    Future<Map<String, dynamic>?> Function(String invoice) callback,
    String backend,
  ) {
    _payInvoiceCallback = callback;
    _currentBackend = backend;
    broLog('💼 PlatformFeeService configurado com backend: $backend');
  }

  /// Verifica se a taxa já foi paga para uma ordem específica
  static bool isFeePaid(String orderId) {
    return _paidOrderIds.contains(orderId);
  }

  /// Retorna os payment hashes de taxas da plataforma (para filtrar no histórico)
  static Set<String> get feePaymentHashes =>
      Set.unmodifiable(_feePaymentHashes);

  /// Registra um payment hash de taxa para que seja ocultado do histórico da carteira.
  /// Usado por taxas internas (ex.: taxa BRIX de 0,5%) que devem ser invisíveis ao usuário.
  static Future<void> registerFeePaymentHash(String hash) async {
    if (hash.isEmpty) return;
    await _saveFeePaymentHash(hash);
  }

  /// Salva um payment hash de taxa no storage
  static Future<void> _saveFeePaymentHash(String hash) async {
    _feePaymentHashes.add(hash);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_feePaymentHashesKey, _feePaymentHashes.toList());
  }

  /// v989: grava o hash da taxa para o histórico da carteira ANTES de pagar.
  ///
  /// Antes só entrava quando o pagamento voltava com sucesso e com hash:
  /// tentativa que falhou, que ficou pendente ou a fatia da fundação
  /// apareciam na carteira como "Enviado" avulso. Este conjunto só serve
  /// para esconder do histórico — não decide cobrança — então erro aqui
  /// nunca impede o pagamento.
  static Future<void> _registrarHashParaHistorico(String? hash) async {
    if (hash == null || hash.isEmpty) return;
    try {
      await _saveFeePaymentHash(hash);
    } catch (e) {
      broLog('⚠️ [Taxa] hash não registrado para o histórico: $e');
    }
  }

  /// v994: logo após o envio o Spark lista a transferência SEM detalhes:
  /// sem hash Lightning, sem fatura e com valor = taxa + rede. O histórico

  static Future<void> _registrarIdDoEnvio(Map<String, dynamic>? resultado) =>
      _registrarHashParaHistorico(resultado?['payment']?['id']?.toString());

  /// Limpa o registro de ordens pagas (usar apenas em casos especiais)
  static Future<void> clearPaidOrders() async {
    _paidOrderIds.clear();
    await _savePaidOrderIds();
    broLog('💼 Registro de taxas pagas limpo');
  }

  /// Registra uma ordem como tendo taxa paga (e persiste no storage)
  static Future<void> _markOrderAsPaid(String orderId) async {
    _paidOrderIds.add(orderId);
    await _savePaidOrderIds();
  }

  static Future<bool> isFeePaymentConfirmed(String paymentHash) {
    return _hashConfirmedInWallet(paymentHash);
  }

  // Uma operação em curso não é uma operação liquidada. Em especial,
  // salvar o sucesso de B não pode persistir como paga a tentativa A.
  static final _activeFees = <String>{};
  // Compartilhar apenas a consulta do mesmo hash. Um envio nunca espera
  // nem adquire a permissão de transporte de outra operação.
  static final _feeChecks =
      <(String, String, String?, int, DateTime?), Future<bool>>{};
  // Fora das ordens, manter o bloqueio em memória sem confundi-lo com
  // a lista persistida de pagamentos concluídos.
  static final _pendingServices = <String>{};

  // No SDK, uma saída Spark nativa pode repetir seu UUID em paymentHash.
  // Um hash Lightning divergente não é um alias válido da fatura emitida.
  static bool _conflictingReference(Object? payment, String? issued) {
    if (payment is! Map) return false;
    final raw = payment['paymentHash'];
    if (raw == null || raw == '') return false;
    final hash = Order.validReceiptLink(raw);
    if (hash == null) return true;
    if (hash == Order.validReceiptLink(issued)) return false;
    return hash.length != 36 || hash != Order.validReceiptLink(payment['id']);
  }

  /// Apenas uma pista para procurar a saída na carteira, nunca uma baixa.
  /// A fatura em si não sai do fluxo de envio. Não usar o recibo da tela.
  static String? pendingPrimaryReference(
      SharedPreferences prefs, String owner, String id) =>
      FeeAttempt.read(prefs, owner, id)?.reference.toLowerCase();

  /// Envia a taxa da plataforma para o Lightning Address configurado
  /// Retorna true se o pagamento foi bem sucedido OU se já foi pago anteriormente
  static Future<bool> sendPlatformFee({
    required String orderId,
    required int totalSats,
    Order? feeOrder,
    String?
        knownFeeHash, // paymentHash da taxa salvo na ordem (se já paga antes)
    double? feePercentOverride,
    Future<void> Function(String paymentHash)? onPaid,
    Future<void> Function(String invoice, String paymentHash)? onAttempt,
    int maxNetworkFeeSats = 0,
    DateTime? referenciaDaOrdem,
    @visibleForTesting
    Future<bool> Function(String paymentHash)? hashConfirmedOverride,
  }) async {
    if (orderId.isEmpty || totalSats <= 0) return false;
    final check = knownFeeHash == null || knownFeeHash.isEmpty
        ? null
        : (orderId, knownFeeHash, _ownerOf(orderId), _receiptRevision, referenciaDaOrdem);
    if (!_activeFees.add(orderId)) {
      final existing = check == null ? null : _feeChecks[check];
      return existing == null ? false : await existing;
    }
    try {
      final result = _sendFeeOnce(
        orderId: orderId, totalSats: totalSats, knownFeeHash: knownFeeHash,
        feeOrder: feeOrder,
        feePercentOverride: feePercentOverride, onPaid: onPaid,
        onAttempt: onAttempt, referenciaDaOrdem: referenciaDaOrdem,
        hashConfirmedOverride: hashConfirmedOverride,
      );
      if (check != null) _feeChecks[check] = result;
      return await result;
    } finally {
      if (check != null) _feeChecks.remove(check);
      _activeFees.remove(orderId);
    }
  }

  static Future<bool> _sendFeeOnce({
    required String orderId,
    required int totalSats,
    required Order? feeOrder,
    String? knownFeeHash,
    double? feePercentOverride,
    Future<void> Function(String paymentHash)? onPaid,
    Future<void> Function(String invoice, String paymentHash)? onAttempt,
    DateTime? referenciaDaOrdem,
    Future<bool> Function(String paymentHash)? hashConfirmedOverride,
  }) async {
    // v992 [DINHEIRO]: ao redescobrir que o provedor de uma ordem antiga já foi
    // pago, a taxa saiu na época (ou se perdeu). Cobrar agora pode ser em dobro.
    if (referenciaDaOrdem != null &&
        DateTime.now().difference(referenciaDaOrdem) > const Duration(days: 5)) {
      broLog('[FEE-TRACE] order=$orderId NAO cobrada: ordem antiga '
          '(ref=${referenciaDaOrdem.toIso8601String()})');
      return true;
    }

    // VERIFICAÇÃO CRÍTICA: Evitar pagamento duplicado
    if (_paidOrderIds.contains(orderId)) {
      if (knownFeeHash != null && knownFeeHash.isNotEmpty) {
        final confirmed = hashConfirmedOverride != null
            ? await hashConfirmedOverride(knownFeeHash)
            : await _hashConfirmedInWallet(knownFeeHash);
        if (confirmed) return true;
        broLog(
            '🛡️ Taxa da ordem ${orderId.length > 8 ? orderId.substring(0, 8) : orderId}: tentativa anterior não confirmada — NÃO repetir');
        return false;
      }
      broLog(
          '💼 Taxa já foi paga para ordem ${orderId.length > 8 ? orderId.substring(0, 8) : orderId} - ignorando');
      return true;
    }

    // ANTI RE-PAGAMENTO (definitivo): se a ordem já tem um paymentHash de taxa
    // salvo localmente E ele consta no
    // histórico real da carteira, a taxa JÁ foi paga — re-marca e NÃO re-paga.
    if (knownFeeHash != null && knownFeeHash.isNotEmpty) {
      final confirmed = hashConfirmedOverride != null
          ? await hashConfirmedOverride(knownFeeHash)
          : await _hashConfirmedInWallet(knownFeeHash);
      if (confirmed) {
        broLog(
            '💼 Taxa da ordem ${orderId.length > 8 ? orderId.substring(0, 8) : orderId} confirmada no histórico (hash) — SEM re-pagar');
        _paidOrderIds.add(orderId);
        await _savePaidOrderIds();
        return true;
      }
      // Um hash salvo é evidência de tentativa anterior. Histórico vazio,
      // incompleto ou indisponível NÃO autoriza uma nova cobrança.
      broLog(
          '🛡️ Taxa da ordem ${orderId.length > 8 ? orderId.substring(0, 8) : orderId}: hash salvo não confirmado — NÃO re-pagar');
      return false;
    }

    final revision = _receiptRevision;
    final owner = _ownerOf(orderId);
    final transport = _payInvoiceCallback;
    bool sameSession() => revision == _receiptRevision &&
        owner == _ownerOf(orderId) && identical(transport, _payInvoiceCallback);
    final isOrder = !orderId.startsWith('brix_') &&
        !orderId.startsWith('mkt_') && !orderId.startsWith('test_');
    // A reserva da outra parcela pode existir ANTES da resposta do transporte.
    // Mesmo se a trava principal sumiu, não reenviar o principal nem o total.
    if (_pendingServices.contains(orderId) ||
        await _hasFoundationRecord(orderId) || !sameSession()) return false;
    final key = FeeAttempt.key(orderId);
    final prefs = await SharedPreferences.getInstance();
    if (isOrder && prefs.containsKey(key)) return false;
    if (!sameSession()) return false;
    if (_paidOrderIds.contains(orderId)) return true;

    // A trava não é um recibo. Nunca persistir a fatura, nem liberar por
    // timeout, resultado nulo, falha na apresentação ou reinicialização.
    Map<String, dynamic>? reservation;
    Future<Map<String, dynamic>?> submit(String invoice, String? ref,
        {FeeSplit? split}) async {
      if (!sameSession() || _paidOrderIds.contains(orderId)) return null;
      if (isOrder) {
        final marker = jsonEncode({
          'owner': owner, 'orderId': orderId, 'ref': Order.validReceiptLink(ref),
          'part': (split?.hasSplit == true ? ReceiptPart.coordinator : ReceiptPart.full).name,
        });
        if (prefs.containsKey(key) || !await prefs.setString(key, marker)) return null;
      }
      if (!sameSession() || _paidOrderIds.contains(orderId)) {
        if (isOrder) await prefs.remove(key); // transporte ainda não chamado
        return null;
      }
      // A reserva não habilita o envio: registra a intenção antes do transporte.
      if (isOrder && split != null && split.hasSplit) {
        final reference = Order.validReceiptLink(ref);
        if (owner == null || reference == null || reference.length != 64) {
          await prefs.remove(key);
          return null;
        }
        final held = <String, dynamic>{
          'version': 2, 'orderId': orderId, 'owner': owner,
          'address': split.foundationAddress, 'sats': split.foundationSats,
          'attempts': 0, 'state': 'held', 'primaryRef': reference,
          'createdAt': DateTime.now().toIso8601String(),
        };
        if (!await _replaceFoundation(orderId, null, held)) return null;
        reservation = held;
        if (!sameSession() || _paidOrderIds.contains(orderId)) {
          if (await _replaceFoundation(orderId, held, null)) await prefs.remove(key);
          return null;
        }
      }
      if (!isOrder) _pendingServices.add(orderId);
      final result = await _payInvoiceCallback!(invoice);
      // Se a sessão ou o transporte mudou, preservar a reserva sem dar baixa.
      if (result == null || !sameSession()) return null;
      final payment = result['payment'];
      // Não contaminar o índice global, a ordem ou o recibo com uma saída
      // alheia. A barreira permanece mesmo se o transporte alegar sucesso.
      if (isOrder && _conflictingReference(payment, ref)) return null;
      final status = payment is Map
          ? payment['status']?.toString().toLowerCase() : null;
      final uncertain = result['pending'] == true ||
          result['mayStillSucceed'] == true;
      // A callback completion is not proof of a settled order fee. Keep
      // the original reservation on an incomplete or contradictory result.
      if (isOrder && result['success'] == true) {
        if (uncertain || payment is! Map ||
            !const {'completed', 'complete', 'paymentstatus.completed'}
                .contains(status)) {
          return null;
        }
        final nativeId = Order.validReceiptLink(payment['id']);
        final returned = Order.validReceiptLink(payment['paymentHash']);
        if (returned == null && nativeId?.length != 36) return null;
      }
      if (!uncertain && result['success'] == false &&
          result['mayStillSucceed'] == false &&
          const {'failed', 'paymentstatus.failed'}.contains(status) &&
          payment is Map && Order.validReceiptLink(ref) != null &&
          Order.validReceiptLink(payment['paymentHash']) == Order.validReceiptLink(ref)) {
        if (isOrder) {
          final held = reservation;
          if (held == null || await _replaceFoundation(orderId, held, null)) {
            await prefs.remove(key);
          }
        } else {
          _pendingServices.remove(orderId);
        }
      }
      if (result['success'] == true && (uncertain ||
          (status != null && !const {'completed', 'complete', 'paymentstatus.completed'}.contains(status)))) {
        return {...result, 'success': false, 'mayStillSucceed': true};
      }
      final held = reservation;
      if (held != null && result['success'] == true) {
        if (!sameSession() || payment is! Map ||
            Order.validReceiptLink(payment['paymentHash']) != held['primaryRef'] ||
            !const {'completed','complete','paymentstatus.completed'}.contains(status)) {
          return {...result, 'success': false, 'mayStillSucceed': true};
        }
        final ready = {...held, 'state': 'ready'};
        if (!await _replaceFoundation(orderId, held, ready)) return null;
        reservation = ready;
      }
      return result;
    }

    Future<void> confirm() async {
      _paidOrderIds.add(orderId);
      _pendingServices.remove(orderId);
      final saved = await prefs.setStringList(_paidOrderIdsKey, _paidOrderIds.toList());
      if (saved && isOrder) await prefs.remove(key);
    }

    // Calcular taxa da plataforma: 2% do valor total (mínimo 1 sat)
    final feePercent = feePercentOverride ?? AppConfig.platformFeePercent;
    final platformFeeRaw = (totalSats * feePercent).round();
    final platformFeeSats = platformFeeRaw < 1 ? 1 : platformFeeRaw;

    if (platformFeeSats <= 0) {
      broLog('💼 Taxa da plataforma = 0 sats, ignorando...');
      return true;
    }

    if (!AppConfig.isPlatformLightningAddressValid) {
      // vSEC: validação de FORMATO (não só isNotEmpty) — endereço malformado
      // no env.json falhava só em runtime, derrubando a taxa silenciosamente.
      broLog('⚠️ platformLightningAddress ausente ou malformado!');

      return false;
    }

    broLog('');
    broLog('💼 ════════════════════════════════════════════════');
    broLog('💼 ENVIANDO TAXA DA PLATAFORMA');
    broLog(
        '💼 Ordem: ${orderId.length > 8 ? orderId.substring(0, 8) : orderId}...');
    broLog('💼 Valor total: $totalSats sats');
    broLog(
        '💼 Taxa (${(feePercent * 100).toStringAsFixed(1)}%): $platformFeeSats sats');

    // v857: split 80/20 quando há coordinator escolhido. Sem coordinator,
    // split.primarySats == platformFeeSats e foundationSats == 0 (idêntico
    // ao comportamento anterior).
    final noteReceipt = _captureReceipt(orderId);
    final record = _writerFor(orderId);
    if (feeOrder != null && (!isOrder || feeOrder.id != orderId ||
        owner == null || owner != feeOrder.userPubkey)) {
      return false;
    }
    final split = feeOrder == null
        ? await resolveFeeSplit(totalFeeSats: platformFeeSats)
        : await resolveOrderFeeSplit(feeOrder, platformFeeSats);
    if (split == null) return false;
    // Não iniciar um rateio de ordem sem conseguir associar as duas
    // parcelas à mesma conta. Não inventar uma conta na recuperação.
    // Também os serviços precisam de titular para recuperar a segunda parcela.
    if (!sameSession() || (split.hasSplit && owner == null)) return false;
    final part = split.hasSplit ? ReceiptPart.coordinator : ReceiptPart.full;
    broLog('💼 Destino: ${split.primaryAddress} (${split.primarySats} sats)'
        '${split.hasSplit ? ' + fundação ${split.foundationAddress} (${split.foundationSats} sats)' : ''}');
    broLog('💼 Backend: $_currentBackend');
    broLog('💼 ════════════════════════════════════════════════');
    broLog('');

    if (_payInvoiceCallback == null) {
      broLog('❌ ERRO: Callback de pagamento não configurado!');
      broLog(
          '   Certifique-se de chamar PlatformFeeService.setPaymentCallback() na inicialização');

      return false;
    }

    try {
      final platformAddress = split.primaryAddress;
      // v857: valor efetivamente enviado ao destino principal (coordinator ou
      // plataforma). Sem split é igual à taxa cheia.
      final primaryAmountSats = split.primarySats > 0 ? split.primarySats : platformFeeSats;

      // Detectar tipo de endereço Lightning
      if (platformAddress.contains('@')) {
        // Lightning Address (user@domain.com)
        broLog('💼 Resolvendo Lightning Address: $platformAddress');

        final result = await _faturaDaTaxa(
          address: platformAddress,
          sats: primaryAmountSats,
          comment:
              'Bro Platform Fee - ${orderId.length > 8 ? orderId.substring(0, 8) : orderId}',
        );

        broLog(
            '💼 Resultado LNURL: success=${result['success']}, hasInvoice=${result['invoice'] != null}');

        if (result['success'] != true || result['invoice'] == null) {
          broLog(
              '❌ Falha ao obter invoice do LN Address: ${result['error'] ?? 'unknown'}');

          return false;
        }

        final invoice = result['invoice'] as String;
        // v869: RASTREABILIDADE — registra o hash da invoice ANTES de pagar.
        // Sem isso é impossível correlacionar um recebimento no extrato do
        // destinatário com a ordem que o gerou (caso 26/11: 8 taxas de 1 sat
        // sem origem identificável). Formato estável para grep:
        //   [FEE-TRACE] order=<id> amount=<sats> hash=<paymentHash> dest=<addr>
        final String? invoiceHash = result['paymentHash'] as String?;
        if (onAttempt != null && invoiceHash != null) {
          await onAttempt(invoice, invoiceHash);
        }
        broLog('[FEE-TRACE] order=$orderId amount=$primaryAmountSats '
            'hash=${invoiceHash ?? "?"} dest=$platformAddress');
        await _registrarHashParaHistorico(invoiceHash);
        await record?.call(part, invoiceHash);
        broLog('💼 Pagando via $_currentBackend...');

        // A taxa BRIX é um serviço e deve ser cobrada. A reserva de rede só
        // evita pagar a taxa duas vezes; nunca impede a cobrança.
        final payResult = await submit(invoice, invoiceHash, split: split);
        if (payResult != null) await record?.call(part, invoiceHash, payResult);
        await _registrarIdDoEnvio(payResult);

        if (payResult != null && payResult['success'] == true) {
          if (isOrder && !sameSession()) return false;
          await confirm();

          // Salvar payment hash para filtrar do histórico da carteira
          final payHash = payResult['payment']?['paymentHash'] as String?;
          if (payHash != null && payHash.isNotEmpty) {
            await _saveFeePaymentHash(payHash);
            if (onPaid != null) await onPaid(payHash);
            // Guardar a referência na cópia local, sem republicar a ordem.
            if (sameSession() && _onFeePaidPersist != null) {
              try {
                await _onFeePaidPersist!(orderId, payHash);
              } catch (_) {}
            }
          }

          broLog('');
          broLog('✅ ════════════════════════════════════════════════');
          broLog('✅ TAXA DA PLATAFORMA PAGA COM SUCESSO!');
          broLog('✅ Valor: $primaryAmountSats sats');
          broLog('✅ Destino: $platformAddress');
          broLog('✅ Backend: $_currentBackend');
          broLog('✅ ════════════════════════════════════════════════');
          broLog('');

          if (!split.hasSplit) noteReceipt?.call(invoiceHash, payResult);
          // v857: fatia da fundação (20%). Falha aqui NÃO invalida o pagamento
          // principal — o coordinator já recebeu. Loga e segue; a fundação
          // pode ser reconciliada depois pelo histórico.
          await _payFoundationShare(split, orderId, writer: record,
              owner: owner, revision: revision, transport: transport,
              previous: reservation);

          // Marcar como coletada no tracking
          await markAsCollected([orderId]);

          return true;
        } else {
          if (!split.hasSplit) noteReceipt?.call(invoiceHash, payResult);
          broLog('❌ Falha no pagamento: $payResult');
          return false;
        }
      } else if (platformAddress.toLowerCase().startsWith('lno1')) {
        // BOLT12 Offer - ainda não suportado
        broLog('⚠️ BOLT12 Offer detectado - não suportado ainda');

        return false;
      } else if (platformAddress.toLowerCase().startsWith('ln')) {
        // Uma entrada legada iniciada por "ln" não prova o tipo ou o valor.
        // Exigir a mesma confirmação do SDK antes de registrar uma tentativa.
        final validada = await _validarFaturaDaTaxa(
            {'success': true, 'invoice': platformAddress},
            platformAddress, primaryAmountSats);
        if (validada == null || !sameSession() || split.hasSplit) return false;
        final bolt11Hash = validada['paymentHash'] as String;
        if (onAttempt != null) {
          await onAttempt(platformAddress, bolt11Hash);
        }
        await _registrarHashParaHistorico(bolt11Hash);
        await record?.call(part, bolt11Hash);

        final payResult = await submit(platformAddress, bolt11Hash);
        if (payResult != null) await record?.call(part, bolt11Hash, payResult);
        await _registrarIdDoEnvio(payResult);

        if (payResult != null && payResult['success'] == true) {
          if (isOrder && !sameSession()) return false;
          await confirm();

          // Salvar payment hash para filtrar do histórico
          final payHash = payResult['payment']?['paymentHash'] as String?;
          if (payHash != null && payHash.isNotEmpty) {
            await _saveFeePaymentHash(payHash);
            if (onPaid != null) await onPaid(payHash);
          }

          if (!split.hasSplit) noteReceipt?.call(bolt11Hash, payResult);
          broLog('✅ TAXA DA PLATAFORMA PAGA COM SUCESSO via $_currentBackend!');
          await markAsCollected([orderId]);
          return true;
        } else {
          if (!split.hasSplit) noteReceipt?.call(bolt11Hash, payResult);
          broLog('❌ Falha no pagamento: $payResult');
          return false;
        }
      }

      broLog('⚠️ Tipo de endereço não reconhecido: $platformAddress');

      return false;
    } catch (e, stack) {
      broLog('❌ ERRO ao pagar taxa da plataforma: $e');
      broLog('   Stack: $stack');
      return false;
    }
  }
}
