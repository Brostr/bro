import 'dart:async';
import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:nostr/nostr.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import 'package:bro_app/services/log_utils.dart';
import 'package:bro_app/services/nip98_signer.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import '../config.dart';
import 'api_service.dart';
import '../models/order.dart';
import 'event_signature_cache.dart';
import 'nip04_service.dart';
import 'nip44_service.dart';
import 'tor_service.dart';
import '../utils/image_compress.dart';
import '../utils/proof_payload.dart';

/// Serviço para publicar e buscar ordens via Nostr Relays
/// 
/// Kinds usados:
/// - 30078: Ordem de pagamento (replaceable event)
/// - 30079: Aceite de ordem pelo provedor
/// - 30080: Confirmação de pagamento
/// - 30081: Conclusão da ordem
class NostrOrderService {
  static final NostrOrderService _instance = NostrOrderService._internal();
  factory NostrOrderService() => _instance;
  NostrOrderService._internal();

  /// R5b: hook de teste — quando não-nulo, substitui o GET HTTP da watchtower
  /// (usado pelos testes de fluxo; produção nunca seta).
  @visibleForTesting
  static Future<Map<String, dynamic>?> Function(String path)? apiGetOverride;

  /// R5b: hook de teste — quando não-nulo, substitui a lista de relays usada
  /// pelo pipeline de busca (permite relays mortos herméticos nos testes).
  @visibleForTesting
  static List<String>? relaysOverride;

  /// R5b: aplica o override de relays (teste) ou restaura a lista de produção.
  @visibleForTesting
  static void applyRelaysOverride() {
    final svc = NostrOrderService();
    if (relaysOverride != null) {
      svc._relays
        ..clear()
        ..addAll(relaysOverride!);
    }
  }

  // Serviço de criptografia NIP-44
  final _nip44 = Nip44Service();

  // Chave privada para descriptografia (configurada pelo order_provider)
  String? _decryptionKey;
  
  // PERFORMANCE: Cache de _fetchAllOrderStatusUpdates com TTL de 15s
  // O Completer lock já previne chamadas paralelas, então TTL curto é seguro
  // e garante dados mais frescos entre polls (45s)
  Map<String, Map<String, dynamic>>? _statusUpdatesCache;
  DateTime? _statusUpdatesCacheTime;
  // PERFORMANCE v226: TTL aumentado de 15s para 40s
  // O timer de provider é 45s, então cache sobrevive entre ciclos
  // Cache é invalidado em escritas (_statusUpdatesCache = null), então dados mutados são sempre frescos
  static const _statusUpdatesCacheTtlSeconds = 40;

  /// v950: `since` incremental da busca de status.
  ///
  /// Antes: sempre 14 dias completos -> ~18 MB por ciclo (medido pelo
  /// auditor: 494 eventos, 40 com foto de ~90 KB, x 7 relays x 2 buscas).
  /// No celular isso nao termina em 5s, por isso voltava 0 eventos.
  ///
  /// Agora: ultimo sucesso menos 15 min de folga (clock skew + evento
  /// atrasado). Os 14 dias completos so na primeira vez da sessao.
  ///
  /// Falha total NAO avanca o since (senao um ciclo ruim esconderia
  /// eventos para sempre).
  /// v954: `since` POR RELAY. Cada relay avanca o seu so quando respondeu
  /// de verdade (EOSE). Um relay fora do ar nao pode fazer o app pular
  /// eventos daquela janela.
  static final Map<String, int> _statusUpdatesSinceByRelay = {};

  /// v983 [P1]: mapa ACUMULADO da sessão (`orderId -> update mais novo`).
  ///
  /// ## Por que isto é obrigatório junto com o `since` incremental
  ///
  /// Antes do v983 o `since` nunca avançava (o timeout de 5 s descartava tudo
  /// antes do EOSE), então cada ciclo baixava 14 dias e o mapa substituído
  /// (`_statusUpdatesCache = updates`) sempre tinha tudo.
  ///
  /// Agora que o `since` avança de verdade, cada ciclo traz só a janela
  /// recente (último sucesso - 1 h de folga). Se o mapa continuasse sendo
  /// SUBSTITUÍDO, quem consome perderia o status das ordens mais antigas —
  /// ordem `completed` de ontem voltaria a aparecer como `pending`.
  ///
  /// Regra: mesclar por `created_at` (mais novo vence), preservando prova e
  /// invoice como o acumulador v406 já faz. Tem o MESMO tempo de vida do
  /// `_statusUpdatesSinceByRelay` (os dois são static): since avançado com
  /// mapa vazio = perda de status.
  static final Map<String, Map<String, dynamic>> _statusUpdatesAccumulated =
      {};

  /// v983: expõe o acumulado para teste.
  @visibleForTesting
  static Map<String, Map<String, dynamic>> get debugAccumulatedForV983 =>
      Map.unmodifiable(_statusUpdatesAccumulated);

  /// v983: mescla [novos] no acumulado e devolve o acumulado.
  ///
  /// Função pura sobre o estado estático, extraída para poder ser testada
  /// sem rede. Regras:
  /// - `created_at` mais novo vence;
  /// - `cancelled` nunca é sobrescrito (estado terminal);
  /// - prova/invoice/billCode do evento mais completo são preservados.
  @visibleForTesting
  static Map<String, Map<String, dynamic>> mergeAccumulatedForV983(
    Map<String, Map<String, dynamic>> novos,
  ) {
    for (final entry in novos.entries) {
      final orderId = entry.key;
      final novo = entry.value;
      final atual = _statusUpdatesAccumulated[orderId];

      if (atual == null) {
        _statusUpdatesAccumulated[orderId] = Map<String, dynamic>.from(novo);
        continue;
      }

      // v983 [STATUS]: mesma regra do ciclo normal (`_isStatusProgression`).
      //


      // das 21:08, e o acumulado regredia `completed` -> `accepted`.
      //
      // Agora: `cancelled` é terminal e nenhum status regride na
      // `statusOrder`. Um update mais novo só troca o status se for
      // progressão; os campos de prova continuam sendo mesclados.
      final statusAtual = atual['status'] as String? ?? '';
      final statusNovo = novo['status'] as String? ?? '';
      final podeTrocarStatus = statusNovo.isEmpty ||
          statusNovo == statusAtual ||
          _isStatusProgression(statusNovo, statusAtual);

      final atualTs = atual['created_at'] as int? ?? 0;
      final novoTs = novo['created_at'] as int? ?? 0;

      if (novoTs >= atualTs) {
        // O novo é mais recente: ele manda no status, mas herda os campos de
        // prova que só o evento antigo tinha (o mais novo pode ser um
        // republish sem comprovante).
        final merged = Map<String, dynamic>.from(novo);
        // v983 [STATUS]: status só avana; prova sempre mescla.
        if (!podeTrocarStatus) {
          merged['status'] = atual['status'];
        }
        for (final campo in const [
          'proofImage',
          'proofImage_nip44',
          'encryption',
          'providerInvoice',
          'completedAt',
          'proofAuthorPubkey',
          'billCode_nip44',
        ]) {
          merged[campo] ??= atual[campo];
        }
        // v1010 (D3): candidatos de código por remetente — união dos dois.
        final candAtual = atual['billCodeCandidates'];
        final candNovo = novo['billCodeCandidates'];
        if (candAtual is Map || candNovo is Map) {
          merged['billCodeCandidates'] = <String, String>{
            ...?((candAtual as Map?)?.map((k, v) => MapEntry(k.toString(), v.toString()))),
            ...?((candNovo as Map?)?.map((k, v) => MapEntry(k.toString(), v.toString()))),
          };
        }
        _statusUpdatesAccumulated[orderId] = merged;
      } else {
        // O acumulado é mais recente: só completa o que falta nele.
        for (final campo in const [
          'proofImage',
          'proofImage_nip44',
          'encryption',
          'providerInvoice',
          'completedAt',
          'proofAuthorPubkey',
          'billCode_nip44',
        ]) {
          atual[campo] ??= novo[campo];
        }
        final candAtual = atual['billCodeCandidates'];
        final candNovo = novo['billCodeCandidates'];
        if (candNovo is Map) {
          atual['billCodeCandidates'] = <String, String>{
            ...?((candAtual as Map?)?.map((k, v) => MapEntry(k.toString(), v.toString()))),
            ...?candNovo.map((k, v) => MapEntry(k.toString(), v.toString())),
          };
        }
      }
    }
    return _statusUpdatesAccumulated;
  }

  /// v983: limpa o acumulado (teste e logout).
  @visibleForTesting
  static void debugResetAccumulatedForV983() =>
      _statusUpdatesAccumulated.clear();

  /// v1010 (D3): candidatos de código cifrado por remetente.
  ///
  /// A "vaga" do billCode era uma só: o último evento processado vencia.
  /// Qualquer chave cifra um "código" para o provedor (orderId e provedor são
  /// públicos) e o último a chegar travava o provedor com uma conta que não é
  /// a do comprador. Aqui cada remetente tem seu candidato e a escolha prefere
  /// o assinado pelo comprador conhecido.
  @visibleForTesting
  static Map<String, String> candidatosDeCodigo(Map<String, dynamic> update) {
    final raw = update['billCodeCandidates'];
    final out = <String, String>{};
    if (raw is Map) {
      for (final e in raw.entries) {
        final k = e.key.toString().toLowerCase();
        final v = e.value;
        if (RegExp(r'^[0-9a-f]{64}$').hasMatch(k) && v is String && v.isNotEmpty) {
          out[k] = v;
        }
      }
    }
    final blob = update['billCode_nip44'];
    final sender = (update['billCode_senderPubkey'] as String? ?? '').toLowerCase();
    if (blob is String && blob.isNotEmpty && RegExp(r'^[0-9a-f]{64}$').hasMatch(sender)) {
      out.putIfAbsent(sender, () => blob);
    }
    return out;
  }

  /// v1010 (D3): escolhe o código do comprador conhecido; sem ele, o último.
  @visibleForTesting
  static ({String blob, String sender})? escolherCodigoDoComprador(
      Map<String, dynamic> update, String? comprador) {
    final candidatos = candidatosDeCodigo(update);
    final dono = (comprador ?? '').toLowerCase();
    if (dono.isNotEmpty && candidatos.containsKey(dono)) {
      return (blob: candidatos[dono]!, sender: dono);
    }
    final blob = update['billCode_nip44'];
    final sender = (update['billCode_senderPubkey'] as String? ?? '').toLowerCase();
    if (blob is String && blob.isNotEmpty && sender.isNotEmpty) {
      return (blob: blob, sender: sender);
    }
    if (candidatos.isNotEmpty) {
      final ultimo = candidatos.entries.last;
      return (blob: ultimo.value, sender: ultimo.key);
    }
    return null;
  }

  /// v1010 (D3): registra um candidato de código sem deixar um estranho
  /// apagar o do comprador. Devolve o mapa atualizado.
  @visibleForTesting
  static Map<String, dynamic> registrarCandidatoDeCodigo(
    Map<String, dynamic> update,
    String blob,
    String? sender,
  ) {
    final s = (sender ?? '').toLowerCase();
    final candidatos = candidatosDeCodigo(update);
    if (RegExp(r'^[0-9a-f]{64}$').hasMatch(s)) {
      candidatos[s] = blob;
    }
    final out = Map<String, dynamic>.from(update);
    out['billCodeCandidates'] = candidatos;
    out['billCode_nip44'] = blob;
    out['billCode_senderPubkey'] = sender;
    return out;
  }

  // v958: REMOVIDO o mapa estatico `_lastRelayEoseOk`.
  //
  // O auditor provou que ele era compartilhado entre buscas DIFERENTES:
  // qualquer busca que recebesse EOSE gravava no mapa, e a busca `#p`
  // (que usa `_fetchMultipleFromRelay`) decidia com a confirmacao da
  // busca de status. Resultado: o `since` da `#p` avancava sem ela ter
  // recebido nada.
  //
  // Agora cada funcao devolve o proprio sinal de EOSE.

  /// v956: `since` por relay para `fetchOrderUpdatesForUser`.
  ///
  /// Mesma regra do `_statusUpdatesSinceByRelay`: so avanca quando o relay
  /// respondeu de verdade (EOSE).
  static final Map<String, int> _orderUpdatesSinceByRelay = {};

  static int _orderUpdatesSinceForRelay(String relay) {
    final last = _orderUpdatesSinceByRelay[relay];
    if (last == null) {
      // Primeira vez: 14 dias completos.
      final d = DateTime.now().subtract(const Duration(days: 14));
      return (d.millisecondsSinceEpoch / 1000).floor();
    }
    return last - _statusUpdatesSinceSlackSec;
  }

  /// v950: exp?e a busca de status para teste (relay local).
  @visibleForTesting
  Future<Map<String, Map<String, dynamic>>>
      debugFetchAllOrderStatusUpdatesForV950() =>
          _fetchAllOrderStatusUpdates();

  /// v950: limpa o cache e o `since` entre testes.
  @visibleForTesting
  void debugResetStatusUpdatesCacheForV950() {
    _statusUpdatesCache = null;
    _statusUpdatesCacheTime = null;
    _statusUpdatesSinceByRelay.clear();
    _orderUpdatesSinceByRelay.clear();
    // v983: o acumulado tem o mesmo tempo de vida do `since`.
    _statusUpdatesAccumulated.clear();
  }

  /// v950b: limpa SO o cache (mantem o `since`) ? para testar o incremental.
  @visibleForTesting
  void debugResetCacheOnlyForV950() {
    _statusUpdatesCache = null;
    _statusUpdatesCacheTime = null;
  }

  /// Folga para tras no `since` incremental.
  /// v954: folga de 1h (era 15 min). O `since` filtra pelo relogio de quem
  /// publicou; um celular com relogio atrasado perderia o evento.
  static const _statusUpdatesSinceSlackSec = 60 * 60;
  // CORREÇÃO v1.0.129: Lock para evitar chamadas simultâneas de _fetchAllOrderStatusUpdates
  // Quando 3 funções chamam em paralelo, a primeira faz o fetch real,
  // as outras esperam pelo mesmo resultado sem criar novas conexões
  Completer<Map<String, Map<String, dynamic>>>? _statusUpdatesFetching;

  // v437: Republish requests recebidos durante fetchOrderUpdatesForUser
  // Provider publica bro_republish_request → customer detecta no sync
  final List<String> _pendingRepublishRequests = [];
  List<String> get pendingRepublishRequests => List.unmodifiable(_pendingRepublishRequests);
  // v774 (auditoria M2): autor de cada request — sem ele, QUALQUER pubkey
  // podia disparar re-envio de billcode (spam + vazamento de timing). O
  // handler só re-envia se o autor for o provedor da ordem.
  final Map<String, String> _pendingRepublishRequestAuthors = {};
  Map<String, String> get pendingRepublishRequestAuthors => Map.unmodifiable(_pendingRepublishRequestAuthors);

  /// v983 [P6]: pedidos de republicação já REJEITADOS, por `orderId`.
  ///
  /// ## O laço medido no aparelho
  ///

  /// por mais de 20 minutos. O `fetchOrderUpdatesForUser` re-adicionava o
  /// pedido na fila a cada sync, o handler rejeitava (autor ≠ provedor da
  /// ordem) e removia — e o próximo sync re-adicionava. Trabalho inútil e
  /// log spam a cada ciclo.
  ///
  /// Agora o pedido rejeitado fica marcado e não volta para a fila. A marca
  /// expira em [_republishRejectedTtl] para o caso de o provedor da ordem
  /// mudar (cura de `providerId`).
  static final Map<String, DateTime> _republishRejected = {};
  static const Duration _republishRejectedTtl = Duration(hours: 6);

  /// v983 [P6]: `true` se este pedido já foi rejeitado e ainda está no prazo.
  bool isRepublishRequestRejected(String orderId) {
    final at = _republishRejected[orderId];
    if (at == null) return false;
    if (DateTime.now().difference(at) > _republishRejectedTtl) {
      _republishRejected.remove(orderId);
      return false;
    }
    return true;
  }

  /// v983 [P6]: marca o pedido como rejeitado (não volta para a fila).
  void markRepublishRequestRejected(String orderId) {
    _republishRejected[orderId] = DateTime.now();
  }

  @visibleForTesting
  void debugResetRepublishRejectedForV983() => _republishRejected.clear();

  void clearRepublishRequests() {
    _pendingRepublishRequests.clear();
    _pendingRepublishRequestAuthors.clear();
    _pendingRepublishRequestCreatedAt.clear();
  }

  /// v1004: `created_at` do pedido de republicação JÁ ATENDIDO, por ordem.
  ///
  /// O pedido do provedor fica no relay por 7 dias (NIP-40) e o sync o relê
  /// a cada ciclo. Sem isto o comprador republicava `completed` a cada ~45 s

  /// sem o preimage apagava a prova de entrega. Pedido NOVO do provedor
  /// (`created_at` maior) é atendido de novo.
  static final Map<String, int> _republishAtendido = {};
  final Map<String, int> _pendingRepublishRequestCreatedAt = {};

  bool _republishJaAtendido(String orderId, int createdAt) {
    final ts = _republishAtendido[orderId];
    return ts != null && createdAt <= ts;
  }

  /// v1004: marca como atendidos os pedidos tratados neste ciclo.
  void markRepublishRequestsHandled(List<String> orderIds) {
    for (final id in orderIds) {
      final ts = _pendingRepublishRequestCreatedAt[id];
      if (ts != null) _republishAtendido[id] = ts;
    }
  }

  @visibleForTesting
  void debugResetRepublishHandledForV1004() => _republishAtendido.clear();

  /// v1004: o mesmo caminho do sync para o pedido de republicação (teste).
  @visibleForTesting
  void debugReceberPedidoDeRepublicacaoForV1004(
      String orderId, String autor, int createdAt) {
    _receberPedidoDeRepublicacao(orderId, autor, createdAt);
  }

  void _receberPedidoDeRepublicacao(String orderId, String? autor, int createdAt) {
    // v983 [P6]: pedido já rejeitado não volta para a fila.
    // Antes, o sync re-adicionava a cada ~23 s e o handler
    // rejeitava de novo — laço medido por 20+ minutos.
    if (isRepublishRequestRejected(orderId)) return;
    if (_republishJaAtendido(orderId, createdAt)) return; // v1004
    if (!_pendingRepublishRequests.contains(orderId)) {
      _pendingRepublishRequests.add(orderId);
    }
    final anterior = _pendingRepublishRequestCreatedAt[orderId] ?? 0;
    if (createdAt > anterior) _pendingRepublishRequestCreatedAt[orderId] = createdAt;
    if (autor != null) _pendingRepublishRequestAuthors[orderId] = autor; // v774
    broLog('📩 fetchOrderUpdatesForUser: bro_republish_request recebido para ${orderId.substring(0, 8)}');
  }

  /// v811 Fix 3: remove apenas os pedidos já processados (o provider processa
  /// no máximo 2 por ciclo para caber no timeout externo de 15s; o resto fica
  /// na fila pro próximo ciclo).
  void removeRepublishRequests(List<String> orderIds) {
    _pendingRepublishRequests.removeWhere(orderIds.contains);
    for (final id in orderIds) {
      _pendingRepublishRequestAuthors.remove(id);
      _pendingRepublishRequestCreatedAt.remove(id);
    }
  }

  // BLOCKLIST LOCAL: IDs de ordens em estado terminal (completed, cancelled, etc)
  // Persistida em SharedPreferences para sobreviver a reinicializações
  // Resolve: relay não retorna evento de status → ordem aparece como disponível
  static const String _blockedOrdersKey = 'blocked_order_ids';
  Set<String> _blockedOrderIds = {};

  /// R5b: resultado do último reconcile em background (ordens só do relay).
  /// O provider lê isso no callback para merge aditivo sem refetch.
  List<Order>? lastRelayReconcileResult;
  List<Order>? get _lastRelayReconcileResult => lastRelayReconcileResult;
  set _lastRelayReconcileResult(List<Order>? v) => lastRelayReconcileResult = v;
  bool _blockedOrdersLoaded = false;

  /// Carrega blocklist do SharedPreferences (chamado 1x na inicialização)
  Future<void> _loadBlockedOrders() async {
    if (_blockedOrdersLoaded) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final list = prefs.getStringList(_blockedOrdersKey) ?? [];
      _blockedOrderIds = list.toSet();
      _blockedOrdersLoaded = true;
      broLog('🚫 Blocklist carregada: ${_blockedOrderIds.length} ordens bloqueadas');
    } catch (e) {
      broLog('⚠️ Erro ao carregar blocklist: $e');
      _blockedOrdersLoaded = true;
    }
  }

  /// Adiciona IDs à blocklist e persiste
  Future<void> _addToBlocklist(Set<String> orderIds) async {
    if (orderIds.isEmpty) return;
    final newIds = orderIds.difference(_blockedOrderIds);
    if (newIds.isEmpty) return;
    _blockedOrderIds.addAll(newIds);
    broLog('🚫 Blocklist: +${newIds.length} ordens (total: ${_blockedOrderIds.length})');
    try {
      final prefs = await SharedPreferences.getInstance();
      // Manter apenas últimas 2000 entradas para não crescer infinitamente
      if (_blockedOrderIds.length > 2000) {
        _blockedOrderIds = _blockedOrderIds.toList().sublist(_blockedOrderIds.length - 2000).toSet();
      }
      await prefs.setStringList(_blockedOrdersKey, _blockedOrderIds.toList());
    } catch (e) {
      broLog('⚠️ Erro ao salvar blocklist: $e');
    }
  }

  /// v864: remove da blocklist as ordens que NÃO são mais terminais.
  ///
  /// A blocklist é persistida em SharedPreferences e sobrevive a updates do
  /// app. Quando a regra muda (como agora: `awaiting_confirmation` deixou de
  /// ser terminal), as entradas antigas continuam escondendo ordens legítimas
  /// do usuário — caso 2646d74f, que ficou invisível em "Minhas Trocas" mesmo
  /// após o fix porque o ID já estava gravado no disco.
  ///
  /// Chamado no boot, depois de `_loadBlockedOrders`. Só remove IDs cuja ordem
  /// o app conhece E cujo status atual NÃO é terminal. IDs desconhecidos ficam
  /// (não temos como julgar).
  Future<int> pruneBlocklistForNonTerminalOrders(
      Iterable<String> knownOrderIdsWithStatus) async {
    await _loadBlockedOrders();
    if (_blockedOrderIds.isEmpty) return 0;

    // Mapa orderId -> status, montado pelo caller (OrderProvider).
    final statusById = <String, String>{};
    for (final entry in knownOrderIdsWithStatus) {
      final sep = entry.indexOf('|');
      if (sep <= 0) continue;
      statusById[entry.substring(0, sep)] = entry.substring(sep + 1);
    }

    const terminal = {'accepted', 'completed', 'cancelled', 'liquidated', 'disputed'};
    final toUnblock = <String>{};
    for (final id in _blockedOrderIds) {
      final status = statusById[id];
      if (status == null) continue; // desconhecida — não julgar
      if (!terminal.contains(status)) toUnblock.add(id);
    }
    if (toUnblock.isEmpty) return 0;

    _blockedOrderIds.removeAll(toUnblock);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_blockedOrdersKey, _blockedOrderIds.toList());
    } catch (e) {
      broLog('⚠️ Erro ao salvar blocklist após prune: $e');
    }
    broLog('🧹 Blocklist: ${toUnblock.length} ordem(ns) desbloqueada(s) por status não-terminal');
    return toUnblock.length;
  }

  /// v437: Público para que OrderProvider possa bloquear ordens canceladas localmente
  Future<void> addToBlocklistPublic(Set<String> orderIds) => _addToBlocklist(orderIds);

  /// v794: Consulta read-only da blocklist (sem carregar do disco).
  /// Usada pelo OrderProvider no early-return de sync vazio para filtrar
  /// ordens zumbis da lista visível mesmo quando API+relays falham.
  bool isOrderBlocklisted(String orderId) => _blockedOrderIds.contains(orderId);

  /// Helper: Verifica se newStatus é progressão válida em relação a currentStatus
  /// Mesma lógica de _isStatusMoreRecent do OrderProvider, mas local
  /// REGRA DE OURO: Status NUNCA regride. cancelled/completed/liquidated/disputed são terminais.
  static bool _isStatusProgression(String newStatus, String currentStatus) {
    if (newStatus == currentStatus) return false;
    // cancelled é TERMINAL ABSOLUTO - só disputed pode sobrescrever
    if (currentStatus == 'cancelled') return newStatus == 'disputed';
    // v708: cancel SO de estados iniciais — disputa resolvida NUNCA vira cancelled
    if (newStatus == 'cancelled') return currentStatus.isEmpty || currentStatus == 'draft' || currentStatus == 'pending';
    // v719: disputed → cancelled VOLTA a valer (resolução resolved_user da
    // mediação). Cancelamento manual segue bloqueado nas pontas (v708).
    if (currentStatus == 'disputed') {
      return newStatus == 'completed' || newStatus == 'cancelled';
    }
    // Status finais NÃO regridem — completed/liquidated é definitivo
    const finalStatuses = ['completed', 'liquidated'];
    if (finalStatuses.contains(currentStatus)) {
      return false;
    }
    // disputed vence sobre status NÃO-FINAIS (abertura de disputa durante fluxo ativo)
    if (newStatus == 'disputed') return true;
    // Progressão linear
    const statusOrder = [
      'draft', 'pending', 'payment_received', 'accepted', 'processing',
      'awaiting_confirmation', 'completed', 'liquidated',
    ];
    final newIdx = statusOrder.indexOf(newStatus);
    final currentIdx = statusOrder.indexOf(currentStatus);
    if (newIdx == -1 || currentIdx == -1) return false;
    return newIdx > currentIdx;
  }
  
  /// Configura a chave privada para descriptografia de campos NIP-44
  /// Chamado pelo OrderProvider quando as chaves estão disponíveis
  void setDecryptionKey(String? privateKey) {
    _decryptionKey = privateKey;
  }

  /// v403: Expor descriptografia NIP-44 para uso pelo OrderProvider durante sync
  String decryptNip44(String ciphertext, String privateKey, String senderPubkey) {
    return _nip44.decryptBetween(ciphertext, privateKey, senderPubkey);
  }

  // Relays para publicar ordens
  // NOTA: nostr.wine REMOVIDO - causa rate limit 429 constante e timeouts
  // v653: inclui o relay "Apex cord" (nosso coordinator na Oracle) no conjunto
  // PRINCIPAL. Ele tem TODOS os dados do Bro e responde rápido, então o sync do
  // provedor não fica refém dos relays públicos lentos. Como o sync AGREGA os
  // resultados de todos os relays (não descarta nada), isso só aumenta a
  // cobertura — a redundância é mantida. Publicar nele também ajuda o
  // coordinator a indexar as ordens/eventos do Bro.
  /// v964: lista padrao, estatica, para a checagem de saude poder ser
  /// estatica (ela roda antes de existir instancia em alguns caminhos).
  /// Manter em sincronia com [_relays].
  /// Ordem importa para `take(3)`: os saudaveis primeiro.
  ///
  /// v695: damus nos 503ava e nos.lol morre direto ? eles na frente faziam
  /// toda busca pagar 5s de timeout a toa (lista de Disponiveis lenta,

  ///
  /// v732: segundo relay PROPRIO, na Fly (nao depende da Oracle). Criado
  /// depois do incidente 06-07/11 em que o apexcord ficou ~24h fora e PERDEU
  /// eventos (relays nao sincronizam entre si ? quem publicou na janela ficou
  /// so nos publicos). Dois proprios = um segura o trafego do outro.
  ///
  /// v799: damus e nos.lol DE VOLTA como redundancia. O v797 removeu baseado
  /// em probe do PC do revisor ? mas alcance de relay e POR REDE: no celular

  /// v791 (aceite bloqueado 0/3, 15/11). Morto pra uns != morto pra todos:
  /// eles ficam por ultimo ? tentativa aditiva, nao custam nada pra quem tem
  /// os 3 saudaveis, e salvam quem nao tem. O remedio certo pra lentidao e
  /// probe por dispositivo (v791 relay health), nao tesoura na lista.
  /// Fonte única: AppConfig.orderRelays (em TEST_ENV vira só o relay local).
  static List<String> get _relaysPadrao => AppConfig.orderRelays;

  /// v965: a lista de trabalho nasce da padrao. Antes eram duas listas
  /// escritas a mao, e a checagem de "todos mortos" usava a estatica ?
  /// mudar uma e esquecer a outra daria veredito errado.
  final List<String> _relays = [...AppConfig.orderRelays];

  // v701: versão REAL do app nos eventos — suporte/forense sem suposição
  // ("qual versão ele tinha?" agora tem resposta nos relays; o mentor pediu
  // isso na pergunta 6 e o bug do 9887605c mostrou a falta dela).
  static String? _appVersionCache;
  static Future<String> _appVersion() async {
    if (_appVersionCache != null) return _appVersionCache!;
    try {
      final info = await PackageInfo.fromPlatform();
      _appVersionCache = '${info.version}+${info.buildNumber}';
    } catch (_) {
      _appVersionCache = 'unknown';
    }
    return _appVersionCache!;
  }

  // v259: Relays de fallback - usados SOMENTE quando os principais falham
  // Não são usados para publicação, apenas para leitura de emergência
  // v653: Apex cord promovido para o conjunto principal; removido daqui p/ não
  // duplicar consultas (já está em _relays).
  static List<String> get _fallbackRelays => AppConfig.fallbackRelays;

  // Kind para ordens Bro (usando addressable event para poder atualizar)
  static const int kindBroOrder = 30078;
  static const int kindBroAccept = 30079;
  static const int kindBroPaymentProof = 30080;
  static const int kindBroComplete = 30081;
  static const int kindBroProviderTier = 30082; // Tier do provedor

  // v580 (Phase 2 / NIP-40): build an ["expiration", "<unix>"] tag so relays
  // SHOULD drop events past this time.
  //
  // vSEC-fix (histórico): NIP-40 REMOVIDO das ORDENS (kind 30078). Expirar a
  // ordem em 7d fazia relays (Damus/Primal/nos.lol) DELETAREM o evento original
  // — e o histórico do provedor é montado buscando a ordem original por #d.
  // Resultado: ordens >7d SUMIAM de "Minhas Ordens". Ordens são HISTÓRICO
  // legítimo e devem persistir. Mantemos expiração APENAS em eventos
  // transitórios (updates/refresh/republish), que não carregam o histórico.
  static List<String> _expirationTag(int days) {
    final unix = DateTime.now().add(Duration(days: days)).millisecondsSinceEpoch ~/ 1000;
    return ['expiration', unix.toString()];
  }

  // v575: Buyer omits plaintext billCode from kind 30078 to keep PIX private
  // from relay scrapers. The billCode is delivered to the accepter via
  // NIP-44-encrypted kind 30080 (`billCode_nip44` field) AFTER the provider
  // accepts (kind 30079). The background relay (v574) wakes the buyer's
  // device via FCM so the encrypted publish happens even if the app is
  // killed/locked, and the foreground sync
  // (`_sendEncryptedBillCodeForAcceptedOrders`) re-tries on app open.
  //
  // Backward compatibility:
  //   - NEW buyer (v575+) + NEW provider (v438+): NIP-44 path. ✓
  //   - OLD buyer (pre-v575)              + any provider: plaintext path. ✓
  //   - NEW buyer + ANCIENT provider (<v438): provider never sees billCode.
  //     Acceptable: v438 shipped many builds ago, ancient providers are rare.
  //
  // The `billCodeProtocol` content field tells providers/buyers to expect
  // NIP-44 delivery rather than waiting indefinitely for plaintext.
  static const bool _omitPlaintextBillCode = true;
  static const String _billCodeProtocolNip44 = 'nip44';

  // Tag para identificar ordens do app
  static const String broTag = 'bro-order';
  static const String broAppTag = 'bro-app';

  /// Retorna billCode de um evento Nostr. v760: o decrypt BRO1 MORREU —
  /// varredura nos relays (08/11): 56 ordens na semana, ZERO BRO1:, zero
  /// plaintext, todas billCode="" com entrega NIP-44. Se um dia aparecer um
  /// "BRO1:" fantasma, vai estourar visível (ciphertext na tela) em vez de
  /// falhar em silêncio — rastreável é melhor que morto.
  String _getBillCode(Map<String, dynamic> content) {
    return content['billCode']?.toString() ?? '';
  }

  /// v1005: providerId de um evento de status.
  ///
  /// O autor do evento só É o provedor em `bro_accept`/`bro_complete`. Em
  /// `bro_order_update` o autor pode ser o COMPRADOR — é o que acontece no
  /// `payment_received` publicado por `_onPaymentReceived` (updateOrderStatus
  /// sem providerId). O fallback `?? event['pubkey']` carimbava a npub do
  /// comprador como provedor; `trocaDeProvedorAutorizada` autorizava (primeiro
  /// preenchimento) e o billcode era bloqueado com "providerId == eu"

  String? _providerIdDoEvento(
    Map<String, dynamic> content,
    Map<String, dynamic> event,
  ) {
    final doContent = content['providerId'] as String?;
    if (doContent != null && doContent.isNotEmpty) return doContent;
    final tipo = content['type'] as String?;
    final kind = event['kind'] as int?;
    final autorEhProvedor = tipo == 'bro_accept' ||
        tipo == 'bro_complete' ||
        kind == kindBroAccept ||
        kind == kindBroComplete;
    if (!autorEhProvedor) return null;
    return event['pubkey'] as String?;
  }

  /// Publica uma ordem nos relays (raw)
  Future<String?> _publishOrderRaw({
    required String privateKey,
    required String orderId,
    required String billType,
    required String billCode,
    required double amount,
    required double btcAmount,
    required double btcPrice,
    required double providerFee,
    required double platformFee,
    required double total,
    String currency = 'BRL',
  }) async {
    try {
      final keychain = Keychain(privateKey);
      
      final encryptedBillCode = billCode; // v437: BRO1 encryption DESATIVADA até todos dispositivos atualizarem
      // TODO: Reativar quando provider-side tiver decrypt: _billCodeCrypto.encrypt(billCode)
      broLog('📡 _publishOrderRaw: orderId=${orderId.substring(0, 8)}, billType=$billType, billCode=${billCode.isNotEmpty ? "SET" : "EMPTY"}, encrypted=DISABLED');
      
      // v575: omit plaintext billCode from kind 30078 when flag is on. The
      // accepter receives it via NIP-44 (kind 30080) after accepting. We keep
      // the billCode field present (empty string) for parser backward
      // compatibility — old code does `content['billCode']?.toString() ?? ''`.
      final publishedBillCode = _omitPlaintextBillCode ? '' : encryptedBillCode;
      final appVer = await _appVersion(); // v701
      final content = jsonEncode({
        'type': 'bro_order',
        'version': '1.0',
        'appVersion': appVer,
        'orderId': orderId,
        'userPubkey': keychain.public,
        'billType': billType,
        'billCode': publishedBillCode,
        'billCodeProtocol': _omitPlaintextBillCode ? _billCodeProtocolNip44 : 'plaintext',
        'currency': currency,
        'amount': amount,
        'btcAmount': btcAmount,
        'btcPrice': btcPrice,
        'providerFee': providerFee,
        'platformFee': platformFee,
        'total': total,
        'status': 'pending',
        // FIX 14/dez (D10): UTC com sufixo Z. Antes era hora local sem fuso

        // 3h de diferença. Afetava métricas, ordenação e o corte de 10 dias.
        'createdAt': DateTime.now().toUtc().toIso8601String(),
        // v1003: SEM `metadata`. O evento é público e nenhum leitor usa esse
        // campo, mas ele levava o que a ordem tivesse guardado — inclusive o
        // comprovante ABERTO (`proofImage`/`paymentProof`, ~58 KB cada) e o
        // cifrado. Varredura de 09/12 no apexcord: 79 ordens de 15 usuários
        // com o comprovante legível por qualquer um (builds até 05/12).
      });

      // Criar evento Nostr
      final event = Event.from(
        kind: kindBroOrder,
        tags: [
          ['d', orderId], // Identificador único (permite atualizar)
          ['t', broTag],
          ['t', broAppTag],
          ['t', billType],
          ['t', 'cur:${currency.toLowerCase()}'], // v606: filtragem por moeda no relay (mesma convenção das ofertas de marketplace)
          ['amount', amount.toStringAsFixed(2)],
          ['status', 'pending'],
          // vSEC-fix: NIP-40 REMOVIDO da ordem — ela É o histórico, não expira.
        ],
        content: content,
        privkey: keychain.private,
      );

      
      // v983 [P4]: publicar em paralelo e devolver no PRIMEIRO OK.
      //
      // O auditor mediu: o evento chegou no apexcord em 0,17 s, mas o app
      // esperava os 5 relays (nos.lol morto) e desistia aos 10 s. Marcava
      // `eventId = null` e republicava — a mesma ordem saiu 5x em 25 s.
      //
      // Agora o `createOrder` recebe o eventId assim que UM relay confirma.
      // Os demais continuam em background (o evento ja foi enviado a todos).
      final futures = _relays
          .map((relay) => _publishToRelay(relay, event).catchError((e) {
                broLog('❌ _publishOrderRaw: relay $relay failed: $e');
                return false;
              }))
          .toList();

      var anyOk = false;
      final pending = List<Future<bool>>.from(futures);
      while (pending.isNotEmpty && !anyOk) {
        final done = await Future.any(pending.map((f) async {
          try {
            return MapEntry(f, await f);
          } catch (_) {
            return MapEntry(f, false);
          }
        }));
        if (done.value) anyOk = true;
        pending.remove(done.key);
      }

      if (anyOk) {
        broLog('📡 _publishOrderRaw: ${orderId.substring(0, 8)} published (primeiro OK)');
        return event.id;
      }

      // Nenhum OK ainda: esperar o resto antes de declarar falha.
      final results = await Future.wait(
        futures.map((f) => f.catchError((_) => false)),
      );
      final successCount = results.where((r) => r).length;
      broLog('📡 _publishOrderRaw: ${orderId.substring(0, 8)} published to $successCount/${_relays.length} relays');
      return successCount > 0 ? event.id : null;
    } catch (e) {
      broLog('❌ _publishOrderRaw: exception for ${orderId.substring(0, 8)}: $e');
      return null;
    }
  }

  /// Atualiza status de uma ordem nos relays
  /// NOTA: Usa kind 30080 (não 30078) para NÃO substituir o evento original!
  Future<bool> updateOrderStatus({
    required String privateKey,
    required String orderId,
    required String newStatus,
    String? providerId,
    String? paymentProof,
    String? orderUserPubkey, // v240: pubkey do dono da ordem para notificação
    Map<String, dynamic>? extraContent, // v630: campos extras (ex.: motivo/valor da disputa)
  }) async {
    try {
      // LOG v1.0.129+232: Alertar quando completed é publicado sem providerId
      // A proteção principal está no OrderProvider.updateOrderStatus()
      if (newStatus == 'completed' && (providerId == null || providerId.isEmpty)) {
        broLog('⚠️ [NostrOrderService] completed sem providerId para ${orderId.substring(0, 8)} - verificar fluxo');
      }
      
      final keychain = Keychain(privateKey);
      final signerPubkey = keychain.public;
      
      // v257: CORREÇÃO CRÍTICA — content.userPubkey DEVE ser o DONO da ordem (orderUserPubkey),
      // NÃO o signatário (keychain.public). Quando o PROVEDOR publica um update,
      // keychain.public é o provedor, mas userPubkey deve ser o criador da ordem.
      // Sem isso, o usuário nunca encontra o update nos relays.
      final contentUserPubkey = (orderUserPubkey != null && orderUserPubkey.isNotEmpty)
          ? orderUserPubkey
          : signerPubkey; // fallback para compatibilidade
      
      final content = jsonEncode({
        'type': 'bro_order_update',
        'orderId': orderId,
        'status': newStatus,
        'providerId': providerId,
        'userPubkey': contentUserPubkey, // v257: pubkey do DONO da ordem (não do signatário)
        'publishedBy': signerPubkey, // v257: quem publicou este update
        'paymentProof': paymentProof,
        'updatedAt': DateTime.now().toIso8601String(),
        // v630: mescla campos extras (motivo/descrição/valor da disputa) para que
        // o admin veja os dados mesmo quando o kind 1 bro-disputa não chega ao relay.
        ...?extraContent,
      });

      // CORREÇÃO: Usar d-tag única por usuário+ordem para evitar conflitos
      // Isso permite que tanto Bro quanto Usuário publiquem updates independentes
      // NOTA: Removida tag 'e' pois orderId é UUID, não event ID hex de 64 chars
      final tags = [
        ['d', '${orderId}_${signerPubkey.substring(0, 8)}_update'], // Tag única por usuário
        ['t', broTag],
        ['t', 'bro-update'],
        ['t', 'status-$newStatus'], // Tag pesquisável por status
        ['r', orderId], // CRÍTICO: Tag 'r' (reference) para busca por orderId nos relays
        ['orderId', orderId], // Tag customizada (não filtrável por relays, só para leitura)
        // v875 [CRÍTICO]: NIP-40 REMOVIDO do status update.
        //
        // O status update É o histórico do ciclo de vida da ordem. Expirá-lo em
        // 30d fazia o relay DELETAR o evento, e a ordem REGREDIA para o status
        // do kind 30078 original ('pending') — o usuário via "confirme
        // pagamento" numa ordem que ele já tinha confirmado e cujo comprovante
        // já tinha sido apagado. Regressão de status terminal é inaceitável:
        // o dinheiro já mudou de mãos.
        //
        // Varredura nos relays (26/11): 360 updates no primal e 370 no
        // bro-relay2 ainda carregavam expiration. Mesma decisão já tomada para
        // kind 30078 (vSEC-fix) e kind 30081 (v864): histórico não expira.
        // Só eventos realmente transitórios (invoice_refresh, republish)
        // mantêm expiração.
      ];
      
      // v257: CORREÇÃO CRÍTICA — Garantir que AMBAS as partes (provedor E usuário)
      // recebam tags #p para descobrir este evento nos relays.
      // Coletar todas as pubkeys únicas que precisam ser tagueadas
      final pTagSet = <String>{};
      
      // Tag do provedor — para que o provedor encontre o update
      if (providerId != null && providerId.isNotEmpty) {
        pTagSet.add(providerId);
      }
      // Tag do dono da ordem — para que o usuário encontre o update
      if (orderUserPubkey != null && orderUserPubkey.isNotEmpty) {
        pTagSet.add(orderUserPubkey);
      }
      // Fallback: se nenhuma #p tag, adicionar o signatário
      if (pTagSet.isEmpty) {
        pTagSet.add(signerPubkey);
      }
      
      for (final pk in pTagSet) {
        tags.add(['p', pk]);
      }
      broLog('📤 updateOrderStatus: orderId=${orderId.substring(0, 8)} status=$newStatus pTags=${pTagSet.map((p) => p.substring(0, 8)).toList()}');

      // IMPORTANTE: Usa kindBroPaymentProof (30080) para não substituir o evento original!
      final event = Event.from(
        kind: kindBroPaymentProof,
        tags: tags,
        content: content,
        privkey: keychain.private,
      );

      // Publicar em PARALELO para ser mais rápido
      //
      // v983 [P4]: relay MORTO (v961) não entra. Medido no aparelho: o
      // nos.lol estava fora e cada `updateOrderStatus` pagava o timeout dele
      // (o AUTO-REPAIR publica 3 por ciclo + 4 completions = 7 publicações
      // x 5 relays). O sync ia a 52 s.
      final relaysVivos = _relays.where((r) => !_isRelayDead(r)).toList();
      final alvos = relaysVivos.isEmpty ? _relays : relaysVivos;

      final results = await Future.wait(
        alvos.map((relay) async {
          try {
            final success = await _publishToRelay(relay, event);
            if (success) return true;
            // Uma única tentativa de retry após delay curto
            await Future.delayed(const Duration(milliseconds: 300));
            return await _publishToRelay(relay, event);
          } catch (e) {
            return false;
          }
        }),
      );

      final successCount = results.where((r) => r).length;
      broLog('📤 updateOrderStatus: publicado em $successCount/${_relays.length} relays (orderId=${orderId.substring(0, 8)}, status=$newStatus)');
      
      // Adicionar à blocklist se status é terminal
      if (successCount > 0) {
        // v864 FIX: `awaiting_confirmation` removido — ver comentário em
        // fetchPendingOrders. Bloquear esse status escondia a ordem do próprio
        // criador enquanto ele aguardava o comprovante (caso 2646d74f).
        const terminalStatuses = ['accepted', 'completed', 'cancelled', 'liquidated', 'disputed'];
        if (terminalStatuses.contains(newStatus)) {
          _addToBlocklist({orderId});
          _statusUpdatesCache = null;
          _statusUpdatesCacheTime = null;
        }
      }
      
      return successCount > 0;
    } catch (e) {
      broLog('❌ updateOrderStatus EXCEPTION: $e');
      return false;
    }
  }

  /// v437: Publica pedido de republish para o customer
  /// Quando o provider detecta ordem presa em awaiting_confirmation,
  /// publica este evento para que o app do customer re-publique o completed
  Future<bool> publishRepublishRequest({
    required String privateKey,
    required String orderId,
    required String customerPubkey,
  }) async {
    try {
      final keychain = Keychain(privateKey);
      final signerPubkey = keychain.public;

      final content = jsonEncode({
        'type': 'bro_republish_request',
        'orderId': orderId,
        'providerId': signerPubkey,
        'userPubkey': customerPubkey,
        'publishedBy': signerPubkey,
        'updatedAt': DateTime.now().toIso8601String(),
      });

      final tags = [
        ['d', '${orderId}_${signerPubkey.substring(0, 8)}_republish'],
        ['t', broTag],
        ['t', 'bro-republish-request'],
        ['r', orderId],
        ['p', customerPubkey],
        _expirationTag(7), // v580: NIP-40 — republish requests expire in 7d
      ];

      final event = Event.from(
        kind: kindBroPaymentProof,
        tags: tags,
        content: content,
        privkey: keychain.private,
      );

      final results = await Future.wait(
        _relays.map((relay) async {
          try {
            return await _publishToRelay(relay, event);
          } catch (_) {
            return false;
          }
        }),
      );

      final successCount = results.where((r) => r).length;
      broLog('📤 publishRepublishRequest: orderId=${orderId.substring(0, 8)} → $successCount/${_relays.length} relays');
      return successCount > 0;
    } catch (e) {
      broLog('❌ publishRepublishRequest EXCEPTION: $e');
      return false;
    }
  }

  /// v438: Publica billCode encriptado via NIP-44 para o provider que aceitou a ordem.
  /// Buyer envia após detectar aceitação (kind 30079).
  /// Provider descriptografa com ECDH(provider_priv, buyer_pub).
  /// Retrocompat: kind 30078 ainda tem billCode plaintext para versões antigas.
  Future<bool> publishEncryptedBillCode({
    required String privateKey,
    required String orderId,
    required String billCode,
    required String providerPubkey,
    required String orderUserPubkey,
  }) async {
    try {
      final keychain = Keychain(privateKey);
      final signerPubkey = keychain.public;

      // NIP-44 ECDH: only the provider can decrypt
      final encryptedBillCode = _nip44.encryptBetween(billCode, privateKey, providerPubkey);

      final content = jsonEncode({
        'type': 'bro_billcode_encrypted',
        'orderId': orderId,
        'billCode_nip44': encryptedBillCode,
        'encryption': 'nip44v2',
        'userPubkey': orderUserPubkey,
        'publishedBy': signerPubkey,
        'updatedAt': DateTime.now().toIso8601String(),
      });

      final tags = [
        ['d', '${orderId}_${signerPubkey.substring(0, 8)}_billcode'],
        ['t', broTag],
        ['t', 'bro-billcode'],
        ['r', orderId],
        ['p', providerPubkey],
        // v581: NIP-40 expiration REMOVED from encrypted billcode. v580 had
        // 7d expiration but relays sometimes failed to deliver expiration-
        // tagged kind 30080 events to the provider, leaving the provider
        // stuck on "Obtendo dados de pagamento...".
      ];

      final event = Event.from(
        kind: kindBroPaymentProof, // 30080 — same kind as other updates
        tags: tags,
        content: content,
        privkey: keychain.private,
      );

      final results = await Future.wait(
        _relays.map((relay) async {
          try {
            return await _publishToRelay(relay, event);
          } catch (_) {
            return false;
          }
        }),
      );

      final successCount = results.where((r) => r).length;
      broLog('🔐 publishEncryptedBillCode: orderId=${orderId.substring(0, 8)} → $successCount/${_relays.length} relays (nip44, provider=${providerPubkey.substring(0, 8)})');
      // v688: canal redundante — além dos relays, deposita o blob cifrado no
      // backend, que acorda o provedor via FCM silencioso. Se os relays
      // falharem no aparelho do comprador, o código ainda chega (72d248d8).
      unawaited(_postBillcodeFallback(orderId, providerPubkey, signerPubkey, encryptedBillCode));
      return successCount > 0;
    } catch (e) {
      broLog('❌ publishEncryptedBillCode EXCEPTION: $e');
      return false;
    }
  }

  /// v688: POST do blob NIP-44 pro canal redundante do backend. Nunca lança.
  Future<void> _postBillcodeFallback(String orderId, String providerPubkey, String senderPubkey, String blob) async {
    final body = {
      'orderId': orderId,
      'providerPubkey': providerPubkey,
      'senderPubkey': senderPubkey,
      'blob': blob,
    };
    // v776: RETRY — antes era 1 tentativa unawaited. Se a rede do comprador
    // engasgava justo naquele momento, o fallback nunca existia e um provedor
    // com relay furado ficava sem o código PRA SEMPRE (caso 5cd0b7f7, 09/11:
    // Nostr entregou mas o app dele não viu, fallback ausente → disputa com
    // os dois lados falando a verdade). 3 tentativas com backoff curto.
    for (int attempt = 1; attempt <= 3; attempt++) {
      try {
        final dio = Dio(BaseOptions(
          baseUrl: AppConfig.defaultBackendUrl,
          connectTimeout: const Duration(seconds: 8),
          receiveTimeout: const Duration(seconds: 8),
        ));
        final headers = await nip98Headers(
          url: '${AppConfig.defaultBackendUrl}/billcode-fallback',
          method: 'POST',
          body: body,
        );
        final resp = await dio.post('/billcode-fallback', data: body, options: Options(headers: headers));
        broLog('📦 billcode fallback POST: ${resp.statusCode} pushed=${resp.data?['pushed']}');
        if (resp.statusCode == 200) return;
      } catch (e) {
        broLog('⚠️ billcode fallback POST tentativa $attempt/3 falhou: $e');
        if (attempt < 3) await Future.delayed(Duration(seconds: 2 * attempt));
      }
    }
  }

  /// v688 (lado do provedor): busca o blob no canal redundante do backend.
  /// Devolve {blob, senderPubkey} ou null.
  Future<Map<String, String>?> fetchBillcodeFallback(String orderId) async {
    try {
      final dio = Dio(BaseOptions(
        baseUrl: AppConfig.defaultBackendUrl,
        // v803: 6s — DNS intermitente não pode segurar o polling da tela.
        connectTimeout: const Duration(seconds: 6),
        receiveTimeout: const Duration(seconds: 6),
      ));
      final headers = await nip98Headers(
        url: '${AppConfig.defaultBackendUrl}/billcode-fallback/$orderId',
        method: 'GET',
      );
      final resp = await dio.get('/billcode-fallback/$orderId', options: Options(headers: headers));
      if (resp.statusCode == 200 && resp.data?['ok'] == true) {
        return {
          'blob': resp.data['blob'] as String,
          'senderPubkey': resp.data['senderPubkey'] as String,
        };
      }
    } catch (_) {}
    return null;
  }

  /// Busca ordens aceitas por um provedor (raw)
  /// Busca em múltiplas fontes:
  /// 1. Ordens (kindBroOrder) onde tag #p = provedor
  /// 2. Eventos de aceitação (kindBroAccept) publicados pelo provedor
  /// 3. Eventos de comprovante (kindBroComplete) publicados pelo provedor
  /// v569: All relays in PARALLEL (was sequential w/ break-on-first-result).
  /// Sequential design lost orders that existed only on relays 2/3 (relays
  /// diverge when a publish fails to reach all of them) and added up to 16s
  /// of latency in the worst case. Now: 3 relays × 2 queries = 6 WebSockets,
  /// all racing with a 5s per-relay timeout. Cross-relay dedup via seenIds
  /// guarantees no duplicates. The 15s status-update cache + Completer lock
  /// (added in v126/v129) prevents the WebSocket fan-out that hurt before.
  /// v906: timeout de leitura de relay.
  ///
  /// ## O problema (medido no aparelho, não suposto)
  ///
  /// A hierarquia de timeouts estava INVERTIDA. O chamador
  /// (`_fetchProviderOrdersRaw`) usava 5s, mas a função interna
  /// (`_fetchFromRelayWithSince`) só completa em 8s (timer) ou 10s
  /// (timeout de segurança). O chamador SEMPRE cortava antes.
  ///
  /// Prova nos logs do aparelho, mesma rodada, em ordem:
  ///   19:59:23.410  [v900] apexcord: 5004ms #p=0 auth=0 (timeout 5000ms)
  ///   19:59:23.410  [v899] orderIdsFromAccepts=0
  ///   19:59:28.038  [v902] apexcord: raw=13 evtMatch=12 eose=1 aceitos=12
  ///   19:59:31.155  [v902] primal:   raw=64 evtMatch=64 eose=0 aceitos=64
  ///
  /// Os eventos CHEGAM e o EOSE CHEGA — 5 a 8 segundos depois do REQ, ou seja,
  /// DEPOIS de o chamador já ter desistido e devolvido lista vazia.
  ///
  /// Um probe em Node.js do PC mediu EOSE em 558–1316ms nos mesmos relays.
  /// A diferença é o aparelho/rede, não o relay: no celular o handshake
  /// WebSocket + entrega de 130–170 eventos leva 5–8s.
  ///
  /// ## A correção
  ///
  /// O chamador precisa de orçamento MAIOR que o interno, senão o interno
  /// nunca tem chance de completar. Base de 12s (acima dos 10s internos).
  /// Com Tor ativo, multiplica por 2 — o circuito SOCKS5 mediu 5–13s.
  static Duration relayReadTimeout({Duration direct = const Duration(seconds: 12)}) {
    if (!TorService.instance.usarTemposDoTor) return direct;
    return Duration(milliseconds: direct.inMilliseconds * 2);
  }

  Future<List<Map<String, dynamic>>> _fetchProviderOrdersRaw(String providerPubkey, {Set<String>? skipOrderIds}) async {
    final orders = <Map<String, dynamic>>[];
    final seenIds = <String>{};
    final orderIdsFromAccepts = <String>{};
    final acceptTimes = <String, int>{}; // v996: orderId -> hora do MEU aceite (unix s)
    // v1001: orderId -> comprador que o MEU aceite assinado nomeia.
    final compradorDoAceite = <String, String>{};
    // v1001: ordens cujo aceite só veio dos relays 4+ (damus, nos.lol).
    final soForaDos3 = <String>{};

    // v996: hora do aceite com o mesmo clamp do v775.
    int tsDoAceite(Map<String, dynamic> event, dynamic content) {
      int ts = event['created_at'] as int? ?? 0;
      final aa = DateTime.tryParse(content['acceptedAt'] as String? ?? '');
      if (aa != null) {
        final aaTs = aa.millisecondsSinceEpoch ~/ 1000;
        if ((aaTs - ts).abs() <= 300) ts = aaTs;
      }
      return ts;
    }

    // v1001: começa junto com os 3 primeiros relays (não soma tempo).
    final aceitesForaFuture = _buscarMeusAceitesForaDos3(providerPubkey);

    // Query all relays in parallel with per-relay timeout (Tor-aware, v906).
    //
    // v906: o `.timeout()` do chamador foi REMOVIDO. Ele era redundante e
    // destrutivo: `_fetchFromRelayWithSince` já garante término em ≤10s
    // (timeout de segurança interno), mas o wrapper de 5s cortava antes e o
    // `onTimeout: () => []` descartava os eventos que JÁ tinham chegado.
    // Medido no aparelho: eventos chegavam em 5–8s e eram jogados fora.
    final relayTasks = _relays.take(3).map((relay) async {
      try {
        final results = await Future.wait([
          // 1. Ordens com tag #p do provedor
          _fetchFromRelay(relay, kinds: [kindBroOrder], tags: {'#p': [providerPubkey]}, limit: 100)
            .catchError((_) => <Map<String, dynamic>>[]),
          // 2. Aceites publicados por este provedor.
          //
          // v1002: só kind 30079. Antes vinham também 30080/30081, e cada
          // 30081 traz a foto do comprovante (~90 KB): medido em 09/12 no
          // iPhone, 4,6 MB por ciclo nos 3 relays (80% fotos), a cada ~1 min
          // no modo Bro. Só aceites: ~80 KB. Nada se perde: a ordem só é
          // recuperada com aceite meu (v774, abaixo), e aceite fora destes 3
          // relays vem da varredura v1001. O limite de 300 agora vale só
          // para aceites (antes as fotos e updates disputavam o mesmo limite).
          _fetchFromRelay(relay, kinds: [kindBroAccept], authors: [providerPubkey], limit: 300)
            .catchError((_) => <Map<String, dynamic>>[]),
        ]);
        return results;
      } catch (_) {
        return <List<Map<String, dynamic>>>[<Map<String, dynamic>>[], <Map<String, dynamic>>[]];
      }
    }).toList();

    final perRelay = await Future.wait(relayTasks);

    // v899: diagnóstico. Sem isso não dá para saber se o relay não respondeu,
    // se respondeu sem eventos, ou se os eventos foram descartados no filtro.
    broLog('🔬 [v899] _fetchProviderOrdersRaw: ${perRelay.length} relays, '
        'por relay: ${perRelay.map((r) => "#p=${r[0].length}/auth=${r[1].length}").join(", ")}');

    // Merge results from ALL relays (cross-relay dedup via seenIds).
    for (final relayResults in perRelay) {
      // 1. Ordens originais do provedor
      for (final order in relayResults[0]) {
        final id = order['id'];
        if (id != null && !seenIds.contains(id)) {
          seenIds.add(id);
          orders.add(order);
        }
      }

      // 2. Extrair orderIds dos eventos de aceitação/update
      for (final event in relayResults[1]) {
        try {
          final content = event['parsedContent'] ?? jsonDecode(event['content']);
          final eventType = content['type'] as String?;
          // v519: WHITELIST — only events that prove THIS pubkey is the real provider of the
          // order should contribute. This blocks ghost orders from dispute resolutions,
          // admin reimbursements, mediator messages, evidence, etc., which are authored by
          // admin but don't mean admin is the provider.
          const providerEventTypes = {'bro_accept', 'bro_complete'};
          final bool isProviderEvidence = providerEventTypes.contains(eventType) ||
              (eventType == 'bro_order_update' &&
                  (content['providerId'] as String?) == providerPubkey);
          if (!isProviderEvidence) continue;
          final orderId = content['orderId'] as String?;
          if (orderId != null) orderIdsFromAccepts.add(orderId);
          // v996: guarda a hora do aceite (mesmo clamp v775) para a ordem
          // recuperada do relay não ficar sem acceptedAt.
          if (orderId != null && eventType == 'bro_accept') {
            final ts = tsDoAceite(event, content);
            if (ts > 0) acceptTimes[orderId] = ts;
            final comprador = content['userPubkey'];
            if (event['pubkey'] == providerPubkey &&
                comprador is String &&
                comprador.isNotEmpty) {
              compradorDoAceite[orderId] ??= comprador;
            }
          }
        } catch (_) {}
      }
    }

    // v1001: aceites que só estão nos relays 4+ entram no mesmo caminho de
    // recuperação (mesma checagem de corrida v774 logo abaixo).
    final aceitesFora = await aceitesForaFuture;
    for (final event in aceitesFora) {
      // O relay pode ignorar o filtro `authors`: só vale o que eu assinei.
      if (event['pubkey'] != providerPubkey) continue;
      try {
        final content = event['parsedContent'] ?? jsonDecode(event['content']);
        if (content['type'] != 'bro_accept') continue;
        final orderId = content['orderId'];
        if (orderId is! String || orderId.isEmpty) continue;
        if (orderIdsFromAccepts.add(orderId)) soForaDos3.add(orderId);
        final ts = tsDoAceite(event, content);
        if (ts > 0) acceptTimes[orderId] ??= ts;
        final comprador = content['userPubkey'];
        if (comprador is String && comprador.isNotEmpty) {
          compradorDoAceite[orderId] ??= comprador;
        }
      } catch (_) {}
    }
    if (aceitesFora.isNotEmpty) {
      broLog('🔬 [v1001] aceites nos relays 4+: ${aceitesFora.length}, '
          'ordem(ns) só lá: ${soForaDos3.map((id) => id.length > 8 ? id.substring(0, 8) : id).join(", ")}');
    }
    
    // Buscar ordens originais pelos IDs dos eventos de aceitação
    broLog('🔬 [v899] _fetchProviderOrdersRaw: orderIdsFromAccepts=${orderIdsFromAccepts.length}, '
        'jaVistos=${seenIds.length}, skip=${skipOrderIds?.length ?? 0}');
    if (orderIdsFromAccepts.isNotEmpty) {
      // vSEC-fix: pular ordens TERMINAIS já em cache local — não re-buscar no
      // relay (evita lentidão e dependência de evento que o relay pode ter podado).
      final missingIds = orderIdsFromAccepts.where((id) =>
        !seenIds.contains(id) && !(skipOrderIds?.contains(id) ?? false)).toList();
      
      if (missingIds.isNotEmpty) {
        // Buscar em lotes de 5 (reduced from 10)
        final acceptsCache = <String, List<String>>{}; // v774: 1 fetch por ordem por sync
        for (int i = 0; i < missingIds.length; i += 5) {
          final batch = missingIds.skip(i).take(5).toList();
          final batchResults = await Future.wait(
            batch.map((orderId) => fetchOrderFromNostr(orderId).catchError((_) => null)),
          );

          // v928 [PERF]: buscar os accepts do lote EM PARALELO.
          //
          // Medido no aparelho: o loop sequencial levava ~40s POR LOTE
          // (lote 0 as 00:06:08, lote 1 as 00:06:51). Cada
          // fetchAllAcceptsForOrder consulta 7 relays com timeout de 8s.
          // Com 16 ordens o _fetchProviderOrdersRaw nunca retornava antes do
          // chamador desistir ? o historico do provedor vinha vazio.
          //
          // Em paralelo o tempo passa a ser o da ordem mais lenta, nao a soma.
          final batchAccepts = await Future.wait(
            batch.map((oid) => acceptsCache.putIfAbsent(oid, () => <String>[]).isNotEmpty
                ? Future.value(acceptsCache[oid]!)
                : fetchAllAcceptsForOrder(oid)
                    // v930: o timeout interno de fetchAllAcceptsForOrder e 8s
                    // (linha ~1024). O externo TEM que ser maior, senao corta
                    // antes e devolve lista vazia ? era o que acontecia com 6s
                    // (medido: accepts=0 para TODAS as ordens, mesmo com 2-4
                    // accepts reais nos relays).
                    // v935: com Tor cada busca pode levar ate 20s (7 relays
                    // x 8s interno, circuito SOCKS5). 12s fixo cortava e a
                    // ordem era pulada. relayReadTimeout ja dobra com Tor.
                    .timeout(relayReadTimeout(direct: const Duration(seconds: 12)),
                        onTimeout: () => <String>[])
                    // v934: catchError OBRIGATORIO. Sem ele, uma excecao em
                    // UMA ordem derrubava o Future.wait inteiro e o passo 3
                    // perdia TODAS as ordens do lote (fail-closed virava
                    // fail-total). Com catchError, a ordem problematica fica
                    // com lista vazia e as outras seguem.
                    .catchError((_) => <String>[])
                    .then((a) { acceptsCache[oid] = a; return a; })),
          );

          for (int j = 0; j < batchResults.length; j++) {
            final orderData = batchResults[j];
            if (orderData != null) {
              seenIds.add(batch[j]);
              // v774 (auditoria A1): ter meu bro_accept no relay NAO prova
              // posse ? prova so PARTICIPACAO. Se eu perdi a corrida e o
              // pos-check v656/v699 nao rodou (fail-open/limite de lote), a
              // ordem voltava como "minha" e eu podia gerar invoice de ganho
              // SEM ter pago o Pix (mesma classe do 7b7542f8, via corrida).
              // Fail-closed: sem dados de aceites -> pula (re-tenta no proximo
              // sync); canonico != eu -> pula (sou perdedor).
              final oid = batch[j];
              final accepts = batchAccepts[j];
              if (accepts.isEmpty) {
                broLog('\uD83D\uDEE1\uFE0F v774: $oid sem aceites verificaveis ? NAO recuperando como minha (retry no proximo sync)');
                continue;
              }
              if (accepts.first != providerPubkey) {
                broLog('\uD83C\uDFC1 v774: $oid ? canonico e ${accepts.first.substring(0, 8)}, nao eu. Corrida perdida, ordem nao e minha.');
                continue;
              }
              // v1001: o 30078 escolhido é o MAIS NOVO de qualquer autor com
              // esse `d`. Para ordem que só volta pelos relays 4+, o comprador
              // tem que ser o que o MEU aceite assinado nomeia; senão o evento
              // não é a ordem que eu aceitei (o comprovante seria cifrado para
              // outra pessoa no reenvio v1000).
              final compradorDoMeuAceite = compradorDoAceite[oid];
              if (soForaDos3.contains(oid) &&
                  compradorDoMeuAceite != null &&
                  orderData['userPubkey'] != compradorDoMeuAceite) {
                broLog('🚫 v1001: $oid — o comprador no relay não é o do meu '
                    'aceite. Não recupero.');
                continue;
              }
              orderData['providerId'] = providerPubkey;
              orderData['acceptedAt'] ??= acceptTimes[oid];
              if (compradorDoMeuAceite != null) {
                orderData['compradorNoMeuAceite'] = compradorDoMeuAceite;
              }
              if (soForaDos3.contains(oid)) {
                broLog('🔬 [v1001] $oid recuperada — aceite só nos relays 4+');
              }
              orders.add(orderData);
            }
          }
        }
      }
    }

    return orders;
  }

  /// v1001: última varredura dos meus aceites nos relays 4+ (vale para o app
  /// todo, não por tela).
  static DateTime? _ultimaBuscaDeAceitesForaDos3;

  /// v1001: o histórico do provedor roda a cada ~1 min no modo Bro; a
  /// varredura extra não precisa (aceite antigo não muda).
  static const Duration intervaloBuscaDeAceitesForaDos3 = Duration(minutes: 10);

  @visibleForTesting
  static void debugResetBuscaDeAceitesForaForV1001() =>
      _ultimaBuscaDeAceitesForaDos3 = null;

  /// v1001: MEUS aceites (30079) nos relays que o histórico não lia.
  ///
  /// `_fetchProviderOrdersRaw` só consulta `_relays.take(3)`. Ordem cujo
  /// aceite ficou só no damus/nos.lol nunca voltava ao histórico do

  /// medido em 09/12, era a única das 42 ordens do iPhone nessa situação.
  ///
  /// Só kind 30079 (~1 KB cada; um 30081 com a foto tem ~90 KB).
  Future<List<Map<String, dynamic>>> _buscarMeusAceitesForaDos3(
      String providerPubkey) async {
    final relays = _relays.skip(3).where((r) => !_isRelayDead(r)).toList();
    if (relays.isEmpty) return const [];
    final agora = DateTime.now();
    final ultima = _ultimaBuscaDeAceitesForaDos3;
    if (ultima != null &&
        agora.difference(ultima) < intervaloBuscaDeAceitesForaDos3) {
      return const [];
    }
    _ultimaBuscaDeAceitesForaDos3 = agora;
    final porRelay = await Future.wait(relays.map((relay) =>
        _fetchFromRelayWithSinceEose(
          relay,
          kinds: [kindBroAccept],
          authors: [providerPubkey],
          limit: 300,
        ).catchError(
            (_) => (events: <Map<String, dynamic>>[], eose: false))));
    // v1002: busca recusada (limite de leitura do damus) ou sem resposta não
    // conta como varredura feita. Medido em 09/12: o damus recusava a maioria

    final respondeu = porRelay.any((r) => r.eose || r.events.isNotEmpty);
    if (!respondeu && identical(_ultimaBuscaDeAceitesForaDos3, agora)) {
      _ultimaBuscaDeAceitesForaDos3 = ultima;
    }
    return [for (final r in porRelay) ...r.events];
  }

  /// v520: Return the Set of orderIds for which [providerPubkey] has a genuine
  /// provider-evidence event on Nostr (bro_accept, bro_complete, or a
  /// bro_order_update whose content.providerId matches).
  /// Used to purge ghost provider orders from local cache when the same
  /// device has also acted as admin/mediator for other orders.
  /// v569: Parallel relay fetch (was sequential w/ break-on-first). Sequential
  /// pattern could miss orderIds that exist only on relays 2/3, leading to
  /// false-positive ghost purges. Parallel + merge fixes that.
  Future<Set<String>> fetchAcceptedOrderIdsForProvider(String providerPubkey) async {
    final acceptedIds = <String>{};
    final relayTasks = _relays.take(3).map((relay) {
      return _fetchFromRelay(
        relay,
        kinds: [kindBroAccept, kindBroPaymentProof, kindBroComplete],
        authors: [providerPubkey],
        limit: 300,
      ).timeout(relayReadTimeout(direct: const Duration(seconds: 12)), onTimeout: () => <Map<String, dynamic>>[])
       .catchError((_) => <Map<String, dynamic>>[]);
    }).toList();
    final perRelay = await Future.wait(relayTasks);
    for (final events in perRelay) {
      for (final event in events) {
        try {
          final content = event['parsedContent'] ?? jsonDecode(event['content']);
          final eventType = content['type'] as String?;
          const providerEventTypes = {'bro_accept', 'bro_complete'};
          final bool isProviderEvidence = providerEventTypes.contains(eventType) ||
              (eventType == 'bro_order_update' &&
                  (content['providerId'] as String?) == providerPubkey);
          if (!isProviderEvidence) continue;
          final orderId = content['orderId'] as String?;
          if (orderId != null) acceptedIds.add(orderId);
        } catch (_) {}
      }
    }
    return acceptedIds;
  }

  /// v712: quantos relays responderam no último fetchAllAcceptsForOrder
  /// (0..N). A entrega do billCode exige >= 2 — um relay sozinho pode estar
  /// com um subconjunto parcial dos aceites.
  int lastAcceptsRelayCoverage = 0;

  /// v808: override de teste para fetchAllAcceptsForOrder (cura do lostRace
  /// envenenado sem rede real). Null em produção.
  @visibleForTesting
  static Future<List<String>> Function(String orderId)? fetchAllAcceptsForOrderOverride;

  /// v541: Busca TODOS os provedores que aceitaram uma ordem (kind 30079).
  /// Retorna lista de pubkeys dos provedores que publicaram bro_accept para
  /// esta ordem, ordenados pelo created_at (primeiro = mais antigo).
  /// Usado para detectar e bloquear double-accept ANTES de revelar o billCode.
  Future<List<String>> fetchAllAcceptsForOrder(String orderId) async {
    // v808: hook de teste — stub sem rede real.
    final override = fetchAllAcceptsForOrderOverride;
    if (override != null) return override(orderId);
    final accepts = <Map<String, dynamic>>[]; // {pubkey, created_at}
    final seenPubkeys = <String>{};
    // vSEC-latency: consultar os relays EM PARALELO (antes era sequencial com
    // timeout de 8s cada → até ~24s). Como esta função roda NO CAMINHO de
    // entrega do billCode (foreground sync + background relay), a latência
    // sequencial atrasava a chegada do código PIX/boleto em >1min sob relay
    // lento. Paralelo: o tempo total = o relay MAIS LENTO, não a soma.
    // v661: consultar TODOS os relays + fallback (antes: `_relays.take(3)`).
    // O caminho de REVELAR o billCode usa esta função para escolher o vencedor
    // canônico — mas ela consultava só 3 relays enquanto fetchOrderProviderPubkey
    // (v648) consulta todos. Se o aceite vencedor só chegou num relay de fallback,
    // o comprador podia revelar o billCode para o provedor ERRADO. Alinhar os dois.
    final allRelays = <String>[..._relays, ..._fallbackRelays];
    // v712: medir COBERTURA — quantos relays responderam (ok ou vazio).
    // Fetch parcial (só 1 relay vivo) produzia "canônico" falso e o billCode
    // ia pro perdedor (caso 58ebf198, 06/11 — dois provedores com o código).
    final results = await Future.wait(
      allRelays.map((relay) async {
        try {
          final events = await _fetchFromRelay(
            relay,
            kinds: [kindBroAccept],
            tags: {'#d': ['${orderId}_accept']},
            limit: 20,
          ).timeout(const Duration(seconds: 8));
          return (events: events, ok: true);
        } catch (_) {
          return (events: <Map<String, dynamic>>[], ok: false);
        }
      }),
    );
    lastAcceptsRelayCoverage = results.where((r) => r.ok).length;
    for (final answer in results) {
      for (final event in answer.events) {
        try {
          final content = event['parsedContent'] ?? jsonDecode(event['content']);
          if (content['orderId'] != orderId) continue;
          if (content['type'] != 'bro_accept') continue;
          final pubkey = event['pubkey'] as String?;
          final createdAt = event['created_at'] as int?;
          if (pubkey == null || pubkey.isEmpty || createdAt == null) continue;
          if (seenPubkeys.contains(pubkey)) continue;
          seenPubkeys.add(pubkey);
          // v679: ordenar pela chave IMUTÁVEL content.acceptedAt (gravada no
          // momento do aceite). O created_at do EVENTO renova a cada republish
          // (evento replaceable) e podia quebrar a corrida — o billCode ia
          // pro provedor errado (caso real 28/out, ordem e32e493e).
          int sortKey = createdAt;
          final acceptedAtStr = content['acceptedAt'] as String?;
          if (acceptedAtStr != null) {
            final parsed = DateTime.tryParse(acceptedAtStr);
            if (parsed != null) {
              final aaTs = (parsed.millisecondsSinceEpoch / 1000).round();
              // v775: acceptedAt é horário LOCAL do aparelho SEM fuso. Um
              // device com relógio/fuso errado finge ter aceitado antes e
              // vira "canônico" pra metade do app (caso 5cd0b7f7, 09/11:
              // aceite às 23:11 com acceptedAt 19:11 → canônico dividido;
              // billcode foi pro vencedor real, disputa endereçada ao errado).
              // Se o auto-declarado diverge do created_at do evento > 5min,
              // desconfia e usa o created_at (relays rejeitam futuro distante).
              sortKey = ((aaTs - createdAt).abs() > 300) ? createdAt : aaTs;
            }
          }
          accepts.add({'pubkey': pubkey, 'created_at': sortKey});
        } catch (_) {}
      }
    }
    accepts.sort((a, b) => (a['created_at'] as int).compareTo(b['created_at'] as int));
    return accepts.map((e) => e['pubkey'] as String).toList();
  }

  /// v983 [P2]: aceites de VÁRIAS ordens numa consulta por relay.
  ///
  /// ## O que o auditor mediu
  ///
  /// `syncProvider` checava aceites **ordem por ordem**, em lotes de 5, com
  /// `fetchAllAcceptsForOrder` (7 relays × 8 s cada). Com 16 ordens pendentes
  /// isso somava dezenas de segundos e a lista de Disponíveis só aparecia

  ///
  /// Aqui é UMA consulta por relay com todos os `#d` de uma vez
  /// (`<id>_accept`), só nos relays vivos. O tempo passa a ser o do relay
  /// mais lento, não a soma dos lotes.
  ///
  /// Devolve `orderId -> lista de pubkeys` (ordenada por `acceptedAt`).
  /// Falha/timeout de um relay não esconde ordem: quem não aparecer fica
  /// fora do mapa e o chamador trata como "sem aceite" (fail-open do v697).
  Future<Map<String, List<String>>> fetchAcceptsForOrders(
    List<String> orderIds,
  ) async {
    final out = <String, List<String>>{};
    if (orderIds.isEmpty) return out;

    final override = fetchAllAcceptsForOrderOverride;
    if (override != null) {
      for (final id in orderIds) {
        final r = await override(id);
        if (r.isNotEmpty) out[id] = r;
      }
      return out;
    }

    // Só os relays vivos (v961) — relay morto não paga timeout.
    final allRelays = <String>[..._relays, ..._fallbackRelays]
        .where((r) => !_isRelayDead(r))
        .toList();
    if (allRelays.isEmpty) return out;

    final dTags = orderIds.map((id) => '${id}_accept').toList();
    final results = await Future.wait(
      allRelays.map((relay) async {
        try {
          final events = await _fetchFromRelay(
            relay,
            kinds: [kindBroAccept],
            tags: {'#d': dTags},
            limit: orderIds.length * 4,
          ).timeout(relayReadTimeout(direct: const Duration(seconds: 8)),
              onTimeout: () => <Map<String, dynamic>>[]);
          return events;
        } catch (_) {
          return <Map<String, dynamic>>[];
        }
      }),
    );

    // orderId -> (pubkey -> menor sortKey)
    final best = <String, Map<String, int>>{};
    for (final events in results) {
      for (final event in events) {
        try {
          final content = event['parsedContent'] ?? jsonDecode(event['content']);
          if (content['type'] != 'bro_accept') continue;
          final orderId = content['orderId'] as String?;
          final pubkey = event['pubkey'] as String?;
          final createdAt = event['created_at'] as int?;
          if (orderId == null || pubkey == null || pubkey.isEmpty) continue;
          if (!orderIds.contains(orderId)) continue;

          // v679/v775: mesma chave canônica de fetchAllAcceptsForOrder —
          // `acceptedAt` imutável, com clamp anti-relógio-errado.
          var sortKey = createdAt ?? 0;
          final acceptedAtStr = content['acceptedAt'] as String?;
          if (acceptedAtStr != null) {
            final parsed = DateTime.tryParse(acceptedAtStr);
            if (parsed != null) {
              final aaTs = (parsed.millisecondsSinceEpoch / 1000).round();
              sortKey = ((aaTs - sortKey).abs() > 300) ? sortKey : aaTs;
            }
          }
          final perOrder = best.putIfAbsent(orderId, () => {});
          final prev = perOrder[pubkey];
          if (prev == null || sortKey < prev) perOrder[pubkey] = sortKey;
        } catch (_) {}
      }
    }

    for (final entry in best.entries) {
      final sorted = entry.value.entries.toList()
        ..sort((a, b) => a.value.compareTo(b.value));
      out[entry.key] = sorted.map((e) => e.key).toList();
    }
    return out;
  }

  /// v702: mesma ordenação canônica (acceptedAt imutável), mas devolvendo os
  /// timestamps — a entrega do billCode precisa saber a IDADE do aceite mais
  /// novo pra respeitar a janela de propagação entre relays antes de decidir.
  Future<List<Map<String, dynamic>>> fetchAllAcceptsWithTimes(String orderId) async {
    final pubkeys = await fetchAllAcceptsForOrder(orderId);
    if (pubkeys.isEmpty) return [];
    // refaz o fetch completo pra pegar os timestamps (barato: relays quentes)
    final allRelays = <String>[..._relays, ..._fallbackRelays];
    final results = await Future.wait(
      allRelays.map((relay) => _fetchFromRelay(
        relay,
        kinds: [kindBroAccept],
        tags: {'#d': ['${orderId}_accept']},
        limit: 20,
      ).timeout(relayReadTimeout(direct: const Duration(seconds: 12)), onTimeout: () => <Map<String, dynamic>>[])
       .catchError((_) => <Map<String, dynamic>>[])),
    );
    final out = <Map<String, dynamic>>[];
    final seen = <String>{};
    for (final events in results) {
      for (final event in events) {
        try {
          final content = event['parsedContent'] ?? jsonDecode(event['content']);
          if (content['orderId'] != orderId || content['type'] != 'bro_accept') continue;
          final pk = event['pubkey'] as String?;
          if (pk == null || !seen.add(pk)) continue;
          int ts = event['created_at'] as int? ?? 0;
          final aa = content['acceptedAt'] as String?;
          if (aa != null) {
            final parsed = DateTime.tryParse(aa);
            if (parsed != null) {
              final aaTs = (parsed.millisecondsSinceEpoch / 1000).round();
              // v775: mesmo clamp anti-relógio-errado de fetchAllAcceptsForOrder
              ts = ((aaTs - ts).abs() > 300) ? ts : aaTs;
            }
          }
          out.add({'pubkey': pk, 'acceptedAt': ts});
        } catch (_) {}
      }
    }
    out.sort((a, b) => (a['acceptedAt'] as int).compareTo(b['acceptedAt'] as int));
    return out;
  }

  /// v656: Deleta o accept de um provedor que PERDEU a corrida (NIP-09 kind 5).
  /// Sem isso, o bro_accept do perdedor fica gravado nos relays (slot separado
  /// por pubkey) e o _fetchProviderOrdersRaw o trata como prova de posse —
  /// criando uma "ordem fantasma" na lista do perdedor (ex.: ordem 0b8eb0f3
  /// aparecia concluída para o Roberto sem ele ter pago). O delete remove o
  /// accept dos relays que honram NIP-09 (Apex cord e Primal confirmados).
  /// Retorna true se publicou o delete em ≥1 relay.
  Future<bool> deleteAcceptEvent({
    required String privateKey,
    required String orderId,
  }) async {
    try {
      final keychain = Keychain(privateKey);
      // NIP-09: kind 5 referenciando o endereço replaceable do accept
      // (a-tag = '30079:<pubkey>:<orderId>_accept'). Relays que honram NIP-09
      // removem o evento; os que não honram simplesmente o ignoram (inofensivo).
      final deletionEvent = Event.from(
        kind: 5, // NIP-09 Event Deletion
        tags: [
          ['a', '$kindBroAccept:${keychain.public}:${orderId}_accept'],
        ],
        content: 'Accept removido — corrida perdida para outro provedor',
        privkey: keychain.private,
      );
      final results = await Future.wait(
        _relays.map((relay) => _publishToRelay(relay, deletionEvent).catchError((_) => false)),
      );
      final ok = results.where((r) => r).length;
      broLog('🗑️ deleteAcceptEvent: ordem ${orderId.substring(0, 8)} — delete em $ok/${_relays.length} relays');
      return ok > 0;
    } catch (e) {
      broLog('❌ deleteAcceptEvent EXCEPTION: $e');
      return false;
    }
  }

    /// R5 (12/11): snapshot HTTP do watchtower (lista <500ms, relays em background).
  Future<List<Map<String, dynamic>>> _fetchProviderOrdersFromApi(String providerPubkey) async {
    try {
      // v803: timeout curto (6s) SÓ nesta chamada — DNS intermitente não pode
      // segurar o render da lista pelo timeout global de 20s do Dio.
      final resp = apiGetOverride != null
          ? await apiGetOverride!('/watchtower/available-orders?provider=' + providerPubkey)
          : await ApiService().get(
              '/watchtower/available-orders?provider=' + providerPubkey,
              options: Options(sendTimeout: const Duration(seconds: 6), receiveTimeout: const Duration(seconds: 6)),
            );
      if (resp != null && resp['orders'] is List) {
        final raw = (resp['orders'] as List).cast<Map<dynamic, dynamic>>();
        return raw.map<Map<String, dynamic>>((r) => {
          'id': r['id'],
          'amount': r['amountBrl'],
          'amount_brl': r['amountBrl'],
          'btcAmount': (r['amountSats'] is int) ? (r['amountSats'] as int) / 1e8 : null,
          'amount_sats': r['amountSats'],
          'status': r['status'],
          'createdAt': DateTime.fromMillisecondsSinceEpoch((r['createdAt'] as int) * 1000).toIso8601String(),
          'created_at': r['createdAt'],
          'acceptedAt': r['acceptedAt'],
          // FIX 14/dez (DIV-1): NÃO carimbar providerId com a pubkey consultada.
          // O snapshot não sabe quem é o provedor — só que a ordem apareceu na
          // consulta. Carimbar aqui fazia a compradora virar "provedora" da

          // filtro `providerId == currentUser` descartava como self-order e o
          // billcode nunca saía. O providerId real vem do bro_accept/relay.
          'providerId': null,
          // FIX 14/dez (DIV-2): userPubkey REAL do snapshot (backend agora envia).
          // Sem isto vinha '' e o guard `order.userPubkey == providerPubkey` do
          // _buildProviderOrdersFromRaw nunca disparava.
          'userPubkey': r['userPubkey']?.toString() ?? '',
          'fromSnapshot': true,
          'billCode': '',
          'type': 'watchtower_snapshot',
          // R5c: resultado da corrida (perdedor agora aparece na lista).
          if (r['raceWon'] is bool) 'raceWon': r['raceWon'],
          if (r['acceptsCount'] is int) 'acceptsCount': r['acceptsCount'],
        }).toList();
      }
    } catch (_) {}
    return const [];
  }

  /// R5: snapshot publico.
  Future<List<Map<String, dynamic>>> _fetchAvailableOrdersFromApi() async {
    try {
      // v803: timeout curto (6s) SÓ nesta chamada — DNS intermitente não pode
      // segurar o render da lista pelo timeout global de 20s do Dio.
      final resp = apiGetOverride != null
          ? await apiGetOverride!('/watchtower/available-orders')
          : await ApiService().get(
              '/watchtower/available-orders',
              options: Options(sendTimeout: const Duration(seconds: 6), receiveTimeout: const Duration(seconds: 6)),
            );
      if (resp != null && resp['orders'] is List) {
        final raw = (resp['orders'] as List).cast<Map<dynamic, dynamic>>();
        return raw.map<Map<String, dynamic>>((r) => {
          'id': r['id'],
          'amount': r['amountBrl'],
          'amount_brl': r['amountBrl'],
          'btcAmount': (r['amountSats'] is int) ? (r['amountSats'] as int) / 1e8 : null,
          'amount_sats': r['amountSats'],
          // O índice indica disponibilidade, não comprova pagamento. Manter a
          // projeção pública anterior para as ofertas realmente disponíveis.
          'status': 'pending',
          'unavailable': r['acceptedAt'] != null ||
              r['acceptedBy'] != null ||
              (r['status'] != null &&
                  r['status'] != 'pending' &&
                  r['status'] != 'payment_received'),
          'createdAt': DateTime.fromMillisecondsSinceEpoch((r['createdAt'] as int) * 1000).toIso8601String(),
          'created_at': r['createdAt'],
          'userPubkey': '',
          'billCode': '',
          'type': 'watchtower_snapshot',
        }).toList();
      }
    } catch (_) {}
    return const [];
  }

/// Busca ordens aceitas por um provedor e retorna como List<Order>
  /// CORREÇÃO: Agora também busca eventos de UPDATE para obter status correto
  ///
  /// vSEC-fix (cache inteligente): [skipOrderIds] = ordens TERMINAIS que já
  /// estão salvas localmente. Elas NÃO são re-buscadas no relay — o histórico
  /// local é a fonte de verdade p/ ordens concluídas. Isso evita que o app
  /// fique lento (dezenas de fetchOrderFromNostr p/ ordens antigas) E evita
  /// perder o histórico quando o relay já podou o evento. Ordens NOVAS/ativas
  /// continuam sendo buscadas normalmente (nada se perde).
  Future<List<Order>> fetchProviderOrders(String providerPubkey, {Set<String>? skipOrderIds, void Function()? onBackgroundReconcile}) async {
    // R5b: snapshot HTTP do watchtower primeiro (lista em <500ms, relays em background).
    final sw = Stopwatch()..start();
    final snapshot = await _fetchProviderOrdersFromApi(providerPubkey);
    if (snapshot.isNotEmpty) {
      // Caminho feliz: monta a lista SÓ do snapshot e retorna imediato.
      final orders = _buildProviderOrdersFromRaw(snapshot, providerPubkey, const {});
      broLog('⏱️ R5b: provider orders renderizadas via API em ${sw.elapsedMilliseconds}ms (${orders.length} ordens)');
      // Relay fan-out em background reconcilia (aditivo) e avisa o provider.
      unawaited(_reconcileProviderOrdersInBackground(providerPubkey, skipOrderIds: skipOrderIds, onBackgroundReconcile: onBackgroundReconcile));
      return orders;
    }
    // Fallback: API vazia/falhou → fluxo relay antigo (bloqueante), intacto.
    final rawOrders = List<Map<String, dynamic>>.from(await _fetchProviderOrdersRaw(providerPubkey, skipOrderIds: skipOrderIds));
    // CORREÇÃO CRÍTICA: Buscar eventos de UPDATE para obter status correto
    // Sem isso, ordens completed apareciam como "pending" ou "accepted"
    final statusUpdates = await _fetchAllOrderStatusUpdates();
    final orders = _buildProviderOrdersFromRaw(rawOrders, providerPubkey, statusUpdates);
    broLog('⏱️ R5b: provider orders via relay fallback em ${sw.elapsedMilliseconds}ms (${orders.length} ordens)');
    // v933 [CRITICO]: o fallback TAMBEM precisa publicar o resultado.
    //
    // Antes, so o caminho do snapshot (API) chamava onBackgroundReconcile.
    // Quando a API vinha vazia, o fallback bloqueante buscava as ordens do
    // relay (medido: 8 ordens em 42s) e as devolvia — mas
    // lastRelayReconcileResult ficava null, entao _applyR5cReconcileMerge
    // nunca aplicava nada e o historico do provedor continuava em 3.
    // v934: NAO sobrescrever um resultado bom com lista vazia.
    //
    // O fallback pode voltar vazio por relay lento/timeout. Se ja tinhamos
    // ordens do relay em lastRelayReconcileResult, manter ? senao o merge
    // aditivo perderia o que ja tinha sido aplicado (regressao do historico
    // do provedor, exatamente o bug que este pacote corrige).
    if (orders.isNotEmpty || _lastRelayReconcileResult == null) {
      _lastRelayReconcileResult = orders;
      onBackgroundReconcile?.call();
    } else {
      broLog('\u23F1\uFE0F R5b: fallback vazio ? mantendo '
          '${_lastRelayReconcileResult!.length} ordens do reconcile anterior');
    }
    return orders;
  }

  /// v996: hora do aceite vinda do snapshot da watchtower (unix em segundos)
  /// ou do relay (ISO).
  static DateTime? horaDoAceite(Object? valor) {
    if (valor is num && valor > 0) {
      return DateTime.fromMillisecondsSinceEpoch((valor * 1000).round());
    }
    if (valor is String) return DateTime.tryParse(valor);
    return null;
  }

  /// R5b: monta List<Order> a partir de raw maps (snapshot e/ou relay).
  List<Order> _buildProviderOrdersFromRaw(List<Map<String, dynamic>> rawOrders, String providerPubkey, Map<String, Map<String, dynamic>> statusUpdates) {
    final orders = <Order>[];
    for (final raw in rawOrders) {
      final rawId = raw['id']?.toString() ?? '';

      // Verificar se já é um Map com campos diretos (vindo de fetchOrderFromNostr)
      // ou se é um evento Nostr que precisa ser parseado
      Order? order;
      if (raw['amount'] != null && raw['amount'] != 0) {
        // É um Map já processado de fetchOrderFromNostr
        try {
          order = Order(
            id: raw['id']?.toString() ?? '',
            eventId: raw['eventId']?.toString(),
            userPubkey: raw['userPubkey']?.toString() ?? '',
            billType: raw['billType']?.toString() ?? 'pix',
            billCode: _getBillCode(raw),
            amount: (raw['amount'] as num?)?.toDouble() ?? 0,
            btcAmount: (raw['btcAmount'] as num?)?.toDouble() ?? 0,
            btcPrice: (raw['btcPrice'] as num?)?.toDouble() ?? 0,
            providerFee: (raw['providerFee'] as num?)?.toDouble() ?? 0,
            platformFee: (raw['platformFee'] as num?)?.toDouble() ?? 0,
            total: (raw['total'] as num?)?.toDouble() ?? 0,
            status: raw['status']?.toString() ?? 'pending',
            // FIX 14/dez (DIV-1): snapshot não carimba providerId. Só o caminho
            // de relay (que tem bro_accept real) pode preencher.
            providerId: raw['fromSnapshot'] == true
                ? null
                : (raw['providerId']?.toString() ?? providerPubkey),
            // v996: sem a hora do aceite o botão "abrir disputa" (20 min sem

            acceptedAt: horaDoAceite(raw['acceptedAt']),
            // CORREÇÃO v1.0.129: Usar timestamp Nostr como fallback em vez de DateTime.now()
            // DateTime.now() fazia TODAS as ordens sem createdAt ficarem com a mesma data (do sync)
            createdAt: DateTime.tryParse(raw['createdAt']?.toString() ?? '') ??
                       (raw['created_at'] != null
                         ? DateTime.fromMillisecondsSinceEpoch((raw['created_at'] as int) * 1000)
                         : DateTime.now()),
            // R5c: resultado da corrida vindo do snapshot do watchtower.
            // lostRace alinhado com a chave v699 já usada pelo app.
            // v807: defesa em profundidade — não setar lostRace se o status
            // já é terminal (dinheiro fluindo/concluído nunca é "perdido").
            metadata: (raw['raceWon'] is bool)
                ? <String, dynamic>{
                    'raceWon': raw['raceWon'],
                    if (raw['acceptsCount'] is int) 'acceptsCount': raw['acceptsCount'],
                    if (raw['raceWon'] == false &&
                        !const ['completed', 'cancelled', 'liquidated', 'disputed']
                            .contains(raw['status']?.toString()))
                      'lostRace': true,
                  }
                : null,
          );
        } catch (e) {
        }
      } else {
        // É um evento Nostr, usar eventToOrder
        order = eventToOrder(raw);
        if (order != null) {
        } else {
        }
      }

      if (order != null) {
        // CORREÇÃO CRÍTICA: Excluir ordens onde o usuário é o próprio dono
        // Quando user == provider (mesmo device), os status updates do usuário
        // são capturados como "provider events" causando contaminação
        if (order.userPubkey == providerPubkey) {
          continue; // Pular ordens próprias — não sou meu próprio Bro!
        }

        // CORREÇÃO CRÍTICA: Garantir que providerId seja setado para ordens do provedor
        // FIX 14/dez (DIV-1): NÃO carimbar quando a origem é o snapshot da API.
        // O snapshot não prova aceite — só que a ordem apareceu na consulta.

        if (raw['fromSnapshot'] != true &&
            (order.providerId == null || order.providerId!.isEmpty)) {
          order = order.copyWith(providerId: providerPubkey);
        }

        // v1001: comprador que o MEU aceite assinado nomeia (âncora do
        // reenvio do comprovante, ver `comprovanteParaReenviar`).
        final ancora = raw['compradorNoMeuAceite'];
        if (ancora is String && ancora.isNotEmpty) {
          order = order.copyWith(
              metadata: {...?order.metadata, 'compradorNoMeuAceite': ancora});
        }

        // CORREÇÃO CRÍTICA: Aplicar status atualizado dos eventos de UPDATE
        // Isso garante que ordens completed/awaiting_confirmation apareçam com status correto
        final antes = order;
        order = _applyStatusUpdate(order, statusUpdates, userPrivateKey: _decryptionKey);
        order = ajustarOrdemRecuperada(
            antes, order, statusUpdates[order.id], providerPubkey);

        orders.add(order);
      }
    }
    return orders;
  }

  /// v1001: acerto da ordem do provedor montada do relay, depois do
  /// `_applyStatusUpdate`.
  ///
  /// Hora do aceite: `_applyStatusUpdate` cria um Order novo sem
  /// `acceptedAt`, então a hora do v996 se perdia sempre que havia update de
  /// status. Sem ela o ghost-check v520 apaga a ordem de novo. Só volta se a
  /// ordem continua minha (o autor do comprovante pode ter trocado o
  /// provedor, v718).
  ///
  /// Prazo de 36 h: o fallback v504 põe `receipt_submitted_at` com a hora de
  /// QUALQUER update. Sem comprovante nos relays, a ordem recuperada nascia
  /// com o prazo vencido e era auto-liquidada, e o comprador paga ordem

  /// e o único update era o AUTO-REPAIR do comprador (29/11).
  @visibleForTesting
  static Order ajustarOrdemRecuperada(Order antes, Order depois,
      Map<String, dynamic>? update, String provedor) {
    var o = depois;
    if (o.acceptedAt == null &&
        antes.acceptedAt != null &&
        o.providerId == provedor) {
      o = o.copyWith(acceptedAt: antes.acceptedAt);
    }
    bool preenchido(Object? v) => v is String && v.isNotEmpty;
    final temComprovante = update != null &&
        (preenchido(update['proofImage']) ||
            preenchido(update['proofImage_nip44']));
    final m = o.metadata;
    if (!temComprovante && m != null) {
      final semPrazo = Map<String, dynamic>.from(m);
      var mudou = false;
      for (final k in const ['receipt_submitted_at', 'proofReceivedAt']) {
        if (antes.metadata?.containsKey(k) != true &&
            semPrazo.remove(k) != null) {
          mudou = true;
        }
      }
      if (mudou) o = o.copyWith(metadata: semPrazo);
    }
    return o;
  }

  /// R5b: reconcile em background — relay fan-out + status updates, merge
  /// ADITIVO (relay pode adicionar ordem que o servidor escondeu; nunca remove),
  /// depois avisa o provider via callback.
  Future<void> _reconcileProviderOrdersInBackground(String providerPubkey, {Set<String>? skipOrderIds, void Function()? onBackgroundReconcile}) async {
    try {
      final relayOrders = await _fetchProviderOrdersRaw(providerPubkey, skipOrderIds: skipOrderIds);
      final statusUpdates = await _fetchAllOrderStatusUpdates();
      final relayBuilt = _buildProviderOrdersFromRaw(relayOrders, providerPubkey, statusUpdates);
      _lastRelayReconcileResult = relayBuilt;
      onBackgroundReconcile?.call();
    } catch (e) {
      broLog('⚠️ R5b: reconcile provider em background falhou (não bloqueia): $e');
    }
  }

  /// Publica evento em relay (wrapper público para uso externo)
  Future<bool> publishToRelayPublic(String relayUrl, Event event) async {
    return _publishToRelay(relayUrl, event);
  }

  /// Busca eventos de relay (wrapper público para uso externo)
  Future<List<Map<String, dynamic>>> fetchFromRelayPublic(
    String relayUrl, {
    required List<int> kinds,
    List<String>? authors,
    Map<String, List<String>>? tags,
    int limit = 50,
  }) async {
    return _fetchFromRelay(relayUrl, kinds: kinds, authors: authors, tags: tags, limit: limit);
  }

  /// Publica evento em um relay específico
  /// Tenta WebSocket primeiro, com timeout maior para iOS
    /// v960: limite de publicacoes SIMULTANEAS por relay.
  ///
  /// O auditor alertou: com 9 rotinas em paralelo, varias publicam nos 5
  /// relays ao mesmo tempo. O Damus ja baniu o app uma vez por excesso.
  ///
  /// Cada relay tem no maximo 3 publicacoes em voo. As demais esperam.
  static final Map<String, int> _publishInFlight = {};
  static const int _maxPublishPerRelay = 3;

  /// v960: expoe o contador para teste.
  @visibleForTesting
  static int debugPublishInFlightForV960(String relay) =>
      _publishInFlight[relay] ?? 0;

  @visibleForTesting
  static void debugResetPublishInFlightForV960() => _publishInFlight.clear();

  /// v960: expoe `_publishToRelay` para teste.
  @visibleForTesting
  Future<bool> debugPublishToRelayForV960(String relay, Event event) =>
      _publishToRelay(relay, event);

  /// v961: relays que nao conectam ficam de fora por um tempo.
  ///
  /// ## O problema medido no aparelho (02/12)
  ///
  /// `wss://nos.lol` estava MORTO (handshake TCP timeout, 3/3 tentativas).
  /// Cada publicacao nele pagava 4s de `channel.ready` + 500ms + 15s de
  /// timeout = ~20s. O sync publica em 5 relays e espera TODOS, entao o


  ///
  /// ## O sinal e CONEXAO, nao EOSE
  ///
  /// A primeira versao usava "a busca nao trouxe EOSE" como falha. Isso
  /// derrubou relays BONS no aparelho: apexcord e bro-relay2 foram marcados
  /// como mortos na mesma rodada em que entregaram 12 updates. EOSE e so o
  /// fim da paginacao — um relay pode responder tudo e nunca mandar EOSE.
  ///
  /// Agora so conta falha quando o handshake WebSocket NAO completou. Isso
  /// e binario e nao depende do comportamento de paginacao do relay.
  ///
  /// ## Por que cooldown e nao remocao
  ///
  /// O v797 removeu damus/nos.lol da lista e o v799 teve que trazer de volta:

  /// Remover de vez zerou o quorum do fail-closed v791 e bloqueou aceites.
  ///
  /// Aqui o relay volta sozinho depois de [_relayDeadCooldown]. Nada e
  /// removido da lista.
  static final Map<String, DateTime> _relayDeadUntil = {};

  /// v961: quantas falhas de CONEXAO seguidas antes de tirar o relay.
  static const int _relayDeadAfterFailures = 2;

  /// v961: quanto tempo o relay fica de fora antes de ser tentado de novo.
  static const Duration _relayDeadCooldown = Duration(minutes: 5);

  static final Map<String, int> _relayConsecutiveFailures = {};

  /// v964: `true` quando o relay esta no cooldown e deve ser pulado.
  ///
  /// ## P1 do auditor: NUNCA tirar todos
  ///
  /// Se TODOS os relays de [_relays] estao de fora, o problema e a rede do
  /// celular, nao os relays. O auditor provou: marcando os dois relays
  /// locais como mortos com os dois no ar, `publishOrder` devolvia null e
  /// nada era publicado por 5 min ? aceite, comprovante, confirmacao,
  /// disputa. E a mesma licao do v797/v799 ("zerou o quorum").
  ///
  /// Agora, quando todos estao de fora, o cooldown e ignorado e todos sao
  /// tentados. Melhor pagar o timeout do que ficar mudo.
  static bool _isRelayDead(String relayUrl) {
    final until = _relayDeadUntil[relayUrl];
    if (until == null) return false;
    if (DateTime.now().isAfter(until)) {
      // Cooldown venceu: tentar de novo (auto-cura).
      _relayDeadUntil.remove(relayUrl);
      _relayConsecutiveFailures.remove(relayUrl);
      return false;
    }
    // v964: se TODOS estao de fora, ignorar o cooldown.
    if (_allRelaysDead()) {
      _relayDeadUntil.clear();
      _relayConsecutiveFailures.clear();
      broLog('[v964] todos os relays estavam de fora ? cooldown ignorado '
          '(o problema e a rede, nao os relays)');
      return false;
    }
    return true;
  }

  /// v964: `true` quando TODOS os relays conhecidos estao no cooldown.
  ///
  /// Usa a lista efetiva (override de teste ou a lista real). Se a lista
  /// estiver vazia, nao ha o que tirar de circulacao.
  static bool _allRelaysDead() {
    final lista = relaysOverride ?? _relaysPadrao;
    if (lista.isEmpty) return false;
    final agora = DateTime.now();
    for (final r in lista) {
      final until = _relayDeadUntil[r];
      if (until == null || agora.isAfter(until)) return false;
    }
    return true;
  }

  /// v964: limpa a saude dos relays. Chamado ao voltar do background ?
  /// o celular pode ter trocado de rede (Wi-Fi -> 4G) e o veredito antigo
  /// nao vale mais.
  static void resetRelayHealth() {
    if (_relayDeadUntil.isEmpty && _relayConsecutiveFailures.isEmpty) return;
    _relayDeadUntil.clear();
    _relayConsecutiveFailures.clear();
    broLog('[v964] saude dos relays zerada (voltou do background)');
  }

  /// v961: registra o resultado de CONEXAO com o relay.
  ///
  /// `conectou == false` so quando o handshake WebSocket falhou. Relay que
  /// conectou e respondeu OK=false (rate-limit, evento rejeitado) NAO conta
  /// como morto — ele esta vivo, so recusou aquele evento.
  static void _recordRelayConnection(String relayUrl, bool conectou) {
    if (conectou) {
      _relayConsecutiveFailures.remove(relayUrl);
      _relayDeadUntil.remove(relayUrl);
      return;
    }
    final n = (_relayConsecutiveFailures[relayUrl] ?? 0) + 1;
    _relayConsecutiveFailures[relayUrl] = n;
    if (n >= _relayDeadAfterFailures) {
      _relayDeadUntil[relayUrl] = DateTime.now().add(_relayDeadCooldown);
      broLog('[v961] relay $relayUrl sem conexao — fora por '
          '${_relayDeadCooldown.inMinutes}min ($n falhas seguidas)');
    }
  }

  @visibleForTesting
  static bool debugIsRelayDeadForV961(String relay) => _isRelayDead(relay);

  @visibleForTesting
  static void debugRecordRelayConnectionForV961(String relay, bool conectou) =>
      _recordRelayConnection(relay, conectou);

  /// v965: expoe a lista efetiva para o teste de sincronia.
  @visibleForTesting
  static List<String> debugRelayListForV965() =>
      List.unmodifiable(relaysOverride ?? _relaysPadrao);

  /// v1001: os fallbacks são relays públicos reais e o `relaysOverride` não
  /// os troca. Teste cujo resultado depende de quem responde tira estes do
  /// ar (cooldown v961).
  @visibleForTesting
  static List<String> debugFallbackRelaysForV1001() =>
      List.unmodifiable(_fallbackRelays);

  @visibleForTesting
  static void debugResetRelayHealthForV961() {
    _relayDeadUntil.clear();
    _relayConsecutiveFailures.clear();
  }

  Future<bool> _publishToRelay(String relayUrl, Event event) async {
    // v961: relay sem conexao nao paga timeout.
    if (_isRelayDead(relayUrl)) {
      return false;
    }
    // v960: esperar vaga se o relay ja tem 3 publicacoes em voo.
    while ((_publishInFlight[relayUrl] ?? 0) >= _maxPublishPerRelay) {
      await Future.delayed(const Duration(milliseconds: 100));
    }
    // v966 [P3 do auditor]: re-checar DEPOIS da fila.
    //
    // Medido: 9 publicacoes simultaneas num relay com conexao travada levavam
    // 40,9s. As 3 primeiras pagavam o prazo e marcavam o relay como morto,
    // mas as 6 que estavam na fila acordavam e pagavam o prazo DE NOVO ?
    // o relay ja estava fora, elas nao tinham o que tentar.
    //

    if (_isRelayDead(relayUrl)) {
      return false;
    }
    _publishInFlight[relayUrl] = (_publishInFlight[relayUrl] ?? 0) + 1;
    try {
      return await _publishToRelayInner(relayUrl, event);
    } finally {
      final n = (_publishInFlight[relayUrl] ?? 1) - 1;
      if (n <= 0) {
        _publishInFlight.remove(relayUrl);
      } else {
        _publishInFlight[relayUrl] = n;
      }
    }
  }

  Future<bool> _publishToRelayInner(String relayUrl, Event event) async {
    final completer = Completer<bool>();
    WebSocketChannel? channel;
    Timer? timeout;
    // v961: declarado fora do try para o `finally` saber se o handshake falhou.
    var readyFalhou = false;
    // v964: relay que mandou QUALQUER mensagem esta vivo, mesmo que o
    // handshake tenha estourado o prazo de 4s. OK true, OK false e NOTICE
    // provam que a conexao funciona.
    var recebeuMensagem = false;

    try {
      
      // Criar conexão WebSocket
      final uri = Uri.parse(relayUrl);
      channel = WebSocketChannel.connect(uri);
      
      // Aguardar conexão estar pronta
      // NOTA: Em iOS, channel.ready pode não funcionar bem, então usamos try/catch
      try {
        await channel.ready.timeout(
          const Duration(seconds: 4),
          onTimeout: () {
            throw TimeoutException('Connection timeout');
          },
        );
      } catch (e) {
        // Se channel.ready falhar, dar um pequeno delay e tentar assim mesmo
        readyFalhou = true;
        await Future.delayed(const Duration(milliseconds: 500));
      }

      // v964: o registro da saude acontece DEPOIS da tentativa (no
      // finally). Antes era aqui, com `!readyFalhou` ? e o auditor provou
      // (P2) que isso marca relay BOM como morto: a conexao tem prazo de
      // 4s, e um relay que conecta em 4,6s e entrega o OK nas duas
      // publicacoes era marcado morto por 5 min. Com 4G fraco todos ficam
      // lentos, todos saem, e cai no P1.
      
      
      // Timeout para resposta.
      //
      // v961: quando o handshake NAO completou, o relay esta morto (caso
      // medido: nos.lol, handshake TCP timeout 3/3). Antes o codigo seguia
      // assim mesmo e esperava os 15s inteiros por um OK que nunca viria:
      // 4s de ready + 500ms + 15s = ~20s POR PUBLICACAO. Com 5 relays e o
      // sync publicando varias vezes, o "Sincronizando" ia a 52s.
      //
      // Mantemos a tentativa (o fallback existe por causa do iOS, onde
      // `ready` pode falhar com a conexao boa), mas com prazo curto.
      // v964: quando o handshake estoura o prazo de 4s, o relay pode
      // estar apenas LENTO (4G fraco), nao morto. O auditor provou (P2)
      // que um relay que conecta em 4,6s e entrega o OK era marcado morto.
      // Damos 8s para a resposta: cobre o relay lento e ainda e bem menos
      // que os 15s de antes.
      final respostaTimeout = readyFalhou
          ? const Duration(seconds: 8)
          : const Duration(seconds: 15);
      timeout = Timer(respostaTimeout, () {
        if (!completer.isCompleted) {
          completer.complete(false);
          channel?.sink.close();
        }
      });

      // Escutar resposta
      channel.stream.listen(
        (message) {
          recebeuMensagem = true; // v964: qualquer mensagem prova que o relay esta vivo
          try {
            final response = jsonDecode(message);
            if (response[0] == 'OK' && response[1] == event.id) {
              final success = response[2] == true;
              if (!success) {
                final reason = response.length > 3 ? response[3] : 'unknown';
                broLog('❌ Relay $relayUrl rejected event: $reason');
              }
              if (!completer.isCompleted) {
                completer.complete(success);
              }
            }
          } catch (e) {
            broLog('⚠️ Relay $relayUrl parse error: $e');
          }
        },
        onError: (e) {
          broLog('❌ Relay $relayUrl stream error: $e');
          if (!completer.isCompleted) completer.complete(false);
        },
        onDone: () {
          if (!completer.isCompleted) completer.complete(false);
        },
      );

      // Enviar evento
      final eventJson = ['EVENT', event.toJson()];
      final payload = jsonEncode(eventJson);
      broLog('📡 _publishToRelay $relayUrl: sending ${(payload.length / 1024).toStringAsFixed(0)}KB event');
      channel.sink.add(payload);

      return await completer.future;
    } on TimeoutException catch (e) {
      broLog('⏰ _publishToRelay $relayUrl: timeout after 15s');
      return false;
    } catch (e) {
      broLog('❌ _publishToRelay $relayUrl: exception $e');
      return false;
    } finally {
      timeout?.cancel();
      // v964: registrar a saude DEPOIS da tentativa. Relay que respondeu
      // qualquer coisa esta vivo, mesmo com o handshake estourando o prazo.
      _recordRelayConnection(relayUrl, !readyFalhou || recebeuMensagem);
      try {
        // v667: sink.close() SEM timeout travava PRA SEMPRE quando o relay
        // estava morto (ex.: nos.lol com TCP timeout) — o handshake de
        // fechamento nunca completava, o Future.wait dos publishers nunca
        // resolvia e a UI ficava no spinner de "enviando" infinito mesmo
        // com a mensagem já publicada nos relays bons (caso real: msg de
        // mediação da disputa 2706f28d "travada" em 18/10).
        //
        // v961: quando o handshake nunca completou, nao ha o que fechar —
        // esperar 3s aqui era so somar ao tempo do relay morto.
        await channel?.sink.close().timeout(
          Duration(seconds: readyFalhou ? 1 : 3),
          onTimeout: () {},
        );
      } catch (_) {}
    }
  }

  /// Busca eventos de um relay
  Future<List<Map<String, dynamic>>> _fetchFromRelay(
    String relayUrl, {
    required List<int> kinds,
    List<String>? authors,
    Map<String, List<String>>? tags,
    int limit = 50,
  }) async {
    return _fetchFromRelayWithSince(
      relayUrl,
      kinds: kinds,
      authors: authors,
      tags: tags,
      limit: limit,
      since: null,
    );
  }
  
  /// Busca eventos de um relay com suporte a 'since' timestamp
  /// CRÍTICO para sincronização entre dispositivos - o 'since' permite
  /// que relays retornem apenas eventos recentes, melhorando consistência
    /// v959: atalho para as 30+ chamadas que so querem os eventos.
  ///
  /// Delega para `_fetchFromRelayWithSinceEose` e descarta o sinal de EOSE.
  Future<List<Map<String, dynamic>>> _fetchFromRelayWithSince(
    String relayUrl, {
    required List<int> kinds,
    List<String>? authors,
    Map<String, List<String>>? tags,
    int? since,
    int limit = 50,
    int? untilOverride,
  }) async {
    final r = await _fetchFromRelayWithSinceEose(
      relayUrl,
      kinds: kinds,
      authors: authors,
      tags: tags,
      since: since,
      limit: limit,
      untilOverride: untilOverride,
    );
    return r.events;
  }

  /// v1002: relay -> último aviso de busca recusada (um por minuto).
  static final Map<String, DateTime> _ultimoAvisoDeRecusa = {};

  static void _avisarBuscaRecusada(String relayUrl, String motivo) {
    final agora = DateTime.now();
    final ultimo = _ultimoAvisoDeRecusa[relayUrl];
    if (ultimo != null && agora.difference(ultimo) < const Duration(minutes: 1)) {
      return;
    }
    _ultimoAvisoDeRecusa[relayUrl] = agora;
    final curto = motivo.length > 80 ? motivo.substring(0, 80) : motivo;
    broLog('[v1002] $relayUrl recusou a busca (CLOSED): $curto');
  }
/// v959: variante que devolve `(events, eose)` SEM estado no servico.
///
/// O auditor provou que um campo do servico nao serve: as buscas nos 7
/// relays rodam em paralelo e compartilham o mesmo campo. O relay que
/// responde marca "ok" e o relay mudo le esse "ok" quando estoura.
///
/// O sinal tem que voltar no RETORNO da propria chamada.
Future<({List<Map<String, dynamic>> events, bool eose})>
    _fetchFromRelayWithSinceEose(
  String relayUrl, {
  required List<int> kinds,
  List<String>? authors,
  Map<String, List<String>>? tags,
  int? since,
  int limit = 50,
  int? untilOverride,
}) async {
    final events = <Map<String, dynamic>>[];
    final subscriptionId = const Uuid().v4().substring(0, 8);
    var eose = false;

    // v902: contadores de diagnóstico. O relay responde mas o app recebe 0
    // eventos — sem saber se a mensagem chegou e foi descartada, ou se nunca
    // chegou, qualquer correção é chute.

    // CORREÇÃO v1.0.128: Usar runZonedGuarded para capturar TODOS os erros assíncronos
    // de WebSocket (DNS failures, HTTP 502, connection refused, etc.)
    // Sem isso, erros de conexão lazy propagam como "Unhandled Exception" no console
    final zoneCompleter =
        Completer<({List<Map<String, dynamic>> events, bool eose})>();

    runZonedGuarded(() async {
      WebSocketChannel? channel;
      Timer? timeout;
      Timer? idleTimer;
      final completer = Completer<List<Map<String, dynamic>>>();

      try {
        // Conectar ao relay
        channel = WebSocketChannel.connect(Uri.parse(relayUrl));
        final ch = channel!; // Capturar referência não-nula

        // Timeout de 8s (v900: 24s com Tor — o circuito SOCKS5 é mais lento
        // que a conexão direta; medido no aparelho, ver relayReadTimeout).
        timeout = Timer(relayReadTimeout(direct: const Duration(seconds: 8)), () {
          if (!completer.isCompleted) {
            completer.complete(events);
            try { ch.sink.close(); } catch (_) {}
          }
        });

        // v904 [CRÍTICO]: EOSE nem sempre chega.
        //
        // Medido no aparelho: apexcord/bro-relay2/primal entregam os eventos
        // (50/25/66) e NUNCA mandam EOSE. Sem EOSE, este método esperava o
        // timer de 8s — e o `.timeout(5s)` do chamador cortava antes,
        // devolvendo lista vazia. Resultado: histórico do provedor em 0.
        //
        // Correção: completar por OCIOSIDADE. Se já recebemos eventos e o
        // relay fica quieto por `idle`, temos o que precisamos. É o que
        // clientes Nostr reais fazem quando o relay não manda EOSE.
        void armIdle() {
          idleTimer?.cancel();
          // v935: 1,2s fixo cortava comprovante/status em rede lenta (e com
          // Tor). Base 3s; com Tor, 6s. Ainda encerra bem antes do timer de
          // 8s/24s, mas da folga para o relay terminar de mandar os eventos.
          idleTimer = Timer(
              TorService.instance.usarTemposDoTor
                  ? const Duration(seconds: 6)
                  : const Duration(seconds: 3), () {
            if (!completer.isCompleted) {
              completer.complete(events);
            }
          });
        }

        // Escutar eventos
        ch.stream.listen(
          (message) {
            try {
              final response = jsonDecode(message);
              if (response[0] == 'EVENT' && response[1] == subscriptionId) {
                final eventData = response[2] as Map<String, dynamic>;

                // v983 [P1]: NAO verificar aqui.
                //
                // Medido no aparelho: com a verificacao dentro do listener,
                // 437 eventos x ~10 ms de Schnorr bloqueavam o event loop por
                // ~4 s. O EOSE chegava mas ficava na fila, o timer de
                // ociosidade (3 s) disparava antes e o `since` nunca avancava
                // - o ciclo seguinte baixava tudo de novo.
                //
                // Agora o listener so acumula. A verificacao roda em lote
                // DEPOIS que o stream termina (ver abaixo).
                events.add(eventData);
                armIdle();
              } else if (response[0] == 'EOSE') {
                idleTimer?.cancel();
                // v959: variavel LOCAL desta chamada. Sem estado no servico.
                eose = true;
                if (!completer.isCompleted) {
                  completer.complete(events);
                }
              } else if (response[0] == 'CLOSED' &&
                  response[1] == subscriptionId) {
                // v1002: o relay encerrou esta busca e não manda mais nada.
                // Medido em 09/12: o damus limita a leitura por IP
                // ("rate-limited: read bandwidth budget exhausted") e cada
                // busca recusada esperava o timer de 8 s à toa. `eose`
                // continua false: quem depende dele trata como sem resposta.
                idleTimer?.cancel();
                _avisarBuscaRecusada(
                    relayUrl, response.length > 2 ? '${response[2]}' : '');
                if (!completer.isCompleted) {
                  completer.complete(events);
                }
              } else if (response[0] == 'EVENT') {
              }
            } catch (_) {
            }
          },
          onError: (e) {
            if (!completer.isCompleted) completer.complete(events);
          },
          onDone: () {
            if (!completer.isCompleted) completer.complete(events);
          },
        );

        // Montar filtro
        final filter = <String, dynamic>{
          'kinds': kinds,
          'limit': limit,
        };
        if (authors != null && authors.isNotEmpty) {
          filter['authors'] = authors;
        }
        if (tags != null) {
          filter.addAll(tags);
        }
        if (since != null) {
          filter['since'] = since;
        }
        if (untilOverride != null) {
          filter['until'] = untilOverride;
        }

        // Enviar requisição
        ch.sink.add(jsonEncode(['REQ', subscriptionId, filter]));

        // Aguardar resultado
        final result = await completer.future;

        // v983 [P1]: verificar em LOTE, fora do listener.
        //
        // O listener ja terminou (EOSE ou ociosidade), entao o event loop
        // esta livre. Aqui pagamos o Schnorr uma vez por par id+sig e
        // devolvemos so os eventos autenticos.
        final verificados = _verificarEventos(result);

        if (!zoneCompleter.isCompleted) {
        zoneCompleter.complete((events: verificados, eose: eose));
      }
      } catch (e) {
        // v983 [SEGURANCA]: NUNCA devolver eventos crus. O auditor provou
        // que este catch, o handler da zona e o timeout de 10 s devolviam
        // `events` sem passar pela verificacao - um relay malicioso que
        // derrubasse a conexao no meio injetava status forjado.
        if (!zoneCompleter.isCompleted) {
        zoneCompleter.complete((events: _verificarEventos(events), eose: eose));
      }
      } finally {
        timeout?.cancel();
        idleTimer?.cancel();
        try { channel?.sink.add(jsonEncode(['CLOSE', subscriptionId])); } catch (_) {}
        try { channel?.sink.close(); } catch (_) {}
      }
    }, (error, stack) {
      // Capturar erros de zona (WebSocket DNS, 502, etc.) silenciosamente
      // v983 [SEGURANCA]: verificar antes de devolver (nunca eventos crus).
      if (!zoneCompleter.isCompleted) {
        zoneCompleter.complete((events: _verificarEventos(events), eose: eose));
      }
    });

    // Timeout de segurança (v900: ciente do Tor)
    return zoneCompleter.future.timeout(
      relayReadTimeout(direct: const Duration(seconds: 10)),
      onTimeout: () => (events: _verificarEventos(events), eose: false),
    );
  }

  /// v983: expoe `_verificarEventos` para teste (os 3 caminhos de erro
  /// usam esta funcao; testar a funcao cobre os tres).
  @visibleForTesting
  List<Map<String, dynamic>> debugVerificarEventosForV983(
          List<Map<String, dynamic>> eventos) =>
      _verificarEventos(eventos);

  /// v983 [CPU]: cache de descriptografia de comprovante por
  /// `ordemId|texto-cifrado`. Valor vazio = tentou e falhou (nao repete).
  ///
  /// O auditor mediu 171 descriptografias/h contra 1/h no v982, e 86
  /// falhas/h. Cada NIP-44 custa ~90 ms no isolate da UI.
  final Map<String, String> _proofDecryptCache = {};

  /// v983 [PERF]: rotulo curto de um filtro, para o diagnostico.
  static String _rotuloFiltroV983(Map<String, dynamic> f) {
    final kinds = (f['kinds'] as List?)?.join('/') ?? '?';
    if (f.containsKey('#p')) return 'p:$kinds';
    if (f.containsKey('authors')) return 'auth:$kinds';
    if (f.containsKey('#r')) return 'r:$kinds';
    if (f.containsKey('#d')) return 'd:$kinds';
    return 'k:$kinds';
  }

  /// v983 [PERF]: liga o log de diagnostico do fetch de updates.
  /// Desligado por padrao (o log percorre todos os eventos).
  static bool debugPerfLogForV983 = false;

  /// v983 [SEGURANCA]: filtra eventos pela assinatura, em LOTE.
  ///
  /// Usado em TODOS os caminhos de `_fetchFromRelayWithSinceEose` — sucesso,
  /// `catch`, handler da zona e timeout. O auditor provou que os três
  /// caminhos de erro devolviam `events` crus: um relay malicioso que
  /// derrubasse a conexão no meio injetava status forjado sem passar pela
  /// verificação.
  ///
  /// Roda fora do listener do WebSocket (o event loop está livre), então o
  /// Schnorr não bloqueia o processamento do EOSE.
  List<Map<String, dynamic>> _verificarEventos(
    List<Map<String, dynamic>> eventos,
  ) {
    if (eventos.isEmpty) return const [];
    final verificados = <Map<String, dynamic>>[];
    for (final eventData in eventos) {
      if (!EventSignatureCache.instance.verify(eventData)) {
        final idStr = eventData['id']?.toString() ?? '?';
        broLog('⚠️ REJEITADO evento com assinatura invalida: '
            '${idStr.length >= 8 ? idStr.substring(0, 8) : idStr}');
        continue;
      }
      try {
        eventData['parsedContent'] = jsonDecode(eventData['content']);
      } catch (_) {}
      verificados.add(eventData);
    }
    return verificados;
  }

  /// v888: divide uma lista de ids em chunks de tamanho fixo.
  ///
  /// Extraido para producao (era inline em 2 loops) para poder ser testado
  /// de verdade. O bug do v812/v815d era exatamente aqui:
  ///   ids.sublist(i, i + 15 > ids.length ? ids.length : i)   // errado
  /// Quando o chunk estava CHEIO, o ternario caia no else = i, entao
  /// sublist(i, i) = lista vazia. E '#d': [] e tratado como SEM FILTRO por
  /// relays nostr-rs (apexcord, bro-relay2) -> 50 eventos alheios por relay.
  ///
  /// Garantias: nenhum chunk vazio, uniao == ids, cada chunk <= size.
  @visibleForTesting
  static List<List<String>> chunkIds(List<String> ids, int size) {
    if (ids.isEmpty || size <= 0) return const [];
    final chunks = <List<String>>[];
    for (var i = 0; i < ids.length; i += size) {
      final end = i + size > ids.length ? ids.length : i + size;
      final chunk = ids.sublist(i, end);
      if (chunk.isEmpty) continue; // defesa: nunca enviar '#d': []
      chunks.add(chunk);
    }
    return chunks;
  }

  /// v886 [PERF-SYNC-2]: busca MÚLTIPLOS filtros numa ÚNICA conexão WebSocket.
  ///
  /// ## O problema
  ///
  /// Cada `_fetchFromRelay` abre uma conexão WebSocket nova, faz handshake,
  /// envia 1 REQ, espera EOSE e fecha. Com 18 ordens ativas, um passe chegava
  /// a ~68 conexões de leitura. Cada handshake custa ~500ms e o relay vê N
  /// conexões do mesmo IP.
  ///
  /// ## A correção
  ///
  /// Um socket, N REQ (cada um com seu subscription id), um EOSE por
  /// subscription. É o padrão do `nostr-tools` e do Amethyst.
  ///
  /// ## O que NÃO muda
  ///
  /// - Filtros idênticos (kinds, authors, tags, since, until, limit)
  /// - Verificação de assinatura em cada evento
  /// - Timeout por subscription (8s) e global (10s)
  /// - Relay que falha retorna listas vazias (nunca lança)
  ///
  /// Retorna uma lista de resultados, na MESMA ORDEM dos filtros pedidos.
  /// v888: exposto para teste real (o integrador apontou que o teste anterior
  /// testava o relay falso, nao o nosso cliente).
  @visibleForTesting
  Future<List<List<Map<String, dynamic>>>> fetchMultipleFromRelayForTest(
    String relayUrl,
    List<Map<String, dynamic>> filters,
  ) =>
      _fetchMultipleFromRelay(relayUrl, filters);

    /// v959: atalho para as chamadas que so querem as listas.
  Future<List<List<Map<String, dynamic>>>> _fetchMultipleFromRelay(
    String relayUrl,
    List<Map<String, dynamic>> filters,
  ) async {
    final r = await _fetchMultipleFromRelayEose(relayUrl, filters);
    return r.lists;
  }
/// v959: variante que devolve `(listas, eoseEmTodos)` SEM estado no servico.
Future<({List<List<Map<String, dynamic>>> lists, bool eoseAll})>
    _fetchMultipleFromRelayEose(
  String relayUrl,
  List<Map<String, dynamic>> filters,
) async {
    if (filters.isEmpty) {
      return (lists: const <List<Map<String, dynamic>>>[], eoseAll: false);
    }
    final results =
        List.generate(filters.length, (_) => <Map<String, dynamic>>[]);
    final subIds = List.generate(
      filters.length,
      (_) => const Uuid().v4().substring(0, 8),
    );
    final subIndex = <String, int>{
      for (var i = 0; i < subIds.length; i++) subIds[i]: i,
    };
    final eoseSeen = <int>{};
    var eoseAll = false;

    final zoneCompleter = Completer<
        ({List<List<Map<String, dynamic>>> lists, bool eoseAll})>();

    // v983 [B1 - SEGURANCA]: TODOS os caminhos de saida passam por aqui.
    //
    // O v983 [F2c] tirou a verificacao do listener (ela bloqueava o event
    // loop e o EOSE ficava na fila). A verificacao passou a ser feita "em
    // lote no fim" - mas so nos caminhos de SUCESSO e de `catch`. O handler
    // de erro da zona e o timeout externo continuavam devolvendo `results`
    // CRU. Antes do F2c isso era seguro (o listener so acumulava evento ja
    // verificado); depois, nao.
    //
    // Agora existe UMA funcao e os 4 caminhos a usam. `_verificarEventos` e
    // idempotente e barata na segunda passada (EventSignatureCache), entao
    // chamar de novo num caminho que ja tinha verificado nao custa Schnorr.
    List<List<Map<String, dynamic>>> verificadas() {
      final out = <List<Map<String, dynamic>>>[];
      for (final lista in results) {
        out.add(_verificarEventos(lista));
      }
      return out;
    }

    // v983 [B1]: gancho de teste - forca um caminho de saida.
    final forcar = debugForcarCaminhoSaidaForV983;
    if (forcar == 'zona' || forcar == 'timeout') {
      // Simula o handler de erro da zona / o timeout externo: `results` ja
      // tem o evento cru. O caminho real usa `verificadas()`.
      results.first.add(_forjadoParaTesteV983());
      return (lists: verificadas(), eoseAll: false);
    }

    runZonedGuarded(() async {
      WebSocketChannel? channel;
      Timer? timeout;
      Timer? idleTimer;
      final completer = Completer<void>();

      try {
        channel = WebSocketChannel.connect(Uri.parse(relayUrl));
        final ch = channel!;

        timeout = Timer(
            debugTimeoutInternoForV983 ??
                relayReadTimeout(direct: const Duration(seconds: 8)), () {
          if (!completer.isCompleted) completer.complete();
        });

        // v904: mesmo defeito do caminho único — EOSE pode nunca chegar.
        // Completar por ociosidade quando já temos eventos e o relay cala.
        // v983 [F3]: armar a ociosidade TAMBEM no inicio.
        //
        // Medido no aparelho (build 984): relay.nostr.band e nostr.mom
        // conectam, aceitam o REQ e NUNCA mandam nada - nem EVENT, nem EOSE.
        // O timer de ociosidade so era armado quando chegava um EVENT, entao
        // esses relays pagavam os 10 s inteiros em TODO ciclo. Eram eles a
        // maior rajada restante da thread da tela (busca+dedupe = 10.839 ms).
        //
        // Prazo do PRIMEIRO evento e maior (5 s) que o entre eventos (3 s):
        // relay lento de verdade ainda tem folga para responder.
        void armIdleInicial() {
          idleTimer?.cancel();
          idleTimer = Timer(
              TorService.instance.usarTemposDoTor
                  ? const Duration(seconds: 10)
                  : const Duration(seconds: 5), () {
            if (!completer.isCompleted) {
              completer.complete();
            }
          });
        }

        void armIdle() {
          idleTimer?.cancel();
          // v935: 1,2s fixo cortava comprovante/status em rede lenta (e com
          // Tor). Base 3s; com Tor, 6s. Ainda encerra bem antes do timer de
          // 8s/24s, mas da folga para o relay terminar de mandar os eventos.
          idleTimer = Timer(
              TorService.instance.usarTemposDoTor
                  ? const Duration(seconds: 6)
                  : const Duration(seconds: 3), () {
            if (!completer.isCompleted) {
              completer.complete();
            }
          });
        }

        ch.stream.listen(
          (message) {
            try {
              final response = jsonDecode(message);
              if (response is! List || response.isEmpty) return;
              final type = response[0];
              if (type == 'EVENT' && response.length >= 3) {
                final idx = subIndex[response[1]?.toString()];
                if (idx == null) return;
                final eventData = response[2] as Map<String, dynamic>;

                // v983 [F2c]: NAO verificar aqui.
                //
                // Medido: a verificacao dentro do listener bloqueia o event
                // loop. O EOSE chega mas fica na fila, o timer de ociosidade
                // (3 s) dispara antes e o relay "demora" 10 s. Mesmo defeito
                // que o v983 [P1] corrigiu no caminho unico.
                //
                // O listener so acumula. A verificacao roda em LOTE depois
                // que o stream termina (ver abaixo).
                results[idx].add(eventData);
                armIdle();
              } else if (type == 'EOSE' && response.length >= 2) {
                final idx = subIndex[response[1]?.toString()];
                if (idx != null) eoseSeen.add(idx);
                // Só encerra quando TODAS as subscriptions deram EOSE.
                if (eoseSeen.length >= filters.length) {
                  eoseAll = true;
                }
              if (eoseSeen.length >= filters.length &&
                    !completer.isCompleted) {
                  idleTimer?.cancel();
                  completer.complete();
                }
              }
            } catch (_) {}
          },
          onError: (e) {
            if (!completer.isCompleted) completer.complete();
          },
          onDone: () {
            if (!completer.isCompleted) completer.complete();
          },
        );

        for (var i = 0; i < filters.length; i++) {
          ch.sink.add(jsonEncode(['REQ', subIds[i], filters[i]]));
        }

        // v983 [F3]: relay que nao manda NADA nao paga os 10 s.
        armIdleInicial();

        // v983 [B1]: gancho de teste - lanca erro DENTRO da zona depois que
        // os eventos ja chegaram, para exercitar o handler `(error, stack)`
        // de verdade (o gancho antigo devolvia antes do runZonedGuarded).
        if (debugLancarErroNaZonaForV983) {
          Future<void>.delayed(const Duration(milliseconds: 50), () {
            throw StateError('erro forcado na zona (teste B1)');
          });
        }

        await completer.future;

        // v983 [F2c]: verificar em LOTE, fora do listener.
        //
        // O listener ja terminou (EOSE ou ociosidade), entao o event loop
        // esta livre. Aqui pagamos o Schnorr uma vez por par id+sig.
        if (!zoneCompleter.isCompleted) {
          zoneCompleter.complete((lists: verificadas(), eoseAll: eoseAll));
        }
      } catch (e) {
        // v983 [SEGURANCA]: nunca devolver eventos crus.
        if (!zoneCompleter.isCompleted) {
          zoneCompleter.complete((lists: verificadas(), eoseAll: eoseAll));
        }
      } finally {
        timeout?.cancel();
        idleTimer?.cancel();
        for (final id in subIds) {
          try {
            channel?.sink.add(jsonEncode(['CLOSE', id]));
          } catch (_) {}
        }
        try {
          channel?.sink.close();
        } catch (_) {}
      }
    }, (error, stack) {
      if (!zoneCompleter.isCompleted) {
        zoneCompleter.complete((lists: verificadas(), eoseAll: eoseAll));
      }
    });

    return zoneCompleter.future.timeout(
      debugTimeoutExternoForV983 ??
          relayReadTimeout(direct: const Duration(seconds: 10)),
      onTimeout: () => (lists: verificadas(), eoseAll: false),
    );
  }

  /// Converte evento Nostr para Order model
  /// RETORNA NULL se ordem inválida (amount=0 e não é evento de update)
  Order? eventToOrder(Map<String, dynamic> event) {
    try {
      final rawContent = event['content'];
      
      final content = event['parsedContent'] ?? jsonDecode(rawContent ?? '{}');
      
      // Verificar se é um evento de update (não tem dados completos)
      final eventType = content['type'] as String?;
      if (eventType == 'bro_order_update') {
        return null; // Updates são tratados separadamente
      }
      
      // Log para debug
      final amount = (content['amount'] as num?)?.toDouble() ?? 0;
      final orderId = content['orderId'] ?? event['id'];
      
      // Se amount é 0, tentar pegar das tags
      double finalAmount = amount;
      if (finalAmount == 0) {
        final tags = event['tags'] as List<dynamic>?;
        if (tags != null) {
          for (final tag in tags) {
            if (tag is List && tag.length >= 2 && tag[0] == 'amount') {
              finalAmount = double.tryParse(tag[1].toString()) ?? 0;
              break;
            }
          }
        }
      }
      
      // VALIDAÇÃO CRÍTICA: Não aceitar ordens com amount=0
      if (finalAmount == 0) {
        return null;
      }
      
      // CRÍTICO: Determinar o userPubkey correto
      // event.pubkey é AUTORITATIVO (assinatura Nostr verificada antes em _fetchFromRelay)
      // content.userPubkey é texto livre — pode ser spoofado.
      // v565: Para kind 30078 (criação de ordem), o signer DEVE ser o dono.
      // Se content.userPubkey estiver presente e diferente do signer, REJEITAR (spoofing).
      final eventPubkey = event['pubkey'] as String?;
      final contentUserPubkey = content['userPubkey'] as String?;

      if (eventPubkey == null || eventPubkey.isEmpty) {
        return null; // Sem signer não há como identificar o dono
      }

      if (contentUserPubkey != null &&
          contentUserPubkey.isNotEmpty &&
          contentUserPubkey != eventPubkey) {
        broLog('🚫 [SECURITY] eventToOrder: spoofed kind 30078 rejeitado — '
            'signer=${eventPubkey.substring(0, 8)} '
            'claim=${contentUserPubkey.substring(0, 8)} '
            'orderId=${orderId.toString().substring(0, 8)}');
        return null;
      }

      // Em ambos os casos válidos (campo presente == signer, ou ausente/legado), o dono é o signer
      final String originalUserPubkey = eventPubkey;
      
      return Order(
        id: orderId,
        eventId: event['id'],
        userPubkey: originalUserPubkey,
        billType: content['billType'] ?? 'pix',
        billCode: _getBillCode(content),
        currency: ((content['currency'] as String?)?.toUpperCase()) ?? 'BRL',
        amount: finalAmount,
        btcAmount: (content['btcAmount'] as num?)?.toDouble() ?? 0,
        btcPrice: (content['btcPrice'] as num?)?.toDouble() ?? 0,
        providerFee: (content['providerFee'] as num?)?.toDouble() ?? 0,
        platformFee: (content['platformFee'] as num?)?.toDouble() ?? 0,
        total: (content['total'] as num?)?.toDouble() ?? 0,
        status: content['status'] ?? _getStatusFromTags(event['tags']),
        providerId: content['providerId'],
        createdAt: DateTime.tryParse(content['createdAt'] ?? '') ?? 
                   DateTime.fromMillisecondsSinceEpoch((event['created_at'] ?? 0) * 1000),
      );
    } catch (e) {
      return null;
    }
  }

  String _getStatusFromTags(List<dynamic>? tags) {
    if (tags == null) return 'pending';
    for (final tag in tags) {
      if (tag is List && tag.length >= 2 && tag[0] == 'status') {
        return tag[1].toString();
      }
    }
    return 'pending';
  }

  /// Busca uma ordem específica do Nostr pelo ID
  /// Usa o evento MAIS RECENTE entre todos os relays
  /// v1002: override de teste para fetchOrderFromNostr. Null em produção.
  @visibleForTesting
  static Future<Map<String, dynamic>?> Function(String orderId)?
      fetchOrderFromNostrOverride;

  Future<Map<String, dynamic>?> fetchOrderFromNostr(String orderId) async {
    final override = fetchOrderFromNostrOverride;
    if (override != null) return override(orderId);
    
    // Buscar em todos os relays em paralelo
    var results = await Future.wait(
      _relays.take(3).map((relay) => _fetchOrderFromRelay(relay, orderId).catchError((_) => null)),
    );
    // v681: se os 3 primeiros falharem (damus 503, nos.lol morto etc), tentar
    // o resto + fallbacks antes de desistir — caso real: cobrança de mediação
    // não achava uma ordem que existia no primal/apexcord.
    if (results.every((r) => r == null)) {
      final extra = <String>[..._relays.skip(3), ..._fallbackRelays];
      results = await Future.wait(
        extra.map((relay) => _fetchOrderFromRelay(relay, orderId).catchError((_) => null)),
      );
    }
    
    // Usar o resultado MAIS RECENTE (maior created_at)
    Map<String, dynamic>? newest;
    int newestTimestamp = 0;
    for (final result in results) {
      if (result == null) continue;
      final ts = result['created_at'] as int? ?? 0;
      if (newest == null || ts > newestTimestamp) {
        newest = result;
        newestTimestamp = ts;
      }
    }
    
    if (newest != null) {
      final billCode = newest['billCode'] as String? ?? '';
      broLog('🔍 [FETCH] fetchOrderFromNostr: ${results.where((r) => r != null).length} relays responderam, '
          'usando evento ts=$newestTimestamp, billCode=${billCode.isNotEmpty ? "OK(${billCode.length}ch)" : "VAZIO"}');
    }
    
    return newest;
  }
  
  /// v681: resolve um PREFIXO de orderId (ex: "e32e493e") para o ID completo
  /// varrendo ordens recentes em TODOS os relays + fallbacks. Retorna o
  /// próprio input se já parecer completo, ou null se não achar.
  Future<String?> resolveOrderIdByPrefix(String prefix) async {
    if (prefix.isEmpty) return null;
    if (prefix.length >= 36) return prefix;
    final allRelays = <String>[..._relays, ..._fallbackRelays];
    final results = await Future.wait(
      allRelays.map((relay) async {
        try {
          return await _fetchFromRelay(
            relay,
            kinds: [kindBroOrder],
            tags: {'#t': ['bro-order']},
            limit: 300,
          ).timeout(const Duration(seconds: 10), onTimeout: () => <Map<String, dynamic>>[]);
        } catch (_) {
          return <Map<String, dynamic>>[];
        }
      }),
    );
    for (final events in results) {
      for (final event in events) {
        try {
          final tags = event['tags'] as List? ?? const [];
          for (final t in tags) {
            if (t is List && t.length >= 2 && t[0] == 'd') {
              final d = t[1] as String?;
              if (d != null && d.startsWith(prefix)) return d;
            }
          }
        } catch (_) {}
      }
    }
    return null;
  }

  /// Helper: Busca ordem de um relay específico
  Future<Map<String, dynamic>?> _fetchOrderFromRelay(String relay, String orderId) async {
    try {
      // Buscar em paralelo: d-tag e t-tag simultaneamente
      final results = await Future.wait([
        _fetchFromRelay(relay, kinds: [kindBroOrder], tags: {'#d': [orderId]}, limit: 5),
        _fetchFromRelay(relay, kinds: [kindBroOrder], tags: {'#t': [orderId]}, limit: 5),
      ]);
      
      // Combinar resultados e ordenar por timestamp DECRESCENTE (mais recente primeiro)
      final allEvents = [...results[0], ...results[1]];
      allEvents.sort((a, b) => ((b['created_at'] as int?) ?? 0).compareTo((a['created_at'] as int?) ?? 0));
      
      // Deduplicar por event id
      final seenIds = <String>{};
      allEvents.removeWhere((e) {
        final id = e['id'] as String? ?? '';
        if (seenIds.contains(id)) return true;
        seenIds.add(id);
        return false;
      });
      
      // Verificar se algum evento tem o orderId no content — PREFERIR O MAIS RECENTE
      for (final event in allEvents) {
        try {
          final content = event['parsedContent'] ?? jsonDecode(event['content']);
          final eventOrderId = content['orderId'] as String?;
          
          if (eventOrderId == orderId) {
            // v565 SECURITY: signer (event.pubkey, assinatura verificada) é autoritativo.
            // Se content.userPubkey existe e diverge do signer, é spoofing — pular.
            final eventPubkey = event['pubkey'] as String?;
            if (eventPubkey == null || eventPubkey.isEmpty) continue;
            final claimedUserPubkey = content['userPubkey'] as String?;
            if (claimedUserPubkey != null &&
                claimedUserPubkey.isNotEmpty &&
                claimedUserPubkey != eventPubkey) {
              broLog('🚫 [SECURITY] _fetchOrderFromRelay: spoofed kind 30078 ignorado — '
                  'signer=${eventPubkey.substring(0, 8)} claim=${claimedUserPubkey.substring(0, 8)}');
              continue;
            }
            final String contentUserPubkey = eventPubkey;

            return {
              'id': orderId,
              'eventId': event['id'],
              'userPubkey': contentUserPubkey,
              'billType': content['billType'] ?? 'pix',
              'billCode': _getBillCode(content),
              'amount': (content['amount'] as num?)?.toDouble() ?? 0,
              'btcAmount': (content['btcAmount'] as num?)?.toDouble() ?? 0,
              'btcPrice': (content['btcPrice'] as num?)?.toDouble() ?? 0,
              'providerFee': (content['providerFee'] as num?)?.toDouble() ?? 0,
              'platformFee': (content['platformFee'] as num?)?.toDouble() ?? 0,
              'total': (content['total'] as num?)?.toDouble() ?? 0,
              'status': content['status'] ?? 'pending',
              'providerId': content['providerId'],
              'createdAt': content['createdAt'],
              'created_at': event['created_at'],
            };
          }
        } catch (_) {}
      }
      
      // v744 (auditoria B5): fallback "usar o mais recente" REMOVIDO — se
      // nenhum evento bate o orderId pedido, a ordem NÃO está neste relay.
      // Aceitar evento de OUTRA ordem podia levar provedor a pagar conta
      // errada. Se o relay respondeu lixo, retornamos null (leitura degrada
      // graciosamente — outros relays ainda são consultados pelo caller).
      if (allEvents.isNotEmpty) {
        broLog('⚠️ _fetchOrderFromRelay: relay retornou ${allEvents.length} evento(s) sem match de orderId — ignorando (B5)');
      }
      if (false) {
        final event = allEvents.first; // unreachable — mantido p/ diff mínimo
        final content = event['parsedContent'] ?? jsonDecode(event['content']);
        // v565 SECURITY: signer (event.pubkey) é autoritativo. Rejeitar spoofing.
        final eventPubkey = event['pubkey'] as String?;
        if (eventPubkey == null || eventPubkey.isEmpty) return null;
        final claimedUserPubkey = content['userPubkey'] as String?;
        if (claimedUserPubkey != null &&
            claimedUserPubkey.isNotEmpty &&
            claimedUserPubkey != eventPubkey) {
          broLog('🚫 [SECURITY] _fetchOrderFromRelay fallback: spoofed kind 30078 ignorado — '
              'signer=${eventPubkey.substring(0, 8)} claim=${claimedUserPubkey.substring(0, 8)}');
          return null;
        }
        final String fallbackUserPubkey = eventPubkey;
        
        return {
          'id': content['orderId'] ?? orderId,
          'eventId': event['id'],
          'userPubkey': fallbackUserPubkey,
          'billType': content['billType'] ?? 'pix',
          'billCode': _getBillCode(content),
          'amount': (content['amount'] as num?)?.toDouble() ?? 0,
          'btcAmount': (content['btcAmount'] as num?)?.toDouble() ?? 0,
          'btcPrice': (content['btcPrice'] as num?)?.toDouble() ?? 0,
          'providerFee': (content['providerFee'] as num?)?.toDouble() ?? 0,
          'platformFee': (content['platformFee'] as num?)?.toDouble() ?? 0,
          'total': (content['total'] as num?)?.toDouble() ?? 0,
          'status': content['status'] ?? 'pending',
          'providerId': content['providerId'],
          'createdAt': content['createdAt'],
          'created_at': event['created_at'],
        };
      }
    } catch (e) {}
    
    return null;
  }
  
  /// Wrapper público: retorna o status mais recente de uma ordem no Nostr
  /// (kind 30080/30081). Usado pelo admin para detectar disputas cujas ordens
  /// já chegaram a um estado terminal (completed/cancelled/liquidated) sem que
  /// houvesse um evento dedicado de resolução de disputa (bro-resolucao).
  ///
  /// v1004: só vale status publicado por uma das [partes] da ordem. Qualquer
  /// chave publicava um 30080 `completed` com a tag da ordem e a tela de admin
  /// dava a disputa por resolvida para sempre (revisão de código, 10/12). Sem
  /// partes conhecidas não há status: a disputa segue aberta para a admin.
  Future<String?> fetchLatestOrderStatus(String orderId,
      {required Set<String> partes}) {
    final validas = partes.where((p) => p.length == 64).toSet();
    if (validas.isEmpty) return Future.value(null);
    return _fetchLatestOrderStatus(orderId, partes: validas);
  }

  /// Busca o status mais recente de uma ordem dos eventos de UPDATE (kind 30080) e COMPLETE (kind 30081)
  /// NOTA: Esta função é lenta e deve ser usada apenas quando necessário, não em batch
  Future<String?> _fetchLatestOrderStatus(String orderId,
      {Set<String>? partes}) async {
    final candidatos =
        await _fetchOrderStatusCandidates(orderId, partes: partes);
    String? latestStatus;
    int latestTimestamp = 0;
    for (final c in candidatos) {
      if (c.createdAt > latestTimestamp) {
        latestTimestamp = c.createdAt;
        latestStatus = c.status;
      }
    }
    return latestStatus;
  }

  /// v1010 (C47b): busca ÚNICA de status da ordem (kind 30080/30081 por
  /// #orderId e #t, `_relays.take(3)`), com o filtro de partes (v1004) e o
  /// clamp do `bro_complete` (v876: kind 30081 nunca vira status terminal).
  /// Devolve todos os candidatos com autor assinante e created_at; quem
  /// chama decide (o mais recente, papel, empate). Mesmos pedidos de antes.
  Future<List<({String status, String author, int createdAt})>>
      _fetchOrderStatusCandidates(String orderId,
          {Set<String>? partes}) async {
    final relayResults = await Future.wait(
      _relays.take(3).map((relay) async {
        try {
          final fetches = await Future.wait([
            _fetchFromRelay(relay, kinds: [kindBroPaymentProof, kindBroComplete], tags: {'#orderId': [orderId]}, limit: 20),
            _fetchFromRelay(relay, kinds: [kindBroPaymentProof, kindBroComplete], tags: {'#t': [orderId]}, limit: 20),
          ]);
          return [...fetches[0], ...fetches[1]];
        } catch (e) {
          return <Map<String, dynamic>>[];
        }
      }),
    );
    final out = <({String status, String author, int createdAt})>[];
    final vistos = <String>{};
    for (final events in relayResults) {
      for (final event in events) {
        try {
          final content = event['parsedContent'] ?? jsonDecode(event['content']);
          if (content['orderId'] != orderId) continue;
          final author = event['pubkey'] as String?;
          if (author == null || author.isEmpty) continue;
          // v1004: status de quem não é parte da ordem não conta.
          if (partes != null && !partes.contains(author)) continue;
          final eventKind = event['kind'] as int?;
          final rawStatus = content['status'] as String?;
          final eventStatus = eventKind == kindBroComplete
              ? 'awaiting_confirmation'
              : rawStatus;
          if (eventStatus == null) continue;
          final createdAt = event['created_at'] as int? ?? 0;
          final id = event['id'] as String? ?? '$author|$eventStatus|$createdAt';
          if (!vistos.add(id)) continue;
          out.add((status: eventStatus, author: author, createdAt: createdAt));
        } catch (_) {}
      }
    }
    return out;
  }

  /// v1010 (C47b): status da ordem com o AUTOR assinante de cada evento,
  /// para o painel aplicar a regra estrita do nível 2 (ROADMAP L86).
  Future<List<({String status, String author, int createdAt})>>
      fetchOrderStatusEventsWithAuthor(String orderId,
          {required Set<String> partes}) async {
    final validas = partes.where((p) => p.length == 64).toSet();
    if (validas.isEmpty) return const [];
    return _fetchOrderStatusCandidates(orderId, partes: validas);
  }

  /// v1003: override de teste para [fetchInvoicesDaOrdem]. Null em produção.
  @visibleForTesting
  static Future<List<({String autor, String invoice})>> Function(
      String orderId)? invoicesDaOrdemOverride;

  /// v1003: TODAS as invoices publicadas para a ordem (comprovante e
  /// invoice_refresh, de qualquer autor), com o autor assinante. Serve para
  /// provar quem recebeu um pagamento: o hash pago é o da invoice de alguém.
  Future<List<({String autor, String invoice})>> fetchInvoicesDaOrdem(
      String orderId) async {
    final override = invoicesDaOrdemOverride;
    if (override != null) return override(orderId);
    final porRelay = await Future.wait(_relaysParaBuscaDeProva().map((relay) =>
        _fetchFromRelay(relay, kinds: [kindBroComplete], tags: {
          '#d': ['${orderId}_complete', '${orderId}_invoice_refresh'],
        }, limit: 20)
            .catchError((_) => <Map<String, dynamic>>[])));
    final vistos = <String>{};
    final saida = <({String autor, String invoice})>[];
    for (final eventos in porRelay) {
      for (final e in eventos) {
        try {
          final content = e['parsedContent'] ?? jsonDecode(e['content']);
          if (content['orderId'] != orderId) continue;
          final invoice = content['providerInvoice'];
          final autor = e['pubkey'];
          if (invoice is! String || invoice.isEmpty || autor is! String) continue;
          if (vistos.add('$autor|$invoice')) {
            saida.add((autor: autor, invoice: invoice));
          }
        } catch (_) {}
      }
    }
    return saida;
  }

  /// Busca o evento COMPLETE de uma ordem para obter o providerInvoice
  /// Retorna um Map com os dados do evento COMPLETE incluindo providerInvoice
  Future<Map<String, dynamic>?> fetchOrderCompleteEvent(String orderId, {String? excludeAuthorPubkey}) async {
    // v768: excludeAuthorPubkey — ignora eventos assinados por ESTA pubkey.
    // Caso real 09/11 (7b7542f8): o app do COMPRADOR republicou um
    // invoice_refresh assinado por ELE MESMO (providerId=self corrompido),
    // e como era o mais novo, virou o "completer" → a guarda de corrida
    // bloqueou o pagamento LEGÍTIMO. Um complete/refresh assinado pelo
    // comprador NUNCA é prova do provedor — o autor é quem assina, não o
    // campo providerId (auto-declarado e corruptível).
    
    // v584: ANTES buscava só em `_relays.take(3)`. Isso causou o bug do
    // leandrogehlen (order 92a2fdeb): o complete só foi aceito por 1 relay
    // (damus.io) por causa do tamanho (88KB). Se o cliente não conseguia
    // chegar nele, o autopay nunca rodava. Agora consultamos TODOS os
    // relays principais + os de fallback pra maximizar a chance de encontrar
    // o providerInvoice (que também é replicado via invoice_refresh leve).
    final allRelays = <String>[..._relays, ..._fallbackRelays];
    final results = await Future.wait(
      allRelays.map((relay) async {
        try {
          // v1002: sem `#orderId`. Tag de várias letras não é indexada: o
          // primal recusa a busca, e bro-relay2/apexcord a ignoram e mandam
          // os últimos 30081 de OUTRAS ordens (medido em 09/12: 92 KB por
          // relay a cada chamada). Os dois 30081 do app têm `d` próprio, e
          // um filtro só com os dois `d` traz os dois (uma conexão, não três).
          final allEvents = await _fetchFromRelay(relay, kinds: [kindBroComplete], tags: {
            '#d': ['${orderId}_complete', '${orderId}_invoice_refresh'],
          }, limit: 10);
          
          // v133: Preferir invoice_refresh (mais recente) sobre complete
          Map<String, dynamic>? bestResult;
          int bestTimestamp = 0;
          
          for (final event in allEvents) {
            try {
              // v768: pular evento auto-assinado (republish do comprador)
              if (excludeAuthorPubkey != null && event['pubkey'] == excludeAuthorPubkey) continue;
              final content = event['parsedContent'] ?? jsonDecode(event['content']);
              final eventOrderId = content['orderId'] as String?;
              
              if (eventOrderId == orderId) {
                final invoice = content['providerInvoice'] as String?;
                if (invoice == null || invoice.isEmpty) continue;
                
                final ts = event['created_at'] as int? ?? 0;
                if (ts >= bestTimestamp) {
                  bestTimestamp = ts;
                  bestResult = {
                    'orderId': orderId,
                    'providerId': content['providerId'] as String?,
                    'providerInvoice': invoice,
                    'completedAt': content['completedAt'],
                    '_ts': ts,
                  };
                }
              }
            } catch (_) {}
          }
          
          return bestResult;
        } catch (e) {}
        return null;
      }),
    );
    
    // v519: Escolher entre todos os relays o evento com maior timestamp.
    // O bug antigo (pick-first-non-null) fazia Carol pegar uma invoice antiga
    // de um relay enquanto o invoice_refresh mais novo estava em outro relay.
    Map<String, dynamic>? best;
    int bestTs = 0;
    for (final result in results) {
      if (result == null) continue;
      final ts = result['_ts'] as int? ?? 0;
      if (ts >= bestTs) {
        bestTs = ts;
        best = result;
      }
    }
    best?.remove('_ts');
    
    return best;
  }

  /// v696: busca o comprovante (bro_complete com proofImage_nip44) DIRETO nos
  /// relays — usado quando o sync local perdeu o evento na hora. A prova
  /// EXISTE mas o usuário via o aviso de "versão antiga" injustamente
  /// (caso 04/11, ordem 2ee6ddd0). Retorna {proofImage_nip44, senderPubkey}.
  /// v983 [F3]: relays usados na busca de prova.
  ///
  /// Relay morto (v961) fica de fora. Nao precisa de fallback para "todos
  /// mortos": o proprio `_isRelayDead` ja ignora o cooldown quando todos
  /// estao de fora (v964 - o problema e a rede, nao os relays).
  @visibleForTesting
  List<String> _relaysParaBuscaDeProva() {
    final todos = <String>[..._relays, ..._fallbackRelays];
    return todos.where((r) => !_isRelayDead(r)).toList();
  }

  @visibleForTesting
  List<String> debugRelaysParaBuscaDeProvaForV983() =>
      _relaysParaBuscaDeProva();

  /// v983 [F3]: expoe a busca multi-relay para teste.
  @visibleForTesting
  Future<({List<List<Map<String, dynamic>>> lists, bool eoseAll})>
      debugFetchMultipleFromRelayEoseForV983(
    String relayUrl,
    List<Map<String, dynamic>> filters,
  ) =>
          _fetchMultipleFromRelayEose(relayUrl, filters);

  /// v983 [B1]: forca um caminho de saida da busca multi-relay.
  ///
  /// `null` = comportamento real. Os valores existem para o teste provar que
  /// os 4 caminhos (sucesso, catch, zona e timeout) devolvem evento
  /// VERIFICADO - o bug do F2c era a zona e o timeout devolverem `results`
  /// cru.
  @visibleForTesting
  static String? debugForcarCaminhoSaidaForV983;

  /// v983 [B1]: prazos injetaveis para o teste exercitar os caminhos REAIS
  /// de timeout e de erro da zona (o gancho `debugForcarCaminhoSaidaForV983`
  /// devolvia antes do `runZonedGuarded` e nunca executava essas linhas).
  @visibleForTesting
  static Duration? debugTimeoutInternoForV983;

  @visibleForTesting
  static Duration? debugTimeoutExternoForV983;

  /// v983 [B1]: lanca um erro assincrono DENTRO da zona, depois que os
  /// eventos ja chegaram. Exercita o handler `(error, stack)` de verdade.
  @visibleForTesting
  static bool debugLancarErroNaZonaForV983 = false;

  /// v983 [B1]: evento com assinatura invalida, para o teste dos caminhos.
  Map<String, dynamic> _forjadoParaTesteV983() => {
        'id': 'a' * 64,
        'pubkey': 'b' * 64,
        'created_at': 1,
        'kind': 30080,
        'tags': const <List<String>>[],
        'content': '{}',
        'sig': 'c' * 128,
      };

  /// v1008: override de teste para fetchProofFromRelay. Null em produção.
  @visibleForTesting
  static Future<Map<String, String>?> Function(String orderId)?
      fetchProofFromRelayOverride;

  Future<Map<String, String>?> fetchProofFromRelay(String orderId) async {
    final override = fetchProofFromRelayOverride;
    if (override != null) return override(orderId);
    // v983 [F3]: relay MORTO (v961) nao entra.
    //
    // Medido no aparelho (build 984, tela apagada): esta funcao era a maior
    // rajada da thread da tela - 16.793 ms no primeiro ciclo de manutencao.
    // A causa nao era o volume (3 ordens), era o `Future.wait` esperando o
    // relay mais lento: nos.lol / nostr.band / nostr.mom conectavam e nunca
    // mandavam EOSE, pagando os 12 s de `_fetchFromRelay` em TODO ciclo.
    //
    // Mesmo tratamento que o v983 [F2] ja deu em `_fetchAllOrderStatusUpdates`.
    final allRelays = _relaysParaBuscaDeProva();
    final distinctSenders = <String>{};
    final results = await Future.wait(
      allRelays.map((relay) async {
        try {
          // v1002: só o `d` (ver fetchOrderCompleteEvent): `#orderId` trazia
          // 10 comprovantes de OUTRAS ordens de bro-relay2/apexcord (356 KB
          // por relay a cada chamada; a tela da ordem chama a cada ~30 s).
          final eventos = await _fetchFromRelay(relay, kinds: [kindBroComplete], tags: {'#d': ['${orderId}_complete']}, limit: 10);
          Map<String, dynamic>? best;
          int bestTs = 0;
          for (final event in eventos) {
            try {
              if (!_isEventSignatureValid(event)) continue;
              final content = event['parsedContent'] ?? jsonDecode(event['content']);
              if (content['type'] != 'bro_complete') continue;
              if (content['orderId'] != orderId) continue;
              final enc = content['proofImage_nip44'] as String?;
              // v820a: prova PLAINTEXT tambem e prova. O fallback de
              // criptografia do provedor (ordem API-sourced com userPubkey
              // vazio -> NIP-44 falha) publica proofImage sem nip44, e o
              // filtro nip44-only deixava essa prova invisivel justo no
              // fetch de ultimo recurso (caso 27c916e7, 17/11: comprovante
              // no relay, app cego, disputa aberta sem necessidade).
              final plainProof = content['proofImage'] as String?;
              final hasEnc = enc != null && enc.isNotEmpty;
              final hasPlain = plainProof != null &&
                  plainProof.isNotEmpty &&
                  !plainProof.startsWith('[encrypted:');
              if (!hasEnc && !hasPlain) continue;
              distinctSenders.add(event['pubkey'] as String);
              final ts = event['created_at'] as int? ?? 0;
              if (ts >= bestTs) {
                bestTs = ts;
                best = event;
              }
            } catch (_) {}
          }
          return best;
        } catch (_) {
          return null;
        }
      }),
    );
    // v781 (H1): detectar provas CONFLITANTES - 2+ participantes distintos
        // da corrida provaram pagamento pra mesma ordem. Devolve a mais nova
        // (compatibilidade) + flag 'conflict' pro caller decidir pausar.
        for (final ev in results) {
          if (ev == null) continue;
          final content = ev['parsedContent'] ?? jsonDecode(ev['content']);
          final encOut = content['proofImage_nip44'] as String?;
          final plainOut = content['proofImage'] as String?;
          return {
            if (encOut != null && encOut.isNotEmpty)
              'proofImage_nip44': encOut,
            // v820a: plaintext quando nao ha nip44 (ver filtro acima)
            if ((encOut == null || encOut.isEmpty) &&
                plainOut != null &&
                plainOut.isNotEmpty &&
                !plainOut.startsWith('[encrypted:'))
              'proofImage_plain': plainOut,
            'senderPubkey': ev['pubkey'] as String,
            if (distinctSenders.length > 1) 'conflict': distinctSenders.join(','),
            if (content['providerInvoice'] != null)
              'providerInvoice': content['providerInvoice'] as String,
          };
        }
        return null;
      }

  /// v723: prova + invoice de QUEM PROVOU. Se o evento da prova não tem
  /// invoice, busca o invoice_refresh MAIS RECENTE assinado pelo MESMO autor
  /// da prova — NUNCA o refresh de outro participante (caso 58ebf198: o
  /// refresh do canônico 0b31181f passou no guarda do autopay e foi pago sem
  /// ter pago o Pix; quem pagou foi 95a800b7).
  Future<Map<String, String>?> fetchProofWithInvoice(String orderId) async {
    final proof = await fetchProofFromRelay(orderId);
    if (proof == null) return null;
    final author = proof['senderPubkey']!;
    var invoice = proof['providerInvoice'];
    if (invoice == null || invoice.isEmpty) {
      final allRelays = <String>[..._relays, ..._fallbackRelays];
      final refreshes = await Future.wait(allRelays.map((relay) async {
        try {
          final events = await _fetchFromRelay(
            relay,
            kinds: [kindBroComplete],
            tags: {'#d': ['${orderId}_invoice_refresh']},
            limit: 10,
          ).timeout(const Duration(seconds: 6), onTimeout: () => <Map<String, dynamic>>[]);
          Map<String, dynamic>? best;
          var bestTs = 0;
          for (final ev in events) {
            if (ev['pubkey'] != author) continue; // SÓ o autor da prova
            try {
              final content = ev['parsedContent'] ?? jsonDecode(ev['content']);
              if (content['type'] != 'bro_invoice_refresh') continue;
              final ts = ev['created_at'] as int? ?? 0;
              if (ts >= bestTs) { bestTs = ts; best = ev; }
            } catch (_) {}
          }
          return best;
        } catch (_) {
          return null;
        }
      }));
      for (final ev in refreshes) {
        if (ev == null) continue;
        final content = ev['parsedContent'] ?? jsonDecode(ev['content']);
        final inv = content['providerInvoice'] as String?;
        if (inv != null && inv.isNotEmpty) { invoice = inv; break; }
      }
    }
    return {
      'senderPubkey': author,
      if (invoice != null && invoice.isNotEmpty) 'providerInvoice': invoice,
    };
  }

  /// v820b: extrai o userPubkey do evento 30078 da ordem (o content do
  /// evento de criação sempre carrega o dono). Usado quando a cópia local da
  /// ordem veio do snapshot API (R5b) com userPubkey '' — sem ele o complete
  /// sairia com prova em plaintext e #p vazio. Retorna null se não achar
  /// (fail-open, chamador decide o fallback).
  Future<String?> _fetchUserPubkeyFromOrderEvent(String orderId) async {
    final allRelays = <String>[..._relays, ..._fallbackRelays];
    final results = await Future.wait(
      allRelays.map((relay) => _fetchFromRelay(
        relay,
        kinds: [kindBroOrder],
        tags: {'#d': [orderId]},
        limit: 5,
      ).timeout(const Duration(seconds: 5), onTimeout: () => <Map<String, dynamic>>[])
       .catchError((_) => <Map<String, dynamic>>[])),
    );
    final hex64 = RegExp(r'^[0-9a-f]{64}$');
    for (final events in results) {
      for (final event in events) {
        try {
          final content = event['parsedContent'] ?? jsonDecode(event['content']);
          if (content['orderId'] != orderId) continue;
          if (content['type'] != 'bro_order') continue;
          final pk = content['userPubkey'] as String?;
          if (pk != null && hex64.hasMatch(pk)) return pk;
        } catch (_) {}
      }
    }
    return null;
  }

  /// v133: Publica invoice refresh para ordem liquidada (provider side)
  /// Usa d-tag diferente para não sobrescrever o evento bro_complete original
  Future<bool> publishInvoiceRefresh({
    required String orderId,
    required String providerPrivateKey,
    required String providerInvoice,
    required String orderUserPubkey,
  }) async {
    try {
      final keychain = Keychain(providerPrivateKey);

      final contentMap = {
        'type': 'bro_invoice_refresh',
        'orderId': orderId,
        'providerId': keychain.public,
        'providerInvoice': providerInvoice,
        'refreshedAt': DateTime.now().toIso8601String(),
      };

      final content = jsonEncode(contentMap);

      final tags = [
        ['d', '${orderId}_invoice_refresh'],
        ['p', orderUserPubkey],
        ['t', broTag],
        ['t', 'bro-invoice-refresh'],
        ['orderId', orderId],
        _expirationTag(7), // v580: NIP-40 — invoice refresh expires in 7d
      ];

      final event = Event.from(
        kind: kindBroComplete,
        tags: tags,
        content: content,
        privkey: keychain.private,
      );

      broLog('[InvoiceRefresh] Publicando invoice refresh para $orderId');

      final futures = _relays.map((relay) => _publishToRelay(relay, event).catchError((_) => false)).toList();

      int successCount = 0;
      for (final future in futures) {
        try {
          final result = await future;
          if (result) successCount++;
        } catch (_) {}
      }

      broLog('[InvoiceRefresh] Publicado em $successCount/${_relays.length} relays');
      return successCount > 0;
    } catch (e) {
      broLog('[InvoiceRefresh] Erro ao publicar: $e');
      return false;
    }
  }

  /// Publica uma ordem usando objeto Order
  Future<String?> publishOrder({
    required Order order,
    required String privateKey,
  }) async {
    return await _publishOrderRaw(
      privateKey: privateKey,
      orderId: order.id,
      billType: order.billType,
      billCode: order.billCode,
      currency: order.currency,
      amount: order.amount,
      btcAmount: order.btcAmount,
      btcPrice: order.btcPrice,
      providerFee: order.providerFee,
      platformFee: order.platformFee,
      total: order.total,
    );
  }

  /// v261: Re-publica o evento kind 30078 com status atualizado.
  /// Como kind 30078 é parameterized replaceable (NIP-33), o relay substitui
  /// o evento antigo (status=pending) pelo novo (status=accepted/completed/etc).
  /// Isso garante que outros provedores NÃO vejam a ordem como disponível,
  /// mesmo se a query de status updates (kind 30079/30080/30081) falhar.
  /// SÓ deve ser chamado pelo DONO da ordem (userPubkey == signer).
  /// v663: Retorna o event.id publicado (null se falhou). O caller grava o
  /// eventId na ordem local — sem isso a ordem ficava eventId=NULL e era
  /// republicada em loop infinito (flood nos relays → rate-limit ban).
  Future<String?> republishOrderWithStatus({
    required String privateKey,
    required Order order,
    required String newStatus,
    String? providerId,
  }) async {
    try {
      final keychain = Keychain(privateKey);

      // Só o dono da ordem pode re-publicar (assinatura deve bater)
      if (order.userPubkey != null && order.userPubkey != keychain.public) {
        broLog('v261: republishOrderWithStatus: SKIP - não sou o dono da ordem');
        return null;
      }

      final appVer = await _appVersion(); // v701
      final content = jsonEncode({
        'type': 'bro_order',
        'version': '1.0',
        'appVersion': appVer,
        'orderId': order.id,
        'userPubkey': keychain.public,
        'billType': order.billType,
        // v575: omit plaintext on republish too. Buyer always has the billCode
        // locally; the accepter gets it via NIP-44 (kind 30080).
        'billCode': _omitPlaintextBillCode ? '' : order.billCode,
        'billCodeProtocol': _omitPlaintextBillCode ? _billCodeProtocolNip44 : 'plaintext',
        'amount': order.amount,
        'btcAmount': order.btcAmount,
        'btcPrice': order.btcPrice,
        'providerFee': order.providerFee,
        'platformFee': order.platformFee,
        'total': order.total,
        'status': newStatus,
        // v629 FIX: nunca gravar providerId == dono da ordem (keychain.public).
        // Um providerId self-referencial faz TODO Bro achar que a ordem já foi
        // aceita e bloqueia a aceitação. providerId válido = pubkey do provedor.
        'providerId': (providerId ?? order.providerId) == keychain.public
            ? null
            : (providerId ?? order.providerId),
        'createdAt': order.createdAt.toUtc().toIso8601String(),
        'updatedAt': DateTime.now().toUtc().toIso8601String(),
      });

      final event = Event.from(
        kind: kindBroOrder,
        tags: [
          ['d', order.id],
          ['t', broTag],
          ['t', broAppTag],
          ['t', order.billType],
          ['amount', order.amount.toStringAsFixed(2)],
          ['status', newStatus],
          // vSEC-fix: NIP-40 REMOVIDO da ordem republicada — é o histórico.
        ],
        content: content,
        privkey: keychain.private,
      );

      final results = await Future.wait(
        _relays.map((relay) => _publishToRelay(relay, event).catchError((_) => false)),
      );
      final successCount = results.where((r) => r).length;
      broLog('v261: republishOrderWithStatus: ${order.id.substring(0, 8)} -> $newStatus ($successCount/${_relays.length} relays)');
      // v663: retornar o event.id para o caller gravar — senão a ordem ficava
      // sem eventId e era republicada em loop (flood nos relays).
      return successCount > 0 ? event.id : null;
    } catch (e) {
      broLog('v261: republishOrderWithStatus ERROR: $e');
      return null;
    }
  }

  /// Provider aceita uma ordem
  ///
  /// v983 [P3]: [acceptedAt] é o horário do TOQUE do provedor, não o horário
  /// em que o evento terminou de ser montado.
  ///

  ///

  /// 21:05:22 — 8,4 s depois, sendo 4,15 s só no probe de relays do v802.

  /// e perdeu por causa do app.**
  ///
  /// O vencedor canônico é decidido por `acceptedAt` (menor vence). Usando o
  /// horário do toque, o provedor que tocou primeiro ganha a corrida mesmo
  /// que o evento chegue ao relay alguns segundos depois.
  Future<bool> acceptOrderOnNostr({
    required Order order,
    required String providerPrivateKey,
    DateTime? acceptedAt,
  }) async {
    try {
      
      final keychain = Keychain(providerPrivateKey);
      // v983 [P3]: horário do toque (ou agora, se o chamador não informou).
      final tapAt = acceptedAt ?? DateTime.now();
      
      final content = jsonEncode({
        'type': 'bro_accept',
        'orderId': order.id,
        'orderEventId': order.eventId,
        'providerId': keychain.public,
        'userPubkey': order.userPubkey ?? '', // v512: Include for watchtower routing
        'acceptedAt': tapAt.toIso8601String(),
      });

      // Construir tags - só incluir 'e' se tivermos eventId válido (64 chars hex)
      final tags = [
        ['d', '${order.id}_accept'],
        ['p', order.userPubkey ?? ''], // Tag do usuário que criou a ordem
        ['t', broTag],
        ['t', 'bro-accept'],
        ['orderId', order.id],
        // v581: NIP-40 expiration REMOVED from accept events. v580 added it
        // but the watchtower/relays sometimes failed to forward expiration-
        // tagged accept events, breaking the billcode delivery push chain.
        // Short-lived (kind 30079) accept events don't need expiration anyway.
      ];
      // Só adicionar tag 'e' se eventId for válido (64 chars hex)
      if (order.eventId != null && order.eventId!.length == 64) {
        tags.insert(1, ['e', order.eventId!]);
      }
      

      final event = Event.from(
        kind: kindBroAccept,
        tags: tags,
        content: content,
        privkey: keychain.private,
        // v983 [P3]: `created_at` = horário do toque. Sem isto o relay e o
        // watchtower usariam o horário da assinatura (até 8 s depois) e o
        // provedor que tocou primeiro perderia a corrida.
        createdAt: tapAt.millisecondsSinceEpoch ~/ 1000,
      );

      
      // Publicar em paralelo - retornar assim que pelo menos 1 relay aceitar
      // Não esperar todos os relays (evita timeout quando um relay é lento)
      final futures = _relays.map((relay) => _publishToRelay(relay, event).catchError((_) => false)).toList();

      // v802: esperar por ORDEM DE CONCLUSÃO, não pela ordem da lista. Antes o
      // loop fazia `await futures[i]` em sequência — se o relay 0 (apexcord)
      // travasse 15s, esperávamos 15s MESMO com o relay 1 (bro-relay2) tendo
      // ACKado em 1s. Agora: primeiro future que completar com true encerra.
      bool anySuccess = false;
      final pending = List<Future<bool>>.from(futures);
      while (pending.isNotEmpty && !anySuccess) {
        final done = await Future.any(pending.map((f) async {
          try { return MapEntry(f, await f); } catch (_) { return MapEntry(f, false); }
        }));
        if (done.value) anySuccess = true;
        pending.remove(done.key);
      }

      // Se nenhum retornou true via loop (pode ter saído cedo), verificar os restantes em background
      if (!anySuccess) {
        final results = await Future.wait(
          futures.map((f) => f.catchError((_) => false)),
        );
        anySuccess = results.any((s) => s);
      }

      // Adicionar à blocklist local imediatamente (não esperar próximo sync)
      if (anySuccess) {
        _addToBlocklist({order.id});
        // Invalidar cache de status updates para forçar re-fetch
        _statusUpdatesCache = null;
        _statusUpdatesCacheTime = null;
      }

      return anySuccess;
    } catch (e, stack) {
      return false;
    }
  }

  /// Provider completa uma ordem (com prova de pagamento)
  /// NOTA: A prova é enviada em base64. Para privacidade total, 
  /// considerar implementar NIP-17 (Gift Wraps) ou enviar via DM separado
  Future<bool> completeOrderOnNostr({
    required Order order,
    required String providerPrivateKey,
    required String proofImageBase64,
    String? providerInvoice, // Invoice Lightning para o provedor receber pagamento
    String? e2eId, // v236: E2E ID do PIX para validação cruzada
    String? confirmationCode, // v890b: código informado pelo provedor (não é E2E)
    // v1000: o reenvio do comprovante (comprovante sumido dos relays) não
    // publica invoice_refresh: a renovação v447 já mantém a invoice nova.
    bool publicarInvoiceRefresh = true,
  }) async {
    try {
      // v337: Validar tamanho da imagem (máximo 500KB em base64)
      final imageSizeBytes = proofImageBase64.length * 3 ~/ 4; // base64 → bytes approx
      if (imageSizeBytes > 500 * 1024) {
        broLog('❌ Comprovante muito grande: ${(imageSizeBytes / 1024).toStringAsFixed(0)}KB (máx 500KB)');
        return false;
      }

      // v890 [CRÍTICO]: o campo `proofImage` só pode carregar IMAGEM.
      //
      // Builds antigos publicavam o código de confirmação / E2E ID aqui quando
      // o provedor não anexava foto (provider_order_detail_screen.dart:1179).
      // O comprador recebia um base64 curto, `base64Decode` não lançava e


      //
      // Recusar aqui impede que o bug volte por qualquer caminho novo.
      if (!ProofPayload.isImageBase64(proofImageBase64)) {
        broLog('❌ [v890] complete RECUSADO: proofImage não é imagem '
            '(${proofImageBase64.length} chars). Código/E2E ID não substitui a foto.');
        return false;
      }

      final keychain = Keychain(providerPrivateKey);

      // v820b: ordem API-sourced (R5b) chega com userPubkey '' — sem ele o
      // NIP-44 falha e a prova sai em PLAINTEXT num relay público (privacidade)
      // e com #p vazio (invisível pra builds antigos). O 30078 original no
      // relay TEM o userPubkey no content — resolver antes de criptografar.
      // Fail-open: se não achar, segue o fluxo anterior (nunca bloquear o
      // complete por causa de relay).
      var effectiveUserPubkey = order.userPubkey;
      if (effectiveUserPubkey == null || effectiveUserPubkey.isEmpty) {
        try {
          final fetched = await _fetchUserPubkeyFromOrderEvent(order.id)
              .timeout(const Duration(seconds: 6), onTimeout: () => null);
          if (fetched != null && fetched.isNotEmpty) {
            effectiveUserPubkey = fetched;
            broLog('🔑 v820b: userPubkey resolvido do 30078 (${fetched.substring(0, 8)}...) — prova vai cifrada e endereçada');
          }
        } catch (_) {}
      }

      // Criptografar comprovante para: usuário, admin E provedor (self)
      String? encryptedProofImage;
      String? encryptedProofImageAdmin;
      String? encryptedProofImageProvider;
      try {
        if (effectiveUserPubkey != null && effectiveUserPubkey.isNotEmpty) {
          encryptedProofImage = _nip44.encryptBetween(
            proofImageBase64,
            keychain.private,
            effectiveUserPubkey,
          );
          broLog('🔐 proofImage criptografado com NIP-44 para usuário (${encryptedProofImage.length} chars)');
        }
        // Criptografar para o admin/mediador (para disputas)
        if (AppConfig.adminPubkey.isNotEmpty) {
          encryptedProofImageAdmin = _nip44.encryptBetween(
            proofImageBase64,
            keychain.private,
            AppConfig.adminPubkey,
          );
          broLog('🔐 proofImage criptografado com NIP-44 para admin (${encryptedProofImageAdmin.length} chars)');
        }
        // Self-encrypt para que o provedor possa rever seu próprio comprovante
        encryptedProofImageProvider = _nip44.encryptToSelf(
          proofImageBase64,
          keychain.private,
          keychain.public,
        );
        broLog('🔐 proofImage criptografado com NIP-44 para provedor/self (${encryptedProofImageProvider.length} chars)');
      } catch (e) {
        broLog('⚠️ Falha ao criptografar proofImage: $e — enviando em plaintext');
      }
      
      final contentMap = {
        'type': 'bro_complete',
        'orderId': order.id,
        'orderEventId': order.eventId,
        'providerId': keychain.public,
        'userPubkey': effectiveUserPubkey ?? '', // v512: Include for watchtower routing
        'recipientPubkey': effectiveUserPubkey, // Para quem é destinado
        'completedAt': DateTime.now().toIso8601String(),
        // v875 [CRÍTICO]: o comprovante carrega o STATUS junto.
        //
        // O bro_complete NÃO expira (v864), então ele é o único registro
        // permanente de que a ordem chegou ao fim. Antes o status vivia só no
        // kind 30080, que expirava em 30d — quando ele sumia, a ordem regredia
        // para 'pending' e o usuário via "confirme pagamento" numa ordem já
        // concluída. Com o status aqui, o evento permanente reconstrói o
        // estado terminal mesmo que todos os updates tenham sido apagados.
        'status': 'awaiting_confirmation',
      };
      
      // Adicionar proofImage (criptografado ou plaintext como fallback)
      // SECURITY v444: Only include user-encrypted copy in main event.
      // Admin and provider copies are omitted to keep event under relay size limits.
      // (3 copies × 175KB = 525KB exceeds most relay limits of 128-512KB)
      // Admin copy can be re-encrypted on demand during disputes.
      if (encryptedProofImage != null) {
        contentMap['proofImage_nip44'] = encryptedProofImage;
        contentMap['proofImage'] = '[encrypted:nip44v2]'; // Marcador para clientes antigos
        contentMap['encryption'] = 'nip44v2';
      } else {
        // v1003: NUNCA em texto claro. Até aqui o envio original publicava a
        // foto aberta quando não sabia quem era o comprador ("melhor que
        // perder a prova"). Varredura de 09/12: 27 comprovantes abertos de 11
        // provedores (14 a 18/11), todos com o comprador vazio — ordens da
        // lista rápida do watchtower. A foto continua no aparelho do provedor,
        // que recebe o erro e tenta de novo.
        broLog('⛔ v1003: comprovante de ${order.id.substring(0, 8)} NÃO '
            'publicado — sem cifra para o comprador (não vai em texto claro)');
        return false;
      }
      
      // Incluir invoice do provedor se fornecido
      if (providerInvoice != null && providerInvoice.isNotEmpty) {
        contentMap['providerInvoice'] = providerInvoice;
      }
      
      // v943: E2E ID do PIX NÃO vai mais em claro.
      //
      // O E2E é dado bancário do comprador: identifica a transação no
      // Banco Central (ISPB + data/hora + sufixo). Publicado em claro num
      // relay público, qualquer um correlaciona a ordem com a transação
      // bancária real — e o relay é permanente (NIP-40 removido no v864).
      //
      // Agora vai cifrado NIP-44 para as partes que precisam dele:
      //   - comprador (dono da ordem)
      //   - admin/mediador (validação em disputa)
      // O provedor já conhece o E2E (foi ele quem digitou).
      //
      // Mesmo padrão do proofImage_nip44. O campo `e2eId` em claro
      // permanece como marcador para builds antigas (mesma técnica do
      // `proofImage: '[encrypted:nip44v2]'`).
      if (e2eId != null && e2eId.isNotEmpty) {
        var e2eEncrypted = false;
        if (effectiveUserPubkey != null && effectiveUserPubkey.isNotEmpty) {
          try {
            contentMap['e2eId_nip44'] = _nip44.encryptBetween(
              e2eId,
              keychain.private,
              effectiveUserPubkey,
            );
            e2eEncrypted = true;
          } catch (e) {
            broLog('⚠️ Falha ao cifrar e2eId para o comprador: $e');
          }
        }
        if (AppConfig.adminPubkey.isNotEmpty) {
          try {
            contentMap['e2eId_admin_nip44'] = _nip44.encryptBetween(
              e2eId,
              keychain.private,
              AppConfig.adminPubkey,
            );
            e2eEncrypted = true;
          } catch (e) {
            broLog('⚠️ Falha ao cifrar e2eId para o admin: $e');
          }
        }
        if (e2eEncrypted) {
          contentMap['e2eId'] = '[encrypted:nip44v2]';
        } else {
          // v1003: sem cifra, o E2E não vai (antes ia em claro). Ele continua
          // no aparelho do provedor, que o digitou.
          broLog('⚠️ e2eId sem destinatário para cifrar — omitido do evento');
        }
      }

      // v890b: código informado pelo provedor que NÃO é um E2E do BCB.
      // Campo próprio para não contaminar a validação de E2E na mediação
      // (que penaliza -0,30 e marca "provavelmente fabricado").
      //
      // v943: também cifrado. Pode ser um identificador bancário (comprovante
      // de outro banco, ID de transação) — mesmo tratamento do e2eId.
      if (confirmationCode != null && confirmationCode.isNotEmpty) {
        var codeEncrypted = false;
        if (effectiveUserPubkey != null && effectiveUserPubkey.isNotEmpty) {
          try {
            contentMap['confirmationCode_nip44'] = _nip44.encryptBetween(
              confirmationCode,
              keychain.private,
              effectiveUserPubkey,
            );
            codeEncrypted = true;
          } catch (e) {
            broLog('⚠️ Falha ao cifrar confirmationCode para o comprador: $e');
          }
        }
        if (AppConfig.adminPubkey.isNotEmpty) {
          try {
            contentMap['confirmationCode_admin_nip44'] = _nip44.encryptBetween(
              confirmationCode,
              keychain.private,
              AppConfig.adminPubkey,
            );
            codeEncrypted = true;
          } catch (e) {
            broLog('⚠️ Falha ao cifrar confirmationCode para o admin: $e');
          }
        }
        if (codeEncrypted) {
          contentMap['confirmationCode'] = '[encrypted:nip44v2]';
        } else {
          broLog('⚠️ confirmationCode sem destinatário — omitido do evento');
        }
      }
      
      final content = jsonEncode(contentMap);

      // Construir tags - só incluir 'e' se tivermos eventId válido (64 chars hex)
      final tags = [
        ['d', '${order.id}_complete'],
        // v820b: com o userPubkey resolvido, o #p volta a endereçar — além de
        // privacidade, o complete fica visível até pra builds sem o fetch #d.
        ['p', effectiveUserPubkey ?? ''], // Tag do usuário que criou a ordem
        ['t', broTag],
        ['t', 'bro-complete'],
        ['orderId', order.id],
        // v864 [CRÍTICO]: NIP-40 REMOVIDO do bro_complete.
        //
        // O comprovante é a PROVA DE PAGAMENTO — é o que garante o histórico
        // do usuário se ele trocar de dispositivo e recuperar a conta. Expirar
        // em 30 dias fazia relays (Damus/Primal/nos.lol) DELETAREM o evento, e
        // o comprovante sumia para sempre. Ordens de 21/11 (4e2c858a) e de
        // 19/11 (1c2dd29e) já estavam com expiration vencendo em 21/12.
        //
        // Mesma decisão já tomada para kind 30078 (vSEC-fix acima): histórico
        // legítimo não expira. Só eventos transitórios (updates, refresh,
        // republish) mantêm expiração.
      ];
      // Só adicionar tag 'e' se eventId for válido (64 chars hex)
      if (order.eventId != null && order.eventId!.length == 64) {
        tags.insert(1, ['e', order.eventId!]);
      }

      final event = Event.from(
        kind: kindBroComplete,
        tags: tags,
        content: content,
        privkey: keychain.private,
      );

      
      // Publicar em paralelo - retornar assim que pelo menos 1 relay aceitar.
      // v563: usar Completer para destravar IMEDIATAMENTE no primeiro `true`,
      // sem esperar relays lentos. Antes, `await futures[0]` bloqueava 15s
      // (timeout do relay) mesmo quando outros relays já tinham respondido OK.
      final completer = Completer<bool>();
      int pending = _relays.length;
      bool anySuccess = false;
      for (final relay in _relays) {
        _publishToRelay(relay, event).then((ok) {
          if (ok && !completer.isCompleted) {
            anySuccess = true;
            completer.complete(true);
          }
          pending--;
          if (pending <= 0 && !completer.isCompleted) {
            completer.complete(anySuccess);
          }
        }).catchError((_) {
          pending--;
          if (pending <= 0 && !completer.isCompleted) {
            completer.complete(anySuccess);
          }
        });
      }
      anySuccess = await completer.future;

      // v811 Fix 5: verificação de visibilidade do 30081 (complete). O
      // publish destrava no PRIMEIRO relay OK (v563), mas o 30081 carrega o
      // proofImage cifrado (~80KB) e relays rejeitam silenciosamente por
      // size limit — o cliente da ordem nunca vê o comprovante (bug das
      // ordens 3f49da19/cdbd6089/ac6ae697). Se <2 relays têm o evento,
      // enfileirar retry em background (não bloqueia o fluxo de dinheiro).
      if (anySuccess) {
        unawaited(_verifyCompleteVisibilityAndRetry(
          order: order,
          event: event,
          providerPrivateKey: providerPrivateKey,
          providerInvoice: providerInvoice,
        ));
      }

      // Adicionar à blocklist local + invalidar cache
      if (anySuccess) {
        _addToBlocklist({order.id});
        _statusUpdatesCache = null;
        _statusUpdatesCacheTime = null;
      }

      // v584: bro_complete inclui proofImage cifrado e pode ficar grande (~80KB+),
      // o que faz alguns relays rejeitarem silenciosamente. Publicamos o
      // providerInvoice em UM EVENTO SEPARADO LEVE (~500 bytes) em paralelo,
      // pra garantir que o cliente sempre recebe o invoice mesmo se o complete
      // for descartado por size limit em algum relay.
      // Era exatamente o bug do leandrogehlen (order 92a2fdeb): complete só
      // aceito em 1 de 6 relays; cliente em outros relays nunca viu o invoice
      // e nunca disparou autopay.
      if (anySuccess && publicarInvoiceRefresh &&
          providerInvoice != null && providerInvoice.isNotEmpty &&
          (order.userPubkey ?? '').isNotEmpty) {
        unawaited(
          publishInvoiceRefresh(
            orderId: order.id,
            providerPrivateKey: providerPrivateKey,
            providerInvoice: providerInvoice,
            orderUserPubkey: order.userPubkey!,
          ).then((ok) {
            broLog('[completeOrderOnNostr] invoice_refresh paralelo: $ok');
          }).catchError((e) {
            broLog('[completeOrderOnNostr] erro invoice_refresh paralelo: $e');
          }),
        );
      }

      return anySuccess;
    } catch (e) {
      return false;
    }
  }

  /// v811 Fix 5: fila de retry do 30081 (complete/comprovante). Verifica em
  /// quantos relays o evento está visível (query por #d = {orderId}_complete);
  /// se <2, re-publica em background com backoff. Garante que o comprovante
  /// chegue ao cliente mesmo quando relays descartam o evento grande.
  /// Hook de teste: [completeVisibilityOverride] substitui a checagem de
  /// visibilidade (produção nunca seta).
  @visibleForTesting
  static Future<int> Function(String orderId)? completeVisibilityOverride;

  static final Map<String, int> _completeRetryAttempts = {};
  static const int _completeMaxRetries = 5;

  Future<void> _verifyCompleteVisibilityAndRetry({
    required Order order,
    required dynamic event,
    String? providerPrivateKey,
    String? providerInvoice,
  }) async {
    try {
      final dTag = '${order.id}_complete';
      int visible = 0;
      final List<String> visibleRelays = [];

      if (completeVisibilityOverride != null) {
        visible = await completeVisibilityOverride!(order.id);
      } else {
        for (final relay in _relays) {
          try {
            final events = await _fetchFromRelay(
              relay,
              kinds: [kindBroComplete],
              tags: {'#d': [dTag]},
              limit: 1,
            ).timeout(const Duration(seconds: 8), onTimeout: () => []);
            if (events.isNotEmpty) {
              visible++;
              visibleRelays.add(relay);
            }
          } catch (_) {
            // relay lento/morto — não conta como visível
          }
        }
      }

      broLog('[v811] complete ${order.id.substring(0, 8)} visível em $visible/${_relays.length} relays (${visibleRelays.join(", ")})');

      if (visible >= 2) return; // quórum OK

      final attempts = (_completeRetryAttempts[order.id] ?? 0) + 1;
      if (attempts > _completeMaxRetries) {
        broLog('[v811] complete ${order.id.substring(0, 8)}: esgotou $_completeMaxRetries retries (visível em $visible relays). Desistindo.');
        _completeRetryAttempts.remove(order.id);
        return;
      }
      _completeRetryAttempts[order.id] = attempts;

      // Backoff progressivo: 15s, 30s, 60s, 120s, 240s
      final delay = Duration(seconds: 15 * (1 << (attempts - 1)));
      broLog('[v811] complete ${order.id.substring(0, 8)}: visível em só $visible relays — retry $attempts/$_completeMaxRetries em ${delay.inSeconds}s.');
      await Future.delayed(delay);

      // Re-publicar o mesmo evento (replaceable — mesmo d tag substitui)
      final republished = await _publishCompleteEvent(
        order: order,
        event: event,
        providerPrivateKey: providerPrivateKey,
        providerInvoice: providerInvoice,
      );
      if (republished) {
        // Re-verificar visibilidade após re-publicação
        await _verifyCompleteVisibilityAndRetry(
          order: order,
          event: event,
          providerPrivateKey: providerPrivateKey,
          providerInvoice: providerInvoice,
        );
      }
    } catch (e) {
      broLog('[v811] erro na verificação de visibilidade do complete ${order.id.substring(0, 8)}: $e');
    }
  }

  /// v811 Fix 5: re-publica o evento complete (30081) em todos os relays.
  Future<bool> _publishCompleteEvent({
    required Order order,
    required dynamic event,
    String? providerPrivateKey,
    String? providerInvoice,
  }) async {
    try {
      final completer = Completer<bool>();
      int pending = _relays.length;
      bool anySuccess = false;
      for (final relay in _relays) {
        _publishToRelay(relay, event).then((ok) {
          if (ok && !completer.isCompleted) {
            anySuccess = true;
            completer.complete(true);
          }
          pending--;
          if (pending <= 0 && !completer.isCompleted) {
            completer.complete(anySuccess);
          }
        }).catchError((_) {
          pending--;
          if (pending <= 0 && !completer.isCompleted) {
            completer.complete(anySuccess);
          }
        });
      }
      return await completer.future;
    } catch (e) {
      broLog('[v811] erro re-publicando complete ${order.id.substring(0, 8)}: $e');
      return false;
    }
  }

  /// Busca ordens pendentes e retorna como List<Order>
  /// Para modo Bro: retorna APENAS ordens que ainda não foram aceitas por nenhum Bro
  /// v1.0.129+205: Usa blocklist local + re-fetch direcionado por #d tag
  /// NOTA: _fetchAllOrderStatusUpdates retorna 0 na maioria dos relays porque
  /// tags #t e queries sem authors não são suportadas para events kind 30000+
  /// Por isso usamos _fetchTargetedStatusUpdates (que usa #d tag) como PRIMARY
  ///
  /// R5b: API-first — snapshot HTTP renderiza imediato; relay reconcilia em
  /// background (aditivo). API vazia/falha → fallback relay síncrono intacto.
  Future<List<Order>> fetchPendingOrders({void Function()? onBackgroundReconcile}) async {

    // PASSO 0: Garantir que blocklist local está carregada
    await _loadBlockedOrders();

    // R5b: snapshot HTTP primeiro — se vier não-vazio, renderiza imediato e
    // reconcilia via relay em background (aditivo). API vazia/falha → fallback.
    final sw = Stopwatch()..start();
    final snapshot = await _fetchAvailableOrdersFromApi();
    if (snapshot.isNotEmpty) {
      final snapshotOrders = _buildPendingOrdersFromSnapshot(snapshot);
      broLog('⏱️ R5b: pending orders renderizadas via API em ${sw.elapsedMilliseconds}ms (${snapshotOrders.length} ordens)');
      unawaited(_reconcilePendingOrdersInBackground(onBackgroundReconcile: onBackgroundReconcile));
      return snapshotOrders;
    }
    broLog('⏱️ R5b: API vazia/falhou → fallback relay (${sw.elapsedMilliseconds}ms)');

    final relayOrders = await _fetchPendingOrdersViaRelayPipeline();
    return relayOrders;
  }

  /// Só o snapshot HTTP das ordens disponíveis, sem relay. Vazio = API sem
  /// ordens OU fora do ar: o chamador nunca pode ler vazio como "acabou".
  Future<List<Order>> fetchAvailableSnapshot() async {
    await _loadBlockedOrders();
    return _buildPendingOrdersFromSnapshot(await _fetchAvailableOrdersFromApi());
  }

  /// R5b: monta List<Order> do snapshot HTTP (render imediato). Aplica
  /// blocklist e filtro de expiração 7 dias; status vem do próprio snapshot.
  List<Order> _buildPendingOrdersFromSnapshot(List<Map<String, dynamic>> snapshot) {
    final now = DateTime.now();
    final orders = <Order>[];
    // Um registro conflitante veta a oferta só neste snapshot. Não alterar
    // a blocklist local nem ocultar a consulta independente aos relays.
    final excluded = <String>{
      for (final row in snapshot)
        if (row['unavailable'] == true) row['id']?.toString() ?? '',
    };
    for (final raw in snapshot) {
      final id = raw['id']?.toString() ?? '';
      if (id.isEmpty || _blockedOrderIds.contains(id) || excluded.contains(id)) continue;
      final createdAt = DateTime.tryParse(raw['createdAt']?.toString() ?? '') ??
          (raw['created_at'] != null
              ? DateTime.fromMillisecondsSinceEpoch((raw['created_at'] as int) * 1000)
              : now);
      // Mesmo filtro de expiração do pipeline de relay (7 dias).
      if (now.difference(createdAt) > const Duration(days: 7)) continue;
      final amountBrl = (raw['amount'] as num?)?.toDouble() ?? (raw['amount_brl'] as num?)?.toDouble() ?? 0;
      final amountSats = (raw['amount_sats'] as num?)?.toInt() ?? ((raw['btcAmount'] as num?)?.toDouble() ?? 0 * 1e8).round();
      orders.add(Order(
        id: id,
        billType: 'pix',
        billCode: raw['billCode']?.toString() ?? '',
        amount: amountBrl,
        btcAmount: amountSats / 1e8,
        btcPrice: amountBrl > 0 && amountSats > 0 ? amountBrl / (amountSats / 1e8) : 0,
        providerFee: 0,
        platformFee: 0,
        total: amountBrl,
        status: raw['status']?.toString() ?? 'pending',
        createdAt: createdAt,
        providerId: raw['providerId']?.toString(),
        userPubkey: raw['userPubkey']?.toString() ?? '',
      ));
    }
    return orders;
  }

  /// R5b: reconcile em background — roda o pipeline de relay completo
  /// (mesmo do fallback), faz merge ADITIVO (ordem que só existe no relay
  /// entra; snapshot nunca censura) e avisa o provider via callback.
  Future<void> _reconcilePendingOrdersInBackground({void Function()? onBackgroundReconcile}) async {
    try {
      final relayOrders = await _fetchPendingOrdersViaRelayPipeline();
      _lastRelayReconcileResult = relayOrders;
      onBackgroundReconcile?.call();
    } catch (e) {
      broLog('⚠️ R5b: reconcile pending em background falhou (não bloqueia): $e');
    }
  }

  /// R5b: pipeline de relay de pending orders extraído do fallback — usado
  /// tanto pelo fallback síncrono quanto pelo reconcile em background.
  Future<List<Order>> _fetchPendingOrdersViaRelayPipeline() async {
    final rawOrders = await _fetchPendingOrdersRaw();
    broLog('📋 fetchPendingOrders: ${rawOrders.length} raw events do relay');
    
    // Converter para Orders COM DEDUPLICAÇÃO por orderId
    // PERFORMANCE v226: Verificar blocklist ANTES de eventToOrder() usando tag 'd'
    // Isso evita JSON decode + construção de Order para ~94% dos eventos (que são bloqueados)
    final seenOrderIds = <String>{};
    final allOrders = <Order>[];
    int nullOrders = 0;
    int blockedCount = 0;
    int skippedByTagCount = 0;
    for (final e in rawOrders) {
      // PERFORMANCE v226: Extrair orderId da tag 'd' ANTES do parsing pesado
      // Tags já estão parseadas pelo WebSocket handler (são List<dynamic>)
      String? tagOrderId;
      final tags = e['tags'] as List<dynamic>?;
      if (tags != null) {
        for (final tag in tags) {
          if (tag is List && tag.length >= 2 && tag[0] == 'd') {
            tagOrderId = tag[1]?.toString();
            break;
          }
        }
      }
      
      // Se temos orderId da tag, verificar blocklist e dedup ANTES de eventToOrder
      if (tagOrderId != null && tagOrderId.isNotEmpty) {
        if (seenOrderIds.contains(tagOrderId)) {
          skippedByTagCount++;
          continue;
        }
        if (_blockedOrderIds.contains(tagOrderId)) {
          seenOrderIds.add(tagOrderId);
          blockedCount++;
          continue;
        }
      }
      
      final order = eventToOrder(e);
      if (order == null) { nullOrders++; continue; }
      
      // DEDUPLICAÇÃO: Só adicionar se ainda não vimos este orderId
      if (seenOrderIds.contains(order.id)) {
        continue;
      }
      seenOrderIds.add(order.id);
      
      // BLOCKLIST: Verificação final (para eventos sem tag 'd')
      if (_blockedOrderIds.contains(order.id)) {
        blockedCount++;
        continue;
      }
      
      // v261: DEFENSE-IN-DEPTH — Se o próprio evento 30078 já tem status terminal
      // (porque o dono re-publicou com status atualizado via republishOrderWithStatus),
      // filtrar IMEDIATAMENTE sem precisar da query de status separada.
      // Isso resolve o bug onde orders aceitas/completadas continuavam aparecendo
      // quando a query de status (kind 30079/30080/30081) falhava por timeout.
      //
      // v864 FIX: `awaiting_confirmation` NÃO é terminal para o CRIADOR da ordem.
      // A blocklist existe para esconder ordens já pegas por outro provedor da
      // lista de DISPONÍVEIS. Mas `fetchPendingOrders` também alimenta o
      // histórico do usuário — e bloquear `awaiting_confirmation` fazia a ordem
      // 2646d74f DESAPARECER da lista "Minhas Trocas" do próprio dono, mesmo
      // com userPubkey == currentUser. O dono precisa ver a ordem que ele criou
      // enquanto aguarda o comprovante.
      const terminalInEvent = ['accepted', 'completed', 'cancelled', 'liquidated', 'disputed'];
      if (terminalInEvent.contains(order.status)) {
        _addToBlocklist({order.id});
        blockedCount++;
        continue;
      }
      
      allOrders.add(order);
    }
    
    broLog('📋 fetchPendingOrders: ${allOrders.length} ordens válidas ($nullOrders rejeitadas, $blockedCount bloqueadas localmente, $skippedByTagCount skipped por tag)');
    
    // Filtrar ordens expiradas ANTES do fetch de status (economiza queries)
    final now = DateTime.now();
    final maxOrderAge = const Duration(days: 7);
    final freshOrders = <Order>[];
    final expiredIds = <String>{};
    
    for (var order in allOrders) {
      final orderAge = now.difference(order.createdAt);
      if (orderAge > maxOrderAge && (order.status == 'pending')) {
        broLog('  ⏰ Ordem ${order.id.substring(0, 8)} expirada: ${orderAge.inDays} dias atrás');
        expiredIds.add(order.id);
        continue;
      }
      freshOrders.add(order);
    }
    
    if (expiredIds.isNotEmpty) {
      _addToBlocklist(expiredIds);
      broLog('📋 ${expiredIds.length} ordens expiradas bloqueadas');
    }
    
    if (freshOrders.isEmpty) {
      broLog('📋 fetchPendingOrders: 0 ordens disponíveis (todas expiradas/bloqueadas)');
      return [];
    }
    
    // PASSO 2: Buscar status via #d tag (PRIMARY - funciona em todos os relays)
    // Esta é a fonte de verdade: busca accept/complete events por #d tag
    final orderIdsToCheck = freshOrders.map((o) => o.id).toList();
    broLog('🔍 fetchPendingOrders: buscando status de ${orderIdsToCheck.length} ordens via #d tag');
    final statusUpdates = await _fetchTargetedStatusUpdates(orderIdsToCheck);
    broLog('🔍 fetchPendingOrders: ${statusUpdates.length} ordens com status via #d');
    
    // PASSO 2.5: Buscar cancelamentos/updates por AUTHOR (pubkey do criador)
    // Cancelamentos são kind 30080 publicados pelo criador da ordem.
    // Os relays NÃO indexam tags #r, mas SEMPRE indexam 'authors'.
    // Coletamos pubkeys dos criadores e buscamos seus events kind 30080.
    final ordersWithoutStatus = freshOrders.where((o) => !statusUpdates.containsKey(o.id)).toList();
    // PERFORMANCE v226: Só chamar _fetchStatusByAuthors se > 5 ordens sem status
    // Para poucas ordens, o _fetchTargetedStatusUpdates (#d tag) já é suficiente
    // Isso economiza 3 WebSocket conexões na maioria dos ciclos
    if (ordersWithoutStatus.length > 5) {
      broLog('🔍 fetchPendingOrders: ${ordersWithoutStatus.length} ordens sem status - buscando por authors');
      final authorUpdates = await _fetchStatusByAuthors(ordersWithoutStatus);
      if (authorUpdates.isNotEmpty) {
        broLog('🔍 fetchPendingOrders: ${authorUpdates.length} updates extras via authors!');
        statusUpdates.addAll(authorUpdates);
      }
    } else if (ordersWithoutStatus.isNotEmpty) {
      broLog('⚡ fetchPendingOrders: ${ordersWithoutStatus.length} ordens sem status (≤5), pulando fetchStatusByAuthors');
    }
    broLog('🔍 fetchPendingOrders: ${statusUpdates.length} ordens com status total');
    
    // LOG DETALHADO de cada ordem
    for (var order in freshOrders) {
      final update = statusUpdates[order.id];
      final updateStatus = update?['status'] as String?;
      broLog('  📦 Ordem ${order.id.substring(0, 8)}: status=${order.status}, update=$updateStatus, amount=${order.amount}');
    }
    
    // PASSO 3: Salvar ordens com status terminal na blocklist local
    // v864 FIX: `awaiting_confirmation` NÃO entra — ver fetchPendingOrders.
    final newBlockedIds = <String>{};
    for (final entry in statusUpdates.entries) {
      final status = entry.value['status'] as String?;
      if (status == 'accepted' ||
          status == 'completed' || status == 'liquidated' ||
          status == 'cancelled' || status == 'disputed') {
        newBlockedIds.add(entry.key);
      }
    }
    if (newBlockedIds.isNotEmpty) {
      _addToBlocklist(newBlockedIds);
    }
    
    // PASSO 4: FILTRAR ordens disponíveis
    final availableOrders = <Order>[];
    
    for (var order in freshOrders) {
      final update = statusUpdates[order.id];
      final updateStatus = update?['status'] as String?;
      
      // Se tem update com status avançado, NÃO está disponível
      final isUnavailable = updateStatus == 'accepted' || updateStatus == 'awaiting_confirmation' || updateStatus == 'completed' || updateStatus == 'liquidated' || updateStatus == 'cancelled' || updateStatus == 'disputed';
      
      if (!isUnavailable) {
        availableOrders.add(order);
      } else {
        broLog('  🚫 Ordem ${order.id.substring(0, 8)} filtrada: updateStatus=$updateStatus');
      }
    }
    
    broLog('📋 fetchPendingOrders: ${availableOrders.length} ordens disponíveis após filtro');
    return availableOrders;
  }
  
  /// Re-fetch direcionado de status updates para ordens específicas
  /// Usa tags single-letter (#d e #r) que são indexadas pelos relays
  /// #d: orderId_accept / orderId_complete (para accept/complete events)
  /// #r: orderId puro (para cancellation/update events via updateOrderStatus)
  /// NOTA: Tags multi-letter como #orderId NÃO são indexadas pelos relays
  Future<Map<String, Map<String, dynamic>>> _fetchTargetedStatusUpdates(List<String> orderIds) async {
    final updates = <String, Map<String, dynamic>>{};
    if (orderIds.isEmpty) return updates;
    
    // Dividir em batches de 15 ordens para não sobrecarregar o relay
    const batchSize = 15;
    final batches = <List<String>>[];
    for (var i = 0; i < orderIds.length; i += batchSize) {
      batches.add(orderIds.sublist(i, i + batchSize > orderIds.length ? orderIds.length : i + batchSize));
    }
    
    broLog('🔍 _fetchTargetedStatusUpdates: ${orderIds.length} ordens em ${batches.length} batches');
    
    // Processar todos os batches
    final allEvents = <Map<String, dynamic>>[];
    
    for (final batch in batches) {
      // Construir lista de #d values: orderId_accept + orderId_complete
      final dTags = <String>[];
      for (final id in batch) {
        dTags.add('${id}_accept');
        dTags.add('${id}_complete');
      }
      
      // Buscar de todos os relays em paralelo com DUAS estratégias.
      // v646: incluir fallback relays (incl. Apex cord) — antes só _relays (3
      // principais). Se o aceite não propagou para o relay que respondeu, a
      // ordem reaparecia como disponível (caso 29daef72).
      final statusRelays = <String>[..._relays, ..._fallbackRelays];
      final relayFutures = statusRelays.map((relay) async {
        try {
          final results = await Future.wait([
            // Estratégia 1: #d tag para accept/complete events (kind 30079, 30081)
            _fetchFromRelayWithSince(
              relay,
              kinds: [kindBroAccept, kindBroComplete],
              tags: {'#d': dTags},
              since: null,
              limit: batch.length * 2,
            ).timeout(const Duration(seconds: 8), onTimeout: () => <Map<String, dynamic>>[]),
            // Estratégia 2: #r tag para updates/cancellations (kind 30080)
            // updateOrderStatus usa tag ['r', orderId] que é indexada como #r
            _fetchFromRelayWithSince(
              relay,
              kinds: [kindBroPaymentProof],
              tags: {'#r': batch}, // orderId direto na tag #r
              since: null,
              limit: batch.length * 3,
            ).timeout(const Duration(seconds: 8), onTimeout: () => <Map<String, dynamic>>[]),
          ]);
          
          final combined = <Map<String, dynamic>>[];
          for (final eventList in results) {
            combined.addAll(eventList);
          }
          return combined;
        } catch (e) {
          return <Map<String, dynamic>>[];
        }
      }).toList();
      
      final results = await Future.wait(relayFutures);
      final seenIds = <String>{};
      for (final relayEvents in results) {
        for (final e in relayEvents) {
          final id = e['id'];
          if (id != null && !seenIds.contains(id)) {
            seenIds.add(id);
            allEvents.add(e);
          }
        }
      }
    }
    
    broLog('🔍 _fetchTargetedStatusUpdates: ${allEvents.length} eventos encontrados');
    
    // Processar eventos
    for (final event in allEvents) {
      try {
        final content = event['parsedContent'] ?? jsonDecode(event['content']);
        final eventType = content['type'] as String?;
        if (eventType != 'bro_accept' && eventType != 'bro_order_update' && eventType != 'bro_complete') continue;
        
        final orderId = content['orderId'] as String?;
        if (orderId == null || !orderIds.contains(orderId)) continue;
        
        final createdAt = event['created_at'] as int? ?? 0;
        final existingUpdate = updates[orderId];
        final existingCreatedAt = existingUpdate?['created_at'] as int? ?? 0;
        
        if (existingUpdate == null || createdAt >= existingCreatedAt) {
          String? status = content['status'] as String?;
          final eventKind = event['kind'] as int?;
          if (eventType == 'bro_accept' || eventKind == kindBroAccept) {
            status = 'accepted';
          } else if (eventType == 'bro_complete' || eventKind == kindBroComplete) {
            status = 'awaiting_confirmation';
          }
          
          final providerId = _providerIdDoEvento(content, event);
          final providerInvoice = content['providerInvoice'] as String?;
          final proofImage = content['proofImage'] as String?;
          final proofImageNip44 = content['proofImage_nip44'] as String?;
          final encryption = content['encryption'] as String?;
          
          updates[orderId] = {
            'orderId': orderId,
            'status': status,
            'providerId': providerId,
            'eventAuthorPubkey': event['pubkey'] as String?,
            'proofImage': proofImage,
            'proofImage_nip44': proofImageNip44,
            // v962b: destinatario do comprovante. Sem isso o app tenta
            // decifrar comprovante de ordem em que NAO e o destinatario
            // (corrida perdida) e loga "HMAC invalido" a cada sync.
            'proofRecipientPubkey': content['recipientPubkey'] as String?,
            'encryption': encryption,
            'providerInvoice': providerInvoice,
            'completedAt': content['completedAt'],
            // v718: se ESTE evento tem prova, o autor dele é a autoridade
            'proofAuthorPubkey': (proofImage != null || proofImageNip44 != null)
                ? event['pubkey'] as String?
                : existingUpdate?['proofAuthorPubkey'],
            'created_at': createdAt,
          };
        }
      } catch (_) {}
    }
    
    return updates;
  }

  /// v1000: conclusões (`completed`) que o COMPRADOR assinou para estas
  /// ordens, buscadas por id e SEM `since`.
  ///
  /// O sync normal só olha os meus updates dos últimos 14 dias (v956). Uma
  /// ordem gravada com status que o app não conhece não anda, e quando a
  /// conclusão sai da janela o app não vê mais que eu mesmo confirmei.

  /// o saldo como ordem em aberto.
  ///
  /// Devolve orderId -> created_at (segundos) da conclusão mais recente.
  Future<Map<String, int>> fetchConclusoesDoComprador(
    String compradorPubkey,
    List<String> orderIds,
  ) async {
    final conclusoes = <String, int>{};
    if (compradorPubkey.isEmpty || orderIds.isEmpty) return conclusoes;
    final ids = orderIds.toSet();
    final vivos = <String>[..._relays, ..._fallbackRelays]
        .where((r) => !_isRelayDead(r))
        .toList();
    final relays =
        vivos.isEmpty ? <String>[..._relays, ..._fallbackRelays] : vivos;
    final porRelay = await Future.wait(relays.map((relay) async {
      try {
        return await _fetchFromRelayWithSince(
          relay,
          kinds: [kindBroPaymentProof],
          authors: [compradorPubkey],
          tags: {'#r': ids.toList()},
          since: null,
          limit: ids.length * 5,
        ).timeout(const Duration(seconds: 30),
            onTimeout: () => <Map<String, dynamic>>[]);
      } catch (_) {
        return <Map<String, dynamic>>[];
      }
    }));
    for (final eventos in porRelay) {
      for (final e in eventos) {
        // O relay pode ignorar o filtro: só vale o que o comprador assinou.
        if (e['pubkey'] != compradorPubkey) continue;
        try {
          final c = e['parsedContent'] ?? jsonDecode(e['content'] as String);
          if (c is! Map) continue;
          if (c['type'] != 'bro_order_update' || c['status'] != 'completed') {
            continue;
          }
          final id = c['orderId'];
          if (id is! String || !ids.contains(id)) continue;
          final ts = e['created_at'] as int? ?? 0;
          if (ts > (conclusoes[id] ?? 0)) conclusoes[id] = ts;
        } catch (_) {}
      }
    }
    return conclusoes;
  }

  /// v1000: o MEU 30081 desta ordem, COM a imagem, está em algum relay?
  ///
  /// `true`: está. `false`: os relays que responderam (EOSE) não têm, ou só

  /// `null`: nenhum relay respondeu — quem chama NÃO republica às cegas.
  ///
  /// Um relay por vez, parando no primeiro que tem: cada resposta traz o
  /// evento inteiro (~90 KB com a foto). Basta um relay ter para o comprador
  /// ver (ele consulta todos).
  Future<bool?> meuComprovanteNosRelays(
    String orderId,
    String minhaPubkey,
  ) async {
    var responderam = 0;
    for (final relay in _relaysParaBuscaDeProva()) {
      try {
        final r = await _fetchFromRelayWithSinceEose(
          relay,
          kinds: [kindBroComplete],
          authors: [minhaPubkey],
          tags: {
            '#d': ['${orderId}_complete']
          },
          limit: 1,
        ).timeout(const Duration(seconds: 30),
            onTimeout: () => (events: <Map<String, dynamic>>[], eose: false));
        if (r.eose) responderam++;
        for (final e in r.events) {
          if (e['pubkey'] != minhaPubkey) continue;
          final c = e['parsedContent'] ?? jsonDecode(e['content'] as String);
          if (c is! Map || c['orderId'] != orderId) continue;
          final cifrado = c['proofImage_nip44'];
          final claro = c['proofImage'];
          if ((cifrado is String && cifrado.length >= 1000) ||
              (claro is String && ProofPayload.isImageBase64(claro))) {
            return true;
          }
        }
      } catch (_) {}
    }
    return responderam == 0 ? null : false;
  }

  /// Busca status updates por AUTHOR (pubkey do criador da ordem)
  /// Resolve: cancelamentos (kind 30080) publicados pelo criador não são encontráveis
  /// por #d ou #r tags, mas SEMPRE por 'authors' (filtro nativo do relay)
  Future<Map<String, Map<String, dynamic>>> _fetchStatusByAuthors(List<Order> orders) async {
    final updates = <String, Map<String, dynamic>>{};
    if (orders.isEmpty) return updates;
    
    // Coletar pubkeys únicos dos criadores
    final pubkeys = orders
        .where((o) => o.userPubkey != null && o.userPubkey!.isNotEmpty)
        .map((o) => o.userPubkey!)
        .toSet()
        .toList();
    
    if (pubkeys.isEmpty) return updates;
    
    // Mapeamento orderId -> set de orderIds que queremos
    final orderIdSet = orders.map((o) => o.id).toSet();
    
    broLog('🔍 _fetchStatusByAuthors: buscando kind 30080 de ${pubkeys.length} authors para ${orders.length} ordens');
    
    // Buscar de todos os relays em paralelo
    final allEvents = <Map<String, dynamic>>[];
    final seenIds = <String>{};
    
    // Buscar desde 8 dias atrás (cobre janela de 7 dias das ordens + margem)
    final sinceSecs = DateTime.now().subtract(const Duration(days: 8)).millisecondsSinceEpoch ~/ 1000;
    
    final relayFutures = _relays.map((relay) async {
      try {
        // Buscar events kind 30080 publicados pelos criadores das ordens
        // authors é SEMPRE indexado por todos os relays
        final events = await _fetchFromRelayWithSince(
          relay,
          kinds: [kindBroPaymentProof],
          authors: pubkeys,
          since: sinceSecs,
          limit: pubkeys.length * 50, // ~50 updates por author (margem ampla)
        ).timeout(const Duration(seconds: 8), onTimeout: () => <Map<String, dynamic>>[]);
        return events;
      } catch (e) {
        return <Map<String, dynamic>>[];
      }
    }).toList();
    
    final results = await Future.wait(relayFutures);
    for (final relayEvents in results) {
      for (final e in relayEvents) {
        final id = e['id'];
        if (id != null && !seenIds.contains(id)) {
          seenIds.add(id);
          allEvents.add(e);
        }
      }
    }
    
    broLog('🔍 _fetchStatusByAuthors: ${allEvents.length} eventos de ${_relays.length} relays');
    
    // Processar: filtrar apenas eventos relevantes para nossas ordens
    for (final event in allEvents) {
      try {
        final content = event['parsedContent'] ?? jsonDecode(event['content']);
        final eventType = content['type'] as String?;
        if (eventType != 'bro_order_update' && eventType != 'bro_complete') continue;
        
        final orderId = content['orderId'] as String?;
        if (orderId == null || !orderIdSet.contains(orderId)) continue;
        
        final status = content['status'] as String?;
        if (status == null) continue;
        
        final createdAt = event['created_at'] as int? ?? 0;
        final existingUpdate = updates[orderId];
        final existingCreatedAt = existingUpdate?['created_at'] as int? ?? 0;
        
        // cancelled SEMPRE vence
        final isCancel = status == 'cancelled';
        final existingIsCancelled = existingUpdate?['status'] == 'cancelled';
        if (existingIsCancelled) continue;
        
        if (existingUpdate == null || isCancel || createdAt >= existingCreatedAt) {
          updates[orderId] = {
            'orderId': orderId,
            'status': status,
            'providerId': content['providerId'] as String?,
            'eventAuthorPubkey': event['pubkey'] as String?,
            'created_at': createdAt,
          };
        }
      } catch (_) {}
    }
    
    return updates;
  }

  /// Pre-fetch status updates para preencher o cache ANTES de chamadas paralelas
  /// Deve ser chamado ANTES de Future.wait([fetchPendingOrders, fetchUserOrders, fetchProviderOrders])
  Future<void> prefetchStatusUpdates() async {
    await _fetchAllOrderStatusUpdates();
  }

  /// v507: Invalidate status updates cache so next fetch gets fresh data from relays.
  /// Called when push notification arrives and triggers force sync.
  void invalidateStatusCache() {
    _statusUpdatesCache = null;
    _statusUpdatesCacheTime = null;
    broLog('📋 invalidateStatusCache: cache cleared for fresh relay fetch');
  }

  /// Busca ordens de um usuário específico e retorna como List<Order>
  /// INCLUI merge com eventos de UPDATE para obter status correto
  /// v1003: ordens MINHAS cujo evento de ordem (30078) nos relays ainda traz
  /// `metadata`. Os builds até 05/12 publicavam ali o comprovante ABERTO
  /// (`proofImage`/`paymentProof`), o cifrado e mais — ~200 KB por ordem,
  /// baixados de novo a cada sync. Atualizado a cada [fetchUserOrders]; o
  /// OrderProvider republica essas ordens sem o campo.
  Set<String> ordensComMetadataNoRelay = <String>{};

  static String? _idComMetadataPublico(Map<String, dynamic> evento) {
    try {
      final content = evento['parsedContent'] ?? jsonDecode(evento['content']);
      final meta = content['metadata'];
      if (meta is! Map || meta.isEmpty) return null;
      final id = content['orderId'];
      return id is String && id.isNotEmpty ? id : null;
    } catch (_) {
      return null;
    }
  }

  Future<List<Order>> fetchUserOrders(String pubkey) async {
    final rawOrders = await _fetchUserOrdersRaw(pubkey);
    final comMetadata = <String>{};
    for (final e in rawOrders) {
      if (e['pubkey'] != pubkey) continue;
      final id = _idComMetadataPublico(e);
      if (id != null) comMetadata.add(id);
    }
    ordensComMetadataNoRelay = comMetadata;
    
    // Buscar eventos de UPDATE para obter status mais recente
    final statusUpdates = await _fetchAllOrderStatusUpdates();
    
    // Converter para Orders e aplicar status atualizado
    // SEGURANÇA CRÍTICA: Filtrar novamente para garantir que só retorne ordens deste usuário
    // (alguns relays podem ignorar o filtro 'authors')
    // IMPORTANTE: Passar pubkey para bloquear status "completed" vindo do Nostr
    final orders = rawOrders
        .map((e) => eventToOrder(e))
        .whereType<Order>()
        .where((order) {
          // Verificar se a ordem realmente pertence ao usuário
          if (order.userPubkey != pubkey) {
            return false;
          }
          return true;
        })
        .map((order) => _applyStatusUpdate(order, statusUpdates, userPrivateKey: _decryptionKey))
        .toList();
    
    return orders;
  }
  
  /// Busca TODOS os eventos de UPDATE de status (kind 30080, 30081)
  /// Inclui: updates de status, conclusões de ordem
  /// CRÍTICO: Busca de TODOS os relays para garantir sincronização
  /// PERFORMANCE: Resultado cacheado por 15s para evitar chamadas redundantes
  Future<Map<String, Map<String, dynamic>>> _fetchAllOrderStatusUpdates() async {
    // PERFORMANCE: Retornar cache se ainda válido (evita 3x chamadas idênticas por sync)
    if (_statusUpdatesCache != null && _statusUpdatesCacheTime != null) {
      final elapsed = DateTime.now().difference(_statusUpdatesCacheTime!).inSeconds;
      if (elapsed < _statusUpdatesCacheTtlSeconds) {
        broLog('📋 _fetchAllOrderStatusUpdates: usando cache (${elapsed}s ago, ${_statusUpdatesCache!.length} updates)');
        return _statusUpdatesCache!;
      }
    }
    
    // CORREÇÃO v1.0.129: Lock de concorrência — se já tem um fetch em andamento,
    // esperar pelo resultado ao invés de criar mais 6 conexões WebSocket
    if (_statusUpdatesFetching != null) {
      broLog('📋 _fetchAllOrderStatusUpdates: aguardando fetch em andamento...');
      return _statusUpdatesFetching!.future;
    }
    _statusUpdatesFetching = Completer<Map<String, Map<String, dynamic>>>();
    
    try {
    final updates = <String, Map<String, dynamic>>{}; // orderId -> latest update
    
    
    // v568: Query ALL relays IN PARALLEL (não mais sequencial). Antes esta
    // operação tomava até 24s (3 relays × 8s) no pior caso, dominando a
    // sincronização do modo provedor. Paralelizando, vai a no máx ~5s.
    final allEvents = <Map<String, dynamic>>[];
    final seenIds = <String>{};
    // v954: since POR RELAY. Cada relay tem o seu, que so avanca quando
    // aquele relay respondeu de verdade (EOSE).
    final fourteenDaysAgo = DateTime.now().subtract(const Duration(days: 14));
    final int sinceInicial =
        (fourteenDaysAgo.millisecondsSinceEpoch / 1000).floor();
    int sinceForRelay(String relay) {
      final last = _statusUpdatesSinceByRelay[relay];
      if (last == null) return sinceInicial;
      return last - _statusUpdatesSinceSlackSec;
    }

    // v810: + fallback relays — o 30081 (comprovante) às vezes só existe em
    // 1 relay; se ele não responder no ciclo, o proof se perde NAQUELE ciclo
    // e o sintoma persiste (mesmo gap do fetchOrderUpdatesForUser v810).
    // v950: UMA busca por relay, nao duas.
    //
    // Antes eram 2 chamadas IDENTICAS em paralelo (a mesma query, com e sem
    // `#t`). O auditor mediu ~3,7 MB por busca nos nossos relays (494 eventos,
    // 40 deles com foto de ~90 KB) -> ~18 MB por ciclo com 7 relays x 2.
    // No celular isso nao termina em 5s, por isso voltava 0 eventos.
    //
    // A busca com `#t` devolve o mesmo que a sem filtro nos nossos relays
    // (verificado pelo auditor). Ficamos com a com `#t`.
    // v954: cada relay devolve (eventos, respondeu). `respondeu` so e true
    // quando o relay mandou EOSE ? falha e timeout NAO contam.
    final _relaysAndFallback = <String>[..._relays, ..._fallbackRelays];
    // v958: nao ha mais mapa para limpar ? cada chamada tem o seu sinal.
    final relayTasks = _relaysAndFallback.map((relay) async {
      // v983 [P1]: relay sem conexao nao paga timeout. Antes, nos.lol /
      // nostr.band / nostr.mom (medidos: 3/3 handshake timeout) cobravam o
      // teto inteiro em TODO ciclo, e o `Future.wait` esperava o mais lento.
      if (_isRelayDead(relay)) {
        return (events: <Map<String, dynamic>>[], respondeu: false);
      }
      final since = sinceForRelay(relay);
      try {
        // v983 [P1]: SEM `.timeout(5s, onTimeout: [])`.
        //
        // O auditor mediu: apexcord entrega 437 eventos em 0,87 s, bro-relay2
        // 411 em 0,85 s, primal 317 em 2,1 s. Com ~1.160 eventos para
        // verificar, o teto de 5 s estourava ANTES de terminar e o
        // `onTimeout` devolvia lista vazia — jogando fora tudo que já tinha
        // chegado. Era o mesmo bug que o v906 corrigiu no
        // `_fetchProviderOrdersRaw`.
        //
        // `_fetchFromRelayWithSinceEose` já encerra sozinho: ociosidade de 3 s
        // (6 s com Tor) ou teto de 8 s (24 s com Tor), e devolve o que
        // recebeu. O `since` continua avançando só com EOSE.
        final r = await _fetchFromRelayWithSinceEose(
          relay,
          kinds: [kindBroAccept, kindBroPaymentProof, kindBroComplete],
          tags: {'#t': [broTag]},
          since: since,
          limit: 500,
        );
        // v959: o EOSE vem no RETORNO desta chamada, nao de um campo.
        return (events: r.events, respondeu: r.eose);
      } catch (_) {
        return (events: <Map<String, dynamic>>[], respondeu: false);
      }
    }).toList();

    final perRelay = await Future.wait(relayTasks);
    // v954: avancar o since SO dos relays que responderam de verdade.
    var relaysOk = 0;
    final nowSec = (DateTime.now().millisecondsSinceEpoch / 1000).floor();
    for (var idx = 0; idx < perRelay.length; idx++) {
      final relayEvents = perRelay[idx].events;
      if (perRelay[idx].respondeu) {
        relaysOk++;
        _statusUpdatesSinceByRelay[_relaysAndFallback[idx]] = nowSec;
      }
      for (final e in relayEvents) {
        final id = e['id'];
        if (id != null && !seenIds.contains(id)) {
          seenIds.add(id);
          allEvents.add(e);
        }
      }
    }

    broLog('📋 _fetchAllOrderStatusUpdates: ${allEvents.length} eventos (parallel relays)');
    
    // v406: CORREÇÃO DEFINITIVA — Acumular dados de comprovante de TODOS os eventos
    // ANTES de processar, para que proof nunca se perca por ordem de processamento.
    // Relays retornam eventos do mais novo ao mais antigo. Se o evento mais novo
    // (kind 30080, completed, sem proof) é processado primeiro, o mais antigo
    // (kind 30081, com proof) era IGNORADO pelo guard de timestamp.
    // O acumulador garante que proof é preservado independente da ordem.
    final proofAccumulator = <String, Map<String, dynamic>>{};
    for (final event in allEvents) {
      try {
        final content = event['parsedContent'] ?? jsonDecode(event['content']);
        final orderId = content['orderId'] as String?;
        if (orderId == null) continue;
        final proofImage = content['proofImage'] as String?;
        final proofImageNip44 = content['proofImage_nip44'] as String?;
        final providerInvoice = content['providerInvoice'] as String?;
        if (proofImage != null || proofImageNip44 != null || providerInvoice != null) {
          // Guardar apenas o PRIMEIRO (mais completo) conjunto de proof encontrado
          if (!proofAccumulator.containsKey(orderId)) {
            proofAccumulator[orderId] = {
              'proofImage': proofImage,
              'proofImage_nip44': proofImageNip44,
              'encryption': content['encryption'] as String?,
              'providerInvoice': providerInvoice,
              'eventAuthorPubkey': event['pubkey'] as String?,
              'completedAt': content['completedAt'] as String?,
            };
          }
        }
      } catch (_) {}
    }
    
    // Processar todos os eventos coletados
    for (final event in allEvents) {
          try {
            final content = event['parsedContent'] ?? jsonDecode(event['content']);
            final eventType = content['type'] as String?;
            final eventKind = event['kind'] as int?;
            
            // Processar eventos de accept, update, complete OU resolução de disputa
            // CORREÇÃO v1.0.129: Incluir bro_dispute_resolution para que as partes
            // envolvidas recebam a atualização de status da resolução do mediador
            if (eventType != 'bro_accept' && 
                eventType != 'bro_order_update' && 
                eventType != 'bro_complete' &&
                eventType != 'bro_dispute_resolution') continue;
            
            // CORREÇÃO v348: Ignorar eventos de reembolso do admin
            // bro_admin_reimbursement NÃO é status update — é invoice de cobrança
            if (eventType == 'bro_admin_reimbursement') continue;
            
            final orderId = content['orderId'] as String?;
            if (orderId == null) continue;
            
            // CORREÇÃO v1.0.129: Para eventos de resolução de disputa,
            // o pubkey do evento é do mediador, não do provedor/usuário.
            // SEGURANÇA: Validar que o pubkey é do admin autorizado.
            if (eventType == 'bro_dispute_resolution') {
              // SEGURANÇA: Apenas o admin pode resolver disputas
              final eventPubkey = event['pubkey'] as String?;
              // vSEC: FAIL-CLOSED — sem adminPubkey no build, rejeitar TUDO
              // (antes o guard virava no-op: qualquer pubkey resolvia disputa)
              if (AppConfig.adminPubkey.isEmpty) {
                broLog('🚨 [SECURITY] adminPubkey NÃO configurado — rejeitando TODAS as resoluções de disputa');
                continue;
              }
              if (eventPubkey == null ||
                  eventPubkey != AppConfig.adminPubkey) {
                broLog('⚠️ REJEITADO: bro_dispute_resolution de pubkey não-admin ${eventPubkey?.substring(0, 8)}');
                continue;
              }
              
              // Extrair status da resolução
              final resolutionStatus = content['status'] as String?;
              if (resolutionStatus == null) continue;
              
              final createdAt = event['created_at'] as int? ?? 0;
              final existingUpdate = updates[orderId];
              final existingCreatedAt = existingUpdate?['created_at'] as int? ?? 0;
              
              if (existingUpdate == null || createdAt >= existingCreatedAt) {
                final providerId = content['providerId'] as String?;
                updates[orderId] = {
                  'orderId': orderId,
                  'status': resolutionStatus,
                  'providerId': providerId,
                  'eventAuthorPubkey': event['pubkey'] as String?,
                  'created_at': createdAt,
                  // v893: desfecho da mediação. A UI usa para mostrar
                  // "Resolvida por mediação — a favor do usuário/provedor"
                  // em vez do rótulo genérico do status.
                  if (content['resolution'] is String)
                    'resolution': content['resolution'],
                  if (content['resolutionOutcome'] is String)
                    'resolutionOutcome': content['resolutionOutcome'],
                };
              }
              continue;
            }
            
            // SEGURANÇA: Validar papel do pubkey do evento
            // Após verificação de assinatura (em _fetchFromRelayWithSince),
            // sabemos que event.pubkey é autêntico. Agora validamos o papel:
            // - bro_accept: pubkey deve ser o providerId (quem aceita)
            // - bro_complete: pubkey deve ser o providerId (quem completa)
            // - bro_order_update: pubkey deve ser providerId OU userPubkey
            final eventPubkey = event['pubkey'] as String?;
            final contentProviderId = content['providerId'] as String?;
            final contentUserPubkey = content['userPubkey'] as String?;
            
            if (eventType == 'bro_accept' || eventType == 'bro_complete') {
              // Apenas o provedor pode aceitar/completar
              if (contentProviderId != null && eventPubkey != null && 
                  eventPubkey != contentProviderId) {
                broLog('⚠️ REJEITADO: ${eventType} de pubkey=${ eventPubkey.substring(0, 8)} mas providerId=${contentProviderId.substring(0, 8)}');
                continue;
              }
            }
            
            // SEGURANÇA: Para status 'disputed', validar que o autor é parte da ordem
            // Apenas userPubkey ou providerId podem abrir disputa
            final contentStatus = content['status'] as String?;
            if (contentStatus == 'disputed' && eventType == 'bro_order_update') {
              final isAuthorUser = contentUserPubkey != null && eventPubkey == contentUserPubkey;
              final isAuthorProvider = contentProviderId != null && eventPubkey == contentProviderId;
              if (!isAuthorUser && !isAuthorProvider) {
                broLog('⚠️ REJEITADO: disputed de pubkey não autorizado ${eventPubkey?.substring(0, 8)}');
                continue;
              }
            }
            
            final createdAt = event['created_at'] as int? ?? 0;
            
            // SEGURANÇA: Rejeitar eventos com timestamp no futuro (clock skew attack)
            final eventTime = DateTime.fromMillisecondsSinceEpoch(createdAt * 1000);
            final now = DateTime.now();
            if (eventTime.isAfter(now.add(const Duration(minutes: 15)))) {
              broLog('⚠️ REJEITADO: evento com timestamp no futuro: $eventTime');
              continue;
            }
            
            // Manter apenas o update mais recente para cada ordem
            final existingUpdate = updates[orderId];
            final existingCreatedAt = existingUpdate?['created_at'] as int? ?? 0;
            
            // CORREÇÃO: Usar >= para timestamps iguais, permitindo que status mais avançado vença
            // Antes usava > (estritamente maior), o que fazia o primeiro evento processado ganhar
            // em caso de empate, mesmo que tivesse status menos avançado
            // CORREÇÃO CRÍTICA: 'cancelled' SEMPRE vence independente de timestamp
            final isCancel = (content['status'] as String?) == 'cancelled';
            final existingIsCancelled = existingUpdate?['status'] == 'cancelled';
            
            // Se existente já é cancelled, NADA pode sobrescrever
            if (existingIsCancelled) continue;
            
            if (existingUpdate == null || isCancel || createdAt >= existingCreatedAt) {
              // v438: bro_billcode_encrypted — only carries billCode_nip44, doesn't change status.
              // Merge into existing update (or create a skeleton) so provider gets the encrypted billCode.
              if (eventType == 'bro_billcode_encrypted') {
                final billCodeNip44 = content['billCode_nip44'] as String?;
                if (billCodeNip44 != null && billCodeNip44.isNotEmpty) {
                  final prev = updates[orderId];
                  if (prev != null) {
                    // v1010 (D3): guarda por remetente — o último a chegar não
                    // apaga o candidato do comprador.
                    final atualizado = registrarCandidatoDeCodigo(
                        prev, billCodeNip44, event['pubkey'] as String?);
                    prev['billCodeCandidates'] = atualizado['billCodeCandidates'];
                    prev['billCode_nip44'] = billCodeNip44;
                    prev['billCode_encryption'] = 'nip44v2';
                    prev['billCode_senderPubkey'] = event['pubkey'] as String?;
                  } else {
                    updates[orderId] = {
                      'orderId': orderId,
                      'status': null, // no status change
                      'billCode_nip44': billCodeNip44,
                      'billCode_encryption': 'nip44v2',
                      'billCode_senderPubkey': event['pubkey'] as String?,
                      'billCodeCandidates': {
                        (event['pubkey'] as String? ?? '').toLowerCase():
                            billCodeNip44,
                      },
                      'created_at': createdAt,
                    };
                  }
                }
                continue; // don't process as normal status update
              }

              // Determinar status baseado no tipo de evento
              String? status = content['status'] as String?;
              if (eventType == 'bro_accept' || eventKind == kindBroAccept) {
                status = 'accepted';
              } else if (eventType == 'bro_complete' || eventKind == kindBroComplete) {
                // SEGURANÇA: bro_complete SEMPRE resulta em 'awaiting_confirmation'
                // O provedor NÃO pode completar unilateralmente — o usuário deve confirmar manualmente
                // Isso evita que um provedor malicioso marque ordens como completed sem o pagamento real
                status = 'awaiting_confirmation'; // Bro pagou, aguardando confirmação do usuário
              }
              
              // PROTEÇÃO: Não regredir status mais avançado
              // CORREÇÃO CRÍTICA: 'cancelled' é estado TERMINAL - não pode ser sobrescrito
              // por nenhum outro status (exceto 'disputed')
              final existingStatus = existingUpdate?['status'] as String?;
              if (existingStatus != null) {
                // Se já está cancelado, NUNCA sobrescrever
                if (existingStatus == 'cancelled') {
                  continue;
                }
                // Se novo status é cancelled, SEMPRE sobrescrever (cancelamento é ação explícita)
                // (não entra aqui, cai no update abaixo)
                
                // Progressão linear — usar lista COMPLETA de status
                // CORREÇÃO v1.0.129: Lista incompleta causava bypass do guard
                const statusOrder = ['draft', 'pending', 'payment_received', 'accepted', 'processing', 'awaiting_confirmation', 'completed', 'liquidated'];
                final existingIdx = statusOrder.indexOf(existingStatus);
                final newIdx = statusOrder.indexOf(status ?? 'pending');
                if (existingIdx >= 0 && newIdx >= 0 && newIdx < existingIdx) {
                  continue;
                }
              }
              
              // IMPORTANTE: Incluir proofImage do comprovante para o usuário ver
              // Se criptografado com NIP-44, incluir versão encriptada para descriptografia posterior
              final proofImage = content['proofImage'] as String?;
              final proofImageNip44 = content['proofImage_nip44'] as String?;
              final encryption = content['encryption'] as String?;
              
              // NOVO: Incluir providerInvoice para pagamento automático
              final providerInvoice = content['providerInvoice'] as String?;

              // v438: billCode encriptado via NIP-44 (post-acceptance)
              final billCodeNip44 = content['billCode_nip44'] as String?;
              
              // providerId pode vir do content ou do pubkey do evento (para accepts)
              final providerId = _providerIdDoEvento(content, event);
              
              // IMPORTANTE: Guardar quem publicou o evento para verificar se foi o próprio usuário
              final eventAuthorPubkey = event['pubkey'] as String?;
              
              // v406: Usar proofAccumulator como fallback DEFINITIVO para proof data
              // Isso garante que proof NUNCA se perde por ordem de processamento de eventos
              final previousUpdate = updates[orderId];
              final accum = proofAccumulator[orderId];
              // v1010 (D3): candidatos de código por remetente (o último não
              // apaga o do comprador).
              final candidatosCodigo = <String, String>{
                ...?((previousUpdate?['billCodeCandidates'] as Map?)?.map(
                    (k, v) => MapEntry(k.toString(), v.toString()))),
              };
              if (billCodeNip44 != null && billCodeNip44.isNotEmpty) {
                final s = (eventAuthorPubkey ?? '').toLowerCase();
                if (RegExp(r'^[0-9a-f]{64}$').hasMatch(s)) {
                  candidatosCodigo[s] = billCodeNip44;
                }
              }
              updates[orderId] = {
                'orderId': orderId,
                'status': status,
                'providerId': providerId ?? previousUpdate?['providerId'] ?? accum?['providerId'],
                'eventAuthorPubkey': eventAuthorPubkey ?? previousUpdate?['eventAuthorPubkey'] ?? accum?['eventAuthorPubkey'],
                'proofImage': proofImage ?? previousUpdate?['proofImage'] ?? accum?['proofImage'],
                'proofImage_nip44': proofImageNip44 ?? previousUpdate?['proofImage_nip44'] ?? accum?['proofImage_nip44'],
                'encryption': encryption ?? previousUpdate?['encryption'] ?? accum?['encryption'],
                'providerInvoice': providerInvoice ?? previousUpdate?['providerInvoice'] ?? accum?['providerInvoice'],
                'completedAt': content['completedAt'] ?? previousUpdate?['completedAt'] ?? accum?['completedAt'],
                'billCode_nip44': billCodeNip44 ?? previousUpdate?['billCode_nip44'] ?? accum?['billCode_nip44'],
                if (candidatosCodigo.isNotEmpty) 'billCodeCandidates': candidatosCodigo,
                // v718: o autor DA PROVA — explícito. O update mais novo pode
                // ser um republish sem prova de OUTRO autor; sem este campo o
                // providerId ficava poluído (caso 58ebf198: prova de 95a800b7
                // + autor de update tardio c4bc52b5 → tela e pagamento errados).
                'proofAuthorPubkey': accum?['eventAuthorPubkey'] ?? previousUpdate?['proofAuthorPubkey'],
                'created_at': createdAt,
              };
            }
          } catch (e) {
            // Ignorar eventos mal formatados
          }
        }
    
    broLog('📋 _fetchAllOrderStatusUpdates: ${updates.length} ordens com updates');
    
    // v983 [P1]: MESCLAR no acumulado da sessão, não substituir.
    //
    // Com o `since` avançando de verdade, `updates` traz só a janela recente.
    // Substituir o cache (como antes) faria o status das ordens mais antigas
    // desaparecer — ordem `completed` de ontem voltaria a `pending`.
    final acumulado = mergeAccumulatedForV983(updates);
    broLog('📋 v983: acumulado com ${acumulado.length} ordens '
        '(${updates.length} neste ciclo)');

    // PERFORMANCE: Salvar no cache para evitar chamadas redundantes
    _statusUpdatesCache = acumulado;
    _statusUpdatesCacheTime = DateTime.now();
    // v954: o since ja foi avancado POR RELAY no laco acima.
    if (relaysOk == 0) {
      broLog('[v954] nenhum relay entregou EOSE ? since NAO avanca');
    }
    
    // Completar o lock para liberar chamadores concorrentes
    if (_statusUpdatesFetching != null && !_statusUpdatesFetching!.isCompleted) {
      _statusUpdatesFetching!.complete(acumulado);
    }
    _statusUpdatesFetching = null;
    
    return acumulado;
    } catch (e) {
      // Em caso de erro, liberar o lock e retornar cache ou vazio
      final fallback = _statusUpdatesCache ?? <String, Map<String, dynamic>>{};
      if (_statusUpdatesFetching != null && !_statusUpdatesFetching!.isCompleted) {
        _statusUpdatesFetching!.complete(fallback);
      }
      _statusUpdatesFetching = null;
      return fallback;
    }
  }
  
  /// Aplica o status mais recente de um update a uma ordem
  /// Aplica updates de status do Nostr a uma ordem
  /// [userPrivateKey]: Se fornecido, descriptografa proofImage NIP-44
  /// v1004: hook de teste para [_applyStatusUpdate].
  @visibleForTesting
  Order debugApplyStatusUpdateForV1004(
          Order order, Map<String, Map<String, dynamic>> statusUpdates,
          {String? userPrivateKey}) =>
      _applyStatusUpdate(order, statusUpdates, userPrivateKey: userPrivateKey);

  Order _applyStatusUpdate(Order order, Map<String, Map<String, dynamic>> statusUpdates, {String? userPrivateKey}) {
    final update = statusUpdates[order.id];
    if (update == null) return order;
    
    final newStatus = update['status'] as String?;
    final updateProviderId = update['providerId'] as String?;
    var proofImage = update['proofImage'] as String?;
    final proofImageNip44 = update['proofImage_nip44'] as String?;
    final encryption = update['encryption'] as String?;
    final completedAt = update['completedAt'] as String?;
    // v714: providerId SÓ troca por prova de trabalho (comprovante anexado).
    // Aceites/updates tardios não roubam mais a referência (caso 58ebf198:
    // o iPhone da Carol apareceu como "provedora" da ordem que outro provedor
    // pagou). Quem comprovou = quem recebe (regra v713) — a exibição segue a
    // mesma verdade.
    String? resolveProviderId() {
      // v718: o autor DA PROVA manda — explícito do mapa de updates (o evento
      // mais novo pode ser republish de outro autor; o acumulador guarda
      // quem publicou o comprovante de verdade).
      final proofAuthor = update['proofAuthorPubkey'] as String?;
      if (proofAuthor != null && proofAuthor.isNotEmpty) return proofAuthor;
      final hasProof = (update['proofImage'] != null && (update['proofImage'] as String).isNotEmpty) ||
          (update['proofImage_nip44'] != null && (update['proofImage_nip44'] as String).isNotEmpty);
      if (hasProof) {
        // autor ASSINANTE do evento com comprovante = provedor real (a
        // assinatura não mente; o campo content poderia ser forjado)
        final author = update['eventAuthorPubkey'] as String?;
        if (author != null && author.isNotEmpty) return author;
        if (updateProviderId != null && updateProviderId.isNotEmpty) return updateProviderId;
      }
      if (order.providerId == null || order.providerId!.isEmpty) {
        return updateProviderId; // primeiro preenchimento (aceite)
      }
      return order.providerId; // já definido: não troca por update tardio
    }
    final providerId = resolveProviderId();
    if (providerId != null && order.providerId != null &&
        providerId != order.providerId) {
    }
    final eventCreatedAt = update['created_at'] as int?; // Nostr event timestamp (Unix seconds)
    final providerInvoice = update['providerInvoice'] as String?; // CRÍTICO: Invoice do provedor
    
    // NIP-44: Descriptografar proofImage se criptografado
    //
    // v983 [CPU]: cache por (ordem, texto cifrado) + trava de destinatario.
    //
    // O auditor mediu 171 descriptografias/h contra 1/h no v982, e 86
    // falhas/h. Cada NIP-44 custa ~90 ms no isolate da UI. As falhas eram
    // ordens onde EU nao sou o destinatario: o ciphertext e NIP-44 entre
    // comprador e provedor, e tentar decifrar com a minha chave sempre falha.
    if (proofImageNip44 != null && proofImageNip44.isNotEmpty &&
        encryption == 'nip44v2' && userPrivateKey != null) {
      final senderPubkey = update['eventAuthorPubkey'] as String? ?? providerId;
      // So tento se sou parte da ordem (comprador ou provedor).
      final meuPubkey = Keychain(userPrivateKey).public;
      final souParte = order.userPubkey == meuPubkey ||
          order.providerId == meuPubkey ||
          senderPubkey == meuPubkey;
      if (senderPubkey != null && souParte) {
        // v983 [MEM]: hash do ciphertext na chave (a chave crua tinha
        // ~90 KB x 200 entradas).
        final cacheKey = '${order.id}|${proofImageNip44.hashCode}';
        final doCache = _proofDecryptCache[cacheKey];
        if (doCache != null) {
          proofImage = doCache.isEmpty ? null : doCache;
        } else {
          try {
            proofImage =
                _nip44.decryptBetween(proofImageNip44, userPrivateKey, senderPubkey);
            broLog('\u{1F513} proofImage descriptografado com NIP-44');
            _proofDecryptCache[cacheKey] = proofImage ?? '';
            if (_proofDecryptCache.length > 200) {
              _proofDecryptCache.remove(_proofDecryptCache.keys.first);
            }
          } catch (e) {
            // Fallback: se o usuario atual e o autor do evento (provedor),
            // usar o userPubkey da ordem como contraparte para ECDH
            if (order.userPubkey != null && order.userPubkey!.isNotEmpty) {
              try {
                proofImage = _nip44.decryptBetween(
                    proofImageNip44, userPrivateKey, order.userPubkey!);
                broLog('\u{1F513} proofImage descriptografado com NIP-44 (via order.userPubkey)');
                _proofDecryptCache[cacheKey] = proofImage ?? '';
              } catch (e2) {
                broLog('\u26A0\uFE0F Falha ao descriptografar proofImage (ambas tentativas): $e / $e2');
                proofImage = null;
                // Guardar o fracasso: nao tentar de novo a cada ciclo.
                _proofDecryptCache[cacheKey] = '';
              }
            } else {
              broLog('\u26A0\uFE0F Falha ao descriptografar proofImage: $e');
              proofImage = null;
              _proofDecryptCache[cacheKey] = '';
            }
          }
        }
      }
    }

    // Se proofImage é o marcador de criptografia, não usar como imagem
    if (proofImage != null && proofImage.startsWith('[encrypted:')) {
      proofImage = null;
    }

    // v438: Descriptografar billCode NIP-44 (enviado pelo buyer post-acceptance)
    String? decryptedBillCode;
    final billCodeNip44 = update['billCode_nip44'] as String?;
    final billCodeEncryption = update['billCode_encryption'] as String?;
    // v1004: código de quem não é o comprador conhecido não entra (mesma
    // regra de OrderProvider.codigoDeOutraPessoa) — qualquer chave cifra um
    // "código" para o provedor e trocaria a conta que ele vai pagar.
    // v1010 (D3): com candidatos por remetente, o do comprador é preferido
    // mesmo que um estranho tenha publicado depois.
    final remetenteDoCodigo = update['billCode_senderPubkey'] as String?;
    final donoDaOrdem = order.userPubkey ?? '';
    String? euMesmo;
    try {
      if (userPrivateKey != null) euMesmo = Keychain(userPrivateKey).public;
    } catch (_) {}
    final codigoDeOutro = RegExp(r'^[0-9a-f]{64}$').hasMatch(donoDaOrdem) &&
        donoDaOrdem != euMesmo &&
        remetenteDoCodigo != null &&
        remetenteDoCodigo.isNotEmpty &&
        remetenteDoCodigo != donoDaOrdem;
    if (codigoDeOutro) {
      broLog('🛡️ v1004: código de ${remetenteDoCodigo.substring(0, 8)} ignorado em ${order.id.substring(0, 8)} — não é o comprador');
    }
    final escolhido = escolherCodigoDoComprador(update, donoDaOrdem);
    final blobParaDecifrar = escolhido?.blob ?? billCodeNip44;
    final remetenteParaDecifrar = escolhido?.sender ?? remetenteDoCodigo;
    final escolhidoEhDoComprador = escolhido != null &&
        RegExp(r'^[0-9a-f]{64}$').hasMatch(donoDaOrdem) &&
        escolhido.sender == donoDaOrdem.toLowerCase();
    if ((!codigoDeOutro || escolhidoEhDoComprador) &&
        blobParaDecifrar != null &&
        blobParaDecifrar.isNotEmpty &&
        userPrivateKey != null) {
      final senderPubkey = remetenteParaDecifrar ?? order.userPubkey;
      if (senderPubkey != null && senderPubkey.isNotEmpty) {
        try {
          decryptedBillCode = _nip44.decryptBetween(blobParaDecifrar, userPrivateKey, senderPubkey);
          broLog('🔐 billCode descriptografado via NIP-44 para ordem ${order.id.substring(0, 8)}');
        } catch (e) {
          broLog('⚠️ Falha ao descriptografar billCode NIP-44: $e');
        }
      }
    }
    
    // NOTA: Não bloqueamos mais "completed" do provedor porque:
    // 1. O pagamento ao provedor só acontece via invoice Lightning que ele gera
    // 2. O pagamento da taxa só acontece quando o USUÁRIO confirma localmente
    // 3. O provedor marcar "completed" não causa dano financeiro
    // 4. Bloquear causa problemas de sincronização entre dispositivos
    
    // v448: Aplicar metadata SEMPRE que houver update, mesmo se status não mudou.
    // CORREÇÃO: Antes, se newStatus == order.status (ex: ambos 'awaiting_confirmation'),
    // o bloco de metadata era pulado inteiramente — proofImage, providerInvoice e
    // receipt_submitted_at nunca eram aplicados. Isso causava timer travado, comprovante
    // não aparecendo e confirmação falhando.
    if (newStatus != null) {
      
      // CORREÇÃO v1.0.129: NUNCA regredir status
      // Se o status atual é mais avançado que o novo, manter o atual
      // Mas ainda atualizar metadata (proofImage, etc)
      final isProgression = _isStatusProgression(newStatus, order.status);
      final statusToApply = isProgression ? newStatus : order.status;
      
      // Mesclar metadata existente com novos dados do comprovante
      final updatedMetadata = Map<String, dynamic>.from(order.metadata ?? {});
      if (proofImage != null && proofImage.isNotEmpty) {
        updatedMetadata['proofImage'] = proofImage;
        updatedMetadata['paymentProof'] = proofImage; // Compatibilidade
      }
      // Preservar dados NIP-44 para re-descriptografia futura
      if (proofImageNip44 != null && proofImageNip44.isNotEmpty) {
        updatedMetadata['proofImage_nip44'] = proofImageNip44;
        // v718: autor DA PROVA (não o do update tardio) — era a fonte da
        // poluição c4bc52b5 no caso 58ebf198
        updatedMetadata['proofImage_senderPubkey'] = update['proofAuthorPubkey'] as String?
            ?? update['eventAuthorPubkey'] as String? ?? providerId;
      }
      if (completedAt != null) {
        updatedMetadata['proofReceivedAt'] = completedAt;
        updatedMetadata['receipt_submitted_at'] = completedAt; // Compatibilidade com auto-liquidação
      } else if (eventCreatedAt != null && eventCreatedAt > 0) {
        // v504: Fallback to Nostr event's created_at when completedAt is missing
        // This is the actual time the proof event was published, NOT discovery time
        final eventTime = DateTime.fromMillisecondsSinceEpoch(eventCreatedAt * 1000).toIso8601String();
        updatedMetadata['proofReceivedAt'] ??= eventTime;
        updatedMetadata['receipt_submitted_at'] ??= eventTime;
      }
      // CRÍTICO: Incluir providerInvoice para pagamento automático
      if (providerInvoice != null && providerInvoice.isNotEmpty) {
        updatedMetadata['providerInvoice'] = providerInvoice;
      }
      // v438: Preservar billCode NIP-44 para re-descriptografia futura
      // v1010 (D3): guarda o candidato escolhido (o do comprador, se houver).
      if (blobParaDecifrar != null && blobParaDecifrar.isNotEmpty) {
        updatedMetadata['billCode_nip44'] = blobParaDecifrar;
        updatedMetadata['billCode_senderPubkey'] =
            remetenteParaDecifrar ?? update['billCode_senderPubkey'] as String? ?? order.userPubkey;
      }
      
      return Order(
        id: order.id,
        eventId: order.eventId,
        userPubkey: order.userPubkey,
        billType: order.billType,
        billCode: decryptedBillCode ?? order.billCode, // v438: prefer NIP-44 decrypted over plaintext
        amount: order.amount,
        btcAmount: order.btcAmount,
        btcPrice: order.btcPrice,
        providerFee: order.providerFee,
        platformFee: order.platformFee,
        total: order.total,
        status: statusToApply,
        providerId: providerId ?? order.providerId,
        createdAt: order.createdAt,
        metadata: updatedMetadata, // IMPORTANTE: Incluir metadata com proofImage!
      );
    }
    
    // v438: Even if no status change, apply decrypted billCode if available
    if (decryptedBillCode != null && decryptedBillCode.isNotEmpty) {
      final updatedMetadata = Map<String, dynamic>.from(order.metadata ?? {});
      if (blobParaDecifrar != null) {
        updatedMetadata['billCode_nip44'] = blobParaDecifrar;
        updatedMetadata['billCode_senderPubkey'] =
            remetenteParaDecifrar ?? update['billCode_senderPubkey'] as String? ?? order.userPubkey;
      }
      return Order(
        id: order.id,
        eventId: order.eventId,
        userPubkey: order.userPubkey,
        billType: order.billType,
        billCode: decryptedBillCode,
        amount: order.amount,
        btcAmount: order.btcAmount,
        btcPrice: order.btcPrice,
        providerFee: order.providerFee,
        platformFee: order.platformFee,
        total: order.total,
        status: order.status,
        providerId: providerId ?? order.providerId,
        createdAt: order.createdAt,
        metadata: updatedMetadata,
      );
    }
    
    return order;
  }

  /// Busca ordens pendentes (raw) - todas as ordens disponíveis para Bros
  /// CRÍTICO: Busca em TODOS os relays para garantir sincronização entre dispositivos
  Future<List<Map<String, dynamic>>> _fetchPendingOrdersRaw() async {
    final orders = <Map<String, dynamic>>[];
    final seenIds = <String>{};

    
    // IMPORTANTE: Buscar ordens dos últimos 45 dias (aumentado de 14)
    // Isso garante que ordens mais antigas ainda disponíveis sejam encontradas
    // Ordens de PIX/Boleto podem demorar para serem aceitas em períodos de baixa atividade
    final fourteenDaysAgo = DateTime.now().subtract(const Duration(days: 14));
    final sinceTimestamp = (fourteenDaysAgo.millisecondsSinceEpoch / 1000).floor();

    // ESTRATÉGIA: Buscar por KIND diretamente (mais confiável que tags)
    // Buscar de TODOS os relays em paralelo para maior velocidade
    final futures = <Future<List<Map<String, dynamic>>>>[];
    
    for (final relay in _relays) {
      futures.add(_fetchPendingFromRelay(relay, sinceTimestamp));
    }
    
    // Aguardar todas as buscas em paralelo
    final results = await Future.wait(futures, eagerError: false);
    
    // Processar resultados
    int successfulRelays = 0;
    for (int i = 0; i < results.length; i++) {
      final relayOrders = results[i];
      
      if (relayOrders.isNotEmpty) successfulRelays++;
      for (final order in relayOrders) {
        final id = order['id'];
        if (!seenIds.contains(id)) {
          seenIds.add(id);
          orders.add(order);
        }
      }
    }
    
    // v259: Se NENHUM relay principal retornou dados, tentar fallback relays
    if (orders.isEmpty && successfulRelays == 0) {
      broLog('⚠️ fetchPendingOrdersRaw: 0 relays principais responderam, tentando fallback...');
      final fallbackFutures = _fallbackRelays.map(
        (relay) => _fetchPendingFromRelay(relay, sinceTimestamp)
      ).toList();
      final fallbackResults = await Future.wait(fallbackFutures, eagerError: false);
      for (final relayOrders in fallbackResults) {
        for (final order in relayOrders) {
          final id = order['id'];
          if (!seenIds.contains(id)) {
            seenIds.add(id);
            orders.add(order);
          }
        }
      }
      if (orders.isNotEmpty) {
        broLog('✅ Fallback relays retornaram ${orders.length} ordens!');
      }
    }
    
    return orders;
  }
  
  /// Helper: Busca ordens pendentes de um relay específico
  /// ROBUSTO: Retorna lista vazia em caso de QUALQUER erro (timeout, conexão, etc)
  /// CRÍTICO: Usa tag #t: ['bro-order'] para filtrar apenas eventos do app BRO
  /// (kind 30078 é usado por muitos apps, sem a tag retorna eventos irrelevantes)
  Future<List<Map<String, dynamic>>> _fetchPendingFromRelay(String relay, int sinceTimestamp) async {
    final orders = <Map<String, dynamic>>[];
    
    try {
      // CRÍTICO: Buscar por KIND 30078 COM tag 'bro-order' para filtrar apenas ordens BRO
      // Sem esta tag, o relay retorna eventos de outros apps (double-ratchet, drss, etc)
      // e as ordens BRO ficam "enterradas" no limit de 200
      final relayOrders = await _fetchFromRelayWithSince(
        relay,
        kinds: [kindBroOrder],
        tags: {'#t': [broTag]}, // CRÍTICO: Filtra apenas ordens do app BRO
        since: sinceTimestamp,
        limit: 200, // Aumentado para pegar mais ordens
      ).timeout(
        const Duration(seconds: 8),
        onTimeout: () {
          return <Map<String, dynamic>>[];
        },
      );
      
      
      broLog('📡 Relay $relay: ${relayOrders.length} eventos kind 30078 retornados');
      
      for (final order in relayOrders) {
        // Verificar se é ordem do Bro app (verificando content)
        try {
          final content = order['parsedContent'] ?? jsonDecode(order['content'] ?? '{}');
          if (content['type'] == 'bro_order') {
            orders.add(order);
          }
        } catch (_) {}
      }
      broLog('📡 Relay $relay: ${orders.length} ordens bro_order válidas');
    } catch (e) {
      broLog('❌ Relay $relay erro: $e');
    }
    
    return orders;
  }

  /// Busca ordens de um usuário (raw)
  Future<List<Map<String, dynamic>>> _fetchUserOrdersRaw(String pubkey) async {
    final orders = <Map<String, dynamic>>[];
    final seenIds = <String>{};

    // v620: Consulta TODOS os relays em paralelo e mescla (sem early-exit).
    // Antes (v390) parávamos no primeiro relay com dados, o que perdia ordens
    // que só existiam em nos.lol/primal quando damus respondia primeiro
    // (ex.: restore em novo aparelho mostrava histórico incompleto).
    // Mesmo padrão já usado em _fetchPendingOrdersRaw / _fetchProviderOrdersRaw.
    final futures = _relays.map((relay) async {
      try {
        return await _fetchUserOrdersFromRelay(relay, pubkey);
      } catch (_) {
        return <Map<String, dynamic>>[];
      }
    }).toList();

    final results = await Future.wait(futures, eagerError: false);
    for (final relayOrders in results) {
      for (final order in relayOrders) {
        final id = order['id'];
        if (id != null && !seenIds.contains(id)) {
          seenIds.add(id);
          orders.add(order);
        }
      }
    }

    return orders;
  }
  
  /// Helper: Busca ordens de um usuário de um relay específico
  /// ROBUSTO: Retorna lista vazia em caso de QUALQUER erro
  Future<List<Map<String, dynamic>>> _fetchUserOrdersFromRelay(String relay, String pubkey) async {
    final orders = <Map<String, dynamic>>[];
    final seenIds = <String>{};

    try {
      // v801: PAGINAÇÃO por janelas de created_at. A query antiga (limit 100,
      // sem since/until) perdia histórico quando o usuário tinha >100 ordens
      // ou o relay podou eventos antigos — era a causa do "sumiço" da aba
      // Minhas após pm clear (recuperação via relay só trazia as 100 mais
      // recentes). Agora paginamos do presente pro passado em janelas de 90
      // dias (limit 100 por janela) até esgotar ou atingir o teto de 10
      // janelas (~2.5 anos de histórico).
      DateTime? windowUntil; // null = presente
      const windowDays = 90;
      const maxWindows = 10;

      for (int w = 0; w < maxWindows; w++) {
        final untilSecs = windowUntil != null ? windowUntil.millisecondsSinceEpoch ~/ 1000 : null;

        final relayOrders = await _fetchFromRelayWithSince(
          relay,
          kinds: [kindBroOrder],
          authors: [pubkey],
          limit: 100,
          since: null,
          untilOverride: untilSecs,
        ).timeout(
          const Duration(seconds: 8),
          onTimeout: () {
            return <Map<String, dynamic>>[];
          },
        );

        int newInWindow = 0;
        int oldestCreatedAt = 0;
        for (final order in relayOrders) {
          // Verificar se é ordem do Bro app
          try {
            final content = order['parsedContent'] ?? jsonDecode(order['content'] ?? '{}');
            if (content['type'] == 'bro_order') {
              final id = order['id'];
              if (id != null && !seenIds.contains(id)) {
                seenIds.add(id);
                orders.add(order);
                newInWindow++;
              }
              final ca = (order['created_at'] as num?)?.toInt() ?? 0;
              if (ca > 0 && (oldestCreatedAt == 0 || ca < oldestCreatedAt)) {
                oldestCreatedAt = ca;
              }
            }
          } catch (_) {}
        }

        // Página cheia → pode haver mais no passado; página vazia/curta → fim.
        if (relayOrders.length < 100 || oldestCreatedAt == 0) break;
        windowUntil = DateTime.fromMillisecondsSinceEpoch((oldestCreatedAt - 1) * 1000);
        if (DateTime.now().difference(windowUntil).inDays > windowDays * maxWindows) break;
      }
    } catch (e) {
    }

    return orders;
  }

  /// Busca eventos de aceitação e comprovante direcionados a um usuário
  /// Isso permite que o usuário veja quando um Bro aceitou sua ordem ou enviou comprovante
  /// PERFORMANCE: Busca em todos os relays EM PARALELO
  /// [idsResolvidosParaD] = ordens terminais com comprovante guardado. Elas
  /// saem do `#d` do complete e do aceite (v983 [F2a]) — o `#r` continua
  /// com todos.
  Future<Map<String, Map<String, dynamic>>> fetchOrderUpdatesForUser(
    String userPubkey, {
    List<String>? orderIds,
    Set<String>? idsResolvidosParaD,
  }) async {
    // v983 [F2]: tempo por fase (a rajada de ~6 s na thread da tela).
    final swTotal = Stopwatch()..start();
    final updates = <String, Map<String, dynamic>>{}; // orderId -> latest update
    
    // PERFORMANCE v1.0.129+218: Se não há ordens ativas para buscar, retornar vazio
    // Isso evita abrir 12 conexões WebSocket desnecessárias
    if (orderIds != null && orderIds.isEmpty) {
      broLog('🔍 fetchOrderUpdatesForUser: 0 ordens ativas, pulando fetch');
      return updates;
    }
    
    // Converter para Set para filtragem O(1) no processamento
    final activeOrderIdSet = orderIds?.toSet();

    // v507: seenIds moved outside loop for cross-relay deduplication
    final allEvents = <Map<String, dynamic>>[];
    final seenIds = <String>{};
    
    // v806: PARALELO em TODOS os relays (mesmo modelo do _fetchAllOrderStatusUpdates
    // v568). Antes: _relays.take(3) SEQUENCIAL — o evento 30081 (comprovante) num
    // relay fora do take(3) ou num relay lento atrasava o status do comprador em
    // dezenas de segundos ("bro encontrado" que nunca evolvia). Pior caso cai de
    // ~3×10s para ~10s. Dedup por seenIds continua cross-relay.
    // v810: + fallback relays (nostr.band, nostr.mom). O 30081 (~80KB+) às vezes
    // é aceito por UM único relay (casos reais: 3dd5cb49 só damus; 92a2fdeb 1/6).
    // Consultar só os 5 principais deixava o comprovante invisível por MUITOS
    // ciclos quando esse relay não respondia (caso cdbd6089/ac6ae697, v809 não
    // resolveu). Mesmo modelo v646 de _fetchTargetedStatusUpdates.
    // v983 [F2]: relay MORTO (v961) nao entra. Medido: os 3 relays bons
    // respondem em 2,2-2,8 s; nos.lol / nostr.band / nostr.mom pagam 10,4 s
    // e o `Future.wait` espera o mais lento. Era essa a rajada de ~6 s.
    final relaysParaBusca = <String>[..._relays, ..._fallbackRelays]
        .where((r) => !_isRelayDead(r))
        .toList();
    final relayTasks = (relaysParaBusca.isEmpty
            ? <String>[..._relays, ..._fallbackRelays]
            : relaysParaBusca)
        .map((relay) async {
      try {
        // v886 [PERF-SYNC-2]: TODOS os filtros numa ÚNICA conexão WebSocket.
        // Antes, cada filtro abria seu próprio socket (handshake ~500ms cada).
        // Com 18 ordens ativas isso chegava a ~49 conexões só neste fetch.
        // Agora: 1 socket, N REQ, 1 EOSE por subscription.
        // v956: `since` incremental na busca #p.
        //
        // O auditor mediu: a busca `#p = eu` trazia as fotos de comprovante
        // (kind 30081, ~87 KB cada) de TODAS as ordens, inclusive as
        // concluidas — 152 eventos por ciclo. As ordens em andamento ja
        // recebem aceite e comprovante pelas buscas por id (#d e #r).
        //
        // Correcao: tirar o 30081 da busca #p e usar `since` nela. As
        // buscas por id ficam SEM since (sao poucas e cobrem o que a
        // incremental perder.
        final sinceP = _orderUpdatesSinceForRelay(relay);
        final filters = <Map<String, dynamic>>[
          // 1. Eventos direcionados ao usuario (accept + status update).
          //    v956: SEM kindBroComplete (30081) — o comprovante com foto
          //    de ~87 KB vem por #d, que ja e buscado abaixo.
          {
            'kinds': [kindBroAccept, kindBroPaymentProof],
            '#p': [userPubkey],
            'since': sinceP,
            'limit': 200,
          },
          // 2. Eventos do PROPRIO USUARIO (kind 30080 — status updates
          //    publicados por mim). v956: com since.
          {
            'kinds': [kindBroPaymentProof],
            'authors': [userPubkey],
            'since': sinceP,
            'limit': 100,
          },
        ];
        // 3. Buscar por #r (orderId) para updates do provedor sem tag #p
        if (activeOrderIdSet != null && activeOrderIdSet.isNotEmpty) {
          // v983 [PERF]: `since` tambem aqui. Medido: 18-30 eventos 30080
          // por ciclo so neste filtro, os MESMOS ja processados. O status
          // de uma ordem nao muda para tras; o acumulado cobre o que a
          // janela perder.
          filters.add({
            'kinds': [kindBroPaymentProof],
            '#r': activeOrderIdSet.toList(),
            'since': sinceP,
            'limit': 100,
          });
          // v812: 4. COMPLETES por #d — RAIZ do "travado em Bro encontrado" /
          // "concluída sem comprovante" (casos ac6ae697/cdbd6089, 16/11).
          // O publish do complete tagueia #p=order.userPubkey, mas ordens
          // vindas do snapshot API (R5b) carregam userPubkey '' no provedor →
          // o complete sai com #p VAZIO e a estratégia 1 (#p=eu) nunca o vê.
          // #d={id}_complete é indexado e não depende de #p nenhum.
          // v983 [F2a]: tirar do `#d` as ordens terminais com comprovante
          // guardado. O `#r` continua com TODOS os ids.
          final ids = activeOrderIdSet
              .where((id) => !(idsResolvidosParaD?.contains(id) ?? false))
              .toList();
          // v888: chunkIds garante nenhum chunk vazio (bug do v812/v815d).
          for (final chunk in chunkIds(ids, 15)) {
            filters.add({
              'kinds': [kindBroComplete],
              '#d': chunk.map((id) => '${id}_complete').toList(),
              // v983 [PERF]: SEM since de proposito.
              //
              // O complete carrega a PROVA (foto do comprovante) e e o
              // evento que destrava "concluida sem comprovante" (v812). Se
              // um relay receber o evento DEPOIS de o `since` avancar, a
              // janela o perderia para sempre. Medido: so 3 eventos por
              // ciclo — nao e o que pesa.
              'limit': 50,
            });
          }
          // v815d: ACEITES por #d — o IRMÃO do bug do complete (prova na ordem
          // e752ad89, 17/11): aceite publicado de ordem API-sourced sai com
          // #p VAZIO → a estratégia 1 (#p=eu) perde o aceite → a ordem fica
          // presa em "aguardando Bro" mesmo aceita (o push chega, o status
          // não anda). #d={id}_accept é indexado e não depende de #p.
          for (final chunk in chunkIds(ids, 15)) {
            filters.add({
              'kinds': [kindBroAccept],
              '#d': chunk.map((id) => '${id}_accept').toList(),
              // v983 [PERF]: SEM since, mesma razao do complete acima.
              // O aceite e o que destrava "aguardando Bro" (v815d); perder
              // um por causa da janela custa mais que os ~20 eventos/ciclo.
              'limit': 50,
            });
          }
        }
        // v886: 1 socket, N REQ.
        final swRelay = Stopwatch()..start();
        final r = await _fetchMultipleFromRelayEose(relay, filters);
        // v983 [F2]: registrar a saude TAMBEM nas buscas. Antes o
        // `_recordRelayConnection` so era chamado na publicacao, entao um
        // relay morto nunca entrava em cooldown por causa das buscas e
        // pagava 10 s em TODO ciclo.
        _recordRelayConnection(relay, r.eoseAll);
        if (debugPerfLogForV983) {
          broLog('[PERF-RELAY] $relay: ${swRelay.elapsedMilliseconds}ms, '
              '${r.lists.fold<int>(0, (a, l) => a + l.length)} eventos, '
              'eoseAll=${r.eoseAll}');
        }
        final combined = <Map<String, dynamic>>[];
        // v983 [PERF]: marcar de qual filtro veio (diagnostico).
        for (var fi = 0; fi < r.lists.length; fi++) {
          final rotulo = fi < filters.length
              ? _rotuloFiltroV983(filters[fi])
              : 'f$fi';
          for (final e in r.lists[fi]) {
            e['_filtroV983'] = rotulo;
            combined.add(e);
          }
        }
        // v959: o EOSE vem no RETORNO desta chamada, nao de um campo.
        if (r.eoseAll) {
          _orderUpdatesSinceByRelay[relay] =
              (DateTime.now().millisecondsSinceEpoch / 1000).floor();
        }
        return combined;
      } catch (_) {
        return <Map<String, dynamic>>[];
      }
    }).toList();

    final perRelayEvents = await Future.wait(relayTasks);

    // v983 [F2]: medir ANTES do dedupe. O `[PERF-FETCH]` conta depois e
    // esconde as copias repetidas que chegam de cada relay - foi por isso
    // que os eventos cairam de 59 para 29 e a rajada de ~6 s nao mudou.
    if (debugPerfLogForV983) {
      var cruTotal = 0;
      var bytesCru = 0;
      var copias = 0;
      final porRelay = <String, int>{};
      for (var ri = 0; ri < perRelayEvents.length; ri++) {
        final relayEvents = perRelayEvents[ri];
        cruTotal += relayEvents.length;
        for (final e in relayEvents) {
          bytesCru += (e['content'] as String?)?.length ?? 0;
          final id = e['id'];
          if (id != null && seenIds.contains(id)) copias++;
        }
        porRelay['r$ri'] = relayEvents.length;
      }
      broLog('[PERF-CRU] $cruTotal eventos crus, '
          '${(bytesCru / 1024).toStringAsFixed(0)}KB, '
          '$copias copias (mesmo id de outro relay), porRelay=$porRelay');
    }

    for (final relayEvents in perRelayEvents) {
      for (final e in relayEvents) {
        final id = e['id'];
        if (id != null && !seenIds.contains(id)) {
          seenIds.add(id);
          allEvents.add(e);
        }
      }
    }

    // v983 [PERF]: medir bytes e eventos por filtro. O auditor mediu ~6 s a
    // 100% na thread da tela aqui, e 10,3 MB baixados em 100 s com a tela
    // apagada. Sem estes numeros crus, qualquer correcao e chute.
    if (debugPerfLogForV983) {
      var bytes = 0;
      final porKind = <int, int>{};
      final porFiltro = <String, int>{};
      for (final e in allEvents) {
        final len = (e['content'] as String?)?.length ?? 0;
        bytes += len;
        final k = e['kind'] as int? ?? 0;
        porKind[k] = (porKind[k] ?? 0) + 1;
        final f = e['_filtroV983'] as String? ?? '?';
        porFiltro[f] = (porFiltro[f] ?? 0) + 1;
      }
      broLog('[PERF-FETCH] ${allEvents.length} eventos, '
          '${(bytes / 1024).toStringAsFixed(0)}KB, '
          'kinds=$porKind, filtros=$porFiltro');
    }
    if (debugPerfLogForV983) {
      broLog('[PERF-FASE] busca+dedupe=${swTotal.elapsedMilliseconds}ms '
          '(${allEvents.length} eventos)');
    }
    broLog('🔍 fetchOrderUpdatesForUser: ${allEvents.length} eventos (parallel relays v806)');
    
    // v406: CORREÇÃO DEFINITIVA — Acumular proof de TODOS os eventos por orderId
    // antes de processar. Garante que proof do kind 30081 (provider complete) NUNCA
    // se perde mesmo quando kind 30080 (user completed, sem proof) é processado primeiro.
    final proofAccumulator = <String, Map<String, dynamic>>{};
    for (final event in allEvents) {
      try {
        final content = event['parsedContent'] ?? jsonDecode(event['content']);
        final orderId = content['orderId'] as String?;
        if (orderId == null) continue;
        final proofImage = content['proofImage'] as String?;
        final proofImageNip44 = content['proofImage_nip44'] as String?;
        if (proofImage != null || proofImageNip44 != null) {
          if (!proofAccumulator.containsKey(orderId)) {
            proofAccumulator[orderId] = {
              'proofImage': proofImage,
              'proofImage_nip44': proofImageNip44,
              'encryption': content['encryption'] as String?,
              'eventAuthorPubkey': event['pubkey'] as String?,
            };
          }
        }
      } catch (_) {}
    }
    
    // Processar todos os eventos
    for (final event in allEvents) {
          try {
            final content = event['parsedContent'] ?? jsonDecode(event['content']);
            final orderId = content['orderId'] as String?;
            final eventKind = event['kind'] as int?;
            final createdAt = event['created_at'] as int? ?? 0;
            
            if (orderId == null) continue;
            
            // PERFORMANCE v1.0.129+218: Ignorar eventos de ordens que não estão na lista ativa
            // Isso filtra eventos de ordens já terminais (completed/cancelled/liquidated)
            if (activeOrderIdSet != null && !activeOrderIdSet.contains(orderId)) continue;
            
            // CORREÇÃO v1.0.129: Ignorar eventos de resolução de disputa publicados pelo PRÓPRIO
            // usuário (quando ele é o mediador). Estes eventos não devem criar/atualizar ordens
            // na lista do mediador, pois ele não é parte da transação.
            final contentType = content['type'] as String?;
            // CORREÇÃO v348: Ignorar eventos de reembolso do admin completamente
            // bro_admin_reimbursement NÃO é status update — não deve afetar lista de ordens
            if (contentType == 'bro_admin_reimbursement') continue;
            // v437: Detectar pedidos de republish do provider
            // Provider publica bro_republish_request quando ordem está presa em awaiting_confirmation
            // Customer re-publica o completed se existir localmente
            if (contentType == 'bro_republish_request') {
              if (orderId != null) {
                _receberPedidoDeRepublicacao(
                    orderId, event['pubkey']?.toString(), createdAt);
              }
              continue;
            }
            if (contentType == 'bro_dispute_resolution') {
              // Se este usuário é o mediador (adminPubkey == userPubkey),
              // ignorar o evento para não poluir a lista do mediador
              final adminPubkey = content['adminPubkey'] as String?;
              if (adminPubkey == userPubkey) continue;
              // Se o usuário é uma das PARTES da disputa, processar normalmente
              // (o status da resolução é relevante para eles)
            }
            
            // SEGURANÇA: Validar papel baseado no tipo de evento
            final eventPubkey = event['pubkey'] as String?;
            final contentProviderId = content['providerId'] as String?;
            
            // Para eventos de accept/complete (do Bro): pubkey deve ser o providerId
            // Para eventos kind 30080: aceitar do PRÓPRIO USUÁRIO ou de OUTRA PARTE se tagged #p
            if (eventKind == kindBroAccept || eventKind == kindBroComplete) {
              // Apenas provedor pode aceitar/completar
              if (contentProviderId != null && eventPubkey != null &&
                  eventPubkey != contentProviderId) {
                continue;
              }
            } else if (eventKind == kindBroPaymentProof) {
              // Aceitar eventos kind 30080 se:
              // 1. Publicado pelo próprio usuário (nosso update)
              // 2. OU publicado pela outra parte E contém orderId válido (disputa/update direcionado)
              // A validação de orderId é feita abaixo (content['orderId'])
              // Não filtrar mais por pubkey - confiar na assinatura verificada pelo relay
            }
            
            // Determinar o novo status baseado no tipo de evento
            String newStatus;
            if (eventKind == kindBroAccept) {
              newStatus = 'accepted';
            } else if (eventKind == kindBroComplete) {
              // v876 [CRÍTICO — BLOQUEADOR]: o `bro_complete` NUNCA pode
              // ditar 'completed'.
              //
              // O v875 passou a publicar `status` dentro do bro_complete (para
              // ser a âncora permanente que sobrevive à expiração do
              // bro_update). Mas LER esse valor como autoridade abriu uma
              // forja: um provedor malicioso publica kind 30081 com
              // `status: 'completed'` + o próprio invoice, e:
              //   1. pending → completed passa em _isStatusProgression;
              //   2. a validação de autor acima só exige
              //      eventPubkey == contentProviderId — que o próprio
              //      provedor controla;
              //   3. a ordem vira "concluída" SEM o comprador confirmar;
              //   4. o reconcile completed-unpaid paga o invoice sozinho.
              //
              // A âncora correta é `awaiting_confirmation`: o provedor declara
              // "paguei", e SÓ o comprador (bro_update assinado por ele) ou
              // uma resolução de admin pode levar a 'completed'.
              //
              // O campo `status` continua sendo publicado (documentação e
              // forense), mas o consumo o ignora de propósito.
              newStatus = 'awaiting_confirmation';
            } else if (eventKind == kindBroPaymentProof) {
              final contentStatus = content['status'] as String?;
              if (contentStatus != null && contentStatus.isNotEmpty) {
                newStatus = contentStatus;
              } else {
                continue;
              }
            } else {
              continue;
            }
            
            // Verificar se este evento deve atualizar o existente
            final existingUpdate = updates[orderId];
            final existingCreatedAt = existingUpdate?['created_at'] as int? ?? 0;
            final existingStatus = existingUpdate?['status'] as String?;
            
            // CORREÇÃO CRÍTICA: Considerar tanto timestamp quanto progressão de status
            // Antes, eventos com createdAt menor eram IGNORADOS mesmo sendo progressão válida
            // Isso causava 'disputed' (kind 30080) ser rejeitado quando kind 30081
            // tinha timestamp mais recente (publicado por outra parte)
            final isNewer = existingUpdate == null || createdAt > existingCreatedAt;
            final isValidProgression = existingStatus != null && _isStatusProgression(newStatus, existingStatus);
            
            if (isNewer) {
              // Evento mais recente: aceitar se não regredir
              if (existingStatus != null && !_isStatusProgression(newStatus, existingStatus)) {
                continue; // Não regredir
              }
            } else if (isValidProgression) {
              // Evento mais antigo MAS progressão válida de status
              // CORREÇÃO v349: Se o update existente é resolução (completed/cancelled),
              // NUNCA permitir que evento 'disputed' mais antigo o sobrescreva
              if ((existingStatus == 'completed' || existingStatus == 'cancelled') && 
                  newStatus == 'disputed') {
                continue; // Resolução é final
              }
            } else {
              continue; // Evento antigo e não é progressão - ignorar
            }
            
            // v404: Preservar dados do comprovante quando evento mais recente não tem
            // Kind 30080 (completed pelo usuário) NÃO tem proofImage, mas Kind 30081 (do provedor) TEM
            // v406: Usar proofAccumulator como fallback DEFINITIVO
            final previousUpdate = updates[orderId];
            final accum = proofAccumulator[orderId];
            updates[orderId] = {
              'orderId': orderId,
              'status': newStatus,
              'eventKind': eventKind,
              'providerId': _providerIdDoEvento(content, event) ?? previousUpdate?['providerId'],
              'proofImage': content['proofImage'] ?? previousUpdate?['proofImage'] ?? accum?['proofImage'],
              'proofImage_nip44': content['proofImage_nip44'] ?? previousUpdate?['proofImage_nip44'] ?? accum?['proofImage_nip44'],
              'encryption': content['encryption'] ?? previousUpdate?['encryption'] ?? accum?['encryption'],
              // v812: a invoice do provedor também entra no mapa — sem ela o
              // autopay/fluxo de pagamento não acha a invoice mesmo com o
              // complete visível (buraco irmão do #p vazio).
              'providerInvoice': content['providerInvoice'] ?? previousUpdate?['providerInvoice'],
              'eventAuthorPubkey': event['pubkey'] as String? ?? previousUpdate?['eventAuthorPubkey'] as String? ?? accum?['eventAuthorPubkey'] as String?,
              // v999: autor DA PROVA (o v718 já faz isso no
              // _fetchAllOrderStatusUpdates). O acumulador cola o comprovante
              // do canônico no update mais novo — que pode ser o 'completed'
              // de um PERDEDOR — e sem este campo o sync via "prova" do

              'proofAuthorPubkey': (content['proofImage'] != null || content['proofImage_nip44'] != null)
                  ? event['pubkey'] as String?
                  : (previousUpdate?['proofAuthorPubkey'] as String? ?? accum?['eventAuthorPubkey'] as String?),
              'created_at': createdAt,
            };
          } catch (e) {
          }
    }

    broLog('🔍 fetchOrderUpdatesForUser: ${updates.length} updates encontrados');
    for (final entry in updates.entries) {
      broLog('   📋 ${entry.key.substring(0, 8)}: status=${entry.value['status']}, kind=${entry.value['eventKind']}, proof=${entry.value['proofImage'] != null || entry.value['proofImage_nip44'] != null}');
    }
    return updates;
  }
  
  /// Busca eventos de update de status para ordens que o provedor aceitou
  /// v390: Sequential relay fallback — reduces WebSocket connections from 15 to 2-3
  Future<Map<String, Map<String, dynamic>>> fetchOrderUpdatesForProvider(String providerPubkey, {List<String>? orderIds}) async {
    final updates = <String, Map<String, dynamic>>{}; // orderId -> latest update
    
    // SEGURANÇA: Se não temos orderIds específicos, não buscar nada
    if (orderIds == null || orderIds.isEmpty) {
      return updates;
    }

    final orderIdSet = orderIds.toSet();
    broLog('🔍 fetchOrderUpdatesForProvider: buscando updates para ${orderIds.length} ordens');
    
    // v390: Sequential relay fallback
    int totalEvents = 0;
    for (final relay in _relays.take(3)) {
      try {
        // 2 core strategies per relay (reduced from 5)
        final results = await Future.wait([
          // 1. Updates direcionados ao provedor via #p
          _fetchFromRelay(relay, kinds: [kindBroPaymentProof], tags: {'#p': [providerPubkey]}, limit: 100)
            .catchError((_) => <Map<String, dynamic>>[]),
          // 2. Updates por #r (orderId batch)
          _fetchFromRelay(relay, kinds: [kindBroPaymentProof], tags: {'#r': orderIds}, limit: 200)
            .catchError((_) => <Map<String, dynamic>>[]),
        ]);
        
        for (final events in results) {
          totalEvents += events.length;
          for (final event in events) {
            try {
              final content = event['parsedContent'] ?? jsonDecode(event['content']);
              final eventOrderId = content['orderId'] as String?;
              final eventType = content['type'] as String?;
              final status = content['status'] as String?;
              final createdAt = event['created_at'] as int? ?? 0;
              
              if (eventOrderId == null) continue;
              if (!orderIdSet.contains(eventOrderId)) continue;

              // v438: bro_billcode_encrypted — merge billCode_nip44 without changing status
              if (eventType == 'bro_billcode_encrypted') {
                final billCodeNip44 = content['billCode_nip44'] as String?;
                if (billCodeNip44 != null && billCodeNip44.isNotEmpty) {
                  final existing = updates[eventOrderId];
                  final sender = event['pubkey'] as String?;
                  if (existing != null) {
                    // v1010 (D3): guarda por remetente — o último a chegar não
                    // apaga o candidato do comprador.
                    final atualizado = registrarCandidatoDeCodigo(
                        existing, billCodeNip44, sender);
                    existing['billCodeCandidates'] = atualizado['billCodeCandidates'];
                    existing['billCode_nip44'] = billCodeNip44;
                    existing['billCode_senderPubkey'] = sender;
                  } else {
                    updates[eventOrderId] = {
                      'orderId': eventOrderId,
                      'status': null,
                      'billCode_nip44': billCodeNip44,
                      'billCode_senderPubkey': sender,
                      'billCodeCandidates': {
                        (sender ?? '').toLowerCase(): billCodeNip44,
                      },
                      'created_at': createdAt,
                    };
                  }
                }
                continue;
              }
              
              if (status == null) continue;
              
              final existingUpdate = updates[eventOrderId];
              final existingCreatedAt = existingUpdate?['created_at'] as int? ?? 0;
              final existingStatus = existingUpdate?['status'] as String?;
              
              final isNewer = existingUpdate == null || createdAt > existingCreatedAt;
              if (isNewer) {
                if (existingStatus != null && !_isStatusProgression(status, existingStatus)) continue;
              } else {
                continue;
              }
              
              // Preserve billCode_nip44 from previous update or bro_billcode_encrypted event
              final previousBillCode = existingUpdate?['billCode_nip44'] as String?;
              final previousSenderPubkey = existingUpdate?['billCode_senderPubkey'] as String?;
              final previousCandidates = existingUpdate?['billCodeCandidates'];
              
              updates[eventOrderId] = {
                'orderId': eventOrderId,
                'status': status,
                'created_at': createdAt,
                if (previousBillCode != null) 'billCode_nip44': previousBillCode,
                if (previousSenderPubkey != null) 'billCode_senderPubkey': previousSenderPubkey,
                if (previousCandidates != null) 'billCodeCandidates': previousCandidates,
              };
            } catch (_) {}
          }
        }
        // If this relay returned data, skip remaining
        if (totalEvents > 0) break;
      } catch (_) {}
    }

    broLog('🔍 fetchOrderUpdatesForProvider RESULTADO: ${updates.length} updates de $totalEvents eventos');
    for (final entry in updates.entries) {
      broLog('   → orderId=${entry.key.substring(0, 8)} status=${entry.value['status']}');
    }
    return updates;
  }

  // ============================================
  // TIER/COLLATERAL - Persistência no Nostr
  // ============================================
  
  /// Kind para dados do provedor (tier, collateral, etc)
  static const int kindBroProviderData = 30082;
  static const String providerDataTag = 'bro-provider-data';
  
  /// Publica os dados do tier/collateral do provedor no Nostr
  Future<bool> publishProviderTier({
    required String privateKey,
    required String tierId,
    required String tierName,
    required int depositedSats,
    required int maxOrderValue,
    required String activatedAt,
  }) async {
    try {
      final keychain = Keychain(privateKey);
      
      final content = jsonEncode({
        'type': 'bro_provider_tier',
        'version': '1.0',
        'tierId': tierId,
        'tierName': tierName,
        'depositedSats': depositedSats,
        'maxOrderValue': maxOrderValue,
        'activatedAt': activatedAt,
        'updatedAt': DateTime.now().toIso8601String(),
      });

      // Usar evento replaceable (kind 30082) com 'd' tag = pubkey do provedor
      // Isso permite atualizar o tier sem criar múltiplos eventos
      final event = Event.from(
        kind: kindBroProviderTier,
        tags: [
          ['d', 'tier_${keychain.public}'], // Identificador único por provedor
          ['t', providerDataTag],
          ['t', broAppTag],
          ['tierId', tierId],
        ],
        content: content,
        privkey: keychain.private,
      );

      
      // PERFORMANCE: Publicar em todos os relays EM PARALELO
      final publishResults = await Future.wait(
        _relays.map((relay) => _publishToRelay(relay, event).catchError((_) => false)),
      );
      final successCount = publishResults.where((s) => s).length;

      return successCount > 0;
    } catch (e) {
      return false;
    }
  }

  /// Busca os dados do tier do provedor no Nostr
  Future<Map<String, dynamic>?> fetchProviderTier(String providerPubkey) async {
    
    // PERFORMANCE: Buscar em todos os relays EM PARALELO
    final results = await Future.wait(
      _relays.map((relay) async {
        try {
          final events = await _fetchFromRelay(
            relay,
            kinds: [kindBroProviderTier],
            tags: {'#d': ['tier_$providerPubkey']},
            limit: 1,
          );
          if (events.isNotEmpty) {
            final event = events.first;
            final content = event['parsedContent'] ?? jsonDecode(event['content']);
            return {
              'tierId': content['tierId'],
              'tierName': content['tierName'],
              'depositedSats': content['depositedSats'],
              'maxOrderValue': content['maxOrderValue'],
              'activatedAt': content['activatedAt'],
              'updatedAt': content['updatedAt'],
            };
          }
        } catch (e) {}
        return null;
      }),
    );
    
    for (final result in results) {
      if (result != null) return result;
    }
    
    return null;
  }

  // ============================================
  // MARKETPLACE - Ofertas NIP-15 like
  // ============================================
  
  static const int kindMarketplaceOffer = 30019; // NIP-15 Classifieds
  static const String marketplaceTag = 'bro-marketplace';

  /// v604: relays usados pelo marketplace. Exclui relay.primal.net
  /// porque na pratica ele filtra/dropa kind 30019 com a tag bro-marketplace
  /// (teste ao vivo confirmou 0 eventos retornados enquanto damus/nos.lol
  /// retornavam 45+). Mantemos os 3 principais que respondem.
  List<String> get _marketplaceRelays =>
      _relays.where((r) => !r.contains('primal.net')).toList();

  /// Publica uma oferta no marketplace
  Future<String?> publishMarketplaceOffer({
    required String privateKey,
    required String title,
    required String description,
    required int priceSats,
    required String category,
    String? siteUrl,
    String? city,
    List<String>? photos, // Lista de fotos em base64
    int quantity = 0, // Quantidade disponível (0 = ilimitado)
    String priceCurrency = 'sats', // v604: moeda escolhida
    double? priceFiat, // v604: valor original na moeda (se != sats)
  }) async {
    try {
      final keychain = Keychain(privateKey);
      final offerId = const Uuid().v4();
      
      final contentMap = {
        'type': 'bro_marketplace_offer',
        'version': '2.0',
        'offerId': offerId,
        'title': title,
        'description': description,
        'priceSats': priceSats,
        'priceCurrency': priceCurrency,
        'priceFiat': priceFiat,
        'category': category,
        'siteUrl': siteUrl,
        'city': city,
        'photos': photos ?? [],
        'quantity': quantity,
        'sold': 0,
        'createdAt': DateTime.now().toIso8601String(),
      };
      
      final content = jsonEncode(contentMap);

      final tags = [
        ['d', offerId],
        ['t', marketplaceTag],
        ['t', 'bro-app'],
        ['t', category],
        ['t', 'cur:${priceCurrency.toLowerCase()}'], // v604: filtragem por moeda via relay
        ['title', title],
        ['price', priceSats.toString(), 'sats'],
      ];
      
      // Adicionar tag de site se fornecido
      if (siteUrl != null && siteUrl.isNotEmpty) {
        tags.add(['r', siteUrl]); // NIP-12 reference tag
      }
      
      // Adicionar tag de localização se fornecida
      if (city != null && city.isNotEmpty) {
        tags.add(['location', city]);
      }

      final event = Event.from(
        kind: kindMarketplaceOffer,
        tags: tags,
        content: content,
        privkey: keychain.private,
      );

      
      // v604: publicar apenas nos relays que respondem ao marketplace
      final publishResults = await Future.wait(
        _marketplaceRelays.map((relay) => _publishToRelay(relay, event).catchError((_) => false)),
      );
      final successCount = publishResults.where((s) => s).length;

      return successCount > 0 ? offerId : null;
    } catch (e) {
      return null;
    }
  }

  /// v248: Atualiza quantidade vendida de uma oferta do marketplace
  /// Republica o evento NIP-33 (kind 30019) com o mesmo 'd' tag para substituir
  Future<bool> updateMarketplaceOfferSold({
    required String privateKey,
    required String offerId,
    required String title,
    required String description,
    required int priceSats,
    required String category,
    String? siteUrl,
    String? city,
    List<String>? photos,
    required int quantity,
    required int newSold,
    String priceCurrency = 'sats', // v604
    double? priceFiat, // v604
  }) async {
    try {
      final keychain = Keychain(privateKey);
      
      final contentMap = {
        'type': 'bro_marketplace_offer',
        'version': '2.0',
        'offerId': offerId,
        'title': title,
        'description': description,
        'priceSats': priceSats,
        'priceCurrency': priceCurrency,
        'priceFiat': priceFiat,
        'category': category,
        'siteUrl': siteUrl,
        'city': city,
        'photos': photos ?? [],
        'quantity': quantity,
        'sold': newSold,
        'createdAt': DateTime.now().toIso8601String(),
      };
      
      final content = jsonEncode(contentMap);

      final tags = [
        ['d', offerId],
        ['t', marketplaceTag],
        ['t', 'bro-app'],
        ['t', category],
        ['t', 'cur:${priceCurrency.toLowerCase()}'], // v604
        ['title', title],
        ['price', priceSats.toString(), 'sats'],
      ];
      
      if (siteUrl != null && siteUrl.isNotEmpty) {
        tags.add(['r', siteUrl]);
      }
      if (city != null && city.isNotEmpty) {
        tags.add(['location', city]);
      }

      final event = Event.from(
        kind: kindMarketplaceOffer,
        tags: tags,
        content: content,
        privkey: keychain.private,
      );

      final publishResults = await Future.wait(
        _marketplaceRelays.map((relay) => _publishToRelay(relay, event).catchError((_) => false)),
      );
      final successCount = publishResults.where((s) => s).length;
      
      broLog('📦 updateMarketplaceOfferSold: offerId=${offerId.substring(0, 8)}, sold=$newSold, publicado em $successCount relays');
      return successCount > 0;
    } catch (e) {
      broLog('❌ updateMarketplaceOfferSold EXCEPTION: $e');
      return false;
    }
  }

  /// v253: Deleta uma oferta do marketplace
  /// Usa NIP-33 (republica com mesmo d-tag) com marcador de deletado + NIP-09 kind 5
  Future<bool> deleteMarketplaceOffer({
    required String privateKey,
    required String offerId,
  }) async {
    try {
      final keychain = Keychain(privateKey);
      
      // Estratégia 1: NIP-33 - Republica com mesmo d-tag mas conteúdo vazio/deletado
      // Isso substitui a oferta original no relay
      final contentMap = {
        'type': 'bro_marketplace_offer',
        'version': '2.0',
        'offerId': offerId,
        'deleted': true,
        'deletedAt': DateTime.now().toIso8601String(),
      };
      
      final replacementEvent = Event.from(
        kind: kindMarketplaceOffer,
        tags: [
          ['d', offerId],
          ['t', marketplaceTag],
          ['t', 'bro-app'],
          ['t', 'deleted'],
        ],
        content: jsonEncode(contentMap),
        privkey: keychain.private,
      );

      // Estratégia 2: NIP-09 - Publica kind 5 (deletion) referenciando o evento
      final deletionEvent = Event.from(
        kind: 5, // NIP-09 Event Deletion
        tags: [
          ['a', '${kindMarketplaceOffer}:${keychain.public}:$offerId'], // Referência NIP-33
        ],
        content: 'Oferta removida pelo vendedor',
        privkey: keychain.private,
      );
      
      // v604: publicar ambos em paralelo apenas nos relays que respondem ao marketplace
      final results = await Future.wait(
        _marketplaceRelays.expand((relay) => [
          _publishToRelay(relay, replacementEvent).catchError((_) => false),
          _publishToRelay(relay, deletionEvent).catchError((_) => false),
        ]).toList(),
      );
      
      final successCount = results.where((s) => s).length;
      broLog('🗑️ deleteMarketplaceOffer: offerId=${offerId.substring(0, 8)}, publicado em ${successCount ~/ 2}/${_marketplaceRelays.length} relays');
      return successCount > 0;
    } catch (e) {
      broLog('❌ deleteMarketplaceOffer EXCEPTION: $e');
      return false;
    }
  }

  /// Busca ofertas do marketplace
  Future<List<Map<String, dynamic>>> fetchMarketplaceOffers() async {
    final offers = <Map<String, dynamic>>[];
    final seenIds = <String>{};


    // v604: buscar apenas nos relays que respondem ao marketplace
    final relayResults = await Future.wait(
      _marketplaceRelays.map((relay) =>
        _fetchFromRelay(relay, kinds: [kindMarketplaceOffer], tags: {'#t': [marketplaceTag]}, limit: 50)
          .catchError((_) => <Map<String, dynamic>>[])
      ),
    );
    for (final events in relayResults) {
      for (final event in events) {
        final id = event['id'];
        if (!seenIds.contains(id)) {
          seenIds.add(id);
          try {
            final content = event['parsedContent'] ?? jsonDecode(event['content']);
            // v253: Filtrar ofertas deletadas
            if (content['deleted'] == true) continue;
            List<String> photos = [];
            if (content['photos'] is List) {
              photos = (content['photos'] as List).cast<String>();
            }
            String? siteUrl = content['siteUrl'];
            String? city = content['city'];
            final tags = event['tags'] as List<dynamic>? ?? [];
            for (final tag in tags) {
              if (tag is List && tag.length > 1) {
                if (tag[0] == 'r' && siteUrl == null) siteUrl = tag[1];
                if (tag[0] == 'location' && city == null) city = tag[1];
              }
            }
            offers.add({
              'id': content['offerId'] ?? id,
              'title': content['title'] ?? '',
              'description': content['description'] ?? '',
              'priceSats': content['priceSats'] ?? 0,
              'priceCurrency': (content['priceCurrency'] as String?) ?? 'sats', // v604
              'priceFiat': (content['priceFiat'] is num) ? (content['priceFiat'] as num).toDouble() : null, // v604
              'category': content['category'] ?? 'outros',
              'sellerPubkey': event['pubkey'],
              'siteUrl': siteUrl,
              'city': city,
              'photos': photos,
              'quantity': content['quantity'] ?? 0,
              'sold': content['sold'] ?? 0,
              'createdAt': DateTime.fromMillisecondsSinceEpoch(
                (event['created_at'] as int) * 1000,
              ).toIso8601String(),
            });
          } catch (e) {}
        }
      }
    }

    return offers;
  }

  /// Busca ofertas de um usuário específico
  Future<List<Map<String, dynamic>>> fetchUserMarketplaceOffers(String pubkey) async {
    final offers = <Map<String, dynamic>>[];
    final seenIds = <String>{};


    // v604: buscar apenas nos relays que respondem ao marketplace
    final relayResults = await Future.wait(
      _marketplaceRelays.map((relay) =>
        _fetchFromRelay(relay, kinds: [kindMarketplaceOffer], authors: [pubkey], tags: {'#t': [marketplaceTag]}, limit: 50)
          .catchError((_) => <Map<String, dynamic>>[])
      ),
    );
    for (final events in relayResults) {
      for (final event in events) {
        final id = event['id'];
        if (!seenIds.contains(id)) {
          seenIds.add(id);
          try {
            final content = event['parsedContent'] ?? jsonDecode(event['content']);
            // v253: Filtrar ofertas deletadas
            if (content['deleted'] == true) continue;
            List<String> photos = [];
            if (content['photos'] is List) {
              photos = (content['photos'] as List).cast<String>();
            }
            String? siteUrl = content['siteUrl'];
            String? city = content['city'];
            final evtTags = event['tags'] as List<dynamic>? ?? [];
            for (final tag in evtTags) {
              if (tag is List && tag.length > 1) {
                if (tag[0] == 'r' && siteUrl == null) siteUrl = tag[1];
                if (tag[0] == 'location' && city == null) city = tag[1];
              }
            }
            offers.add({
              'id': content['offerId'] ?? id,
              'title': content['title'] ?? '',
              'description': content['description'] ?? '',
              'priceSats': content['priceSats'] ?? 0,
              'priceCurrency': (content['priceCurrency'] as String?) ?? 'sats', // v604
              'priceFiat': (content['priceFiat'] is num) ? (content['priceFiat'] as num).toDouble() : null, // v604
              'category': content['category'] ?? 'outros',
              'sellerPubkey': event['pubkey'],
              'siteUrl': siteUrl,
              'city': city,
              'photos': photos,
              'quantity': content['quantity'] ?? 0,
              'sold': content['sold'] ?? 0,
              'createdAt': DateTime.fromMillisecondsSinceEpoch(
                (event['created_at'] as int) * 1000,
              ).toIso8601String(),
            });
          } catch (e) {}
        }
      }
    }

    return offers;
  }

  /// Publica uma notificação de disputa no Nostr como kind 1 (nota)
  /// Kind 1 NÃO é addressable, então #t tags SÃO indexadas pelos relays
  /// Isso permite que o admin busque todas as disputas de qualquer dispositivo
  Future<bool> publishDisputeNotification({
    required String privateKey,
    required String orderId,
    required String reason,
    required String description,
    required String openedBy,
    Map<String, dynamic>? orderDetails,
    String? userEvidence, // v236: foto de evidência do usuário (base64)
  }) async {
    try {
      final keychain = Keychain(privateKey);
      
      // v648: duplo aceite — notificar TODOS os provedores que aceitaram, não só
      // o que abriu a disputa. Buscar todos os aceites para incluir nas tags #p
      // (senão o provedor que PAGOU mas não abriu a disputa nunca era avisado).
      List<String> allAccepters = [];
      try {
        allAccepters = await fetchAllAcceptsForOrder(orderId)
            .timeout(const Duration(seconds: 8), onTimeout: () => <String>[]);
      } catch (_) {}
      
      final contentMap = {
        'type': 'bro_dispute',
        'orderId': orderId,
        'reason': reason,
        'description': description,
        'openedBy': openedBy,
        // v670b: NÃO gravar a pubkey do publicante como userPubkey — quando o
        // PROVEDOR abria a disputa, o campo ficava corrompido com a pubkey
        // DELE (a tela de admin mostrava "Aberta por: Usuário" e o registro
        // de provedores o rejeitava — disputa 2706f28d). Preferir o usuário
        // real da ordem; se desconhecido e quem abre é o provedor, omitir.
        'userPubkey': orderDetails?['userPubkey'] ?? (openedBy == 'provider' ? null : keychain.public),
        'publisherPubkey': keychain.public,
        'amount_brl': orderDetails?['amount_brl'],
        'amount_sats': orderDetails?['amount_sats'],
        'payment_type': orderDetails?['payment_type'],
        'pix_key': orderDetails?['pix_key'],
        'previous_status': orderDetails?['status'],
        'provider_id': orderDetails?['provider_id'],
        'createdAt': DateTime.now().toIso8601String(),
      };
      // v236: incluir evidência do usuário se fornecida (criptografada com NIP-44)
      if (userEvidence != null && userEvidence.isNotEmpty) {
        try {
          final encryptedEvidence = _nip44.encryptBetween(
            userEvidence, keychain.private, AppConfig.adminPubkey,
          );
          contentMap['user_evidence_nip44'] = encryptedEvidence;
          contentMap['user_evidence'] = '[encrypted:nip44v2]'; // Marcador
          broLog('🔐 user_evidence criptografada com NIP-44 (${encryptedEvidence.length} chars)');
        } catch (e) {
          broLog('⚠️ Falha ao criptografar user_evidence: $e — não incluindo imagem');
          // NÃO enviar em plaintext — dados sensíveis (fotos de banco/CPF)
        }
      }
      final content = jsonEncode(contentMap);
      
      // v253: Incluir #p tag do provedor para que ele descubra a disputa nos relays
      // v648: com duplo aceite, notificar TODOS os aceites (não só o que abriu).
      final providerIdFromDetails = orderDetails?['provider_id'] as String?;
      final tags = [
        ['t', 'bro-disputa'],
        ['t', broTag],
        ['r', orderId],
        ['p', AppConfig.adminPubkey], // Notificar admin/mediador
      ];
      // Todos os aceites (se houver) OU o provider_id legado (se não houver).
      final toNotify = allAccepters.isNotEmpty
          ? allAccepters
          : [if (providerIdFromDetails != null && providerIdFromDetails.isNotEmpty) providerIdFromDetails];
      for (final pk in toNotify) {
        if (pk.isNotEmpty && pk != AppConfig.adminPubkey && !tags.any((t) => t.length > 1 && t[0] == 'p' && t[1] == pk)) {
          tags.add(['p', pk]); // Notificar cada provedor que aceitou
        }
      }
      
      final event = Event.from(
        kind: 1, // Nota regular - #t tags SÃO indexadas!
        tags: tags,
        content: content,
        privkey: keychain.private,
      );
      
      final results = await Future.wait(
        _relays.map((relay) async {
          try {
            return await _publishToRelay(relay, event);
          } catch (_) {
            return false;
          }
        }),
      );
      
      final successCount = results.where((r) => r).length;
      broLog('📤 publishDisputeNotification: publicado em $successCount/${_relays.length} relays');
      return successCount > 0;
    } catch (e) {
      broLog('❌ publishDisputeNotification EXCEPTION: $e');
      return false;
    }
  }

  /// Busca notificações de disputa do Nostr
  /// Estratégia dupla:
  /// 1. Kind 1 com tag bro-disputa (notificações explícitas, build 207+)
  /// 2. Kind 30080 com tag status-disputed (updates de status 'disputed', qualquer build)
  /// Usado pelo admin para ver TODAS as disputas de qualquer dispositivo
  Future<List<Map<String, dynamic>>> fetchDisputeNotifications() async {
    final allEvents = <Map<String, dynamic>>[];
    final seenIds = <String>{};
    final seenOrderIds = <String>{}; // Para deduplicar por orderId
    
    final results = await Future.wait(
      // v687: incluir fallback relays — a lista de disputas do admin não pode
      // sumir quando damus/nos.lol falham (caso real 72d248d8: a disputa só
      // apareceu 3 dias depois).
      [..._relays, ..._fallbackRelays].map((relay) async {
        try {
          // Buscar AMBAS as fontes em paralelo
          final fetches = await Future.wait([
            // Estratégia 1: Kind 1 - notificações explícitas de disputa (build 207+)
            _fetchFromRelay(
              relay,
              kinds: [1],
              tags: {'#t': ['bro-disputa']},
              limit: 100,
            ).timeout(const Duration(seconds: 8), onTimeout: () => <Map<String, dynamic>>[]),
            // Estratégia 2: Kind 30080 com tag status-disputed (qualquer build)
            _fetchFromRelay(
              relay,
              kinds: [kindBroPaymentProof],
              tags: {'#t': ['status-disputed']},
              limit: 100,
            ).timeout(const Duration(seconds: 8), onTimeout: () => <Map<String, dynamic>>[]),
          ]);
          return [...fetches[0], ...fetches[1]];
        } catch (_) {
          return <Map<String, dynamic>>[];
        }
      }),
    );
    
    for (final events in results) {
      for (final e in events) {
        final id = e['id'] as String?;
        if (id != null && !seenIds.contains(id)) {
          seenIds.add(id);
          allEvents.add(e);
        }
      }
    }
    
    broLog('📤 fetchDisputeNotifications: ${allEvents.length} disputas encontradas');
    return allEvents;
  }

  /// v662: Verifica a assinatura Schnorr de um evento recebido via WebSocket
  /// cru (métodos que NÃO passam pelo _fetchFromRelay, que já valida). Sem isso,
  /// um relay malicioso podia injetar eventos forjados (prova/evidência/chat/
  /// resolução falsos) e induzir o admin a decidir errado numa mediação.
  bool _isEventSignatureValid(Map<String, dynamic> eventData) {
    // v983 [P1]: via cache — id recalculado a cada chamada, Schnorr só na
    // primeira vez que este par id+sig aparece.
    return EventSignatureCache.instance.verify(eventData);
  }

  /// Busca TODAS as resoluções de disputas do Nostr
  /// Estratégia dupla (v240):
  /// 1. Kind 1 com tag bro-resolucao (evento principal de resolução)
  /// 2. Kind 30080 com tag bro-resolucao (evento audit de resolução)
  /// CORREÇÃO build 218: Necessário porque após resolução, o evento original de disputa
  /// pode não ser mais retornado pelo relay, fazendo a aba "Resolvidas" ficar vazia.
  /// Buscando resoluções diretamente, podemos reconstruir a lista de disputas resolvidas.
  /// v980: `true` quando a ultima busca de resolucoes teve pelo menos um
  /// relay respondendo. Lista vazia com relays OK = "nada resolvido";
  /// lista vazia com todos falhando = "nao sabemos".
  bool _lastResolutionFetchHadRelays = false;
  bool get lastResolutionFetchHadRelays => _lastResolutionFetchHadRelays;

  Future<List<Map<String, dynamic>>> fetchAllDisputeResolutions() async {
    final allResolutions = <Map<String, dynamic>>[];
    final seenOrderIds = <String>{};
    
    final results = await Future.wait(
      _relays.map((relay) async {
        try {
          final channel = WebSocketChannel.connect(Uri.parse(relay));
          // v937: `WebSocketChannel.connect` NÃO lança de forma síncrona — a
          // falha de socket chega como erro ASSÍNCRONO no stream. Sem este
          // `ready` aguardado, um relay morto gerava "Unhandled Exception:
          // WebSocketException" no logcat e o `catch` abaixo nunca via o erro
          // (o Future.wait estourava e a lista voltava vazia). Mesmo bug que
          // o v858 corrigiu em fetchProofForOrder, mas este caminho ficou de
          // fora — e é justamente o que alimenta o painel do admin.
          await channel.ready.timeout(const Duration(seconds: 8));
          final subId = 'allres_${DateTime.now().millisecondsSinceEpoch % 100000}';
          final subId2 = 'allresA_${DateTime.now().millisecondsSinceEpoch % 100000}';
          final events = <Map<String, dynamic>>[];
          
          // Estratégia 1: Kind 1 com bro-resolucao
          // v616: limite elevado 100->500. Com 100, resoluções antigas eram
          // truncadas, fazendo disputas resolvidas reaparecerem como abertas
          // (sobretudo em install novo, onde a persistência local está vazia).
          channel.sink.add(jsonEncode(['REQ', subId, {
            'kinds': [1],
            '#t': ['bro-resolucao'],
            'limit': 500,
          }]));
          // Estratégia 2: Kind 30080 (audit) com bro-resolucao (v240)
          channel.sink.add(jsonEncode(['REQ', subId2, {
            'kinds': [kindBroPaymentProof],
            '#t': ['bro-resolucao'],
            'limit': 500,
          }]));
          
          int eoseCount = 0;
          await for (final msg in channel.stream.timeout(
            const Duration(seconds: 10), onTimeout: (sink) => sink.close())) {
            final data = jsonDecode(msg.toString());
            if (data is List && data.length >= 3 && data[0] == 'EVENT') {
              final ev = data[2] as Map<String, dynamic>;
              if (!_isEventSignatureValid(ev)) continue; // v662: rejeitar forjado
              events.add(ev);
            }
        if (data is List && data[0] == 'EOSE') {
          // v937: o incremento e OBRIGATORIO. Sem ele o break nunca dispara
          // e o laco so sai pelo timeout de 10s ? a busca de resolucoes
          // levava 10s em vez de ~36ms e o painel do admin (limite 10s)
          // recebia lista vazia. Regressao introduzida no v936 ao remover
          // os contadores de diagnostico.
          eoseCount++;
          if (eoseCount >= 2) break;
        }
          }
          
          channel.sink.add(jsonEncode(['CLOSE', subId]));
          channel.sink.add(jsonEncode(['CLOSE', subId2]));
          channel.sink.close();
          return events;
        } catch (_) {
          return <Map<String, dynamic>>[];
        }
      }),
    );
    
    // v980: algum relay respondeu? (lista vazia com relays OK != falha)
    _lastResolutionFetchHadRelays = results.any((r) => r.isNotEmpty);

    // Deduplicar por orderId, mantendo o mais recente
    final bestByOrderId = <String, Map<String, dynamic>>{};
    
    // v856 [SECURITY]: só o ADMIN pode resolver disputa. Antes este método
    // aceitava qualquer evento com assinatura válida — bastava um terceiro
    // publicar um `bro_dispute_resolution` falso para a disputa desaparecer
    // da aba "Abertas" do admin (e ser persistida localmente como resolvida
    // por markDisputeResolved). fetchDisputeResolution já fazia essa checagem;
    // este caminho em massa não fazia. Fail-closed: sem adminPubkey, nada vale.
    if (AppConfig.adminPubkey.isEmpty) {
      broLog('🚨 [SECURITY] adminPubkey NÃO configurado — fetchAllDisputeResolutions retorna vazio');
      return allResolutions;
    }

    for (final events in results) {
      for (final event in events) {
        try {
          if (event['pubkey'] != AppConfig.adminPubkey) {
            broLog('⚠️ REJEITADA resolução de não-admin: ${(event['pubkey'] as String?)?.substring(0, 8) ?? '?'}');
            continue;
          }
          final content = jsonDecode(event['content'] as String) as Map<String, dynamic>;
          if (content['type'] != 'bro_dispute_resolution') continue;
          final orderId = content['orderId'] as String? ?? '';
          if (orderId.isEmpty) continue;
          
          final createdAt = event['created_at'] as int? ?? 0;
          final existing = bestByOrderId[orderId];
          if (existing == null || createdAt > (existing['_createdAt'] as int? ?? 0)) {
            bestByOrderId[orderId] = {
              ...content,
              '_createdAt': createdAt,
              '_eventId': event['id'],
            };
          }
        } catch (_) {}
      }
    }
    
    allResolutions.addAll(bestByOrderId.values);
    broLog('📤 fetchAllDisputeResolutions: ${allResolutions.length} resoluções encontradas');
    return allResolutions;
  }

  /// Publica invoice de reembolso do admin no Nostr
  /// Quando o admin paga o provedor da própria carteira, publica um invoice
  /// para que o usuário pague o admin de volta automaticamente.
  Future<bool> publishAdminReimbursementInvoice({
    required String privateKey,
    required String orderId,
    required String adminInvoice,
    required int amountSats,
    String? userPubkey,
    String? reason, // v680: motivo da cobrança de mediação (opcional)
  }) async {
    try {
      final keychain = Keychain(privateKey);
      
      final content = jsonEncode({
        'type': 'bro_admin_reimbursement',
        'orderId': orderId,
        'adminInvoice': adminInvoice,
        'adminPubkey': keychain.public,
        'amountSats': amountSats,
        if (reason != null && reason.isNotEmpty) 'reason': reason, // v680
        'createdAt': DateTime.now().toIso8601String(),
      });
      
      final tags = [
        ['d', '${orderId}_admin_reimbursement'],
        ['t', broTag],
        ['t', 'bro-admin-reimbursement'],
        ['r', orderId],
        ['orderId', orderId],
      ];
      if (userPubkey != null && userPubkey.isNotEmpty) {
        tags.add(['p', userPubkey]);
      }
      
      final event = Event.from(
        kind: kindBroPaymentProof, // kind 30080
        tags: tags,
        content: content,
        privkey: keychain.private,
      );
      
      final results = await Future.wait(
        _relays.map((relay) => _publishToRelay(relay, event).catchError((_) => false)),
      );
      final successCount = results.where((r) => r).length;
      broLog('📤 publishAdminReimbursementInvoice: publicado em $successCount/${_relays.length} relays');
      return successCount > 0;
    } catch (e) {
      broLog('❌ publishAdminReimbursementInvoice EXCEPTION: $e');
      return false;
    }
  }

  /// v728: o PROVEDOR publica o invoice pro pagamento da mediação (resposta
  /// ao push admin_payment_request). #p = admin, d-tag fixa por ordem.
  Future<bool> publishAdminPaymentInvoice({
    required String privateKey,
    required String orderId,
    required String invoice,
    required int amountSats,
    required String adminPubkey,
  }) async {
    try {
      final keychain = Keychain(privateKey);
      final content = jsonEncode({
        'type': 'bro_admin_payment_invoice',
        'orderId': orderId,
        'invoice': invoice,
        'amountSats': amountSats,
        'providerPubkey': keychain.public,
        'createdAt': DateTime.now().toIso8601String(),
      });
      final event = Event.from(
        kind: kindBroPaymentProof,
        tags: [
          ['d', '${orderId}_admin_payment'],
          ['t', broTag],
          ['t', 'bro-admin-payment'],
          ['p', adminPubkey],
        ],
        content: content,
        privkey: keychain.private,
      );
      final results = await Future.wait(
        _relays.map((relay) => _publishToRelay(relay, event).catchError((_) => false)),
      );
      final ok = results.where((r) => r).isNotEmpty;
      broLog('📤 publishAdminPaymentInvoice: ${ok ? "OK" : "falhou"} (${orderId.substring(0, 8)})');
      return ok;
    } catch (e) {
      broLog('❌ publishAdminPaymentInvoice: $e');
      return false;
    }
  }

  /// v728: admin busca o invoice que o provedor publicou (mais recente).
  ///
  /// v856 [SECURITY]: `expectedPubkey` é OBRIGATÓRIO. Antes este método
  /// devolvia o evento mais recente com `#d: <orderId>_admin_payment` sem
  /// olhar quem assinou — qualquer pessoa podia publicar um invoice falso
  /// nessa d-tag e a admin pagaria para o atacante (o valor sai da carteira
  /// dela). Agora só aceita o evento assinado pelo provedor que ela mesma
  /// acionou via push.
  Future<Map<String, dynamic>?> fetchAdminPaymentInvoice(
    String orderId, {
    required String expectedPubkey,
  }) async {
    if (expectedPubkey.isEmpty) {
      broLog('🚨 [SECURITY] fetchAdminPaymentInvoice sem expectedPubkey — recusando');
      return null;
    }
    final allRelays = <String>[..._relays, ..._fallbackRelays];
    final results = await Future.wait(allRelays.map((relay) async {
      try {
        final events = await _fetchFromRelay(
          relay,
          kinds: [kindBroPaymentProof],
          tags: {'#d': ['${orderId}_admin_payment']},
          limit: 5,
        ).timeout(const Duration(seconds: 6), onTimeout: () => <Map<String, dynamic>>[]);
        Map<String, dynamic>? best;
        var bestTs = 0;
        for (final ev in events) {
          try {
            // _fetchFromRelay já validou a assinatura (Event.fromJson verify:true),
            // então ev['pubkey'] é autêntico — basta exigir que seja o provedor.
            if (ev['pubkey'] != expectedPubkey) {
              broLog('⚠️ [SECURITY] invoice de admin_payment de autor inesperado: ${(ev['pubkey'] as String?)?.substring(0, 8) ?? '?'} (esperado ${expectedPubkey.substring(0, 8)})');
              continue;
            }
            final content = ev['parsedContent'] ?? jsonDecode(ev['content']);
            if (content['type'] != 'bro_admin_payment_invoice') continue;
            final ts = ev['created_at'] as int? ?? 0;
            if (ts >= bestTs) { bestTs = ts; best = {...content, 'eventAuthor': ev['pubkey']}; }
          } catch (_) {}
        }
        return best;
      } catch (_) {
        return null;
      }
    }));
    for (final r in results) { if (r != null) return r; }
    return null;
  }

  /// v709: o DEVEDOR publica recibo do pagamento da cobrança de mediação —
  /// torna o pagamento auditável nos relays (antes invisível: Lightning não
  /// passa pelo Nostr e a admin só sabia olhando a própria carteira).
  Future<bool> publishMediationChargePaid({
    required String privateKey,
    required String orderId,
    required String adminPubkey,
    required int amountSats,
  }) async {
    try {
      final keychain = Keychain(privateKey);
      final content = jsonEncode({
        'type': 'bro_admin_reimbursement_paid',
        'orderId': orderId,
        'amountSats': amountSats,
        'paidBy': keychain.public,
        'paidAt': DateTime.now().toIso8601String(),
      });
      final tags = [
        ['d', '${orderId}_admin_reimbursement_paid'],
        ['t', broTag],
        ['t', 'bro-admin-reimbursement-paid'],
        ['r', orderId],
        ['orderId', orderId],
        ['p', adminPubkey],
      ];
      final event = Event.from(
        kind: kindBroPaymentProof,
        tags: tags,
        content: content,
        privkey: keychain.private,
      );
      final results = await Future.wait(
        _relays.map((relay) => _publishToRelay(relay, event).catchError((_) => false)),
      );
      final successCount = results.where((r) => r).length;
      broLog('📤 publishMediationChargePaid: publicado em $successCount/${_relays.length} relays');
      return successCount > 0;
    } catch (e) {
      broLog('❌ publishMediationChargePaid EXCEPTION: $e');
      return false;
    }
  }

  /// Busca invoice de reembolso do admin para uma ordem
  /// Retorna o adminInvoice se o admin já pagou o provedor
  Future<String?> fetchAdminReimbursementInvoice(String orderId) async {
    final results = await Future.wait(
      _relays.take(3).map((relay) async {
        try {
          final events = await _fetchFromRelay(
            relay,
            kinds: [kindBroPaymentProof],
            tags: {'#d': ['${orderId}_admin_reimbursement']},
            limit: 5,
          );
          for (final event in events) {
            try {
              // SEGURANÇA: só o admin pode redirecionar o invoice de reembolso.
              // _fetchFromRelay já verifica a assinatura (Event.fromJson verify:true),
              // então event['pubkey'] é autêntico — basta exigir que seja o admin.
              // Sem isso, qualquer um poderia publicar um invoice falso e desviar
              // o pagamento do usuário.
              final eventPubkey = event['pubkey'] as String?;
              // vSEC: FAIL-CLOSED — sem adminPubkey no build, rejeitar TUDO
              if (AppConfig.adminPubkey.isEmpty) {
                broLog('🚨 [SECURITY] adminPubkey NÃO configurado — rejeitando TODOS os invoices de reembolso');
                continue;
              }
              if (eventPubkey != AppConfig.adminPubkey) {
                broLog('⚠️ REJEITADO reembolso de não-admin: ${eventPubkey?.substring(0, 8) ?? '?'} (ordem ${orderId.substring(0, 8)})');
                continue;
              }
              final content = event['parsedContent'] ?? jsonDecode(event['content']);
              if (content['type'] == 'bro_admin_reimbursement' && content['orderId'] == orderId) {
                return content['adminInvoice'] as String?;
              }
            } catch (_) {}
          }
        } catch (_) {}
        return null;
      }),
    );
    for (final result in results) {
      if (result != null) return result;
    }
    return null;
  }

  /// v680: busca cobranças de mediação (bro_admin_reimbursement) destinadas a
  /// MIM (tag #p) — usado pelo autopay de cobranças de mediação. Só eventos
  /// ASSINADOS pelo admin (AppConfig.adminPubkey, fail-closed) e com assinatura válida.
  /// Retorna o mais recente por orderId.
  Future<List<Map<String, dynamic>>> fetchMyMediationCharges(String myPubkey) async {
    final byOrder = <String, Map<String, dynamic>>{};
    // vSEC: fail-closed — sem adminPubkey no build, nenhuma cobrança é válida
    if (AppConfig.adminPubkey.isEmpty) return [];
    final results = await Future.wait(
      _relays.map((relay) async {
        try {
          return await _fetchFromRelay(
            relay,
            kinds: [kindBroPaymentProof],
            tags: {'#p': [myPubkey], '#t': ['bro-admin-reimbursement']},
            limit: 50,
          );
        } catch (_) {
          return <Map<String, dynamic>>[];
        }
      }),
    );
    for (final events in results) {
      for (final event in events) {
        try {
          if (!_isEventSignatureValid(event)) continue; // v662
          if (event['pubkey'] != AppConfig.adminPubkey) continue; // só o admin
          final content = event['parsedContent'] ?? jsonDecode(event['content']);
          if (content['type'] != 'bro_admin_reimbursement') continue;
          final orderId = content['orderId'] as String?;
          final invoice = content['adminInvoice'] as String?;
          final amount = (content['amountSats'] as num?)?.toInt() ?? 0;
          if (orderId == null || orderId.isEmpty || invoice == null || invoice.isEmpty || amount <= 0) continue;
          final ts = event['created_at'] as int? ?? 0;
          final existing = byOrder[orderId];
          if (existing == null || ts > (existing['_ts'] as int)) {
            byOrder[orderId] = {
              'orderId': orderId,
              'amountSats': amount,
              'reason': content['reason'] as String? ?? '',
              '_ts': ts,
            };
          }
        } catch (_) {}
      }
    }
    final out = byOrder.values.toList()
      ..sort((a, b) => (a['_ts'] as int).compareTo(b['_ts'] as int));
    return out;
  }

  /// Publica resolução de disputa no Nostr (kind 1 com tag bro-resolucao)
  /// Chamado pelo admin ao resolver uma disputa a favor de uma das partes
  /// v621: Publica um evento em TODOS os relays, mas resolve assim que >=1
  /// confirmar — nao bloqueia esperando relays lentos (damus/nostr.band as vezes
  /// travam ~20s). Os demais relays continuam publicando em background
  /// (fire-and-forget) para durabilidade. Evita o falso-negativo "falha ao
  /// publicar" quando o evento na verdade JA entrou em pelo menos um relay.
  Future<bool> _publishToAnyRelay(Event event, String label) {
    final firstSuccess = Completer<bool>();
    int done = 0;
    int successCount = 0;
    for (final relay in _relays) {
      _publishToRelay(relay, event).then((ok) {
        if (ok) {
          successCount++;
          if (!firstSuccess.isCompleted) firstSuccess.complete(true);
        }
      }).catchError((_) {
        // erro por-relay ignorado — outros relays ainda podem confirmar
      }).whenComplete(() {
        done++;
        if (done == _relays.length) {
          broLog('📤 $label publicado em $successCount/${_relays.length} relays');
          if (!firstSuccess.isCompleted) firstSuccess.complete(false);
        }
      });
    }
    return firstSuccess.future;
  }

  Future<bool> publishDisputeResolution({
    required String privateKey,
    required String orderId,
    required String resolution, // 'resolved_user' ou 'resolved_provider'
    required String notes,
    String? userPubkey,
    String? providerId,
    bool semCulpado = false,
  }) async {
    try {
      // v975 [DINHEIRO]: so decisao de verdade. 'cancelled' e marca
      // automatica (backfill/30 dias), nao decisao do admin ? publicar
      // isso decidiria dinheiro que ninguem decidiu.
      if (resolution != 'resolved_user' &&
          resolution != 'resolved_provider') {
        broLog('publishDisputeResolution RECUSADO: resolution="$resolution" '
            'nao e decisao de admin (orderId='
            '${orderId.length >= 8 ? orderId.substring(0, 8) : orderId})');
        return false;
      }
      final keychain = Keychain(privateKey);
      broLog('📤 publishDisputeResolution START: orderId=$orderId resolution=$resolution adminPubkey=${keychain.public.substring(0, 8)}');

      // v993: "sem culpado" so existe no cancelamento (a favor do usuario).
      final semCulpadoValido = semCulpado && resolution == 'resolved_user';
      final loserPubkey = perdedorDaResolucao(
        resolution: resolution,
        userPubkey: userPubkey,
        providerId: providerId,
        semCulpado: semCulpadoValido,
      );

      final content = jsonEncode({
        'type': 'bro_dispute_resolution',
        'orderId': orderId,
        'resolution': resolution,
        'resolvedBy': 'admin',
        'adminPubkey': keychain.public,
        'notes': notes,
        'userPubkey': userPubkey,
        'providerId': providerId,
        'resolvedAt': DateTime.now().toIso8601String(),
        // v247: Marcar quem perdeu a disputa para tracking de reincidentes
        'loserPubkey': loserPubkey,
        'loserRole': loserPubkey == null
            ? null
            : (resolution == 'resolved_user' ? 'provider' : 'user'),
        if (semCulpadoValido) 'semCulpado': true,
      });
      
      final tags = [
        ['t', 'bro-resolucao'],
        ['t', broTag],
        ['r', orderId],
      ];
      
      // Notificar ambas as partes
      if (userPubkey != null && userPubkey.isNotEmpty) {
        tags.add(['p', userPubkey]);
      }
      if (providerId != null && providerId.isNotEmpty) {
        tags.add(['p', providerId]);
      }
      
      // v247: Tag do perdedor para busca de reincidentes
      if (loserPubkey != null && loserPubkey.isNotEmpty) {
        tags.add(['t', 'bro-dispute-loser-$loserPubkey']);
      }
      
      final event = Event.from(
        kind: 1,
        tags: tags,
        content: content,
        privkey: keychain.private,
      );
      
      // v621: Resolve assim que >=1 relay confirmar (nao espera os lentos).
      final anyPublished = await _publishToAnyRelay(
        event,
        'publishDisputeResolution: kind 1 (orderId=${orderId.substring(0, 8)}, resolution=$resolution)',
      );
      
      // AUDITABILIDADE: Publicar também como kind 30080 com tags de status
      // Isso permite que QUALQUER pessoa busque a resolução pela cadeia de eventos da ordem
      try {
        final auditContent = jsonEncode({
          'type': 'bro_dispute_resolution',
          'orderId': orderId,
          'resolution': resolution,
          'resolvedBy': 'admin',
          'adminPubkey': keychain.public,
          'notes': notes,
          'userPubkey': userPubkey,
          'providerId': providerId,
          'resolvedAt': DateTime.now().toIso8601String(),
          // v935 [REVERTIDO da v893]: o status publicado volta a ser
          // 'cancelled' (usuario ganhou) / 'completed' (provedor ganhou).
          //
          // A v893 publicava 'disputed' nos DOIS desfechos para corrigir um
          // problema de ROTULO ("CANCELLED" no historico do provedor). Mas
          // isso quebrou dinheiro:
          //   - 'completed' era o gatilho do pagamento automatico ao provedor
          //     vencedor (order_provider.dart:6445 -> disputePaymentPending).
          //     Publicando 'disputed', o gatilho sumia.
          //   - o sync local converte resolved_provider -> 'completed' e
          //     resolved_user -> 'cancelled' (order_provider.dart:6443-6446).
          //     Publicar 'disputed' criava divergencia entre o relay e o app,
          //     a mesma classe do loop zumbi v810-v812.
          //
          // O rotulo correto ("Resolvida por mediacao") vem dos DADOS da
          // resolucao na tela (resolutionOutcome), nao do status publicado.
          'status': resolution == 'resolved_user' ? 'cancelled' : 'completed',
          'resolutionOutcome': resolution,
          if (semCulpadoValido) 'semCulpado': true,
        });
        
        final auditTags = [
          ['d', '${orderId}_resolution'],
          ['t', broTag],
          ['t', 'bro-resolucao'],
          ['t', 'status-${resolution == 'resolved_user' ? 'cancelled' : 'completed'}'],
          ['r', orderId],
          ['orderId', orderId],
        ];
        if (userPubkey != null && userPubkey.isNotEmpty) auditTags.add(['p', userPubkey]);
        if (providerId != null && providerId.isNotEmpty) auditTags.add(['p', providerId]);
        
        final auditEvent = Event.from(
          kind: kindBroPaymentProof, // kind 30080 - na cadeia de eventos da ordem
          tags: auditTags,
          content: auditContent,
          privkey: keychain.private,
        );
        
        // v621: idem — retorna assim que >=1 relay confirmar o evento de auditoria.
        final auditPublished = await _publishToAnyRelay(
          auditEvent,
          'publishDisputeResolution: kind 30080 (audit)',
        );
        if (!auditPublished) {
          broLog('⚠️ Audit event (kind 30080) não confirmado em nenhum relay');
        }
      } catch (e) {
        broLog('⚠️ Audit event (kind 30080) falhou: $e');
      }
      
      return anyPublished;
    } catch (e) {
      broLog('❌ publishDisputeResolution EXCEPTION: $e');
      return false;
    }
  }

  /// v993: quem a resolucao marca como perdedor. "Sem culpado" (so existe a
  /// favor do usuario) nao marca ninguem.
  static String? perdedorDaResolucao({
    required String resolution,
    String? userPubkey,
    String? providerId,
    bool semCulpado = false,
  }) {
    if (resolution == 'resolved_user') return semCulpado ? null : providerId;
    if (resolution == 'resolved_provider') return userPubkey;
    return null;
  }

  /// v993: papel de [pubkey] na derrota ('provider'/'user'), ou null se a
  /// resolucao nao conta contra ele. So vale decisao assinada pela admin
  /// (regra v856) e "sem culpado" nao conta.
  static String? papelNaDerrota({
    required Map<String, dynamic> content,
    required String pubkey,
    required String autor,
    required String adminPubkey,
  }) {
    if (adminPubkey.isEmpty || autor != adminPubkey) return null;
    if (content['semCulpado'] == true) return null;
    if (content['loserPubkey'] == pubkey) {
      return content['loserRole'] as String? ?? 'unknown';
    }
    final resolution = content['resolution'];
    if (resolution == 'resolved_user' && content['providerId'] == pubkey) {
      return 'provider';
    }
    if (resolution == 'resolved_provider' && content['userPubkey'] == pubkey) {
      return 'user';
    }
    return null;
  }

  /// v247: Busca quantas disputas um pubkey perdeu (como user ou provider)
  /// Retorna lista de resoluções onde o pubkey foi o perdedor
  Future<List<Map<String, dynamic>>> fetchDisputeLosses(String pubkey) async {
    final losses = <Map<String, dynamic>>[];
    final seenOrderIds = <String>{};
    
    try {
      // Buscar resoluções onde o pubkey é uma das partes
      // Estratégia 1: Buscar por tag de perdedor (v247+)
      final relayResults1 = await Future.wait(
        _relays.take(3).map((relay) =>
          _fetchFromRelay(relay, kinds: [1], 
            tags: {'#t': ['bro-dispute-loser-$pubkey']}, 
            limit: 50,
          ).catchError((_) => <Map<String, dynamic>>[])
        ),
      );
      
      // Estratégia 2: Buscar por #p tag (resoluções antigas)
      final relayResults2 = await Future.wait(
        _relays.take(3).map((relay) =>
          _fetchFromRelay(relay, kinds: [1], 
            tags: {'#t': ['bro-resolucao'], '#p': [pubkey]}, 
            limit: 50,
          ).catchError((_) => <Map<String, dynamic>>[])
        ),
      );
      
      final allResults = [...relayResults1, ...relayResults2];
      
      for (final events in allResults) {
          for (final event in events) {
            try {
              final content = event['parsedContent'] ?? jsonDecode(event['content'] ?? '{}');
              if (content['type'] != 'bro_dispute_resolution') continue;
              
              final orderId = content['orderId'] as String? ?? '';
              if (seenOrderIds.contains(orderId)) continue;

              final resolution = content['resolution'] as String? ?? '';
              final loserRole = papelNaDerrota(
                content: Map<String, dynamic>.from(content as Map),
                pubkey: pubkey,
                autor: event['pubkey'] as String? ?? '',
                adminPubkey: AppConfig.adminPubkey,
              );

              if (loserRole != null) {
                seenOrderIds.add(orderId);
                losses.add({
                  'orderId': orderId,
                  'resolution': resolution,
                  'loserRole': loserRole,
                  'resolvedAt': content['resolvedAt'] ?? '',
                  'notes': content['notes'] ?? '',
                });
              }
            } catch (_) {}
          }
        }
      
      broLog('📊 fetchDisputeLosses($pubkey): ${losses.length} derrotas');
    } catch (e) {
      broLog('❌ fetchDisputeLosses EXCEPTION: $e');
    }
    
    return losses;
  }

  /// Publica mensagem do mediador no Nostr (kind 1, tag bro-mediacao)
  /// Permite o admin enviar mensagem direta para user, provider ou ambos
  Future<bool> publishMediatorMessage({
    required String privateKey,
    required String orderId,
    required String message,
    required String target, // 'user', 'provider', 'both'
    String? userPubkey,
    String? providerId,
    List<String>? allProviderIds, // v649: duplo aceite — todos os provedores
  }) async {
    try {
      final keychain = Keychain(privateKey);
      
      final content = jsonEncode({
        'type': 'bro_mediator_message',
        'orderId': orderId,
        'message': message,
        'target': target,
        'adminPubkey': keychain.public,
        'userPubkey': userPubkey,
        'providerId': providerId,
        'sentAt': DateTime.now().toIso8601String(),
      });
      
      final tags = [
        ['t', 'bro-mediacao'],
        ['t', broTag],
        ['r', orderId],
      ];
      
      if ((target == 'user' || target == 'both') && userPubkey != null && userPubkey.isNotEmpty) {
        tags.add(['p', userPubkey]);
      }
      // v649: com duplo aceite, marcar TODOS os provedores (allProviderIds);
      // senão, só o providerId (canônico).
      final providerTags = (allProviderIds != null && allProviderIds.isNotEmpty)
          ? allProviderIds
          : [if (providerId != null && providerId.isNotEmpty) providerId];
      if (target == 'provider' || target == 'both') {
        for (final pk in providerTags) {
          if (pk.isNotEmpty && !tags.any((t) => t.length > 1 && t[0] == 'p' && t[1] == pk)) {
            tags.add(['p', pk]);
          }
        }
      }
      
      final event = Event.from(kind: 1, tags: tags, content: content, privkey: keychain.private);
      
      final results = await Future.wait(
        _relays.map((relay) => _publishToRelay(relay, event).catchError((_) => false)),
      );
      
      final successCount = results.where((r) => r).length;
      broLog('📤 publishMediatorMessage: publicado em $successCount/${_relays.length} relays (target=$target, orderId=${orderId.substring(0, 8)})');
      return successCount > 0;
    } catch (e) {
      broLog('❌ publishMediatorMessage EXCEPTION: $e');
      return false;
    }
  }

  // Instância NIP-04 para DMs do admin
  final _nip04 = Nip04Service();

  /// v239: Envia DM NIP-04 (kind 4) do admin para um pubkey específico.
  /// Isso garante que o destinatário veja a mensagem na caixa de entrada Nostr,
  /// mesmo em versões antigas do app que não suportam bro-mediacao.
  Future<bool> sendAdminNip04DM({
    required String adminPrivateKey,
    required String recipientPubkey,
    required String message,
  }) async {
    try {
      if (recipientPubkey.isEmpty) {
        broLog('⚠️ sendAdminNip04DM: recipientPubkey vazia, pulando');
        return false;
      }

      final keychain = Keychain(adminPrivateKey);
      
      // Criptografar mensagem usando NIP-04
      final encryptedContent = _nip04.encrypt(
        message,
        adminPrivateKey,
        recipientPubkey,
      );
      
      // Criar evento kind 4 (NIP-04 DM)
      final event = Event.from(
        kind: 4,
        tags: [['p', recipientPubkey]],
        content: encryptedContent,
        privkey: keychain.private,
      );
      
      final results = await Future.wait(
        _relays.map((relay) => _publishToRelay(relay, event).catchError((_) => false)),
      );
      
      final successCount = results.where((r) => r).length;
      broLog('📨 sendAdminNip04DM: DM enviada para ${recipientPubkey.substring(0, 16)}... '
          'em $successCount/${_relays.length} relays');
      return successCount > 0;
    } catch (e) {
      broLog('❌ sendAdminNip04DM EXCEPTION: $e');
      return false;
    }
  }

  /// v1003: o conteúdo é uma resolução de disputa? Só decide o LOG da
  /// rejeição por pubkey em [fetchDisputeResolution], nunca a rejeição.
  static bool _conteudoEhResolucao(Object? content) {
    try {
      final m = jsonDecode(content as String);
      return m is Map && m['type'] == 'bro_dispute_resolution';
    } catch (_) {
      return false;
    }
  }

  /// Busca resolução de disputa para uma ordem específica (kind 1, tag bro-resolucao)
  /// Retorna o mapa de resolução ou null se não encontrada
  Future<Map<String, dynamic>?> fetchDisputeResolution(String orderId) async {
    try {
      // v815: REMOVIDA a exigência de '#t bro-resolucao' — resoluções de builds
      // antigos (ex.: 20/10, disputa 2706f28d) não carregam essa tag e ficavam
      // invisíveis PRA SEMPRE: a disputa ressurgia como aberta em qualquer
      // install novo (marca local morre no reinstall). A guarda real já está
      // abaixo: type==bro_dispute_resolution + assinatura Schnorr válida +
      // pubkey == adminPubkey (fail-closed). O #t era redundante E excluía
      // legado. READ-ONLY: isto só LÊ o relay — não publica nada, não dispara
      // pagamento (re-resolver republicaria resolved_provider e o autopay
      // v801 pagaria de novo — por isso o conserto é na LEITURA).
      // v815b: o #r TAMBÉM varia — builds antigos gravavam o PREFIXO de 8 chars
      // em vez do UUID completo. Tentar os dois, senão a resolução velha
      // continua invisível (a de outubro sobreviveu ao v815 por isso).
      final rTags = <String>[orderId];
      if (orderId.length > 8) rTags.add(orderId.substring(0, 8));
      final filter = {
        'kinds': [1],
        '#r': rTags,
        'limit': 5,
      };
      
      Map<String, dynamic>? latestResolution;
      int latestTimestamp = 0;
      
      for (final relay in _relays.take(3)) {
        try {
          final channel = WebSocketChannel.connect(Uri.parse(relay));
          // v937: sem o `ready` aguardado a falha de socket vira erro
          // assíncrono não tratado e escapa do try/catch abaixo.
          await channel.ready.timeout(const Duration(seconds: 8));
          final subId = 'res_${orderId.substring(0, 8)}_${DateTime.now().millisecondsSinceEpoch % 10000}';
          
          channel.sink.add(jsonEncode(['REQ', subId, filter]));
          
          await for (final msg in channel.stream.timeout(const Duration(seconds: 8), onTimeout: (sink) => sink.close())) {
            final data = jsonDecode(msg.toString());
            if (data is List && data.length >= 3 && data[0] == 'EVENT') {
              final eventData = data[2] as Map<String, dynamic>;
              final createdAt = eventData['created_at'] as int? ?? 0;
              
              if (createdAt > latestTimestamp) {
                try {
                  // SEGURANÇA: verificar a assinatura do evento (este caminho usa
                  // WebSocket cru, sem passar pelo _fetchFromRelay que já valida).
                  // Sem isso, um relay malicioso poderia servir um evento forjado.
                  try {
                    Event.fromJson(eventData, verify: true);
                  } catch (_) {
                    continue;
                  }
                  // SEGURANÇA: só o admin pode resolver disputa. Após a verificação
                  // de assinatura acima, eventData['pubkey'] é autêntico.
                  final eventPubkey = eventData['pubkey'] as String?;
                  // vSEC: FAIL-CLOSED — sem adminPubkey no build, rejeitar TUDO
                  if (AppConfig.adminPubkey.isEmpty) {
                    broLog('🚨 [SECURITY] adminPubkey NÃO configurado — rejeitando TODAS as resoluções de disputa');
                    continue;
                  }
                  if (eventPubkey != AppConfig.adminPubkey) {
                    // v1003: o filtro (#r = ordem) também traz a abertura da
                    // disputa, as evidências e o chat. O log antigo fazia a
                    // ABERTURA da disputa parecer uma resolução assinada pela

                    // A rejeição continua valendo para QUALQUER evento.
                    if (_conteudoEhResolucao(eventData['content'])) {
                      broLog('⚠️ REJEITADO resolução de não-admin: ${eventPubkey?.substring(0, 8) ?? '?'} (ordem ${orderId.substring(0, 8)})');
                    }
                    continue;
                  }
                  final contentMap = jsonDecode(eventData['content'] as String) as Map<String, dynamic>;
                  if (contentMap['type'] == 'bro_dispute_resolution') {
                    latestResolution = contentMap;
                    latestTimestamp = createdAt;
                  }
                } catch (_) {}
              }
            }
            if (data is List && data[0] == 'EOSE') break;
          }
          
          channel.sink.add(jsonEncode(['CLOSE', subId]));
          channel.sink.close();
        } catch (_) {}
      }
      
      if (latestResolution != null) {
        broLog('✅ fetchDisputeResolution: resolução encontrada para ${orderId.substring(0, 8)} - ${latestResolution['resolution']}');
      } else {
        broLog('🔍 fetchDisputeResolution: nenhuma resolução para ${orderId.substring(0, 8)}');
      }
      
      return latestResolution;
    } catch (e) {
      broLog('❌ fetchDisputeResolution EXCEPTION: $e');
      return null;
    }
  }

  /// Busca TODAS as mensagens de mediação de uma ordem (admin vê tudo)
  /// Diferente de fetchMediatorMessages que filtra por pubkey do destinatário
  Future<List<Map<String, dynamic>>> fetchAllMediatorMessagesForOrder(String orderId) async {
    try {
      final filter = <String, dynamic>{
        'kinds': [1],
        '#t': ['bro-mediacao'],
        '#r': [orderId],
        'limit': 50,
      };
      
      final messages = <Map<String, dynamic>>[];
      // v645d: agregar TODOS os relays + fallback (antes só take(3)); dedup por
      // eventId (a checagem por sentAt+message deixava passar duplicata de
      // relays distintos quando o conteúdo diferia em campos internos).
      final seenIds = <String>{};
      final allRelays = <String>[..._relays, ..._fallbackRelays];
      
      for (final relay in allRelays) {
        try {
          final channel = WebSocketChannel.connect(Uri.parse(relay));
          // v937: sem o `ready` aguardado a falha de socket vira erro
          // assíncrono não tratado e escapa do try/catch abaixo.
          await channel.ready.timeout(const Duration(seconds: 8));
          final subId = 'medord_${orderId.substring(0, 8)}_${DateTime.now().millisecondsSinceEpoch % 10000}';
          
          channel.sink.add(jsonEncode(['REQ', subId, filter]));
          
          await for (final msg in channel.stream.timeout(const Duration(seconds: 8), onTimeout: (sink) => sink.close())) {
            final data = jsonDecode(msg.toString());
            if (data is List && data.length >= 3 && data[0] == 'EVENT') {
              final eventData = data[2] as Map<String, dynamic>;
              if (!_isEventSignatureValid(eventData)) continue; // v662
              try {
                final content = jsonDecode(eventData['content'] as String) as Map<String, dynamic>;
                if (content['type'] == 'bro_mediator_message') {
                  content['eventCreatedAt'] = eventData['created_at'];
                  content['eventId'] = eventData['id'];
                  final id = (eventData['id'] as String? ?? '');
                  if (id.isNotEmpty && !seenIds.contains(id)) {
                    seenIds.add(id);
                    messages.add(content);
                  }
                }
              } catch (_) {}
            }
            if (data is List && data[0] == 'EOSE') break;
          }
          
          channel.sink.add(jsonEncode(['CLOSE', subId]));
          channel.sink.close();
        } catch (_) {}
      }
      
      // Ordenar por data (mais antiga primeiro para exibir como chat)
      messages.sort((a, b) => (a['eventCreatedAt'] as int? ?? 0).compareTo(b['eventCreatedAt'] as int? ?? 0));
      broLog('📨 fetchAllMediatorMessagesForOrder: ${messages.length} mensagens para ordem ${orderId.substring(0, 8)}');
      return messages;
    } catch (e) {
      broLog('❌ fetchAllMediatorMessagesForOrder EXCEPTION: $e');
      return [];
    }
  }

  /// Busca mensagens do mediador para um usuário ou provedor específico
  /// Retorna lista de mensagens relevantes
  Future<List<Map<String, dynamic>>> fetchMediatorMessages(String pubkey, {String? orderId}) async {
    try {
      final filter = <String, dynamic>{
        'kinds': [1],
        '#t': ['bro-mediacao'],
        '#p': [pubkey],
        'limit': 20,
      };
      if (orderId != null) {
        filter['#r'] = [orderId];
      }
      
      final messages = <Map<String, dynamic>>[];
      
      for (final relay in _relays.take(3)) {
        try {
          final channel = WebSocketChannel.connect(Uri.parse(relay));
          // v937: sem o `ready` aguardado a falha de socket vira erro
          // assíncrono não tratado e escapa do try/catch abaixo.
          await channel.ready.timeout(const Duration(seconds: 8));
          final subId = 'med_${pubkey.substring(0, 8)}_${DateTime.now().millisecondsSinceEpoch % 10000}';
          
          channel.sink.add(jsonEncode(['REQ', subId, filter]));
          
          await for (final msg in channel.stream.timeout(const Duration(seconds: 8), onTimeout: (sink) => sink.close())) {
            final data = jsonDecode(msg.toString());
            if (data is List && data.length >= 3 && data[0] == 'EVENT') {
              final eventData = data[2] as Map<String, dynamic>;
              if (!_isEventSignatureValid(eventData)) continue; // v662
              try {
                final content = jsonDecode(eventData['content'] as String) as Map<String, dynamic>;
                if (content['type'] == 'bro_mediator_message') {
                  content['eventCreatedAt'] = eventData['created_at'];
                  final existing = messages.any((m) => m['sentAt'] == content['sentAt'] && m['orderId'] == content['orderId']);
                  if (!existing) messages.add(content);
                }
              } catch (_) {}
            }
            if (data is List && data[0] == 'EOSE') break;
          }
          
          channel.sink.add(jsonEncode(['CLOSE', subId]));
          channel.sink.close();
        } catch (_) {}
      }
      
      messages.sort((a, b) => (b['eventCreatedAt'] as int? ?? 0).compareTo(a['eventCreatedAt'] as int? ?? 0));
      broLog('📨 fetchMediatorMessages: ${messages.length} mensagens para ${pubkey.substring(0, 8)}');
      return messages;
    } catch (e) {
      broLog('❌ fetchMediatorMessages EXCEPTION: $e');
      return [];
    }
  }

  /// v236: Publica evidência de disputa (foto + texto) por qualquer parte
  /// Usado por usuário e provedor para enviar provas durante a mediação
  Future<bool> publishDisputeEvidence({
    required String privateKey,
    required String orderId,
    required String senderRole, // 'user' ou 'provider'
    String? imageBase64, // foto em base64
    String? description, // texto descritivo
  }) async {
    try {
      final keychain = Keychain(privateKey);
      
      // v247: Verificar tamanho da imagem antes de enviar
      // Reduzir se muito grande para caber nos relays (limite ~64KB para evento)
      String? finalImage = imageBase64;
      if (finalImage != null && finalImage.isNotEmpty) {
        final imageBytes = finalImage.length;
        broLog('📏 Evidência imagem: ${(imageBytes / 1024).toStringAsFixed(1)}KB base64');
        // v786 (R1): defesa em profundidade — clientes antigos (v247) enviavam
        // base64 cru que podia estourar o plaintext NIP-44 (65535 bytes) e virar
        // tela preta no receptor. A escada do helper encaixa no teto mantendo a
        // imagem nítida; se já está dentro do teto, volta como está (sem
        // recompressão — regra da Carol: nunca degradar o que já é legível).
        if (imageBytes > kNip44MaxImageBase64) {
          try {
            final decoded = base64Decode(finalImage.split(',').last);
            final compressed = compressImageToBase64ForNip44(decoded);
            if (compressed.isNotEmpty && compressed.length <= kNip44MaxImageBase64) {
              finalImage = compressed;
              broLog('🖼️ [R1] Evidência recomprimida no gate: ${(finalImage.length / 1024).toStringAsFixed(1)}KB base64');
            } else {
              broLog('⚠️ [R1] Evidência acima do teto NIP-44 mesmo após compress — abortando envio da imagem');
              finalImage = null;
            }
          } catch (e) {
            broLog('⚠️ [R1] Falha ao recomprimir evidência: $e — abortando envio da imagem');
            finalImage = null;
          }
        }
      }
      
      final contentMap = {
        'type': 'bro_dispute_evidence',
        'orderId': orderId,
        'senderRole': senderRole,
        'senderPubkey': keychain.public,
        'sentAt': DateTime.now().toIso8601String(),
      };
      if (description != null && description.isNotEmpty) {
        contentMap['description'] = description;
      }
      if (finalImage != null && finalImage.isNotEmpty) {
        contentMap['image'] = finalImage;
      }
      
      final plainContent = jsonEncode(contentMap);
      
      // 🔒 Criptografar conteúdo com NIP-44 entre remetente e admin
      // Apenas o admin (mediador) pode descriptografar as evidências
      String content;
      try {
        content = jsonEncode({
          'encrypted': true,
          'encryption': 'nip44v2',
          'senderPubkey': keychain.public,
          'payload': _nip44.encryptBetween(plainContent, keychain.private, AppConfig.adminPubkey),
        });
        broLog('🔐 Evidência criptografada com NIP-44 para admin');
      } catch (e) {
        broLog('⚠️ Falha ao criptografar evidência: $e — abortando envio por segurança');
        return false; // NÃO enviar em plaintext — dados sensíveis
      }
      
      final event = Event.from(
        kind: 1,
        tags: [
          ['t', 'bro-disputa-evidencia'],
          ['t', broTag],
          ['r', orderId],
          ['p', AppConfig.adminPubkey],
        ],
        content: content,
        privkey: keychain.private,
      );
      
      final results = await Future.wait(
        _relays.map((relay) async {
          try {
            return await _publishToRelay(relay, event);
          } catch (_) {
            return false;
          }
        }),
      );
      
      final successCount = results.where((r) => r).length;
      broLog('📤 publishDisputeEvidence: $senderRole enviou evidência para ordem ${orderId.substring(0, 8)}, $successCount relays');
      return successCount > 0;
    } catch (e) {
      broLog('❌ publishDisputeEvidence EXCEPTION: $e');
      return false;
    }
  }

  /// v645e: O PROVEDOR publica uma cópia do comprovante criptografada para o
  /// admin quando a ordem entra em disputa. Necessário porque o evento
  /// bro_complete (kind 30081) OMITE a cópia do admin p/ caber no limite de
  /// tamanho do relay (v444) — o comprovante vai cifrado só p/ o usuário
  /// (proofImage_nip44). O admin não tem a chave do usuário, então via a prova
  /// "sumir" na mediação. Aqui o provedor (dono da imagem, guardada localmente
  /// em metadata['proofImage'] ao completar) re-encripta p/ o admin num kind 1
  /// separado, pequeno o suficiente p/ os relays. Admin lê em fetchProofForOrder
  /// via 'proofImage_nip44_admin' (já implementado).
  Future<bool> publishProofCopyForAdmin({
    required String privateKey,
    required String orderId,
    required String proofImageBase64,
  }) async {
    try {
      if (AppConfig.adminPubkey.isEmpty) {
        broLog('⚠️ publishProofCopyForAdmin: adminPubkey vazio, pulando');
        return false;
      }
      if (proofImageBase64.isEmpty) return false;
      final keychain = Keychain(privateKey);
      final adminCopy = _nip44.encryptBetween(
        proofImageBase64,
        keychain.private,
        AppConfig.adminPubkey,
      );
      final content = jsonEncode({
        'type': 'bro_dispute_evidence',
        'orderId': orderId,
        'senderRole': 'provider',
        'senderPubkey': keychain.public,
        'sentAt': DateTime.now().toIso8601String(),
        'description': '[Cópia do comprovante para mediação]',
        'proofImage_nip44_admin': adminCopy,
      });
      final event = Event.from(
        kind: 1,
        tags: [
          ['t', 'bro-disputa-evidencia'],
          ['t', broTag],
          ['r', orderId],
          ['p', AppConfig.adminPubkey],
        ],
        content: content,
        privkey: keychain.private,
      );
      final results = await Future.wait(
        _relays.map((relay) async {
          try { return await _publishToRelay(relay, event); } catch (_) { return false; }
        }),
      );
      final ok = results.where((r) => r).length;
      broLog('📤 publishProofCopyForAdmin: ordem ${orderId.substring(0, 8)} → $ok/${_relays.length} relays');
      return ok > 0;
    } catch (e) {
      broLog('❌ publishProofCopyForAdmin EXCEPTION: $e');
      return false;
    }
  }
  
  /// v236: Busca todas as evidências de disputa para uma ordem
  /// Retorna lista de evidências de ambas as partes, ordenadas por data
  /// Se adminPrivateKey for fornecido, tenta descriptografar conteúdo NIP-44
  Future<List<Map<String, dynamic>>> fetchDisputeEvidence(String orderId, {String? adminPrivateKey}) async {
    final evidences = <Map<String, dynamic>>[];
    
    try {
      // v645d: agregar TODOS os relays + fallback (antes só take(3) e parava no
      // 1º que respondesse). Evidências ficam espalhadas (prova só no damus,
      // prints divididos entre damus e primal) — parar cedo fazia a tela mostrar
      // um subconjunto e, ao recarregar de outro relay, repetir/sumir itens.
      final allRelays = <String>[..._relays, ..._fallbackRelays];
      for (final relay in allRelays) {
        try {
          final channel = WebSocketChannel.connect(Uri.parse(relay));
          // v937: idem — sem o `ready` aguardado a falha de socket vira
          // erro assíncrono não tratado e escapa do try/catch.
          await channel.ready.timeout(const Duration(seconds: 8));
          final subId = 'evid_${orderId.substring(0, 8)}_${DateTime.now().millisecondsSinceEpoch % 10000}';
          
          channel.sink.add(jsonEncode(['REQ', subId, {
            'kinds': [1],
            '#t': ['bro-disputa-evidencia'],
            '#r': [orderId],
            'limit': 50,
          }]));
          
          await for (final msg in channel.stream.timeout(const Duration(seconds: 8), onTimeout: (sink) => sink.close())) {
            final data = jsonDecode(msg.toString());
            if (data is List && data.length >= 3 && data[0] == 'EVENT') {
              try {
                final eventData = data[2] as Map<String, dynamic>;
                if (!_isEventSignatureValid(eventData)) continue; // v662
                final eventId = eventData['id'] as String? ?? '';
                final eventPubkey = eventData['pubkey'] as String? ?? '';
                final createdAt = eventData['created_at'] as int? ?? 0;
                final createdAtIso = createdAt > 0
                    ? DateTime.fromMillisecondsSinceEpoch(createdAt * 1000, isUtc: true).toIso8601String()
                    : '';
                var content = jsonDecode(eventData['content'] as String) as Map<String, dynamic>;
                
                final isEncrypted = content['encrypted'] == true && content['encryption'] == 'nip44v2';
                final outerSenderPubkey = content['senderPubkey'] as String? ?? eventPubkey;
                
                // 🔓 Tentar descriptografar se o conteúdo está criptografado com NIP-44
                if (isEncrypted) {
                  bool decrypted = false;
                  if (adminPrivateKey != null) {
                    try {
                      final payload = content['payload'] as String;
                      final plain = _nip44.decryptBetween(payload, adminPrivateKey, outerSenderPubkey);
                      content = jsonDecode(plain) as Map<String, dynamic>;
                      decrypted = true;
                      broLog('🔓 Evidência descriptografada de ${outerSenderPubkey.substring(0, 8)}');
                    } catch (e) {
                      broLog('⚠️ Falha ao descriptografar evidência: $e');
                    }
                  }
                  if (!decrypted) {
                    // v-fix: NÃO descartar evidência não-descriptografável.
                    // orderId/type/senderRole ficam DENTRO do payload cifrado, então
                    // sem descriptografar o guard antigo descartava tudo silenciosamente.
                    // Aqui retornamos os metadados disponíveis (o que ficou no relay),
                    // para o admin ver que a evidência EXISTE mesmo sem a imagem.
                    content = <String, dynamic>{
                      'orderId': orderId,
                      'type': 'bro_dispute_evidence',
                      'senderPubkey': outerSenderPubkey,
                      'encrypted': true,
                      'decryptable': false,
                      'sentAt': createdAtIso,
                      'description': adminPrivateKey == null
                          ? '[Evidência criptografada — faça login com a identidade admin (ADMIN_PUBKEY) para visualizar o conteúdo]'
                          : '[Evidência criptografada — não foi possível descriptografar com a identidade atual. O conteúdo foi cifrado para o ADMIN_PUBKEY configurado no build.]',
                      'image': null,
                    };
                  } else {
                    content['decryptable'] = true;
                  }
                }
                
                if (content['orderId'] == orderId && content['type'] == 'bro_dispute_evidence') {
                  // Evitar duplicatas por eventId
                  if (!evidences.any((e) => e['eventId'] == eventId)) {
                    content['eventId'] = eventId;
                    // Garantir sentAt/senderPubkey para ordenação e exibição
                    content['sentAt'] = (content['sentAt'] as String?)?.isNotEmpty == true
                        ? content['sentAt']
                        : createdAtIso;
                    content['senderPubkey'] = content['senderPubkey'] ?? outerSenderPubkey;
                    evidences.add(content);
                  }
                }
              } catch (_) {}
            }
            if (data is List && data[0] == 'EOSE') break;
          }
          
          channel.sink.add(jsonEncode(['CLOSE', subId]));
          channel.sink.close();
          
          // v645d: NÃO parar ao achar evidências — continuar agregando os demais
          // relays (dedup por eventId abaixo já impede duplicata).
        } catch (e) {
          broLog('⚠️ fetchDisputeEvidence relay error: $e');
        }
      }
      
      // Ordenar por data (mais antiga primeiro)
      evidences.sort((a, b) {
        final aDate = a['sentAt'] as String? ?? '';
        final bDate = b['sentAt'] as String? ?? '';
        return aDate.compareTo(bDate);
      });
      
      broLog('📥 fetchDisputeEvidence: ${evidences.length} evidências para ${orderId.substring(0, 8)}');
      return evidences;
    } catch (e) {
      broLog('❌ fetchDisputeEvidence EXCEPTION: $e');
      return [];
    }
  }

  /// v631: Chat de disputa visível às 3 partes (comprador, provedor, admin).
  /// Cada mensagem é cifrada par-a-par (NIP-44) para as OUTRAS duas partes,
  /// então o evento carrega um payload por destinatário. O próprio remetente
  /// consegue redescriptografar seus payloads (segredo ECDH é simétrico).
  Future<bool> publishDisputeChatMessage({
    required String privateKey,
    required String orderId,
    required String message,
    required String senderRole, // 'user' | 'provider' | 'admin'
    required List<String> recipientPubkeys, // as OUTRAS duas partes
  }) async {
    try {
      final keychain = Keychain(privateKey);
      final myPub = keychain.public;

      // Cifrar a mensagem separadamente para cada destinatário (par-a-par).
      final payloads = <String, String>{};
      for (final rp in recipientPubkeys) {
        if (rp.isEmpty || rp == myPub) continue;
        if (payloads.containsKey(rp)) continue;
        try {
          payloads[rp] = _nip44.encryptBetween(message, keychain.private, rp);
        } catch (e) {
          broLog('⚠️ Falha ao cifrar chat p/ ${rp.substring(0, 8)}: $e');
        }
      }
      if (payloads.isEmpty) {
        broLog('❌ publishDisputeChatMessage: nenhum destinatário válido/cifrável');
        return false;
      }

      final content = jsonEncode({
        'type': 'bro_dispute_chat',
        'orderId': orderId,
        'senderRole': senderRole,
        'senderPubkey': myPub,
        'sentAt': DateTime.now().toIso8601String(),
        'encrypted': true,
        'encryption': 'nip44v2',
        'payloads': payloads,
      });

      final tags = <List<String>>[
        ['t', 'bro-disputa-chat'],
        ['t', broTag],
        ['r', orderId],
      ];
      for (final rp in payloads.keys) {
        tags.add(['p', rp]);
      }

      final event = Event.from(kind: 1, tags: tags, content: content, privkey: keychain.private);

      final results = await Future.wait(
        _relays.map((relay) => _publishToRelay(relay, event).catchError((_) => false)),
      );
      final successCount = results.where((r) => r).length;
      broLog('📤 publishDisputeChatMessage: $senderRole → ${payloads.length} dest, $successCount/${_relays.length} relays (ordem ${orderId.substring(0, 8)})');
      return successCount > 0;
    } catch (e) {
      broLog('❌ publishDisputeChatMessage EXCEPTION: $e');
      return false;
    }
  }

  /// v631: Busca o chat de disputa de uma ordem e descriptografa as mensagens
  /// que a identidade atual (myPrivateKey) consegue ler (como remetente ou
  /// destinatário). Retorna lista ordenada da mais antiga para a mais recente
  /// com: eventId, message, senderRole, senderPubkey, sentAt, eventCreatedAt, isMine.
  Future<List<Map<String, dynamic>>> fetchDisputeChatMessages(
    String orderId, {
    required String myPrivateKey,
  }) async {
    final messages = <Map<String, dynamic>>[];
    try {
      final keychain = Keychain(myPrivateKey);
      final myPub = keychain.public;

      for (final relay in _relays.take(3)) {
        try {
          final channel = WebSocketChannel.connect(Uri.parse(relay));
          final subId = 'dchat_${orderId.substring(0, 8)}_${DateTime.now().millisecondsSinceEpoch % 10000}';
          channel.sink.add(jsonEncode(['REQ', subId, {
            'kinds': [1],
            '#t': ['bro-disputa-chat'],
            '#r': [orderId],
            'limit': 100,
          }]));

          await for (final msg in channel.stream.timeout(const Duration(seconds: 8), onTimeout: (sink) => sink.close())) {
            final data = jsonDecode(msg.toString());
            if (data is List && data.length >= 3 && data[0] == 'EVENT') {
              try {
                final eventData = data[2] as Map<String, dynamic>;
                if (!_isEventSignatureValid(eventData)) continue; // v662
                final eventId = eventData['id'] as String? ?? '';
                final createdAt = eventData['created_at'] as int? ?? 0;
                final content = jsonDecode(eventData['content'] as String) as Map<String, dynamic>;
                if (content['type'] != 'bro_dispute_chat') continue;
                if (content['orderId'] != orderId) continue;
                if (messages.any((m) => m['eventId'] == eventId)) continue;

                final senderPubkey = (content['senderPubkey'] as String?) ?? (eventData['pubkey'] as String? ?? '');
                final payloads = (content['payloads'] as Map?)?.cast<String, dynamic>() ?? const <String, dynamic>{};
                final isMine = senderPubkey == myPub;

                String? plain;
                if (isMine) {
                  // Remetente: descriptografa qualquer payload (priv própria + chave do destinatário).
                  for (final entry in payloads.entries) {
                    try {
                      plain = _nip44.decryptBetween(entry.value as String, keychain.private, entry.key);
                      break;
                    } catch (_) {}
                  }
                } else {
                  // Destinatário: o payload endereçado a mim é payloads[myPub].
                  final mine = payloads[myPub] as String?;
                  if (mine != null && mine.isNotEmpty) {
                    try {
                      plain = _nip44.decryptBetween(mine, keychain.private, senderPubkey);
                    } catch (_) {}
                  }
                }
                if (plain == null) continue; // não é pra mim / não decifrável

                messages.add({
                  'eventId': eventId,
                  'message': plain,
                  'senderRole': content['senderRole'] ?? '',
                  'senderPubkey': senderPubkey,
                  'sentAt': (content['sentAt'] as String?)?.isNotEmpty == true
                      ? content['sentAt']
                      : (createdAt > 0
                          ? DateTime.fromMillisecondsSinceEpoch(createdAt * 1000, isUtc: true).toIso8601String()
                          : ''),
                  'eventCreatedAt': createdAt,
                  'isMine': isMine,
                });
              } catch (_) {}
            }
            if (data is List && data[0] == 'EOSE') break;
          }
          channel.sink.add(jsonEncode(['CLOSE', subId]));
          channel.sink.close();
        } catch (_) {}
      }

      messages.sort((a, b) => (a['eventCreatedAt'] as int? ?? 0).compareTo(b['eventCreatedAt'] as int? ?? 0));
      broLog('💬 fetchDisputeChatMessages: ${messages.length} msgs para ${orderId.substring(0, 8)}');
      return messages;
    } catch (e) {
      broLog('❌ fetchDisputeChatMessages EXCEPTION: $e');
      return [];
    }
  }

  /// Busca o comprovante de pagamento para uma ordem específica
  /// Pesquisa kind 30081 (bro_complete) e kind 30080 diretamente pelo orderId
  /// Retorna Map com 'proofImage' (plaintext ou null) e 'encrypted' (bool)
  /// CORREÇÃO build 216: Usar tags single-letter (#d, #r, #t) suportadas por relays
  /// em vez de #orderId que é multi-char e NÃO é suportada por relays
  Future<Map<String, dynamic>> fetchProofForOrder(String orderId, {String? providerPubkey, String? privateKey}) async {
    try {
      final result = <String, dynamic>{
        'proofImage': null,
        'encrypted': false,
        'providerPubkey': providerPubkey,
      };
      
      // v645: consultar TODOS os relays principais + fallback (antes era só
      // `_relays.take(3)` = damus/nos.lol/primal). O comprovante (88KB) às
      // vezes é aceito por UM único relay (ex.: damus na ordem 3dd5cb49) — se
      // esse relay falha no momento da consulta, a prova 'sumia' da tela do
      // admin mesmo existindo. NÃO parar no primeiro relay que responde:
      // agregamos os resultados de todos para cobrir o relay certo.
      final allRelays = <String>[..._relays, ..._fallbackRelays];
      for (final relay in allRelays) {
        try {
          final channel = WebSocketChannel.connect(Uri.parse(relay));
          // v858: `WebSocketChannel.connect` NÃO lança de forma síncrona — a
          // falha de socket chega como erro ASSÍNCRONO no stream. Sem este
          // `ready` aguardado, um relay morto (nostr.mom, nos.lol, damus 503)
          // gerava "Unhandled Exception: SocketException: Connection timed
          // out" no logcat e o `catch` abaixo nunca via o erro. O `ready`
          // converte a falha em exceção aguardável, que o catch trata.
          await channel.ready.timeout(const Duration(seconds: 8));
          final subId = 'proof_${orderId.substring(0, 8)}_${DateTime.now().millisecondsSinceEpoch % 10000}';
          
          // Buscar kind 30081 (complete) e kind 30080 (payment proof)
          final filters = <Map<String, dynamic>>[];
          
          // Filter 1: kind 30081 complete por #d tag = '{orderId}_complete'
          filters.add({
            'kinds': [kindBroComplete],
            '#d': ['${orderId}_complete'],
            'limit': 10,
          });
          
          // Filter 2: kind 30080 por #r tag (reference ao orderId) - funciona!
          filters.add({
            'kinds': [kindBroPaymentProof],
            '#r': [orderId],
            'limit': 10,
          });
          
          // Filter 3: por #t bro-complete (fallback mais amplo, filtrar por content)
          filters.add({
            'kinds': [kindBroComplete],
            '#t': ['bro-complete'],
            'limit': 20,
          });
          
          // Filter 4: se conhecemos o provedor, buscar por autor
          if (providerPubkey != null && providerPubkey.isNotEmpty) {
            filters.add({
              'kinds': [kindBroComplete, kindBroPaymentProof],
              'authors': [providerPubkey],
              'limit': 20,
            });
          }
          
          // Filter 5 (v645e): cópia do comprovante cifrada PARA O ADMIN,
          // publicada pelo provedor num kind 1 (bro-disputa-evidencia) quando a
          // ordem entra em disputa. O evento bro_complete omite a cópia do admin
          // (v444, limite de tamanho do relay); sem este filtro o admin nunca
          // recebia a imagem.
          filters.add({
            'kinds': [1],
            '#t': ['bro-disputa-evidencia'],
            '#r': [orderId],
            'limit': 20,
          });
          
          // Enviar todos os filters
          for (int i = 0; i < filters.length; i++) {
            channel.sink.add(jsonEncode(['REQ', '${subId}_$i', filters[i]]));
          }
          
          int eoseCount = 0;
          await for (final msg in channel.stream.timeout(const Duration(seconds: 10), onTimeout: (sink) => sink.close())) {
            final data = jsonDecode(msg.toString());
            if (data is List && data.length >= 3 && data[0] == 'EVENT') {
              final eventData = data[2] as Map<String, dynamic>;
              if (!_isEventSignatureValid(eventData)) continue; // v662
              try {
                final content = jsonDecode(eventData['content'] as String) as Map<String, dynamic>;
                final eventOrderId = content['orderId'] as String?;
                
                // Filtrar pelo orderId correto
                if (eventOrderId != orderId) continue;
                
                // Extrair providerId se disponível
                final eventProviderId = content['providerId'] as String?;
                if (eventProviderId != null && eventProviderId.isNotEmpty) {
                  result['providerPubkey'] = eventProviderId;
                }
                
                // v943: E2E ID do PIX — agora cifrado NIP-44.
                //
                // Ordem de tentativa:
                //   1. `e2eId` em claro (builds antigas e fail-open)
                //   2. `e2eId_nip44` (cifrado para o comprador)
                //   3. `e2eId_admin_nip44` (cifrado para o admin)
                //
                // O marcador '[encrypted:nip44v2]' NUNCA vira valor de E2E.
                String? e2eId;
                final e2eIdPlain = content['e2eId'] as String?;
                if (e2eIdPlain != null &&
                    e2eIdPlain.isNotEmpty &&
                    !e2eIdPlain.startsWith('[encrypted:')) {
                  e2eId = e2eIdPlain;
                }
                if (e2eId == null && privateKey != null) {
                  final senderPubkey = eventData['pubkey'] as String?;
                  if (senderPubkey != null && senderPubkey.isNotEmpty) {
                    for (final field in const [
                      'e2eId_nip44',
                      'e2eId_admin_nip44',
                    ]) {
                      final enc = content[field] as String?;
                      if (enc == null || enc.isEmpty) continue;
                      try {
                        final dec = _nip44.decryptBetween(
                          enc,
                          privateKey,
                          senderPubkey,
                        );
                        if (dec.isNotEmpty) {
                          e2eId = dec;
                          break;
                        }
                      } catch (_) {
                        // Não é para mim (ex.: cópia do admin lida pelo
                        // comprador). Tentar o próximo campo.
                      }
                    }
                  }
                }
                if (e2eId != null && e2eId.isNotEmpty) {
                  result['e2eId'] = e2eId;
                }

                // v890b: código informado pelo provedor que não é E2E do BCB.
                // Fica em campo próprio para o comprador ver sem que a
                // mediação o trate como E2E inválido.
                // v943: mesmo tratamento do e2eId — claro (builds antigas)
                // ou cifrado NIP-44 para comprador/admin.
                String? confirmationCode;
                final codePlain = content['confirmationCode'] as String?;
                if (codePlain != null &&
                    codePlain.isNotEmpty &&
                    !codePlain.startsWith('[encrypted:')) {
                  confirmationCode = codePlain;
                }
                if (confirmationCode == null && privateKey != null) {
                  final senderPubkey = eventData['pubkey'] as String?;
                  if (senderPubkey != null && senderPubkey.isNotEmpty) {
                    for (final field in const [
                      'confirmationCode_nip44',
                      'confirmationCode_admin_nip44',
                    ]) {
                      final enc = content[field] as String?;
                      if (enc == null || enc.isEmpty) continue;
                      try {
                        final dec = _nip44.decryptBetween(
                          enc,
                          privateKey,
                          senderPubkey,
                        );
                        if (dec.isNotEmpty) {
                          confirmationCode = dec;
                          break;
                        }
                      } catch (_) {}
                    }
                  }
                }
                if (confirmationCode != null && confirmationCode.isNotEmpty) {
                  result['confirmationCode'] = confirmationCode;
                }
                
                // Verificar proofImage
                final proofImage = content['proofImage'] as String?;
                final proofImageNip44 = content['proofImage_nip44'] as String?;
                
                // v645e: cópia cifrada PARA O ADMIN num kind 1 de disputa
                // (provedor re-publicou). Descriptografar direto aqui.
                if (privateKey != null) {
                  final adminCopyDirect = content['proofImage_nip44_admin'] as String?;
                  if (adminCopyDirect != null && adminCopyDirect.isNotEmpty && result['proofImage'] == null) {
                    try {
                      final senderPk = content['senderPubkey'] as String? ?? (eventData['pubkey'] as String?);
                      if (senderPk != null) {
                        final dec = _nip44.decryptBetween(adminCopyDirect, privateKey, senderPk);
                        result['proofImage'] = dec;
                        result['encrypted'] = false;
                        broLog('🔓 Comprovante descriptografado (cópia admin kind1) para ${orderId.substring(0, 8)}');
                      }
                    } catch (e) {
                      broLog('⚠️ Falha decrypt cópia admin kind1: $e');
                    }
                  }
                }
                
                if (proofImage != null && proofImage.isNotEmpty && proofImage != '[encrypted:nip44v2]') {
                  // Plaintext - perfeito
                  result['proofImage'] = proofImage;
                  result['encrypted'] = false;
                  broLog('✅ Comprovante plaintext encontrado para ${orderId.substring(0, 8)}');
                } else if (privateKey != null) {
                  // v863 FIX: NÃO sobrescrever um comprovante JÁ OBTIDO.
                  // O loop percorre TODOS os relays e agrega. Antes, um relay
                  // posterior cujo evento não decifrava (ou vinha sem proof)
                  // fazia `result['encrypted'] = true` e zerava o resultado bom
                  // do relay anterior. Sintoma exato da ordem 1c2dd29e:
                  //   found=true, encrypted=false   (relay A decifrou)
                  //   found=true, encrypted=true    (relay B sobrescreveu)
                  // e a tela mostrava "comprovante não disponível".
                  if (result['proofImage'] != null) {
                    continue;
                  }
                  // Tentar descriptografar com a chave privada fornecida
                  final proofImageNip44Admin = content['proofImage_nip44_admin'] as String?;
                  final senderPubkey = content['providerId'] as String? ?? (eventData['pubkey'] as String?);
                  bool decrypted = false;
                  
                  // Tentar primeiro a cópia do admin
                  if (proofImageNip44Admin != null && proofImageNip44Admin.isNotEmpty && senderPubkey != null) {
                    try {
                      final decryptedProof = _nip44.decryptBetween(proofImageNip44Admin, privateKey, senderPubkey);
                      result['proofImage'] = decryptedProof;
                      result['encrypted'] = false;
                      decrypted = true;
                      broLog('🔓 Comprovante descriptografado (admin copy) para ${orderId.substring(0, 8)}');
                    } catch (e) {
                      broLog('⚠️ Falha decrypt admin copy: $e');
                    }
                  }
                  
                  // Tentar cópia do provedor (self-encrypted)
                  final proofImageNip44Provider = content['proofImage_nip44_provider'] as String?;
                  if (!decrypted && proofImageNip44Provider != null && proofImageNip44Provider.isNotEmpty) {
                    try {
                      final myPubkey = Keychain(privateKey).public;
                      final decryptedProof = _nip44.decryptFromSelf(proofImageNip44Provider, privateKey, myPubkey);
                      result['proofImage'] = decryptedProof;
                      result['encrypted'] = false;
                      decrypted = true;
                      broLog('🔓 Comprovante descriptografado (provider self copy) para ${orderId.substring(0, 8)}');
                    } catch (e) {
                      broLog('⚠️ Falha decrypt provider self copy: $e');
                    }
                  }
                  
                  // Fallback: tentar a cópia do usuário
                  if (!decrypted && proofImageNip44 != null && proofImageNip44.isNotEmpty && senderPubkey != null) {
                    try {
                      final decryptedProof = _nip44.decryptBetween(proofImageNip44, privateKey, senderPubkey);
                      result['proofImage'] = decryptedProof;
                      result['encrypted'] = false;
                      decrypted = true;
                      broLog('🔓 Comprovante descriptografado (user copy) para ${orderId.substring(0, 8)}');
                    } catch (e) {
                      broLog('⚠️ Falha decrypt user copy: $e');
                    }
                  }
                  
                  if (!decrypted) {
                    result['encrypted'] = true;
                    if (proofImageNip44 != null) result['proofImage_nip44'] = proofImageNip44;
                  }
                } else if (proofImageNip44 != null && proofImageNip44.isNotEmpty) {
                  // Existe mas é criptografado e sem chave para descriptografar
                  if (result['proofImage'] == null) {
                    result['encrypted'] = true;
                    result['proofImage_nip44'] = proofImageNip44;
                  }
                  broLog('🔐 Comprovante NIP-44 criptografado para ${orderId.substring(0, 8)}');
                } else if (proofImage == '[encrypted:nip44v2]') {
                  if (result['proofImage'] == null) {
                    result['encrypted'] = true;
                  }
                }
              } catch (_) {}
            }
        if (data is List && data[0] == 'EOSE') {
          // v937: idem ? sem o incremento o break nunca dispara e o
          // comprovante espera 10s POR RELAY (7 relays = 70s+).
          eoseCount++;
          if (eoseCount >= filters.length) break;
        }
          }
          
          for (int i = 0; i < filters.length; i++) {
            channel.sink.add(jsonEncode(['CLOSE', '${subId}_$i']));
          }
          channel.sink.close();
          
          // v645: não quebrar o loop ao achar a prova — continuar agregando os
          // demais relays (antes um break aqui fazia o método depender do
          // primeiro relay que respondesse, e a prova sumia se ela estivesse só
          // num relay posterior).
        } catch (e) {
          broLog('⚠️ fetchProofForOrder relay error: $e');
        }
      }
      
      broLog('🔍 fetchProofForOrder: orderId=${orderId.substring(0, 8)}, found=${result['proofImage'] != null}, encrypted=${result['encrypted']}');
      return result;
    } catch (e) {
      broLog('❌ fetchProofForOrder EXCEPTION: $e');
      return {'proofImage': null, 'encrypted': false};
    }
  }

  /// Busca o provedor que aceitou uma ordem (via kind 30079 accept event)
  /// Retorna o pubkey do provedor ou null
  /// CORREÇÃO build 216: Usar #d tag (single-letter, suportada por relays)
  /// em vez de #orderId (multi-char, NÃO suportada por relays)
  ///
  /// v802: [perRelayTimeout] parametrizável (antes: 8s fixo). Chamadores no
  /// caminho crítico do ACEITE passam 3s — a agregação de todos os relays
  /// (v648) continua, mas o wall time do aceite não paga 8s de relay morto.
  /// Fora do aceite (sync, ghost-check, telas) o default 8s se mantém.
  Future<String?> fetchOrderProviderPubkey(String orderId, {Duration perRelayTimeout = const Duration(seconds: 8)}) async {
    try {
      // v648: consultar TODOS os relays + fallback (antes: `_relays.take(3)` e
      // parava no 1º que respondesse). No duplo-aceite (ordem 72fd7667), o 2º
      // provedor consultou um relay que ainda não tinha o aceite do 1º e passou
      // — dois provedores aceitaram a mesma ordem. Agora agregamos os aceites
      // de todos os relays antes de decidir o vencedor canônico (menor
      // created_at, desempate menor pubkey).
      final allRelays = <String>[..._relays, ..._fallbackRelays];
      final candidates = <Map<String, dynamic>>[]; // {pubkey, created_at}
      final seenEventIds = <String>{};

      await Future.wait(allRelays.map((relay) async {
        try {
          // Estratégia 1: #d tag = '{orderId}_accept' (accept event padrão)
          var events = await _fetchFromRelay(
            relay,
            kinds: [kindBroAccept],
            tags: {'#d': ['${orderId}_accept']},
            limit: 5,
          ).timeout(perRelayTimeout, onTimeout: () => <Map<String, dynamic>>[]);

          // Estratégia 2: #t bro-accept (fallback mais amplo)
          if (events.isEmpty) {
            events = await _fetchFromRelay(
              relay,
              kinds: [kindBroAccept],
              tags: {'#t': ['bro-accept']},
              limit: 30,
            ).timeout(perRelayTimeout, onTimeout: () => <Map<String, dynamic>>[]);
          }
          
          for (final event in events) {
            final evId = event['id'] as String?;
            if (evId == null || seenEventIds.contains(evId)) continue;
            seenEventIds.add(evId);
            try {
              final content = event['parsedContent'] ?? jsonDecode(event['content']);
              if (content['orderId'] == orderId) {
                // v679: preferir content.acceptedAt (IMUTÁVEL) ao created_at
                // do evento (renova a cada republish e quebrava a corrida).
                int ts = event['created_at'] as int? ?? 0x7FFFFFFFFFFFFFFF;
                final accStr = content['acceptedAt'] as String?;
                final accParsed = accStr != null ? DateTime.tryParse(accStr) : null;
                if (accParsed != null) ts = (accParsed.millisecondsSinceEpoch / 1000).round();
                final providerId = content['providerId'] as String?;
                if (providerId != null && providerId.isNotEmpty) {
                  candidates.add({'pubkey': providerId, 'created_at': ts});
                  continue;
                }
                final eventPubkey = event['pubkey'] as String?;
                if (eventPubkey != null && eventPubkey.isNotEmpty) {
                  candidates.add({'pubkey': eventPubkey, 'created_at': ts});
                }
              }
            } catch (_) {}
          }
        } catch (_) {}
      }));

      if (candidates.isNotEmpty) {
        candidates.sort((a, b) {
          final t = (a['created_at'] as int).compareTo(b['created_at'] as int);
          if (t != 0) return t;
          return (a['pubkey'] as String).compareTo(b['pubkey'] as String);
        });
        final winner = candidates.first['pubkey'] as String;
        if (candidates.length > 1) {
          broLog('⚠️ fetchOrderProviderPubkey: ${candidates.length} accepts concorrentes — vencedor canônico: ${winner.substring(0, 8)}');
        }
        broLog('✅ fetchOrderProviderPubkey: ${winner.substring(0, 8)} para ordem ${orderId.substring(0, 8)}');
        return winner;
      }
      broLog('🔍 fetchOrderProviderPubkey: não encontrado para ${orderId.substring(0, 8)}');
      return null;
    } catch (e) {
      broLog('❌ fetchOrderProviderPubkey EXCEPTION: $e');
      return null;
    }
  }
}
