import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';

/// GUARDA ANTI-GASTO-DUPLO do pagamento AO PROVEDOR.
///
/// O pagamento do invoice do provedor (o valor "grande" da conta) NÃO tinha
/// proteção persistente contra duplicidade — só o `_isConfirming` por instância
/// de tela e a detecção "already paid" do SDK (que só funciona se for o MESMO
/// bolt11 e o SDK reportar). Se a ordem voltasse para `awaiting_confirmation`
/// (ex.: `bro_republish_request` do provedor + sync), o botão Confirmar
/// reaparecia e o usuário pagava DE NOVO — gasto duplo real.
///
/// Este guarda registra, POR ORDEM e de forma PERSISTENTE (sobrevive a
/// ao reinício se os dados do aplicativo forem mantidos). É consultado
/// ANTES de qualquer pagamento. Segue o mesmo padrão de lock síncrono do
/// [PlatformFeeService] para também cobrir concorrência na mesma sessão.
class ProviderPaymentGuard {
  static const String _paidKey = 'provider_paid_order_ids';
  static const String _attemptHashKey = 'provider_paid_attempt_hashes';
  static const String _attemptHistoryKey = 'provider_paid_attempt_history';

  /// Ordens cujo provedor JÁ foi pago (settled). Bloqueio absoluto.
  static final Set<String> _paidOrderIds = {};

  /// orderId -> último paymentHash TENTADO (mesmo se ficou pending/timeout).
  /// Permite re-checar o status daquele hash específico antes de pagar de novo.
  static final Map<String, String> _attemptHashes = {};

  /// orderId -> todos os hashes tentados, em ordem de tentativa (último = atual).
  /// Registro anterior ao envio: nenhum hash é perdido em renovação A→B,
  /// marcação, clearPaid ou reinício.
  static final Map<String, List<String>> _attemptHistory = {};

  // Legado: o registro de uma única tentativa não prova que era a primeira.
  // A lacuna deve sobreviver inclusive à gravação de uma OUTRA ordem.
  static final Set<String> _incompleteHistory = {};
  static final Set<String> _dirty = {};
  static final Set<String> _paying = {};
  static final Set<String> _issued = {};
  static bool _damaged = false;
  static Future<void> _writeChain = Future<void>.value();

  static String _normalize(String hash) {
    final value = hash.trim();
    return RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(value)
        ? value.toLowerCase() : value;
  }

  static Future<void> initialize() async {
    await _writeChain;
    _paying.clear();
    _issued.clear();
    _paidOrderIds.clear();
    _attemptHashes.clear();
    _attemptHistory.clear();
    _incompleteHistory.clear();
    _dirty.clear();
    _damaged = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      _paidOrderIds.addAll(prefs.getStringList(_paidKey) ?? const []);
      final legacy = prefs.getString(_attemptHashKey);
      if (legacy != null) {
        final map = jsonDecode(legacy) as Map<String, dynamic>;
        for (final e in map.entries) {
          final hash = _normalize(e.value as String);
          if (hash.isEmpty) throw const FormatException('hash ausente');
          _attemptHashes[e.key] = hash;
        }
      }
      final raw = prefs.getString(_attemptHistoryKey);
      if (raw != null) {
        final data = jsonDecode(raw) as Map<String, dynamic>;
        final orders = data['orders'] as Map<String, dynamic>;
        _incompleteHistory.addAll((data['incomplete'] as List).cast<String>());
        for (final e in orders.entries) {
          final hashes = (e.value as List).cast<String>().map(_normalize).toSet();
          if (hashes.isEmpty || hashes.contains('')) {
            throw const FormatException('histórico inválido');
          }
          _attemptHistory[e.key] = hashes.toList();
          if (_attemptHashes[e.key] != hashes.last) {
            _incompleteHistory.add(e.key);
            _attemptHashes.putIfAbsent(e.key, () => hashes.last);
          }
        }
      }
    } catch (_) {
      // Não apagar o histórico danificado nem tratá-lo como instalação nova.
      _damaged = true;
    }
    for (final entry in _attemptHashes.entries) {
      final history = _attemptHistory.putIfAbsent(entry.key, () => []);
      if (!history.contains(entry.value)) {
        history.add(entry.value);
        _incompleteHistory.add(entry.key);
      }
    }
  }

  static bool isPaid(String orderId) => _paidOrderIds.contains(orderId);
  static String? attemptHashFor(String orderId) => _attemptHashes[orderId];
  static List<String> attemptHashesFor(String orderId) =>
      List.unmodifiable(_attemptHistory[orderId] ?? const <String>[]);
  static bool hasIncompleteHistory(String orderId) =>
      _damaged || _incompleteHistory.contains(orderId) || _dirty.contains(orderId);

  static bool tryAcquire(String orderId) =>
      !isPaid(orderId) && _paying.add(orderId);

  static void release(String orderId) {
    _issued.remove(orderId);
    _paying.remove(orderId);
  }

  // Serializar a mutação junto com o snapshot, não só o I/O. Se uma escrita
  // falhar, o chamador recebe a falha e a fila continua para as outras ordens.
  static Future<void> _write(Future<void> Function(SharedPreferences) op) {
    final next = _writeChain.then((_) async {
      if (_damaged) throw StateError('Registro de tentativas ilegível');
      await op(await SharedPreferences.getInstance());
    });
    _writeChain = next.catchError((_) {});
    return next;
  }

  static Future<void> recordAttempt(String orderId, String? paymentHash) {
    final hash = _normalize(paymentHash ?? '');
    if (hash.isEmpty) return Future.value();
    return _write((prefs) async {
      if (_attemptHashes[orderId] == hash && !_dirty.contains(orderId)) return;
      final history = _attemptHistory.putIfAbsent(orderId, () => []);
      history.remove(hash);
      history.add(hash);
      _attemptHashes[orderId] = hash;
      _dirty.add(orderId);
      final snapshot = jsonEncode({
        'orders': _attemptHistory,
        'incomplete': _incompleteHistory.toList(),
      });
      if (!await prefs.setString(_attemptHistoryKey, snapshot) ||
          !await prefs.setString(_attemptHashKey, jsonEncode(_attemptHashes))) {
        throw StateError('Registro de tentativa não confirmado');
      }
      _dirty.remove(orderId);
    });
  }

  static Future<void> clearPaid(String orderId) => _write((prefs) async {
    if (!isPaid(orderId)) return;
    final ids = {..._paidOrderIds}..remove(orderId);
    if (!await prefs.setStringList(_paidKey, ids.toList())) {
      throw StateError('Erro ao limpar marca de ordem');
    }
    _paidOrderIds.remove(orderId);
  });

  static Future<void> markPaid(String orderId, {String? paymentHash}) async {
    if (paymentHash != null) await recordAttempt(orderId, paymentHash);
    await _write((prefs) async {
      if (isPaid(orderId)) return;
      final ids = {..._paidOrderIds, orderId};
      try {
        if (!await prefs.setStringList(_paidKey, ids.toList())) {
          throw StateError('Erro ao persistir liquidação');
        }
        _paidOrderIds.add(orderId);
      } catch (_) {
        _incompleteHistory.add(orderId);
        rethrow;
      }
    });
  }

  /// Toma a mesma trava de tryAcquire ANTES de qualquer await. Uma ordem
  /// paga ainda pode ser consultada (ex.: falta a prova); não pode ser enviada.
  static Future<T> exclusive<T>(
    String orderId, {
    required T busy,
    required Future<T> Function() run,
  }) async {
    if (!_paying.add(orderId)) return busy;
    try {
      return await run();
    } finally {
      release(orderId);
    }
  }

  /// Última barreira antes da carteira. Só aceitar hashes Lightning válidos
  /// e exigir sucesso do armazenamento, mesmo se o SDK puder tentar resolver.
  ///
  /// Se já existe hash anterior para a ordem, exige autorização explícita
  /// (`falhaConfirmada`) baseada em falha terminal de TODAS as tentativas no
  /// ciclo atual. Ausência, not_found, legado ou pendente nunca autorizam.
  static Future<void> registerBeforeSend(
    String orderId,
    String? hash, {
    bool falhaConfirmada = false,
  }) async {
    final hasPrevious = (_attemptHistory[orderId]?.isNotEmpty ?? false) ||
        _attemptHashes.containsKey(orderId);
    if (!_paying.contains(orderId) ||
        orderId.trim().isEmpty ||
        isPaid(orderId) ||
        hasIncompleteHistory(orderId) ||
        hash == null ||
        !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(hash.trim()) ||
        (hasPrevious && !falhaConfirmada) ||
        !_issued.add(orderId)) {
      throw StateError('Envio sem identificação ou estado seguro');
    }
    await recordAttempt(orderId, hash);
  }

  /// Conferir cada tentativa distinta. Um envio liquidado prevalece,
  /// inclusive sobre falhas mais recentes. Uma tentativa ausente não falhou.
  static Future<Reconciliacao> reconciliar(
    String orderId,
    Future<Map<String, dynamic>> Function(String hash) consultar,
  ) async {
    final hashes = attemptHashesFor(orderId);
    var incerto = hasIncompleteHistory(orderId) || isPaid(orderId);
    if (hashes.isEmpty) {
      return incerto ? Reconciliacao.esperar : Reconciliacao.semTentativa;
    }
    for (final hash in hashes.reversed) {
      Map<String, dynamic> st;
      try {
        st = await consultar(hash);
      } catch (_) {
        incerto = true;
        continue;
      }
      final returned = st['paymentHash']?.toString();
      if (returned != null && _normalize(returned) != hash) {
        incerto = true;
        continue;
      }
      switch (decidirPelaTentativa(st)) {
        case TentativaDecisao.jaPago:
          await markPaid(orderId, paymentHash: hash);
          return Reconciliacao.jaPago;
        case TentativaDecisao.esperar:
          incerto = true;
          break;
        case TentativaDecisao.pagarDeNovo:
          break;
      }
    }
    return incerto ? Reconciliacao.esperar : Reconciliacao.pagarDeNovo;
  }

  /// SDK: apenas falha terminal de um envio libera a próxima tentativa.
  static TentativaDecisao decidirPelaTentativa(Map<String, dynamic>? st) {
    if (st == null ||
        (st['error']?.toString() ?? '').isNotEmpty ||
        (st['direction'] != null && st['direction'] != 'send') ||
        st['pending'] == true || st['mayStillSucceed'] == true) {
      return TentativaDecisao.esperar;
    }
    final status = (st['status']?.toString().trim().toLowerCase() ?? '')
        .replaceFirst(RegExp(r'^paymentstatus\.'), '');
    if ((status == 'completed' || status == 'complete') && st['paid'] != false ||
        status.isEmpty && st['paid'] == true) {
      return TentativaDecisao.jaPago;
    }
    if (status == 'failed' && st['paid'] != true &&
        (st['preimage']?.toString() ?? '').isEmpty) {
      return TentativaDecisao.pagarDeNovo;
    }
    return TentativaDecisao.esperar;
  }

}

/// v970: o que fazer com uma tentativa de pagamento anterior.
enum TentativaDecisao {
  /// O pagamento liquidou: marcar como pago e NAO pagar de novo.
  jaPago,

  /// O pagamento falhou de forma explícita: pode pagar.
  pagarDeNovo,

  /// Em transito, erro de consulta ou status desconhecido: esperar.
  esperar,
}

/// v971: o que o chamador deve fazer depois de reconciliar.
enum Reconciliacao {
  /// A tentativa anterior liquidou: marcar pago e NAO pagar de novo.
  jaPago,

  /// Em transito, erro ou status desconhecido: NAO pagar agora.
  esperar,

  /// A tentativa anterior falhou de forma explícita: pode pagar.
  pagarDeNovo,

  /// Nunca houve tentativa para esta ordem: pode pagar.
  semTentativa,
}
