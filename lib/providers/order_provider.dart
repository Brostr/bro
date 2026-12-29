import 'dart:async';
import 'package:flutter/foundation.dart' show defaultTargetPlatform, TargetPlatform, mapEquals, visibleForTesting, ValueNotifier;
import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';
import 'package:bro_app/services/log_utils.dart';
import 'package:bro_app/services/relay_service.dart';
import 'package:bro_app/utils/payment_proof.dart';
import 'package:bro_app/utils/proof_payload.dart';
import 'package:bro_app/services/provider_payment_guard.dart';
import 'package:bro_app/utils/bolt11.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:convert';
import '../services/api_service.dart';
import '../services/nostr_service.dart';
import '../services/nostr_order_service.dart';
import '../services/local_collateral_service.dart';
import '../services/platform_fee_service.dart';
import '../services/coordinator_service.dart';
import '../services/order_reminder_service.dart';
import '../services/orders_storage.dart';
import '../models/order.dart';
import '../config.dart';
import 'package:firebase_messaging/firebase_messaging.dart';

/// A navegação pode trazer um orçamento que já inclui as taxas.
/// A base vem da ordem, no mesmo arredondamento do pagamento automático.
int? platformFeeBasisSats(Order? order) {
  if (order == null) return null;
  final raw = order.btcAmount * 100000000;
  if (!raw.isFinite || raw <= 0) return null;
  final sats = raw.round();
  return sats > 0 ? sats : null;
}

Future<bool> requestOrderPlatformFee(Order? order) async {
  final basis = platformFeeBasisSats(order);
  if (order == null || basis == null || order.id.isEmpty) return false;
  final saved = order.metadata?['feePaymentHash'];
  if (saved != null && saved is! String) return false;
  return PlatformFeeService.sendPlatformFee(
    orderId: order.id,
    feeOrder: order,
    totalSats: basis,
    knownFeeHash: saved as String?,
    referenciaDaOrdem: OrderProvider.referenciaDaTaxa(order),
  );
}

class OrderProvider with ChangeNotifier {
  /// v1012 (C57): sinal local e específico de alteração de vínculo de taxa
  /// (feePaymentHash salvo em memória). Não expõe hash nem montante e não
  /// dispara notifyListeners global. A carteira aberta escuta para refazer
  /// índice e filtro da lista já em memória.
  final ValueNotifier<int> feeLinkRevision = ValueNotifier<int>(0);

  final ApiService _apiService = ApiService();
  final NostrService _nostrService = NostrService();
  final NostrOrderService _nostrOrderService = NostrOrderService();

  List<Order> _orders = [];  // APENAS ordens do usu�?¡rio atual
  List<Order> _availableOrdersForProvider = [];  // Ordens dispon�?­veis para Bros (NUNCA salvas)
  Order? _currentOrder;
  bool _isLoading = false;
  String? _error;
  bool _isInitialized = false;
  String? _activePubkey;
  String? get _currentUserPubkey => _activePubkey;
  set _currentUserPubkey(String? next) {
    if (_activePubkey != next) _receiptSessionEpoch++;
    _activePubkey = next;
  }

  // v1012 (C65-B): vínculo local de recibo (somente memória/disco local).
  // Não alimenta metadata, cobrança, publicação nem rede.
  int _receiptSessionEpoch = 0;
  Object? _receiptOwnerToken;
  bool _receiptObserverInstalled = false;
  bool _disposed = false;
  static Object? _activeReceiptOwnerToken;
  bool _isProviderMode = false;  // Modo provedor ativo (para UI, n�?£o para filtro de ordens)

  // PERFORMANCE: Throttle para evitar syncs/saves/notifies excessivos
  Completer<void>? _providerSyncCompleter; // v252: Permite pull-to-refresh aguardar sync em andamento
  bool _isSyncingUser = false; // Guard contra syncs concorrentes (modo usu�?¡rio)
  bool _isSyncingProvider = false; // Guard contra syncs concorrentes (modo provedor)
  // v806: sync de usuário engolido durante sync em andamento. O evento RT/FCM
  // (ex: comprovante) dispara syncOrdersFromNostr enquanto a cadeia de
  // pós-processamentos segura o lock — antes o sync era descartado e o status
  // ficava preso em "bro encontrado" até o próximo tick. Agora re-executamos
  // uma vez ao final do sync em andamento.
  bool _userSyncQueued = false;
  bool _autoRepairDoneThisSession = false; // v256: Auto-repair roda apenas UMA VEZ por sessao
  DateTime? _syncUserStartedAt; // v259: Timestamp de quando sync user iniciou (para detectar lock stale)
  DateTime? _syncProviderStartedAt; // v259: Timestamp de quando sync provider iniciou

  /// v983 [B5]: pubkey cuja carga do disco ja foi disparada no boot.
  String? _bootLoadPubkey;

  /// v983 [B5]: future da carga do boot. `initialize` espera o MESMO future
  /// em vez de zerar a lista e ler o disco de novo.
  Future<void>? _bootLoadFuture;

  /// v983 [B5]: `true` enquanto a leitura do disco da pubkey atual nao
  /// terminou. O save nao pode gravar antes disso - senao uma lista vazia
  /// (estado inicial) sobrescreve o disco com as ordens.
  bool _discoCarregando = false;

  /// v983 [R4]: um save foi pedido durante a leitura do disco e precisa
  /// rodar quando ela terminar (adiado, nao descartado).
  bool _saveAdiadoPelaLeitura = false;

  /// v983 [R4]: quantos saves adiados foram executados (diagnostico/teste).
  @visibleForTesting
  int debugSavesAdiadosExecutados = 0;

  /// v983 [F5]: um gatilho (push/RT) chegou durante um sync do provedor.
  /// Roda uma vez quando o sync atual terminar.
  bool _providerSyncQueued = false;

  /// v983 [F5]: marca o gatilho engolido. `true` = havia sync em andamento.
  @visibleForTesting
  bool _agendarGatilhoDoProvedor() {
    if (!_isSyncingProvider) return false;
    _providerSyncQueued = true;
    broLog('v983 [F5]: sync do provedor em andamento - gatilho agendado');
    return true;
  }

  /// v983 [F5]: consome o gatilho agendado. `true` = precisa rodar de novo.
  @visibleForTesting
  bool _consumirGatilhoDoProvedor() {
    if (!_providerSyncQueued) return false;
    _providerSyncQueued = false;
    return true;
  }

  @visibleForTesting
  bool debugAgendarGatilhoDoProvedorForV983() => _agendarGatilhoDoProvedor();

  @visibleForTesting
  bool debugConsumirGatilhoDoProvedorForV983() => _consumirGatilhoDoProvedor();

  @visibleForTesting
  void debugSetSyncingProviderForV983(bool v) => _isSyncingProvider = v;

  /// v1003: simula um sync de usuário em andamento (teste do polling da tela).
  @visibleForTesting
  void debugSetSyncingUserForV1003(bool v) {
    _isSyncingUser = v;
    _syncUserStartedAt = v ? DateTime.now() : null;
  }

  /// v1003: o re-run do v806 ficou agendado?
  @visibleForTesting
  bool get debugUserSyncQueuedForV1003 => _userSyncQueued;

  /// v983 [F4]: o historico do provedor ja foi carregado nesta sessao.
  /// Depois da primeira carga ele nao bloqueia mais o sync.
  bool _providerHistoryLoadedThisSession = false;

  /// v983 [N1]: pede uma nova carga do historico do provedor.
  ///
  /// O sync nao dispara mais o historico a cada ciclo (o resultado era
  /// descartado e o fallback de relay de 38-50 s podia sobrepor). Quem
  /// precisa de dado fresco - a tela de historico - chama isto.
  void forceProviderHistoryForV983() {
    _providerHistoryLoadedThisSession = false;
  }

  /// v983 [N1]: quando o historico do provedor foi atualizado pela ultima vez.
  DateTime? _lastProviderHistoryAt;

  /// v983 [N1]: intervalo do refresh automatico em segundo plano.
  static const Duration providerHistoryRefreshInterval =
      Duration(minutes: 10);

  /// v983 [N1]: `true` quando ja passou do intervalo de refresh.
  ///
  /// O auditor pediu que o historico volte a ser automatico: ao abrir a tela
  /// e a cada 10 min em segundo plano, sem sobrepor uma busca em andamento.
  @visibleForTesting
  bool precisaAtualizarHistoricoDoProvedor(DateTime agora) {
    if (_isSyncingProvider) return false; // nao sobrepor
    final ultimo = _lastProviderHistoryAt;
    if (ultimo == null) return true;
    return agora.difference(ultimo) >= providerHistoryRefreshInterval;
  }

  /// v983 [N1]: marca que o historico foi atualizado agora.
  void marcarHistoricoDoProvedorAtualizado() {
    _lastProviderHistoryAt = DateTime.now();
  }
  static const int _maxSyncDurationSeconds = 60; // v390: Max 1 min de sync antes de forcar reset (was 120)
  static const int _maxRepairBatchSize = 3; // v390: Max 3 ordens reparadas por sessao (was 5)
  final Set<String> _ordersNeedingUserPubkeyFix = {}; // v257: Ordens com userPubkey corrompido
  bool _didMigratePlainTextBillCode = false; // v388: one-time migration
  DateTime? _lastUserSyncTime; // Timestamp do �?ºltimo sync de usu�?¡rio
  DateTime? _lastProviderSyncTime; // Timestamp do �?ºltimo sync de provedor
  /// v983 [CPU]: cache do provedor CANONICO por ordem (1 h).
  ///
  /// O ghost-check consultava `fetchOrderProviderPubkey` para cada ordem
  /// terminal a cada sync (40 consultas em 10 min, cada uma abrindo 7
  /// WebSockets). O canonico de uma ordem terminal nao muda.
  final Map<String, String> _canonicalCache = {};
  final Map<String, DateTime> _canonicalCacheAt = {};

  /// v983 [CPU]: cache de descriptografia de comprovante por
  /// `ordemId|texto-cifrado`. Valor vazio = tentou e falhou (não repete).
  ///
  /// O auditor mediu 171 descriptografias/h contra 1/h no v982, e 86
  /// falhas/h. Cada NIP-44 custa ~90 ms no isolate da UI.
  final Map<String, String> _proofDecryptCache = {};

  static const int _minSyncIntervalSeconds = 30; // v390: was 15 // Intervalo m�?­nimo entre syncs autom�?¡ticos
  Timer? _saveDebounceTimer; // Debounce para _saveOrders
  Timer? _notifyDebounceTimer; // Debounce para notifyListeners
  bool _notifyPending = false; // Flag para notify pendente

  // v437: Tracking de nudges enviados (orderId → último nudge) para throttle
  final Map<String, DateTime> _nudgedOrders = {};
  static const int _nudgeCooldownMinutes = 30;

  // v552: Sync expectations triggered by FCM push.
  // Quando chega um push de order_update, marcamos a ordem como "sincronizando"
  // ate o evento Nostr correspondente chegar (e o status bater com o esperado)
  // OU ate o timeout (120s). UI consulta isSyncing(orderId) para mostrar spinner.
  // v553: timeout aumentado de 20s -> 120s. A sequencia pending->accepted->
  // awaiting_confirmation pode levar mais de 20s se o relay esta lento, e o
  // spinner sumindo no meio do caminho confunde mais que ajuda. Tambem
  // resetamos o timer a cada progresso parcial detectado em _reconcileSyncExpectations.
  final Map<String, _SyncExpectation> _syncExpectations = {};
  static const Duration _syncExpectationTimeout = Duration(seconds: 120);
  // vSEC: cap de segurança — nunca deixar o mapa crescer sem limite
  // (cada entry segura um Timer). Entradas se auto-removem no timeout, mas
  // um flood de pushes poderia inflar o mapa entre timeouts.
  static const int _syncExpectationsMaxSize = 200;

  // vSEC (clock skew): maior created_at visto em eventos Nostr durante syncs.
  // Usado como referência de "agora" pela auto-liquidação — o relógio local
  // do device pode estar adiantado/atrasado, e liquidar CEDO por clock skew
  // rouba o prazo de confirmação do usuário.
  int _lastNetworkTimeSec = 0;
  @visibleForTesting
  void debugSetNetworkTimeSec(int sec) => _lastNetworkTimeSec = sec;
  void _noteNetworkTime(int? createdAtSec) {
    if (createdAtSec != null && createdAtSec > _lastNetworkTimeSec) {
      _lastNetworkTimeSec = createdAtSec;
    }
  }

  // v448: Flag para saber se o sync inicial já completou
  // Enquanto false, UI mostra "sincronizando" ao invés de "nenhuma troca"
  bool _hasCompletedInitialSync = false;

  // v406: Cache write-once de proofImage decriptografado por orderId
  // Uma vez que proof é decriptografado com sucesso, NUNCA pode ser perdido
  final Map<String, String> _proofImageCache = {};
  bool _proofCacheLoaded = false;

  // v132: Callback para auto-pagamento de ordens liquidadas
  // Setado pelo main.dart com acesso aos providers Lightning
  Future<bool> Function(String orderId, Order order)? onAutoPayLiquidation;

  // Callback para auto-pagamento EM BACKGROUND do reembolso de disputa
  // resolvida a favor do provedor. Setado pelo main.dart; busca o invoice de
  // reembolso (assinado pelo admin) e paga. Antes isso só rodava ao ABRIR a
  // tela da ordem — mas "ninguém volta na ordem", então nunca acontecia.
  Future<bool> Function(String orderId, Order order)? onAutoPayDisputeReimbursement;

  // v801: Callback para auto-pagamento do VENCEDOR pós-resolução de disputa
  // (regra da dona: sem botão). Quando a resolução resolved_provider chega
  // via sync, o app da usuária paga a invoice do provedor sozinha (idempotente:
  // ProviderPaymentGuard + disputeProviderPaid). Setado pelo main.dart.
  Future<bool> Function(String orderId, Order order)? onAutoPayDisputeWinner;

  // v820f: Callback para reconciliar pagamento de ordem 'completed' SEM
  // evidência de envio liquidado ao provedor — o "completed sem pagamento"
  // (falso-positivo do guarda anti double-pay) deixava o provedor que
  // trabalhou sem receber pra sempre (caso 98bc3e84, 17/11). Setado pelo
  // main.dart (precisa da carteira). Idempotente: evidência settled → só marca.
  Future<bool> Function(String orderId, Order order)? onReconcileProviderPayment;

  // v133: Callback para gerar invoice Lightning (provider side)
  // Usado para renovar invoices expirados em ordens liquidadas
  Future<String?> Function(int amountSats, String orderId)? onGenerateProviderInvoice;

  // v493: FCM token re-registration (ensure token survives server restarts)
  DateTime? _lastFcmReRegisterTime;
  static const int _fcmReRegisterIntervalSeconds = 3600; // Re-register every 1h

  // Prefixo para salvar no SharedPreferences (ser�?¡ combinado com pubkey)
  static const String _ordersKeyPrefix = 'orders_';

  // SEGURAN�?�?�A CR�?TICA: Filtrar ordens por usu�?¡rio - NUNCA mostrar ordens de outros!
  // Esta lista �?© usada por TODOS os getters (orders, pendingOrders, etc)
  List<Order> get _filteredOrders {
    // SEGURAN�?�?�A ABSOLUTA: Sem pubkey = sem ordens
    if (_currentUserPubkey == null || _currentUserPubkey!.isEmpty) {
      return [];
    }
    
    // SEMPRE filtrar por usu�?¡rio - mesmo no modo provedor!
    // No modo provedor, mostramos ordens dispon�?­veis em tela separada, n�?£o aqui
    final filtered = _orders.where((o) {
      // REGRA 1 (v923): ordem SEM userPubkey só é rejeitada se NÃO for minha
      // como provedor.
      //
      // Antes: `if (userPubkey vazio) return false` ? incondicional. Isso
      // escondia do histórico do provedor toda ordem cujo userPubkey não
      // chegou. Medido no aparelho (v922):



      // caminho (snapshot do watchtower monta 'userPubkey': '').
      //
      // O motivo original era barrar dado corrompido. Mas uma ordem com
      // providerId == eu é prova de fluxo real: eu sou o Bro dela. Esconder
      // isso é perder histórico — exatamente o que a usuária reclamou.
      // A REGRA 3 (providerId == eu) já cobre a posse.
      //
      // Não exigimos status terminal: o provedor precisa ver a ordem em
      // qualquer estado (pendente, aceita, em disputa). Filtrar por status é
      // responsabilidade de quem consome a lista, não da REGRA 1.
      if (o.userPubkey == null || o.userPubkey!.isEmpty) {
        if (o.providerId == _currentUserPubkey) {
          return true;
        }
        return false;
      }
      
      // REGRA 2: Ordem criada por este usu�?¡rio
      final isOwner = o.userPubkey == _currentUserPubkey;
      
      // REGRA 3: Ordem que este usu�?¡rio aceitou como Bro (providerId)
      final isMyProviderOrder = o.providerId == _currentUserPubkey;

      // v896 [CRITICO]: a REGRA 4 do v348 escondia da lista as ordens onde o
      // admin reembolsou o provedor numa disputa. O provedor perdia o
      // historico de uma ordem que ele PAGOU e foi reembolsado (caso

      // apagar o registro. O calculo de saldo ja trata o reembolso
      // separadamente (disputeProviderPaid/disputeProviderPaidAt).
      return isOwner || isMyProviderOrder;
    }).toList();
    
    // Log apenas quando h�?¡ filtros aplicados
    if (_orders.length != filtered.length) {
    }
    // v1000: uma entrada por id (a primeira: é a que os updates por
    // indexWhere alteram). Repetida em memória contava 2x no saldo travado.
    final vistos = <String>{};
    return filtered.where((o) => vistos.add(o.id)).toList();
  }

  // Getters - USAM _filteredOrders para SEGURAN�?�?�A
  // NOTA: orders N�?�?O inclui draft (ordens n�?£o pagas n�?£o aparecem na lista do usu�?¡rio)
  List<Order> get orders => _filteredOrders.where((o) => o.status != 'draft').toList();
  List<Order> get pendingOrders => _filteredOrders.where((o) => o.status == 'pending' || o.status == 'payment_received').toList();
  List<Order> get activeOrders => _filteredOrders.where((o) => ['payment_received', 'confirmed', 'accepted', 'processing'].contains(o.status)).toList();
  List<Order> get completedOrders => _filteredOrders.where((o) => o.status == 'completed').toList();
  
  /// v338: Ordens com pagamento pendente p�s-resolu��o de disputa
  List<Order> get disputePaymentPendingOrders => _filteredOrders.where((o) =>
    o.metadata?['disputePaymentPending'] == true &&
    o.metadata?['disputeProviderPaid'] != true
  ).toList();
  
  bool get isProviderMode => _isProviderMode;
  Order? get currentOrder => _currentOrder;
  bool get isLoading => _isLoading;
  String? get error => _error;

  /// v655: true quando a ÚLTIMA tentativa de aceite perdeu a corrida para
  /// outro provedor. A tela de aceite lê isso para mostrar o pop-up
  /// "Que pena! Outro Bro aceitou esta ordem antes de você." em vez do
  /// erro genérico de publish. Resetada no início de cada acceptOrderAsProvider.
  bool get lastAcceptWasRaceLost => _lastAcceptWasRaceLost;
  bool _lastAcceptWasRaceLost = false;
  bool get hasCompletedInitialSync => _hasCompletedInitialSync;
  
  /// Getter p�?ºblico para a pubkey do usu�?¡rio atual (usado para verifica�?§�?µes externas)
  String? get currentUserPubkey => _currentUserPubkey;
  
  /// Getter publico para a chave privada Nostr (usado para publicar disputas)
  String? get nostrPrivateKey => _nostrService.privateKey;

  /// SEGURAN�?�?�A: Getter para ordens que EU CRIEI (modo usu�?¡rio)
  /// Retorna APENAS ordens onde userPubkey == currentUserPubkey
  /// Usado na tela "Minhas Trocas" do modo usu�?¡rio
  List<Order> get myCreatedOrders {
    // Se n�?£o temos pubkey, tentar buscar do NostrService
    if (_currentUserPubkey == null || _currentUserPubkey!.isEmpty) {
      final fallbackPubkey = _nostrService.publicKey;
      if (fallbackPubkey != null && fallbackPubkey.isNotEmpty) {
        _currentUserPubkey = fallbackPubkey;
      } else {
        return [];
      }
    }
    
    final result = _orders.where((o) {
      // Apenas ordens que EU criei (n�?£o ordens aceitas como provedor)
      return o.userPubkey == _currentUserPubkey && o.status != 'draft';
    }).toList();

    // v864: diagnostico - ordens do usuario que NAO entraram na lista.
    if (_orders.isNotEmpty) {
      final mine = _orders.where((o) => o.userPubkey == _currentUserPubkey).toList();
      final drafts = mine.where((o) => o.status == 'draft').length;
      final notMine = _orders.where((o) => o.userPubkey != _currentUserPubkey).length;
      broLog('myCreatedOrders: ${result.length} visiveis, $drafts draft, '
          '$notMine de outros, ${_orders.length} total em memoria');
    }

    return result;
  }
  
  /// SEGURAN�?�?�A: Getter para ordens que EU ACEITEI como Bro (modo provedor)
  /// Retorna APENAS ordens onde providerId == currentUserPubkey
  /// Usado na tela "Minhas Ordens" do modo provedor
  List<Order> get myAcceptedOrders {
    // Se n�?£o temos pubkey, tentar buscar do NostrService
    if (_currentUserPubkey == null || _currentUserPubkey!.isEmpty) {
      final fallbackPubkey = _nostrService.publicKey;
      if (fallbackPubkey != null && fallbackPubkey.isNotEmpty) {
        _currentUserPubkey = fallbackPubkey;
      } else {
        return [];
      }
    }
    

    final result = _orders.where((o) {
      // Apenas ordens que EU aceitei como provedor (n�?£o ordens que criei)
      return o.providerId == _currentUserPubkey && o.userPubkey != _currentUserPubkey;
    }).toList();
    
    return result;
  }

  /// CR�?TICO: M�?©todo para sair do modo provedor e limpar ordens de outros
  /// Deve ser chamado quando o usu�?¡rio sai da tela de modo Bro
  void exitProviderMode() {
    _isProviderMode = false;
    
    // Limpar lista de ordens dispon�?­veis para provedor (NUNCA eram salvas)
    _availableOrdersForProvider = [];
    
    // IMPORTANTE: N�?�?O remover ordens que este usu�?¡rio aceitou como provedor!
    // Mesmo que userPubkey seja diferente, se providerId == _currentUserPubkey,
    // essa ordem deve ser mantida para aparecer em "Minhas Ordens" do provedor
    final before = _orders.length;
    _orders = _orders.where((o) {
      // Sempre manter ordens que este usu�?¡rio criou
      final isOwner = o.userPubkey == _currentUserPubkey;
      // SEMPRE manter ordens que este usu�?¡rio aceitou como provedor
      final isProvider = o.providerId == _currentUserPubkey;
      
      if (isProvider) {
      }
      
      return isOwner || isProvider;
    }).toList();
    
    final removed = before - _orders.length;
    if (removed > 0) {
    }
    
    // Salvar lista limpa
    _saveOnlyUserOrders();
    
    _throttledNotify();
  }
  
  /// Getter para ordens dispon�?­veis para Bros (usadas na tela de provedor)
  /// Esta lista NUNCA �?© salva localmente!
  /// IMPORTANTE: Retorna uma C�?�??PIA para evitar ConcurrentModificationException
  /// quando o timer de polling modifica a lista durante itera�?§�?£o na UI
  List<Order> get availableOrdersForProvider {
    // CORRE��O v1.0.129+223: Cross-check com _orders para eliminar ordens stale
    // Se uma ordem j� existe em _orders com status terminal, N�O mostrar como dispon�vel
    const terminalStatuses = ['accepted', 'awaiting_confirmation', 'completed', 'cancelled', 'liquidated', 'disputed'];
    return List<Order>.from(_availableOrdersForProvider.where((o) {
      if (o.userPubkey == _currentUserPubkey) return false;
      // Se a ordem j� foi movida para _orders e tem status n�o-pendente, excluir
      final inOrders = _orders.cast<Order?>().firstWhere(
        (ord) => ord?.id == o.id,
        orElse: () => null,
      );
      if (inOrders != null && terminalStatuses.contains(inOrders.status)) {
        return false;
      }
      // v1003: a cópia da lista rápida do watchtower vem sem comprador; a
      // minha própria ordem pendente aparecia em Disponíveis.
      if (inOrders != null && inOrders.userPubkey == _currentUserPubkey) {
        return false;
      }
      return true;
    }));
  }

  /// Calcula o total de sats comprometidos com ordens pendentes/ativas (modo cliente)
  /// Este valor deve ser SUBTRA�?DO do saldo total para calcular saldo dispon�?­vel para garantia
  /// 
  /// IMPORTANTE: S�?³ conta ordens que ainda N�?�?O foram pagas via Lightning!
  /// - 'draft': Invoice ainda n�?£o pago - COMPROMETIDO
  /// - 'pending': Invoice pago, aguardando Bro aceitar - J�? SAIU DA CARTEIRA
  /// - 'payment_received': Invoice pago, aguardando Bro - J�? SAIU DA CARTEIRA
  /// - 'accepted', 'awaiting_confirmation', 'completed': J�? PAGO
  /// 
  /// Na pr�?¡tica, APENAS ordens 'draft' deveriam ser contadas, mas removemos
  /// esse status ao refatorar o fluxo (invoice �?© pago antes de criar ordem)
  int get committedSats {
    // v257: Contar sats de ordens pagas com saldo da carteira (wallet payments)
    // Ordens com paymentHash 'wallet_*' NAO saem via Lightning - sats continuam na carteira
    // Precisamos travar esses sats para o saldo exibido ser correto
    //
    // v560: ESTENDIDO para incluir tambem ordens Lightning recebidas (paymentHash
    // != null e nao 'wallet_*'). Quando o usuario paga uma invoice externa, os
    // sats CHEGAM na carteira interna e ficam ali ate confirmar pagamento ao Bro.
    // Sem trava, esses sats podem ser "gastos" em outra ordem antes da confirmacao,
    // resultando em "Saldo insuficiente" na hora de pagar o Bro.
    //
    // CRITICO: filtrar apenas ordens onde o usuario eh o BUYER (owner). Ordens
    // onde o usuario eh o PROVIDER tem paymentHash do invoice gerado pelo Bro
    // para receber pagamento (sats RECEBIDOS, nao a pagar) e nao devem ser
    // travados aqui.
    //
    // v882 [FAIL-CLOSED — caso 9d4c8dbf]: antes, exigir `paymentHash != null`
    // deixava passar ordens PAGAS sem hash gravado. O `paymentHash` é dado
    // LOCAL (não vai para o Nostr), então uma ordem paga em outro aparelho —
    // ou cujo `setOrderPaymentHashAndStatusLocal` falhou — ficava com
    // `committedSats = 0` e os sats disponíveis para GASTO DUPLO.
    //
    // Agora: ordens em estado que implica pagamento feito (payment_received,
    // accepted, processing, awaiting_confirmation) travam `totalInvoiceSats`
    // MESMO sem hash. Direção do erro é sempre travar mais, nunca menos.

    if (_currentUserPubkey == null || _currentUserPubkey!.isEmpty) return 0;
    const terminalStatuses = ['completed', 'cancelled', 'liquidated'];

    // Estados em que o comprador JÁ pagou (ou está pagando) e os sats precisam
    // ficar travados até a ordem terminar.
    //
    // v883 [gap apontado na auditoria do merge]: `disputed` incluído.
    // Uma ordem paga em OUTRO aparelho (sem hash local) que entra em disputa
    // ficava sem trava. Se a resolução for a favor do provedor, o pagamento é
    // devido com sats possivelmente já gastos. Janela estreita (exige
    // cross-device + disputa), mas a direção fail-closed pede incluir.
    //
    // `disputed` NÃO é terminal: a ordem ainda vai ser resolvida (completed ou
    // cancelled). Até lá, os sats continuam comprometidos.
    const paidStatuses = [
      'payment_received',
      'accepted',
      'processing',
      'awaiting_confirmation',
      'completing',
      'disputed',
    ];

    int locked = 0;
    for (final o in _filteredOrders) {
      // v944: REVERTIDO o v942. Ele trocava a condicao para
      //   isMine = userPubkey == eu || userPubkey vazio
      // e isso travava o saldo do PROVEDOR.
      //
      // Pela REGRA 1 de _filteredOrders, as UNICAS ordens com userPubkey
      // vazio que entram na lista sao aquelas em que EU SOU O PROVEDOR:
      //   if (userPubkey vazio) { if (providerId == eu) return true;
      //                           return false; }
      //
      // Entao o v942 travava os sats de quem vai RECEBER (a garantia do
      // tier usa esse numero -> podia impedir de aceitar ordens e sacar)
      // e NAO travava o comprador (a ordem dele nem aparece na lista).
      //
      // Medido com OrderProvider real: provedor com userPubkey vazio
      // travava 58.771 sats no v942; 0 no v939.
      //
      // v560: SO travar ordens onde sou o buyer (vou pagar ao Bro).
      if (o.userPubkey != _currentUserPubkey) continue;

      // Nao contar ordens terminais (ja foram resolvidas)
      if (terminalStatuses.contains(o.status)) continue;

      final hasHash = o.paymentHash != null && o.paymentHash!.isNotEmpty;
      final isPaidStatus = paidStatuses.contains(o.status);

      // v882: trava se tem hash (wallet_* ou Lightning) OU se o status já
      // implica pagamento feito. Sem hash e sem status pago = ordem ainda
      // não paga (pending/draft) → não trava.
      if (!hasHash && !isPaidStatus) continue;

      // v939: travar o valor REAL que vai sair da carteira, nao so a
      // invoice do Bro. O pagamento custa `totalInvoiceSats` + taxa de
      // rede (preparedNetworkFeeSats), e o pre-check de payInvoice exige
      // esse total. Travar so a invoice deixava a diferenca "livre" para
      // ser gasta em outra ordem ? e na confirmacao faltava saldo.
      //

      // A folga de 1.108 sats era exatamente a taxa da plataforma (2%).
      // Se a taxa de rede passasse disso, o pagamento falhava.
      //
      // v940b: a margem precisa cobrir DUAS coisas, nao uma:
      //
      // 1. A taxa de rede do Spark (0,1%-1% da invoice).
      // 2. A tolerancia de validacao da invoice: order_status_screen.dart:5143
      //    e main.dart:1043 aceitam invoice ate `expectedWithFee * 1.03`.
      //    Ou seja, o provedor pode cobrar ate 3% acima do esperado e o
      //    app paga. Travar so +2% deixava 571 sats descobertos no caso

      //
      // v944: 3% + PISO FIXO. O auditor mediu que 3% sozinho nao cobre
      // ordem pequena: a taxa Lightning tem componente fixo. Numa ordem
      // de R$ 10 (~2.300 sats, limite do tier trial) a taxa pode passar
      // de 5%. E se o provedor mandar a invoice no teto aceito (+3%),
      // a margem inteira vai para a tolerancia e nao sobra nada.
      //
      // Piso de 250 sats cobre a taxa fixa das ordens pequenas. Para
      // ordens grandes o percentual domina e o piso nao muda nada.
      // Direcao do erro continua fail-closed: trava mais, nunca menos.
      // v952: formula do auditor ? teto + reserva, com constantes
      // compartilhadas (AppConfig.invoiceToleranceFactor etc).
      //
      //   teto    = ceil(total * 1.03)   <- maximo que o app aceita pagar
      //   reserva = max(250, ceil(teto * 1%))  <- taxa de rede
      //   trava   = teto + reserva
      //
      // O piso de 250 cobre a taxa fixa das ordens pequenas; o 1% cobre
      // as grandes. Antes era `* 1.03 + 250` fixo, que numa ordem de
      // 300 mil sats deixava a taxa de rede descoberta.
      final teto =
          (o.totalInvoiceSats * AppConfig.invoiceToleranceFactor).ceil();
      final reservaPercentual =
          (teto * AppConfig.networkFeeReservePercent).ceil();
      final reserva = reservaPercentual > AppConfig.networkFeeReserveFloorSats
          ? reservaPercentual
          : AppConfig.networkFeeReserveFloorSats;
      // v1008 [D7]: a taxa da plataforma (2%) é um SEGUNDO pagamento, com
      // taxa de rede própria. Sem reservar esse custo, o comprador confirma
      // com o saldo exato da invoice e a taxa falha por saldo insuficiente
      // (medido 15/12: taxa 2 sats, rede 3 sats, saldo 2). A reserva é o
      // piso de 10 sats (cobre a rede observada de 3-4 sats com margem).
      final taxaPlataforma = (o.totalInvoiceSats * AppConfig.platformFeePercent).round();
      final reservaDaTaxa = taxaPlataforma > 0
          ? taxaPlataforma + AppConfig.feeNetworkReserveFloorSats
          : 0;
      final sats = teto + reserva + reservaDaTaxa;
      if (sats > 0) {
        locked += sats;
        final kind = !hasHash
            ? 'sem-hash'
            : (o.paymentHash!.startsWith('wallet_') ? 'wallet' : 'lightning');
        broLog('LOCKED[$kind]: ordem=${o.id.substring(0, 8)} '
            'status=${o.status} sats=$sats');
      }
    }

    if (locked > 0) {
      broLog('TOTAL LOCKED: $locked sats (ordens nao confirmadas como buyer)');
    }

    return locked;
  }

  // Chave �?ºnica para salvar ordens deste usu�?¡rio
  String get _ordersKey => '${_ordersKeyPrefix}${_currentUserPubkey ?? 'anonymous'}';

  /// PERFORMANCE: notifyListeners throttled â�?��?� coalesce calls within 100ms
  void _throttledNotify() {
    _notifyPending = true;
    if (_notifyDebounceTimer?.isActive ?? false) return;
    _notifyDebounceTimer = Timer(const Duration(milliseconds: 100), () {
      if (_notifyPending) {
        _notifyPending = false;
        notifyListeners();
      }
    });
  }


  /// Immediate notify - for loading/error state transitions that must reach UI instantly
  void _immediateNotify() {
    _notifyDebounceTimer?.cancel();
    _notifyPending = false;
    notifyListeners();
  }

  // Cache de ordens salvas localmente â�?��?� usado para proteger contra regress�?£o de status
  // quando o relay n�?£o retorna o evento de conclus�?£o mais recente
  final Map<String, Order> _savedOrdersCache = {};

  /// R5c: merge ADITIVO do resultado do reconcile de relay
  /// (NostrOrderService.lastRelayReconcileResult) nas listas visíveis.
  /// Regras (mesmas travas do syncProvider):
  /// - Ordem minha (userPubkey == eu) ou que aceitei (providerId == eu) →
  ///   entra/atualiza em _orders (status só avança; finais protegidos).
  /// - Ordem de outro, ainda pending → entra nas Disponíveis (dedup por id).
  /// - NUNCA remove ordem existente (aditivo puro).
  void _applyR5cReconcileMerge() {
    final relayResult = _nostrOrderService.lastRelayReconcileResult;
    if (relayResult == null || relayResult.isEmpty) return;
    int merged = 0;
    for (final relayOrder in relayResult) {
      if (relayOrder.amount <= 0) continue;
      final existingIndex = _orders.indexWhere((o) => o.id == relayOrder.id);
      if (existingIndex == -1) {
        final isMyOrder = relayOrder.userPubkey == _currentUserPubkey;
        final isMyProviderOrder = relayOrder.providerId == _currentUserPubkey;
        if (!isMyOrder && !isMyProviderOrder) {
          // Ordem de outro: só nas Disponíveis, se ainda pendente.
          if (relayOrder.status == 'pending' &&
              !_availableOrdersForProvider.any((o) => o.id == relayOrder.id)) {
            _availableOrdersForProvider = [
              ..._availableOrdersForProvider,
              relayOrder,
            ];
            merged++;
          } else if (relayOrder.status == 'pending') {
            // v1003: a cópia da lista rápida do watchtower não tem o
            // comprador (o backend o omite da lista pública); a do relay tem.
            final i = _availableOrdersForProvider.indexWhere((o) =>
                o.id == relayOrder.id && (o.userPubkey ?? '').isEmpty);
            final comprador = relayOrder.userPubkey ?? '';
            if (i != -1 && _hex64.hasMatch(comprador)) {
              _availableOrdersForProvider = [
                for (var k = 0; k < _availableOrdersForProvider.length; k++)
                  k == i
                      ? _availableOrdersForProvider[k]
                          .copyWith(userPubkey: comprador)
                      : _availableOrdersForProvider[k],
              ];
            }
          }
          continue;
        }
        // Minha/aceita: proteger contra regressão com o cache local.
        final savedOrder = _savedOrdersCache[relayOrder.id];
        var toAdd = relayOrder;
        if (savedOrder != null &&
            relayOrder.status != 'cancelled' &&
            _isStatusMoreRecent(savedOrder.status, relayOrder.status)) {
          toAdd = relayOrder.copyWith(
            status: savedOrder.status,
            completedAt: savedOrder.completedAt,
          );
        }
        _orders.add(toAdd);
        merged++;
      } else {
        var existing = _orders[existingIndex];
        // SEGURANÇA: só atualizar se a ordem é minha ou que aceitei.
        final isOwnerExisting = existing.userPubkey == _currentUserPubkey;
        final isProviderExisting = existing.providerId == _currentUserPubkey;
        if (!isOwnerExisting && !isProviderExisting) continue;
        // v1003: ordem que aceitei pela lista rápida, sem comprador.
        if (isProviderExisting && _preencherComprador(existingIndex, relayOrder.userPubkey)) {
          existing = _orders[existingIndex];
        }
        // Status finais não regridem (mesma trava do syncProvider).
        const protectedStatuses = ['cancelled', 'completed', 'liquidated'];
        if (protectedStatuses.contains(existing.status)) continue;
        if (_isStatusMoreRecent(relayOrder.status, existing.status)) {
          _orders[existingIndex] = existing.copyWith(
            providerId: existing.providerId ?? relayOrder.providerId,
            status: relayOrder.status,
            completedAt: relayOrder.status == 'completed' ? DateTime.now() : existing.completedAt,
          );
          merged++;
        }
      }
    }
    if (merged > 0) {
      broLog('⏱️ R5c: reconcile em background aplicou $merged ordem(ns) na lista visível');
    }
  }

  static final RegExp _hex64 = RegExp(r'^[0-9a-f]{64}$');

  /// v1003: completa o comprador de uma ordem que eu aceitei e que chegou
  /// sem ele (lista rápida do watchtower, R5b: o backend omite o comprador
  /// da lista pública, v695/v790). Só preenche vazio; nunca troca um
  /// comprador já conhecido nem aceita a mim mesmo como comprador.
  ///
  /// Sem o comprador, o aceite saía com `userPubkey` e `p` vazios desde
  /// 17/11, e os updates do provedor (recibo v823b, 'completed') diziam que
  /// o comprador era o próprio provedor (`updateOrderStatus` cai no

  bool _preencherComprador(int index, String? comprador) {
    final atual = _orders[index].userPubkey ?? '';
    if (atual.isNotEmpty) return false;
    if (comprador == null || !_hex64.hasMatch(comprador)) return false;
    if (comprador == _currentUserPubkey) return false;
    _orders[index] = _orders[index].copyWith(userPubkey: comprador);
    return true;
  }

  /// v1004: o comprador que o MEU aceite assinado nomeia (v1001), sem rede.
  /// O aceite levou o comprador do 30078 assinado pelo dono (v1003).
  ///
  /// O autor do código cifrado (`billCode_senderPubkey`) NÃO serve: nada
  /// prova que ele é o dono da ordem — qualquer chave cifra um "código" para
  /// o provedor e passaria a receber o comprovante (revisão de código, 10/12).
  @visibleForTesting
  static String? compradorConhecidoLocal(Order o, String? eu) {
    final pk = (o.metadata ?? const <String, dynamic>{})['compradorNoMeuAceite'];
    if (pk is String && _hex64.hasMatch(pk) && pk != eu) return pk;
    return null;
  }

  /// v1004: código cifrado de quem NÃO é o comprador conhecido é ignorado.
  /// Qualquer chave cifra um "código" para o provedor (orderId e provedor são
  /// públicos); sem esta trava o último a chegar trocava o código da conta
  /// que o provedor ia pagar. Comprador desconhecido (ou corrompido como eu
  /// mesmo) segue a regra antiga.
  @visibleForTesting
  static bool codigoDeOutraPessoa(Order o, String? remetente, String? eu) {
    final dono = o.userPubkey ?? '';
    if (!_hex64.hasMatch(dono) || dono == eu) return false;
    return remetente != null && remetente.isNotEmpty && remetente != dono;
  }

  /// v1004: a prova de entrega que o MEU update de status já levou e que
  /// toda republicação tem que levar de novo — o update é replaceable (`d` =
  /// ordem + assinante) e o novo APAGA o anterior:
  ///  - comprador: o preimage do pagamento ao provedor (v823a);
  ///  - provedor: o recibo `received:<hash da invoice>` (v823b).

  /// nudge republicou `completed` sem ele a cada ~45 s — a prova sumiu dos
  /// relays.
  @visibleForTesting
  static String? atestadoParaRepublicar(Order o, String? eu) {
    final m = o.metadata ?? const <String, dynamic>{};
    final preimage = m['paymentPreimage'];
    if (preimage is String && preimage.isNotEmpty) return preimage;
    if (eu != null && eu.isNotEmpty && o.providerId == eu &&
        m['paymentReceiptPublished'] == true) {
      final hash = m['providerInvoiceHash'];
      if (hash is String && _hex64.hasMatch(hash)) return 'received:$hash';
    }
    return null;
  }

  /// v1003: comprador de uma ordem sem ele, antes do aceite. Primeiro a
  /// cópia do relay em memória; senão o 30078 nos relays (o assinante é o
  /// dono, v565). Null se não achar: o aceite segue como antes.
  Future<String?> _compradorDaOrdem(String orderId) async {
    for (final o in [..._availableOrdersForProvider, ..._orders]) {
      final pk = o.userPubkey ?? '';
      if (o.id == orderId && _hex64.hasMatch(pk)) return pk;
    }
    try {
      final dados = await _nostrOrderService
          .fetchOrderFromNostr(orderId)
          .timeout(const Duration(seconds: 4), onTimeout: () => null);
      final pk = dados?['userPubkey'];
      if (pk is String && _hex64.hasMatch(pk)) return pk;
    } catch (_) {}
    return null;
  }

  @visibleForTesting
  void debugSeedAvailableForV1003(List<Order> seed) {
    _availableOrdersForProvider = [..._availableOrdersForProvider, ...seed];
  }

  /// Completa a ordem local com o que veio no histórico do provedor.
  void _completarComOHistorico(int existingIndex, Order provOrder) {
    // v996: ordem aceita sem hora do aceite (veio do snapshot/relay
    // antes do v996) — completa com a do snapshot. Sem isso o botão
    // "abrir disputa" do provedor nunca aparecia.
    if (_orders[existingIndex].acceptedAt == null && provOrder.acceptedAt != null) {
      _orders[existingIndex] = _orders[existingIndex].copyWith(acceptedAt: provOrder.acceptedAt);
    }
    // v1003: mesma ideia para o comprador (aceite pela lista rápida).
    if (_orders[existingIndex].providerId == _currentUserPubkey) {
      _preencherComprador(existingIndex, provOrder.userPubkey);
    }
  }

  @visibleForTesting
  void debugCompletarComOHistoricoForV1003(Order provOrder) {
    final i = _orders.indexWhere((o) => o.id == provOrder.id);
    if (i != -1) _completarComOHistorico(i, provOrder);
  }

  // v697: ordens que o último sync descobriu já aceitas via relay. O snapshot
  // pode ainda não saber; sem isto elas piscariam na lista a cada ciclo.
  Set<String> _acceptedElsewhereIds = {};

  /// Publica o snapshot HTTP na lista de Disponíveis sem esperar os relays.
  /// Só ADICIONA: quem remove é o sync completo, que roda logo atrás.
  Future<void> publishAvailableSnapshot() async {
    final me = _currentUserPubkey;
    try {
      final snapshot = await _nostrOrderService.fetchAvailableSnapshot();
      if (me != _currentUserPubkey) return; // trocou de conta no meio
      final fresh = snapshot.where((o) =>
          o.amount > 0 &&
          o.status == 'pending' &&
          !_acceptedElsewhereIds.contains(o.id) &&
          !_orders.any((mine) => mine.id == o.id) &&
          !_availableOrdersForProvider.any((a) => a.id == o.id)).toList();
      if (fresh.isEmpty) return;
      _availableOrdersForProvider = [...fresh, ..._availableOrdersForProvider];
      broLog('⚡ snapshot: ${fresh.length} ordem(ns) na lista antes dos relays');
      _immediateNotify();
    } catch (e) {
      broLog('⚠️ snapshot rápido falhou (sync completo segue): $e');
    }
  }

  // R5c: hooks de teste (@visibleForTesting) — mesmo padrão dos hooks do
  // NostrOrderService (R5b). Não alteram nenhum caminho de produção.
  /// v964: injeta a chave privada para o teste de NIP-44 real (T2).
  @visibleForTesting
  void debugSetPrivateKeyForV964(String privkeyHex, String pubkeyHex) {
    _nostrService.setKeys(privkeyHex, pubkeyHex);
    _nostrOrderService.setDecryptionKey(privkeyHex);
  }

  @visibleForTesting
  void debugSetCurrentUserPubkeyForR5c(String pubkey) {
    _currentUserPubkey = pubkey;
  }

  @visibleForTesting
  void debugSeedOrdersForR5c(List<Order> seed) {
    _orders.addAll(seed);
  }

  /// v983 [R4]: limpa a lista em memoria (teste da remocao da ultima ordem).
  @visibleForTesting
  void debugClearOrdersForV983() {
    _orders = [];
  }

  /// v983 [DINHEIRO]: expoe o estado que o teste do fail-closed do v791
  /// precisa conferir (ordem saiu de `_orders`, nada salvo como accepted).
  @visibleForTesting
  List<Order> get debugOrdersForV983 => List.unmodifiable(_orders);

  /// v983 [PERF]: expoe o save coalescido para o teste do debounce.
  @visibleForTesting
  Future<void> debugSaveOrdersForV983() => _saveOrders();

  /// v983 [PERF]: expoe o flush (grava sem debounce).
  @visibleForTesting
  Future<void> debugFlushSaveForV983() => _flushSave();

  @visibleForTesting
  String? get debugErrorForV983 => _error;

  /// v983 [DINHEIRO]: hook de teste - substitui a publicacao do aceite.
  /// `true` = publicado; `false` = nenhum relay deu OK.
  @visibleForTesting
  static Future<bool> Function()? acceptPublishOverrideForV983;

  /// v983 [DINHEIRO]: hook de teste - substitui o pre-check de corrida.
  @visibleForTesting
  static Future<String?> Function()? racePrecheckOverrideForV983;

  /// v983 [F3]: hook de teste - substitui a publicacao da republicacao.
  @visibleForTesting
  static Future<bool> Function({
    required String orderId,
    String? paymentProof,
  })? republishPublishOverrideForV983;

  /// v983 [F3]: hook de teste - substitui `fetchProofFromRelay`.
  @visibleForTesting
  static Future<Map<String, String>?> Function(String orderId)?
      proofFetchOverrideForV983;

  /// v983 [F4]: hook de teste - substitui `fetchPendingOrders`.
  @visibleForTesting
  static Future<List<Order>> Function()? pendingOrdersOverrideForV983;

  /// v983 [F4]: hook de teste - substitui `fetchProviderOrders`.
  @visibleForTesting
  static Future<List<Order>> Function()? providerHistoryOverrideForV983;

  /// v983 [F4]: exp?e a lista de Dispon?veis para teste.
  @visibleForTesting
  List<Order> get debugAvailableOrdersForV983 =>
      List<Order>.unmodifiable(_availableOrdersForProvider);

  /// v983 [F4]: roda um ciclo de sync do provedor para teste.
  @visibleForTesting
  Future<void> debugSyncProviderForV983() =>
      syncAllPendingOrdersFromNostr(force: true);

  @visibleForTesting
  void debugApplyR5cReconcileMerge() => _applyR5cReconcileMerge();

  /// v936: expõe o ghost-check local para teste.
  ///
  /// `_removeGhostProviderOrders` é síncrono e é o que decide se uma ordem
  /// terminal do provedor some do histórico. O teste v897 anterior verificava
  /// só o getter `orders`, então continuava verde com a correção desligada.
  @visibleForTesting
  void debugRemoveGhostProviderOrdersForV936(String userPubkey) =>
      _removeGhostProviderOrders(userPubkey);

  /// v1000: expõe o cross-check contra o Nostr (v520) para teste.
  @visibleForTesting
  Future<void> debugRemoveGhostsAgainstNostrForV1000(String userPubkey) =>
      _removeGhostsAgainstNostr(userPubkey);

  /// v1003: ordem -> quando o `/canonical` dela foi consultado pela cura
  /// v769/v772 (no máximo a cada 6 h).
  final Map<String, DateTime> _canonicoConferidoEm = {};

  /// v1003: substitui `ApiService().get` no `/canonical` da cura v769/v772.
  @visibleForTesting
  static Future<Map<String, dynamic>?> Function(String path)?
      apiGetCanonicoForTest;

  @visibleForTesting
  void debugMarcarCorrecaoDeUserPubkeyForV1002(String orderId) =>
      _ordersNeedingUserPubkeyFix.add(orderId);

  @visibleForTesting
  Future<void> debugCorrigirUserPubkeysForV1002() => _fixCorruptedUserPubkeys();

  /// v1002: última busca do cross-check de fantasmas (v520).
  DateTime? _ultimoCrossCheckDeFantasmas;

  /// v1002: intervalo mínimo entre duas buscas do cross-check.
  static const Duration intervaloCrossCheckDeFantasmas = Duration(minutes: 30);

  // v806: hook de teste — propagação de lostRace do snapshot HTTP pro cache
  // local (caminho do syncProvider, ramo "ordem já existe em _orders").
  @visibleForTesting
  void debugPropagateLostRaceFromSnapshotForV806(Order provOrder) {
    final existingIndex = _orders.indexWhere((o) => o.id == provOrder.id);
    if (existingIndex == -1) return;
    var existing = _orders[existingIndex];
    // v807: mesmo guard do syncProvider — não propagar lostRace em ordem
    // evoluída (dinheiro fluindo). v712 sticky envenenaria.
    final v807StatusOk = existing.status == 'pending' || existing.status == 'accepted';
    if (provOrder.metadata?['raceWon'] == false &&
        existing.metadata?['lostRace'] != true &&
        v807StatusOk) {
      final mergedMeta = Map<String, dynamic>.from(existing.metadata ?? {});
      mergedMeta['raceWon'] = false;
      mergedMeta['lostRace'] = true;
      if (provOrder.metadata?['acceptsCount'] is int) {
        mergedMeta['acceptsCount'] = provOrder.metadata!['acceptsCount'];
      }
      _orders[existingIndex] = existing.copyWith(metadata: mergedMeta);
    }
  }

  // v808: CURA do lostRace envenenado (3f49da19) — prova canônica POSITIVA
  // (snapshot do watchtower com raceWon=true) desmente a marca v712 sticky.
  // Sticky v712 continua valendo para fetch PARCIAL/sem dados: cura exige
  // prova explícita, nunca mera ausência de lostRace.
  bool _cureLostRaceFromSnapshot(int existingIndex, Order provOrder) {
    final existing = _orders[existingIndex];
    if (existing.metadata?['lostRace'] != true) return false;
    if (provOrder.metadata?['raceWon'] != true) return false;
    final mergedMeta = Map<String, dynamic>.from(existing.metadata ?? {});
    mergedMeta.remove('lostRace');
    mergedMeta.remove('lostRaceTo');
    mergedMeta['raceWon'] = true;
    mergedMeta['raceChecked'] = true;
    if (provOrder.metadata?['acceptsCount'] is int) {
      mergedMeta['acceptsCount'] = provOrder.metadata!['acceptsCount'];
    }
    _orders[existingIndex] = existing.copyWith(metadata: mergedMeta);
    broLog('💊 [v808] lostRace CURADO por snapshot canônico (raceWon=true) em ${existing.id.substring(0, 8)}');
    _debouncedSave();
    notifyListeners();
    return true;
  }

  // v808: hook de teste — cura via snapshot canônico.
  @visibleForTesting
  bool debugCureLostRaceFromSnapshotForV808(Order provOrder) {
    final existingIndex = _orders.indexWhere((o) => o.id == provOrder.id);
    if (existingIndex == -1) return false;
    return _cureLostRaceFromSnapshot(existingIndex, provOrder);
  }
  // v790: hook de teste para a regressão do userPubkey vazio (73de8b9a).
  @visibleForTesting
  Future<void> debugRepublishUnpublishedPendingOrdersForV790() =>
      _republishUnpublishedPendingOrders();

  // v809: orderIds do fetch de updates do sync de usuário — ordens ativas +
  // terminais RECENTES (janela 48h). O 30081 (comprovante) pode chegar DEPOIS
  // do 30080 (completed); se a ordem terminal ficar fora do orderIds, o filtro
  // do serviço descarta o proof e a ordem fica "concluída sem comprovante"
  // para sempre (caso 3f49da19). Terminais antigas continuam fora
  // (performance preservada).
  List<String> _computeSyncOrderIdsForV809() {
    const terminalStatuses = ['completed', 'cancelled', 'liquidated'];
    final activeOrders = _orders.where((o) => !terminalStatuses.contains(o.status)).toList();
    final recentCutoff = DateTime.now().subtract(const Duration(hours: 48));
    bool isRecentTerminal(Order o) {
      final proofAt = o.metadata?['proofReceivedAt'];
      if (proofAt is String && proofAt.isNotEmpty) {
        final dt = DateTime.tryParse(proofAt);
        if (dt != null) return dt.isAfter(recentCutoff);
      }
      final completedAt = o.completedAt;
      if (completedAt != null) return completedAt.isAfter(recentCutoff);
      // Sem âncora de tempo confiável: assumir recente (o sync vai preencher
      // proofReceivedAt no primeiro ciclo e a ordem sai da janela naturalmente).
      return true;
    }
    final recentTerminalOrders = _orders
        .where((o) => terminalStatuses.contains(o.status) && isRecentTerminal(o))
        .toList();
    final orderIds = (activeOrders + recentTerminalOrders).map((o) => o.id).toList();
    broLog('syncOrdersFromNostr: ${orderIds.length} ordens ativas, ${_orders.length - orderIds.length} terminais antigas ignoradas (v809: ${recentTerminalOrders.length} terminais recentes incluídas)');
    return orderIds;
  }

  @visibleForTesting
  List<String> debugComputeSyncOrderIdsForV809() => _computeSyncOrderIdsForV809();

  /// v983 [F2a]: ids que NAO precisam mais ser buscados por `#d`.
  ///
  /// ## O que o auditor mediu
  ///
  /// 430 eventos crus / 877 KB por ciclo, `busca+dedupe = 10.842 ms` na
  /// thread da tela. **0 copias** entre relays: cada relay traz eventos
  /// DIFERENTES. O custo e o volume, nao o dedupe.
  ///
  /// ## A regra
  ///
  /// Ordem TERMINAL (`completed`/`liquidated`/`cancelled`) **com o
  /// comprovante ja guardado** nao precisa mais do `#d` do complete (30081)
  /// nem do `#d` do aceite (30079):
  /// - o complete so serve para trazer a prova, que ja temos;
  /// - o aceite so serve para a corrida e o "aguardando Bro" (v815d), que
  ///   so valem enquanto a ordem esta ativa.
  ///

  /// chega atrasada). `disputed` NAO e terminal: continua em tudo.
  ///
  /// O `#r` continua com todos os ids (ele ja usa `since`).
  Set<String> _computeIdsResolvidosParaD() {
    const terminais = ['completed', 'liquidated', 'cancelled'];
    final out = <String>{};
    final agora = DateTime.now();
    for (final o in _orders) {
      if (!terminais.contains(o.status)) continue;
      final claro = o.metadata?['proofImage'];
      final temClaro = claro is String &&
          claro.isNotEmpty &&
          !claro.startsWith('[encrypted:');
      final temCache = getProofImageFromCache(o.id) != null;
      if (temClaro || temCache) {
        out.add(o.id);
        continue;
      }
      // v1003: o comprovante CIFRADO já está guardado na ordem (o v809
      // grava `proofImage_nip44` mesmo quando não decifra). Medido em 09/12
      // no Android (modo usuário, sync a cada ~16 s): 12 ordens concluídas
      // recentes cujo comprovante não abria (HMAC) ou nunca foi aberto
      // voltavam a cada ciclo — 610 a 872 KB por relay, ~2,3 MB por ciclo
      // só em 3 relays. Busca uma vez por sessão e depois a cada 6 h: se o
      // provedor reenviar uma cópia que abre, ela ainda chega.
      final cifrado = o.metadata?['proofImage_nip44'];
      if (cifrado is! String || cifrado.length < 100) continue;
      final ultima = _cifradoRebuscadoEm[o.id];
      if (ultima != null &&
          agora.difference(ultima) < const Duration(hours: 6)) {
        out.add(o.id);
      } else {
        _cifradoRebuscadoEm[o.id] = agora;
      }
    }
    return out;
  }

  /// v1003: ordem terminal com comprovante só cifrado -> quando ele foi
  /// buscado de novo pela última vez nesta sessão.
  final Map<String, DateTime> _cifradoRebuscadoEm = {};

  /// v1003: simula a passagem do tempo desde a última busca do cifrado.
  @visibleForTesting
  void debugEnvelhecerRebuscaDoCifradoForV1003(Duration d) {
    _cifradoRebuscadoEm.updateAll((_, t) => t.subtract(d));
  }

  @visibleForTesting
  Set<String> debugComputeIdsResolvidosParaD() =>
      _computeIdsResolvidosParaD();

  // v809: aplica SÓ o metadata do proof a uma ordem já terminal (caminho do
  // early-continue de protectedStatuses). Status/providerId intocados.
  // Retorna true se aplicou (o caller faz continue).
  bool _applyTerminalProofOnly(int existingIndex, Map<String, dynamic> update) {
    final existing = _orders[existingIndex];
    final hasProofData = update['proofImage'] != null ||
        update['proofImage_nip44'] != null ||
        update['providerInvoice'] != null;
    final existingProof = existing.metadata?['proofImage'] as String?;
    final hasDecryptedProof = existingProof != null &&
        existingProof.isNotEmpty &&
        !existingProof.startsWith('[encrypted:');
    if (!hasProofData || hasDecryptedProof) return false;
    final proofImageNip44 = update['proofImage_nip44'] as String?;
    final senderPubkey = update['eventAuthorPubkey'] as String? ?? update['providerId'] as String?;
    // v962b: nao tentar decifrar comprovante de ordem em que NAO sou o
    // destinatario. O auditor confirmou que a falha de HMAC e esperada
    // nesse caso (a chave nao abre mesmo), mas tentar gera um aviso de erro
    // a cada sync e gasta processamento a toa.
    final proofRecipient = update['proofRecipientPubkey'] as String?;
    final souDestinatario = proofRecipient == null ||
        proofRecipient.isEmpty ||
        proofRecipient == _currentUserPubkey;
    String? decryptedProofImage;
    if (proofImageNip44 != null && proofImageNip44.isNotEmpty && souDestinatario) {
      final privateKey = _nostrService.privateKey;
      if (privateKey != null && senderPubkey != null) {
        // v1000: mesmo cache do sync (v983), com o remetente na chave: a
        // mesma cifra com outro remetente (o evento mais novo mudou de autor)

        // Android) era decifrada e falhava a cada ciclo.
        final cacheKey =
            '${existing.id}|${proofImageNip44.hashCode}|$senderPubkey';
        final doCache = _proofDecryptCache[cacheKey];
        if (doCache != null) {
          if (doCache.isNotEmpty) decryptedProofImage = doCache;
        } else {
          try {
            decryptedProofImage = _nostrOrderService.decryptNip44(
              proofImageNip44, privateKey, senderPubkey,
            );
            broLog('🔓 v809: proofImage descriptografado (ordem terminal) para ${existing.id.substring(0, 8)}');
            _proofDecryptCache[cacheKey] = decryptedProofImage;
            if (_proofDecryptCache.length > 200) {
              _proofDecryptCache.remove(_proofDecryptCache.keys.first);
            }
            cacheProofImage(existing.id, decryptedProofImage!);
          } catch (e) {
            _proofDecryptCache[cacheKey] = '';
            broLog('⚠️ v809: falha ao descriptografar proofImage (terminal): $e');
          }
        }
      }
    }
    final proofCreatedAtSec = update['created_at'] as int?;
    final proofTimeIso = proofCreatedAtSec != null
        ? DateTime.fromMillisecondsSinceEpoch(proofCreatedAtSec * 1000).toIso8601String()
        : DateTime.now().toIso8601String();
    final updatedMetadata = {
      ...?existing.metadata,
      if (decryptedProofImage != null) 'proofImage': decryptedProofImage,
      if (decryptedProofImage != null) 'paymentProof': decryptedProofImage,
      if (decryptedProofImage == null && !hasDecryptedProof && update['proofImage'] != null)
        'proofImage': update['proofImage'],
      if (update['providerInvoice'] != null) 'providerInvoice': update['providerInvoice'],
      if (proofImageNip44 != null) 'proofImage_nip44': proofImageNip44,
      if (senderPubkey != null) 'proofImage_senderPubkey': senderPubkey,
      if (update['encryption'] != null) 'encryption': update['encryption'],
      'proofReceivedAt': existing.metadata?['proofReceivedAt'] ?? proofTimeIso,
      'receipt_submitted_at': existing.metadata?['receipt_submitted_at'] ?? proofTimeIso,
    };
    // v1000: nada novo (comprovante que não abre, já gravado) — não regravar
    // nem acordar a UI a cada ciclo.
    if (mapEquals(existing.metadata, updatedMetadata)) return true;
    _orders[existingIndex] = existing.copyWith(metadata: updatedMetadata);
    final p2proof = updatedMetadata['proofImage'] as String?;
    if (p2proof != null && p2proof.isNotEmpty && !p2proof.startsWith('[encrypted:')) {
      cacheProofImage(existing.id, p2proof);
    }
    // v806: avisar a UI na hora (tela mostra o comprovante sem esperar o
    // próximo ciclo de sync).
    _immediateNotify();
    broLog('📥 v809: proof aplicado a ordem terminal ${existing.id.substring(0, 8)} (status/providerId preservados)');
    return true;
  }

  @visibleForTesting
  bool debugApplyTerminalProofForV809(Order order, Map<String, dynamic> update) {
    final idx = _orders.indexWhere((o) => o.id == order.id);
    if (idx == -1) return false;
    return _applyTerminalProofOnly(idx, update);
  }
  
  /// PERFORMANCE: Debounced save â�?��?� coalesce rapid writes into one 500ms later
  void _debouncedSave() {
    _saveDebounceTimer?.cancel();
    _saveDebounceTimer = Timer(const Duration(milliseconds: 500), () {
      _saveOnlyUserOrders();
    });
  }

  // Inicializar com a pubkey do usu�?¡rio
  Future<void> initialize({String? userPubkey}) async {
    // Se passou uma pubkey, usar ela
    if (userPubkey != null && userPubkey.isNotEmpty) {
      _currentUserPubkey = userPubkey;
    } else {
      // Tentar pegar do NostrService
      _currentUserPubkey = _nostrService.publicKey;
    }
    
    // SEGURAN�?�?�A: Fornecer chave privada para descriptografar proofImage NIP-44
    _nostrOrderService.setDecryptionKey(_nostrService.privateKey);
    
    // ðŸ§¹ SEGURAN�?�?�A: Limpar storage 'orders_anonymous' que pode conter ordens vazadas
    await _cleanupAnonymousStorage();
    
    // Resetar estado - CR�?TICO: Limpar AMBAS as listas de ordens!
    // v983 [B5]: NAO zerar nem reler o disco se o boot ja carregou esta pubkey.
    //
    // Medido no build 986: `disco: 56 ordens carregadas` aparecia DUAS vezes
    // (+3,64 s e +3,81 s). O `main` cria o OrderProvider e chama
    // `loadOrdersForUser`; depois o `create` do MultiProvider chama
    // `initialize()` na MESMA instancia, que zerava `_orders` e lia o disco de
    // novo. Eram duas decifragens em paralelo e a lista ficava vazia na
    // memoria no meio - janela para gravar lista vazia por cima do disco.
    final jaCarregado =
        _bootLoadPubkey == _currentUserPubkey && _bootLoadFuture != null;
    if (!jaCarregado) {
      _orders = [];
      _availableOrdersForProvider = [];
      _isInitialized = false;

      // SEMPRE carregar ordens locais primeiro (para preservar status atualizados)
      // Antes estava s�?³ em testMode, mas isso perdia status como payment_received
    // NOTA: S�?³ carrega se temos pubkey v�?¡lida (preven�?§�?£o de vazamento)
      await _loadSavedOrders();
    } else {
      // Espera a MESMA carga do boot terminar (sem zerar, sem reler).
      try {
        await _bootLoadFuture!;
      } catch (_) {}
      broLog('v983 [B5]: initialize reaproveitou a carga do boot '
          '(${_orders.length} ordens)');
    }

    // ðŸ§¹ LIMPEZA: Remover ordens DRAFT antigas (n�?£o pagas em 1 hora)
    await _cleanupOldDraftOrders();
    
    // CORRE�?�?��?�?O AUTOM�?TICA: Identificar ordens marcadas incorretamente como pagas
    // Se temos m�?ºltiplas ordens "payment_received" com valores pequenos e criadas quase ao mesmo tempo,
    // �?© prov�?¡vel que a reconcilia�?§�?£o autom�?¡tica tenha marcado incorretamente.
    // A ordem 4c805ae7 foi marcada incorretamente - ela foi criada DEPOIS da primeira ordem
    // e nunca recebeu pagamento real.
    // v764: _fixIncorrectlyPaidOrders NUNCA MAIS chamar — revertia
    // payment_received legítimo → pending e republicava as ordens como NOVAS
    // no Nostr (zumbis reais 09/11: 7b7542f8 e 0ebdebc7, ambas já completas,
    // voltaram aceitáveis pros provedores). Função mantida como no-op.
    await _fixIncorrectlyPaidOrders();
    
    // Vínculo local: salvar uma taxa não é publicar a ordem de novo.
    PlatformFeeService.setOnFeePaidPersist((orderId, paymentHash) async {
      await _persistFeeHashOnOrder(orderId, paymentHash);
    });
    _installReceiptObserver();

    // Depois sincronizar do Nostr (em background)
    if (_currentUserPubkey != null) {
      _syncFromNostrBackground();
    }
    
    _isInitialized = true;
    _immediateNotify();
  }

  /// COORD-06: persiste o paymentHash da taxa SÓ localmente (sem republicar
  /// a ordem no Nostr). Mantém o vínculo para o recibo e o anti re-pagamento.
  Future<void> _persistFeeHashOnOrder(String orderId, String paymentHash) async {
    try {
      if (_disposed || !_aplicarVinculoDeTaxaEmMemoria(orderId, paymentHash)) return;
      await _flushSave();
    } catch (_) {
      broLog('⚠️ Não foi possível salvar a referência local da taxa');
    }
  }

  /// v1012 (C57): atualiza o vínculo de taxa SÓ em memória e sinaliza a
  /// carteira aberta (sem hash/montante e sem notifyListeners global). Não
  /// persiste nem publica. A gravação local fica em _persistFeeHashOnOrder.
  /// COORD-06: exige titular/ordem exatos e nunca substitui referência
  /// conflitante (metadata ou vínculo local já existente).
  bool _aplicarVinculoDeTaxaEmMemoria(String orderId, String paymentHash) {
    final owner = _currentUserPubkey;
    if (owner == null || owner.isEmpty || orderId.isEmpty) return false;
    final normalized = Order.validReceiptLink(paymentHash);
    if (normalized == null) return false;
    var index = -1;
    for (var i = 0; i < _orders.length; i++) {
      final o = _orders[i];
      if (o.id != orderId) continue;
      if (index != -1 || o.userPubkey != owner) return false;
      index = i;
    }
    if (index == -1) return false;
    final target = _orders[index];
    final md = Map<String, dynamic>.from(target.metadata ?? {});
    final anterior = md['feePaymentHash']?.toString() ?? '';
    if (anterior.isNotEmpty && Order.validReceiptLink(anterior) != normalized) return false;
    final localRef = target.feeReferenceForReceipt;
    if (localRef != null && localRef != normalized) return false;
    if (anterior == normalized) return true;
    md['feePaymentHash'] = normalized;
    _orders[index] = target.copyWith(metadata: md);
    feeLinkRevision.value++;
    return true;
  }

  void _installReceiptObserver() {
    if (_disposed) return;
    final token = Object();
    _receiptOwnerToken = token;
    _activeReceiptOwnerToken = token;
    _receiptObserverInstalled = true;
    PlatformFeeService.setReceiptObserver(
      _prepareReceiptLinkForOrder,
      ownerFor: (id) {
        // BRIX e marketplace não têm uma Order em _orders. Somente a fila
        // do rateio usa o titular; eles não viram recibos de contas.
        if (id.startsWith('brix_send_') || id.startsWith('mkt_')) {
          return !_disposed && identical(_activeReceiptOwnerToken, token)
              ? _currentUserPubkey
              : null;
        }
        return _prepareReceiptLinkForOrder(id) == null ? null : _currentUserPubkey;
      },
    );
  }

  void _uninstallReceiptObserver() {
    if (!_receiptObserverInstalled) return;
    _receiptObserverInstalled = false;
    if (identical(_activeReceiptOwnerToken, _receiptOwnerToken)) {
      _activeReceiptOwnerToken = null;
      PlatformFeeService.setReceiptObserver(null);
    }
    _receiptOwnerToken = null;
  }

  /// v1012 (C65-B): prepara o vínculo local de recibo para uma ordem única.
  /// Retorna callback que só grava referência local válida (hash de fatura ou
  /// UUID de tentativa), nunca metadata, cobrança, publicação ou rede.
  void Function(String)? _prepareReceiptLinkForOrder(String orderId) {
    if (_disposed) return null;
    if (orderId.isEmpty) return null;
    final owner = _receiptOwnerToken;
    if (owner == null || !identical(owner, _activeReceiptOwnerToken)) {
      return null;
    }
    final session = _currentUserPubkey;
    if (session == null || session.isEmpty) return null;
    final epoch = _receiptSessionEpoch;
    int position() {
      int found = -1;
      for (var i = 0; i < _orders.length; i++) {
        if (_orders[i].id != orderId) continue;
        if (found != -1 || _orders[i].userPubkey != session) return -1;
        found = i;
      }
      return found;
    }
    if (position() < 0) return null;
    return (String reference) {
      if (_disposed) return;
      if (!identical(_receiptOwnerToken, owner)) return;
      if (!identical(_activeReceiptOwnerToken, owner)) return;
      if (_receiptSessionEpoch != epoch) return;
      if (_currentUserPubkey != session) return;
      final idx = position();
      if (idx < 0) return;
      final target = _orders[idx];
      final normalized = Order.validReceiptLink(reference);
      if (normalized == null || target.feeReferenceForReceipt != null) return;
      final mdRef = target.metadata?['feePaymentHash'];
      if (mdRef != null && mdRef.toString().isNotEmpty) return;
      _orders[idx] = target.copyWith(localReceiptLink: normalized);
      // O dispose cancela o debounce. Inicie a gravação do vínculo agora,
      // sem aguardar o disco no fluxo de envio nem disparar outro pagamento.
      unawaited(_flushSave());
      feeLinkRevision.value++;
    };
  }

  @visibleForTesting
  void Function(String)? debugPrepareReceiptLinkForC65(String orderId) =>
      _prepareReceiptLinkForOrder(orderId);

  @visibleForTesting
  void debugInstallReceiptObserverForC65() => _installReceiptObserver();

  @visibleForTesting
  bool get debugReceiptObserverInstalledForC65 => _receiptObserverInstalled;
  
  /// ðŸ§¹ SEGURAN�?�?�A: Limpar storage 'orders_anonymous' que pode conter ordens de usu�?¡rios anteriores
  /// Tamb�?©m limpa qualquer cache global que possa ter ordens vazadas
  /// v1012 (C57b): teste do sinal em memória — não persiste, não publica e
  /// não chama serviços.
  @visibleForTesting
  bool debugAplicarVinculoDeTaxaEmMemoriaForC57(
          String orderId, String paymentHash) =>
      _aplicarVinculoDeTaxaEmMemoria(orderId, paymentHash);

  Future<void> _cleanupAnonymousStorage() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      
      // 1. Remover ordens do usu�?¡rio 'anonymous'
      if (prefs.containsKey('orders_anonymous')) {
        await prefs.remove('orders_anonymous');
      }
      
      // 2. Remover cache global de ordens (pode conter ordens de outros usu�?¡rios)
      if (prefs.containsKey('cached_orders')) {
        await prefs.remove('cached_orders');
      }
      
      // 3. Remover chave legada 'saved_orders'
      if (prefs.containsKey('saved_orders')) {
        await prefs.remove('saved_orders');
      }
      
      // 4. Remover cache de ordens do cache_service
      if (prefs.containsKey('cache_orders')) {
        await prefs.remove('cache_orders');
      }
      
    } catch (e) {
    }
  }
  
  /// ðŸ§¹ Remove ordens draft que n�?£o foram pagas em 1 hora
  /// Isso evita ac�?ºmulo de ordens "fantasma" que o usu�?¡rio abandonou
  Future<void> _cleanupOldDraftOrders() async {
    final now = DateTime.now();
    final draftCutoff = now.subtract(const Duration(hours: 1));
    
    final oldDrafts = _orders.where((o) => 
      o.status == 'draft' && 
      o.createdAt != null && 
      o.createdAt!.isBefore(draftCutoff)
    ).toList();
    
    if (oldDrafts.isEmpty) return;
    
    for (final draft in oldDrafts) {
      _orders.remove(draft);
    }
    
    await _saveOrders();
  }

  // Recarregar ordens para novo usu�?¡rio (ap�?³s login)
  Future<void> loadOrdersForUser(String userPubkey) async {
    // v983 [R4]: a trava do save cobre SO a leitura do disco.
    //
    // Antes `_discoCarregando` so voltava a `false` no `finally` do
    // `loadOrdersForUser` INTEIRO, que inclui `syncOrdersFromNostr()` e
    // `_removeGhostsAgainstNostr()`. Medido no aparelho (987): disco lido em
    // +3,1 s e `initialize reaproveitou` em +20,8 s - 17,7 s em que TODO save
    // era descartado em silencio, e o primeiro sync com dados caiu para
    // +53,9 s (era +33 s no 986; meta 10 s).
    //
    // Agora:
    // - `_bootLoadFuture` e o Future SO da leitura do disco;
    // - `_discoCarregando` cai logo depois dela;
    // - save pedido durante a leitura e ADIADO e executado depois.
    _bootLoadPubkey = userPubkey;
    _discoCarregando = true;
    final leitura = _carregarDoDisco(userPubkey);
    _bootLoadFuture = leitura;
    try {
      await leitura;
    } finally {
      _discoCarregando = false;
      // v983 [R4]: executa o save que ficou adiado durante a leitura.
      if (_saveAdiadoPelaLeitura) {
        _saveAdiadoPelaLeitura = false;
        debugSavesAdiadosExecutados++;
        broLog('v983 [R4]: executando save adiado durante a leitura do disco');
        unawaited(_saveOrders());
      }
    }
    // A parte de rede continua, mas sem segurar a trava do save.
    await _loadOrdersForUserInner(userPubkey);
  }

  /// v983 [R4]: so a leitura do disco (o que a trava do save precisa cobrir).
  Future<void> _carregarDoDisco(String userPubkey) async {
    await _cleanupAnonymousStorage();
    _currentUserPubkey = userPubkey;
    _orders = [];
    _availableOrdersForProvider = [];
    _isInitialized = false;
    _isProviderMode = false;
    _nostrOrderService.setDecryptionKey(_nostrService.privateKey);
    _immediateNotify();
    await _loadSavedOrders();
    await _loadProofCache();
    _registrarComprovantesSemOrdem();
  }

  /// v1001: comprovante guardado (`proof_cache_`) cuja ordem não está mais no
  /// aparelho. O cache sobrevive à remoção da ordem; sem este log não dá para

  void _registrarComprovantesSemOrdem() {
    final ids = _orders.map((o) => o.id).toSet();
    final semOrdem =
        _proofImageCache.keys.where((id) => !ids.contains(id)).toList();
    if (semOrdem.isEmpty) return;
    broLog('🗂️ v1001: ${semOrdem.length} comprovante(s) guardado(s) sem '
        'ordem: ${semOrdem.take(20).map((id) => id.length > 8 ? id.substring(0, 8) : id).join(", ")}');
  }

  Future<void> _loadOrdersForUserInner(String userPubkey) async {
    // v983 [R4]: a leitura do disco ja foi feita em `_carregarDoDisco`.
    // Aqui roda so o que depende de rede/estado pos-disco.

    final originalCount = _orders.length;
    _orders = _orders.where((order) {
      // Manter ordens deste usu�?¡rio (criador)
      if (order.userPubkey == userPubkey) return true;
      // Manter ordens que este usu�?¡rio aceitou como Bro
      if (order.providerId == userPubkey) return true;
      // Manter ordens sem pubkey definido (legado, mas marcar como deste usu�?¡rio)
      if (order.userPubkey == null || order.userPubkey!.isEmpty) {
        return false; // Remover ordens sem dono identificado
      }
      // Remover ordens de outros usu�?¡rios
      return false;
    }).toList();
    
    if (_orders.length < originalCount) {
      await _saveOrders(); // Salvar lista limpa
    }

    // v864: limpar a blocklist de ordens que NÃO são mais terminais.
    // A blocklist é persistida e sobrevive a updates do app — entradas antigas
    // (gravadas quando `awaiting_confirmation` era tratado como terminal)
    // continuavam escondendo ordens legítimas do usuário (caso 2646d74f).
    try {
      final statusPairs = _orders.map((o) => '${o.id}|${o.status}').toList();
      final unblocked = await _nostrOrderService
          .pruneBlocklistForNonTerminalOrders(statusPairs);
      if (unblocked > 0) {
        broLog('🧹 v864: $unblocked ordem(ns) voltaram a ser visíveis');
      }
    } catch (e) {
      broLog('⚠️ v864 prune blocklist: $e');
    }

    // v519: CLEANUP — Remove ghost provider orders from dispute-resolution bug.
    // Runs BEFORE AND AFTER syncOrdersFromNostr so both cached and re-synced ghosts
    // are removed. A REAL provider always has providerInvoice in metadata — without it,
    // you can't have accepted any order.
    _removeGhostProviderOrders(userPubkey);
    
    // v901: diagnóstico estágio-a-estágio. As 3 ordens do provedor existem no
    // disco mas só 1 chega na tela — sem saber em qual passo as outras 2 caem,
    // qualquer correção é chute.
    
    _isInitialized = true;
    _immediateNotify();
    
    // v540: Sync com timeout de 15s para nao travar login se relays estiverem lentos.
    // Se o timeout disparar, a tela home abre com ordens do cache local e
    // o sync continua em background (proxima refresh completa).
    try {
      await syncOrdersFromNostr().timeout(
        const Duration(seconds: 15),
        onTimeout: () {
          broLog('[OrderProvider] syncOrdersFromNostr timeout — continuing with cache');
        },
      );
      _removeGhostProviderOrders(userPubkey);
      await _removeGhostsAgainstNostr(userPubkey).timeout(
        const Duration(seconds: 10),
        onTimeout: () {},
      );
    } catch (e) {
      broLog('[OrderProvider] sync error (continuing): $e');
    }
  }

  /// v519: Remove ghost provider orders — providerId==me but no invoice/proof.
  /// Runs both on local load and after Nostr sync to prevent re-addition.
  void _removeGhostProviderOrders(String userPubkey) {
    final now = DateTime.now();
    // v631 HEAL: ordem que EU realmente aceitei (acceptedAt setado) mas cujo
    // providerId ficou errado — null, ou == userPubkey do comprador por bug de
    // carimbo (quando _nostrService.publicKey volta null o copyWith preservava
    // o providerId poluído do evento do comprador). Sem isso a ordem some de
    // "Minhas Ordens" porque myAcceptedOrders filtra providerId == eu.
    bool healed = false;
    for (int i = 0; i < _orders.length; i++) {
      final o = _orders[i];
      if (o.acceptedAt != null &&
          o.userPubkey != null &&
          o.userPubkey!.isNotEmpty &&
          o.userPubkey != userPubkey &&
          o.providerId != userPubkey) {
        _orders[i] = o.copyWith(providerId: userPubkey);
        healed = true;
        broLog('🩹 HEAL providerId=me em ${o.id.substring(0, 8)} (era ${o.providerId == null ? "null" : o.providerId!.substring(0, 8)}; aceita localmente)');
      }
    }
    if (healed) _saveOnlyUserOrders();

    final before = _orders.length;
    // v566: Janela de tolerância para ordens recém-aceitas (sem invoice ainda).
    const recentGrace = Duration(minutes: 30);
    _orders = _orders.where((order) {
      final isMeAsProvider = order.providerId == userPubkey;
      final someoneElseIsCustomer = order.userPubkey != null &&
          order.userPubkey!.isNotEmpty &&
          order.userPubkey != userPubkey;
      if (!isMeAsProvider || !someoneElseIsCustomer) return true;
      // v631: NUNCA remover ordem que EU aceitei de verdade (acceptedAt setado).
      // O provedor pode ficar MUITO tempo aguardando o billcode do comprador ou
      // pagando o PIX — legítima mesmo sem invoice/proof ainda. Só stamping-ghosts
      // (providerId=me carimbado por sync bugado, sem aceite real) têm
      // acceptedAt == null. Isso é a persistência que o usuário pediu: uma vez
      // que aceitei, a ordem fica salva no dispositivo e não some mais.
      if (order.acceptedAt != null) return true;
      final hasProviderInvoice = (order.metadata?['providerInvoice'] as String?)?.isNotEmpty == true;
      final hasProof = (order.metadata?['proofImage'] as String?)?.isNotEmpty == true ||
          (order.metadata?['paymentProof'] as String?)?.isNotEmpty == true;
      if (!hasProviderInvoice && !hasProof) {
        // acceptedAt == null aqui → nunca aceitei de verdade; tolerar se recente
        if (now.difference(order.createdAt) < recentGrace) {
          return true;
        }
        // v897 [CRÍTICO]: ordem TERMINAL nunca é ghost.
        //
        // Antes, uma ordem concluída/disputada sem acceptedAt, sem invoice e
        // sem proof era removida como "stamping ghost". Mas o provedor pode
        // ter aceitado em OUTRO aparelho (acceptedAt é local) e a ordem já


        // memória).
        //
        // Regra: se a ordem chegou a um estado terminal, houve fluxo real.
        // Histórico não se apaga por falta de metadado local.
        const terminalForGhost = [
          'completed', 'cancelled', 'liquidated', 'disputed'
        ];
        if (terminalForGhost.contains(order.status)) {
          broLog('🛡️ [v897] ordem terminal ${order.id.substring(0, 8)} '
              '(${order.status}) mantida — não é ghost');
          return true;
        }
        broLog('🧹 Ghost order removida (stamping sem acceptedAt/invoice/proof, status ${order.status}): ${order.id.substring(0, 8)}');
        return false;
      }
      return true;
    }).toList();
    if (_orders.length < before) {
      _saveOrders();
    }
  }

  /// v520: Authoritative ghost-removal against Nostr.
  /// If the cache says I'm the provider for an order, but Nostr has no
  /// bro_accept/bro_complete event from me for that order, it's a ghost
  /// (e.g. stamped by a buggy sync when this device acted as admin/mediator).
  /// Safe: if the Nostr fetch fails or returns empty, keep the cache as-is.
  Future<void> _removeGhostsAgainstNostr(String userPubkey) async {
    try {
      // v769: providerId == EU numa ordem que EU CRIEI é SEMPRE corrupção
      // (self-provider — nasceu do zumbi v764 que resetava o campo). Com ela,
      // TODOS os fluxos de provedor rodam para o próprio comprador: o
      // "ganho como Bro" da 7b7542f8 (09/11) era o depósito escrow da
      // compradora voltando pelo cano de ganho do provedor, rotulado errado.
      // Cura automática pela autoridade do watchtower (aceites acumulados).
      //
      // v772: estender pra providerId VAZIO em ordem já aceita/concluída —
      // mesmo zumbi apagava o campo, e o FeeReconcile PULA ordem sem
      // providerId → a taxa da plataforma ficava órfã pra sempre (09/11:
      // 7b7542f8 e 0ebdebc7 completaram sem pagar os ~15/~77 sats de taxa).
      // O check known:true do servidor garante que só ordens COM aceite
      // real são curadas (pending legítima não tem canônico → intocada).
      final selfCorrupted = _orders
          .where((o) => o.userPubkey == userPubkey &&
              (o.providerId == userPubkey ||
               ((o.providerId == null || o.providerId!.isEmpty) &&
                o.status != 'pending' && o.status != 'draft')))
          .toList();
      // v1003: no máximo 5 ordens por rodada e cada uma a cada 6 h. Esta
      // consulta rodava para TODAS as ordens sem provedor (inclusive as
      // canceladas antes de alguém aceitar), uma a uma, a cada sync do modo
      // usuário. Medido em 09/12 no iPhone: 717 respostas 429 do backend em
      // 15 min (25 consultas por ordem). O watchtower não aprende o canônico
      // de uma ordem antiga de uma hora para outra.
      final agoraCanonico = DateTime.now();
      final aConferir = selfCorrupted
          .where((o) {
            final ultima = _canonicoConferidoEm[o.id];
            return ultima == null ||
                agoraCanonico.difference(ultima) >= const Duration(hours: 6);
          })
          .take(5)
          .toList();
      var curouAlguma = false;
      for (final o in aConferir) {
        _canonicoConferidoEm[o.id] = agoraCanonico;
        try {
          final wt = await (apiGetCanonicoForTest ?? ApiService().get)('/canonical/${o.id}')
              .timeout(const Duration(seconds: 6), onTimeout: () => null);
          final canon = wt != null && wt['known'] == true ? wt['canonical']?.toString() ?? '' : '';
          if (canon.isNotEmpty && canon != userPubkey) {
            final idx = _orders.indexWhere((x) => x.id == o.id);
            if (idx != -1) {
              _orders[idx] = _orders[idx].copyWith(providerId: canon);
              curouAlguma = true;
              broLog('🩹 v769: providerId self curado → canônico ${canon.substring(0, 8)} em ${o.id.substring(0, 8)}');
            }
          }
        } catch (_) {}
      }
      // v1003: gravava a lista inteira no disco a cada sync, mesmo sem cura.
      if (curouAlguma) await _saveOnlyUserOrders();

      final providerOrdersInCache = _orders
          .where((o) => o.providerId == userPubkey && o.userPubkey != userPubkey)
          .toList();
      if (providerOrdersInCache.isEmpty) return;
      // v1002: o cross-check baixa TODOS os meus 30079/30080/30081 dos 3
      // relays — os 30081 trazem a foto do comprovante (medido 09/12 no
      // iPhone: 4,6 MB) — e rodava depois de CADA sync do modo usuário.
      // Remover fantasma não é urgente; pular a checagem só adia a remoção.
      final agora = DateTime.now();
      final ultimo = _ultimoCrossCheckDeFantasmas;
      if (ultimo != null &&
          agora.difference(ultimo) < intervaloCrossCheckDeFantasmas) {
        return;
      }
      _ultimoCrossCheckDeFantasmas = agora;
      final acceptedIds = await _nostrOrderService
          .fetchAcceptedOrderIdsForProvider(userPubkey)
          .timeout(const Duration(seconds: 10), onTimeout: () => <String>{});
      if (acceptedIds.isEmpty) return; // can't prove anything, don't touch cache
      final before = _orders.length;
      // v566: Tolerância de propagação Nostr — não remover ordens aceitas
      // recentemente (< 15 min). Sem isso, o relay pode ainda não ter
      // indexado o bro_accept do provedor e removeríamos a ordem legítima.
      final now = DateTime.now();
      const propagationGrace = Duration(minutes: 15);
      _orders = _orders.where((order) {
        final isMeAsProvider = order.providerId == userPubkey;
        final someoneElseIsCustomer = order.userPubkey != null &&
            order.userPubkey!.isNotEmpty &&
            order.userPubkey != userPubkey;
        if (isMeAsProvider && someoneElseIsCustomer && !acceptedIds.contains(order.id)) {
          // v631: acceptedAt setado = EU aceitei localmente. Relays PODAM eventos
          // antigos, então o bro_accept pode simplesmente não voltar do relay —
          // isso NÃO é prova de ghost. A persistência local é a fonte de verdade;
          // nunca remover um aceite real (era a causa das ordens antigas de
          // "Minhas" sumindo e reaparecendo — 5 numa hora, 51 na outra).
          if (order.acceptedAt != null) {
            return true;
          }
          // v1000: ordem em que ESTE aparelho enviou o comprovante não é
          // fantasma: eu paguei a conta. Apagar aqui levava junto o
          // comprovante guardado, e o relay pode já ter perdido o 30081

          if (_enviouComprovanteDaqui(order)) {
            broLog('🛡️ v1000: ${order.id.substring(0, 8)} mantida — '
                'comprovante enviado deste aparelho');
            return true;
          }
          // vSEC-fix: ordem TERMINAL (completed/cancelled/liquidated) NUNCA é
          // ghost — ela foi levada a um estado final por um fluxo real. Remover
          // seria perda de histórico. Manter sempre.
          // (v656: a exceção de race-perdida para terminais é tratada num passo
          // async separado logo abaixo, fora deste .where() síncrono.)
      // v894/v936: 'disputed' tambem e terminal AQUI (anti-ghost).
      //
      // Este bloco e o ghost-check: ele decide se uma ordem some do
      // historico. Ordem em disputa ? aberta ou resolvida ? nao pode sumir.

      //
      // ATENCAO: 'disputed' aqui e SO para anti-ghost. Nas listas de
      // DINHEIRO (committedSats, reembolso, sync) ele NAO entra ? disputa
      // aberta ainda vai ser resolvida. Ver v935.
          const terminalStatuses = ['completed', 'cancelled', 'liquidated', 'disputed'];
          if (terminalStatuses.contains(order.status)) {
            return true;
          }
          // Sem acceptedAt: pode ser stamping-ghost. Tolerar se criada há pouco
          // (propagação Nostr), senão remover.
          if (now.difference(order.createdAt) < propagationGrace) {
            broLog('⏳ Ghost-check: mantendo ordem ${order.id.substring(0, 8)} criada há ${now.difference(order.createdAt).inSeconds}s (sem acceptedAt, propagação Nostr)');
            return true;
          }
          broLog('🧹 Ghost order removida via Nostr cross-check (sem acceptedAt nem bro_accept meu): ${order.id.substring(0, 8)}');
          return false;
        }
        return true;
      }).toList();

      // v656: PASSO ASYNC separado — limpar ordens TERMINAIS que são FANTASMAS
      // de double-accept: EU sou o providerId mas NÃO sou o aceite canônico
      // (perdi a corrida; outro provedor completou). Ex.: ordem 0b8eb0f3
      // aparecia concluída p/ o perdedor sem ele ter pago. O .where() acima não
      // pode fazer await, então verificamos o canônico aqui, uma a uma.
      // Fail-safe: consulta falhou => manter (não remover histórico por dúvida).
      final terminalGhosts = _orders.where((o) =>
        o.providerId == userPubkey &&
        o.userPubkey != null && o.userPubkey!.isNotEmpty && o.userPubkey != userPubkey &&
        // v894: 'disputed' incluído — disputa encerrada é terminal e não pode
        // ser tratada como ghost de double-accept.
        const ['completed', 'cancelled', 'liquidated', 'disputed'].contains(o.status)
      ).toList();
      var removedTerminal = 0;
      for (final order in terminalGhosts) {
        // v983 [CPU]: cache do canonico por ordem.
        //
        // O auditor mediu 40 consultas de `fetchOrderProviderPubkey` em 10
        // min (cada uma abre 7 WebSockets). O canonico de uma ordem TERMINAL
        // nao muda — cachear por 1 h elimina a repeticao.
        final cacheKey = 'ghost|${order.id}';
        final cacheAt = _canonicalCacheAt[cacheKey];
        if (cacheAt != null &&
            DateTime.now().difference(cacheAt) < const Duration(hours: 1)) {
          final cached = _canonicalCache[cacheKey];
          if (cached != null &&
              cached.toLowerCase() != userPubkey.toLowerCase()) {
            _orders.removeWhere((o) => o.id == order.id);
            removedTerminal++;
          }
          continue;
        }
        // v983 [CPU]: marcar ANTES do await.
        //
        // O ghost-check roda dentro de um `.timeout(10s)` no chamador. Se o
        // await estoura, o cache nunca era gravado e a MESMA ordem era
        // consultada de novo no ciclo seguinte (medido: 3x em segundos).
        // Marcando antes, o proximo ciclo ja pula.
        _canonicalCacheAt[cacheKey] = DateTime.now();
        try {
          final canonical = await _nostrOrderService
              .fetchOrderProviderPubkey(order.id)
              .timeout(const Duration(seconds: 6), onTimeout: () => userPubkey);
          if (canonical != null) {
            _canonicalCache[cacheKey] = canonical;
            if (_canonicalCache.length > 300) {
              final k = _canonicalCache.keys.first;
              _canonicalCache.remove(k);
              _canonicalCacheAt.remove(k);
            }
          }
          if (canonical != null && canonical.toLowerCase() != userPubkey.toLowerCase()) {
            broLog('🧹 Ghost terminal removida (race perdida, canônico=${canonical.substring(0, 8)}): ${order.id.substring(0, 8)}');
            _orders.removeWhere((o) => o.id == order.id);
            removedTerminal++;
          }
        } catch (_) {
          // manter em caso de erro de consulta
        }
      }
      if (removedTerminal > 0) {
        broLog('🧹 v656: $removedTerminal ordem(ns) terminal(is) fantasma(s) removida(s)');
      }
      if (_orders.length < before) {
        await _saveOrders();
        _immediateNotify();
      }
    } catch (e) {
      broLog('⚠️ _removeGhostsAgainstNostr error: $e');
    }
  }
  
  // Sincronizar ordens do Nostr em background
  void _syncFromNostrBackground() {
    if (_currentUserPubkey == null) return;
    
    
    // Executar em background sem bloquear a UI
    Future.microtask(() async {
      try {
        // v951: NAO chamar republishLocalOrdersToNostr() em paralelo.
        //
        // `syncOrdersFromNostr` ja chama `_republishUnpublishedPendingOrders`,
        // que faz o mesmo trabalho com o status ATUAL e exclui ordens
        // encerradas. As duas rodando juntas publicavam a MESMA ordem 2x
        // para os 5 relays (medido no aparelho: 10 publicacoes em 20s,
        // todas duplicadas).
        await syncOrdersFromNostr();
      } catch (e) {
      }
    });
  }

  // Limpar ordens ao fazer logout - SEGURAN�?�?�A CR�?TICA
  // Carregar ordens do SharedPreferences
  /// v983 [B5]: quantas vezes o disco foi lido. O teste exige 1 por pubkey.
  @visibleForTesting
  int debugLoadSavedOrdersCount = 0;

  /// v983 [B5]: atraso injetavel na leitura do disco (teste da janela).
  @visibleForTesting
  static Duration debugReadDelayForV983 = Duration.zero;

  /// v989: recebe os IDs que cada sync de usuário vai buscar (teste do
  /// primeiro sync do boot).
  @visibleForTesting
  static void Function(List<String> ids)? debugOnSyncOrderIdsForV989;

  Future<void> _loadSavedOrders() async {
    debugLoadSavedOrdersCount++;
    if (debugReadDelayForV983 > Duration.zero) {
      await Future<void>.delayed(debugReadDelayForV983);
    }
    // SEGURAN�?�?�A CR�?TICA: N�?£o carregar ordens de 'orders_anonymous'
    // Isso previne vazamento de ordens de outros usu�?¡rios para contas novas
    if (_currentUserPubkey == null || _currentUserPubkey!.isEmpty) {
      return;
    }
    
    try {
      final prefs = await SharedPreferences.getInstance();
      // v578: read via OrdersStorage (decrypts encrypted blobs, passes
      // through legacy plaintext for one-time migration on next save).
      final ordersJson = await OrdersStorage.read(prefs, _currentUserPubkey!);

      // vSEC: distinguir AUSÊNCIA de CORRUPÇÃO. read() retorna null nos dois
      // casos. Se o blob EXISTE mas não descriptografou (HMAC mismatch, chave
      // perdida, blob truncado), NÃO seguir silenciosamente com lista vazia —
      // as ordens "sumiam" até o sync e o usuário achava que perdeu tudo.
      // Fail-loud: logar, sinalizar erro na UI e MANTER o blob p/ recuperação.
      if (ordersJson == null) {
        final rawBlob = prefs.getString(OrdersStorage.prefsKey(_currentUserPubkey!));
        if (rawBlob != null && rawBlob.isNotEmpty) {
          broLog('🚨 [OrdersStorage] CORRUPÇÃO: blob existe (${rawBlob.length} bytes) mas falhou ao ler/descriptografar — MANTENDO dado p/ recuperação');
          _error = 'Falha ao ler ordens locais. Suas ordens serão restauradas do Nostr no próximo sync.';
          _immediateNotify();
        }
        return;
      }
      
      if (ordersJson != null) {
        final List<dynamic> ordersList = json.decode(ordersJson);
        _orders = ordersList.map((data) {
          try {
            final o = Order.fromJson(data, fromDisk: true);
            // v983: ao carregar do disco, o `paymentProof` pode ter sido
            // omitido (o disco nao guarda as copias do comprovante). Se o
            // texto claro existe, usar como alias — a tela de detalhe do
            // provedor le `metadata['paymentProof']` e ficaria sem imagem
            // mesmo com o comprovante salvo.
            final m = o.metadata;
            if (m != null &&
                (m['paymentProof'] == null ||
                    (m['paymentProof'] as String).isEmpty)) {
              final claro = m['proofImage'];
              if (claro is String &&
                  claro.isNotEmpty &&
                  !claro.startsWith('[encrypted:')) {
                final novo = Map<String, dynamic>.from(m);
                novo['paymentProof'] = claro;
                return o.copyWith(metadata: novo);
              }
            }
            return o;
          } catch (e) {
            return null;
          }
        }).whereType<Order>().toList(); // Remove nulls

        // v1000: ordem repetida no disco contava em dobro no saldo travado

        final lidas = _orders.length;
        _orders = _semOrdensRepetidas(_orders);
        final repetidasRemovidas = lidas - _orders.length;
        if (repetidasRemovidas > 0) {
          broLog('v1000: $repetidasRemovidas ordem(ns) repetida(s) no disco '
              'unificada(s)');
        }

        // v894: diagnóstico do disco. Sem isso não dá para saber se as
        // ordens do provedor nunca foram salvas ou se foram salvas e o
        // filtro as descarta.
        final diskProv = <String, int>{};
        for (final o in _orders) {
          final p = (o.providerId == null || o.providerId!.isEmpty)
              ? '(vazio)'
              : o.providerId!.substring(0, 8);
          diskProv[p] = (diskProv[p] ?? 0) + 1;
        }
        broLog('💾 [v894] disco: ${_orders.length} ordens carregadas. '
            'providerId: $diskProv');
        
        // PROTE�?�?��?�?O: Cachear ordens salvas para proteger contra regress�?£o de status
        // Quando o relay n�?£o retorna o evento 'completed', o cache local preserva o status correto
        for (final order in _orders) {
          _savedOrdersCache[order.id] = order;
          // v406: Popular proof cache com proofImage existente nas ordens salvas
          final proof = order.metadata?['proofImage'] as String?;
          if (proof != null && proof.isNotEmpty && !proof.startsWith('[encrypted:')) {
            if (!_proofImageCache.containsKey(order.id)) {
              _proofImageCache[order.id] = proof;
            }
          }
        }
        
        
        // SEGURAN�?�?�A CR�?TICA: Filtrar ordens de OUTROS usu�?¡rios que vazaram para este storage
        // Isso pode acontecer se o modo provedor salvou ordens incorretamente
        final beforeFilter = _orders.length;
        _orders = _orders.where((o) {
          // REGRA ESTRITA: Ordem DEVE ter userPubkey igual ao usu�?¡rio atual
          // N�?£o aceitar mais ordens sem pubkey (eram causando vazamento)
          final isOwner = o.userPubkey == _currentUserPubkey;
          // Ordem que este usu�?¡rio aceitou como provedor
          final isProvider = o.providerId == _currentUserPubkey;
          
          if (isOwner || isProvider) {
            return true;
          }
          
          // Log ordens removidas
          if (o.userPubkey == null || o.userPubkey!.isEmpty) {
          } else {
          }
          return false;
        }).toList();
        
        final removedOtherUsers = beforeFilter - _orders.length;
        if (removedOtherUsers > 0) {
          // Salvar storage limpo
          await _saveOnlyUserOrders();
        }
        
        // CORRE�?�?��?�?O: Remover providerId falso (provider_test_001) de ordens
        // Este valor foi setado erroneamente por migra�?§�?£o antiga
        // O providerId correto ser�?¡ recuperado do Nostr durante o sync
        bool needsMigration = repetidasRemovidas > 0;
        for (int i = 0; i < _orders.length; i++) {
          final order = _orders[i];
          
          // Se ordem tem o providerId de teste antigo, REMOVER (ser�?¡ corrigido pelo Nostr)
          if (order.providerId == 'provider_test_001') {
            // Setar providerId como null para que seja recuperado do Nostr
            _orders[i] = order.copyWith(providerId: null);
            needsMigration = true;
          }
        }
        
        // v257: Corrigir userPubkey corrompido em ordens aceitas como provedor
        // Quando a ordem tem userPubkey == currentUserPubkey E providerId == currentUserPubkey,
        // o userPubkey esta errado (deveria ser o criador, nao o provedor)
        if (_currentUserPubkey != null) {
          for (int i = 0; i < _orders.length; i++) {
            final order = _orders[i];
            if (order.userPubkey == _currentUserPubkey &&
                order.providerId == _currentUserPubkey) {
              // userPubkey == providerId == eu => userPubkey esta errado
              // Marcar para correcao durante proximo sync
              broLog('v257-FIX: ordem  tem userPubkey corrompido (== providerId)');
              needsMigration = true;
              // Flag para republish posterior
              _ordersNeedingUserPubkeyFix.add(order.id);
            }
          }
        }
        
        // Se houve migracao, salvar
        if (needsMigration) {
          await _saveOrders();
        }
      } else {
      }
    } catch (e) {
      // vSEC: NÃO deletar silenciosamente — fazer BACKUP do blob corrompido
      // antes de remover, para permitir recuperação manual/forense. Antes,
      // um parse error apagava as ordens sem rastro.
      broLog('🚨 _loadOrders parse error: $e — fazendo backup do blob antes de limpar');
      try {
        final prefs = await SharedPreferences.getInstance();
        final raw = prefs.getString(_ordersKey);
        if (raw != null && raw.isNotEmpty) {
          await prefs.setString(
            '${_ordersKey}_corrupted_${DateTime.now().millisecondsSinceEpoch}',
            raw,
          );
        }
        await prefs.remove(_ordersKey);
      } catch (e2) {
      }
    }
  }

  /// Corrigir ordens que foram marcadas incorretamente como "payment_received"
  /// pela reconcilia�?§�?£o autom�?¡tica antiga (baseada apenas em saldo).
  /// 
  /// Corrigir ordens marcadas incorretamente como "payment_received"
  /// 
  /// REGRA SIMPLES: Se a ordem tem status "payment_received" mas N�?�?O tem paymentHash,
  /// �?© um falso positivo e deve voltar para "pending".
  /// 
  /// Ordens COM paymentHash foram verificadas pelo SDK Breez e s�?£o v�?¡lidas.
  Future<void> _fixIncorrectlyPaidOrders() async {
    // v764: DESATIVADA — ver nota no call-site (init). Reverter
    // payment_received→pending sem prova destrói ordens reais e o
    // re-publish-all criava ordens zumbis nos relays.
    broLog('🪦 v764: _fixIncorrectlyPaidOrders desativada (no-op)');
    return;
    // Buscar ordens com payment_received
    // ignore: dead_code
    final paidOrders = _orders.where((o) => o.status == 'payment_received').toList();
    
    if (paidOrders.isEmpty) {
      return;
    }
    
    
    bool needsCorrection = false;
    
    for (final order in paidOrders) {
      // Se N�?�?O tem paymentHash, �?© falso positivo!
      if (order.paymentHash == null || order.paymentHash!.isEmpty) {
        
        final index = _orders.indexWhere((o) => o.id == order.id);
        if (index != -1) {
          _orders[index] = _orders[index].copyWith(status: 'pending');
          needsCorrection = true;
        }
      } else {
      }
    }
    
    if (needsCorrection) {
      await _saveOrders();
      
      // Republicar no Nostr com status correto
      for (final order in _orders.where((o) => o.status == 'pending')) {
        try {
          await _publishOrderToNostr(order);
        } catch (e) {
        }
      }
    }
  }

  // v406: Cache write-once de proofImage — uma vez decriptografado, NUNCA perde
  static const String _proofCachePrefix = 'proof_cache_';
  
  /// Salvar proof decriptografado no cache persistente (write-once)
  Future<void> cacheProofImage(String orderId, String proofImage) async {
    if (proofImage.isEmpty || proofImage.startsWith('[encrypted:')) return;
    if (_proofImageCache.containsKey(orderId)) return; // write-once
    _proofImageCache[orderId] = proofImage;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('$_proofCachePrefix$orderId', proofImage);
    } catch (_) {}
  }
  
  /// Recuperar proof do cache persistente (sync, do mapa em memória)
  String? getProofImageFromCache(String orderId) {
    final v = _proofImageCache[orderId];
    // v875 [CRÍTICO]: builds antigos gravavam o MARCADOR no cache. Ele é
    // write-once, então o marcador ficava para sempre e bloqueava toda
    // recuperação futura (o guard de _fetchProofFromRelayOnce só checava
    // não-nulo). Caso real 4e2c858a (26/11): cache com '[encrypted:nip44v2]'
    // de 19 chars, imagem real disponível nos relays, tela sem comprovante.
    if (v == null || v.isEmpty || v.startsWith('[encrypted:')) return null;
    return v;
  }
  
  /// Recuperar proof do cache persistente (async, do SharedPreferences)
  Future<String?> getProofImageCached(String orderId) async {
    // Check memory first
    if (_proofImageCache.containsKey(orderId)) {
      return _proofImageCache[orderId];
    }
    // Check SharedPreferences
    try {
      final prefs = await SharedPreferences.getInstance();
      final cached = prefs.getString('$_proofCachePrefix$orderId');
      if (cached != null && cached.isNotEmpty) {
        _proofImageCache[orderId] = cached; // Load into memory
        return cached;
      }
    } catch (_) {}
    return null;
  }
  
  /// Carregar cache de proofs do SharedPreferences (chamado em loadOrdersForUser)
  Future<void> _loadProofCache() async {
    if (_proofCacheLoaded) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final allKeys = prefs.getKeys();
      for (final key in allKeys) {
        if (key.startsWith(_proofCachePrefix)) {
          final orderId = key.substring(_proofCachePrefix.length);
          final cached = prefs.getString(key);
          // v875: NÃO carregar o marcador de criptografia no cache. Builds
          // antigos o gravaram; como o cache é write-once, ele nunca mais
          // seria substituído pela imagem real e a ordem ficaria sem
          // comprovante para sempre (caso 4e2c858a, 26/11).
          if (cached != null &&
              cached.isNotEmpty &&
              !cached.startsWith('[encrypted:')) {
            _proofImageCache[orderId] = cached;
          } else if (cached != null && cached.startsWith('[encrypted:')) {
            broLog('🧹 v875: descartando marcador do cache de proof ($orderId)');
            await prefs.remove(key);
          }
        }
      }
      _proofCacheLoaded = true;
    } catch (_) {}
  }
  
  // Salvar ordens no SharedPreferences (SEMPRE salva)�?£o s�?³ em testMode)
  // SEGURAN�?�?�A: Agora s�?³ salva ordens do usu�?¡rio atual (igual _saveOnlyUserOrders)
  /// v983 [PERF]: single-flight SEM atraso.
  ///
  /// ## O que o auditor provou no debounce de 8 s (3a rodada)
  ///
  /// - o aceite foi de 4,0 s para 12,0 s;
  /// - `createOrder` grava antes e depois de publicar: 16 s ou mais;
  /// - um save pedido durante outro em voo era DESCARTADO (`_savePending`
  ///   marcado e nunca lido) — o estado novo não chegava ao disco;
  /// - gatilhos a cada 5 s adiavam a primeira gravação para 23 s;
  /// - não reduziu nada: 20,7 saves/10min contra 17,5 antes.
  ///
  /// ## Regra agora
  ///
  /// 1. `await _saveOrders()` = gravado. Sem timer, sem espera.
  /// 2. Se já existe uma gravação em voo, esta chamada espera ela e
  ///    pede MAIS UMA passada (com o estado atual). Quem fez `await` só
  ///    volta quando o estado da sua chamada estiver no disco.
  /// 3. Gravação com conteúdo IDÊNTICO ao último gravado é pulada.
  ///    É isso que reduz o número de writes, sem atrasar nada.
  bool _saveInFlight = false;
  Completer<void>? _saveWaiter;

  /// v983: último JSON gravado por pubkey (para pular gravação idêntica).
  final Map<String, String> _lastSavedJson = {};

  Future<void> _coalescedSave() async {
    // v983: single-flight com "mais uma passada".
    //
    // Regra: quem chamou so volta quando o estado DA SUA CHAMADA estiver no
    // disco. Se outra gravacao esta em voo, espera ela e roda mais uma
    // (com o estado atual). Nunca descarta.
    while (_saveInFlight) {
      final waiter = _saveWaiter;
      if (waiter == null) break;
      await waiter.future;
    }

    _saveInFlight = true;
    final completer = Completer<void>();
    _saveWaiter = completer;
    try {
      await _saveOrdersNow();
    } finally {
      _saveInFlight = false;
      _saveWaiter = null;
      if (!completer.isCompleted) completer.complete();
    }
  }

  /// v983: flush publico para o ciclo de vida do app (pausa/detach).
  void flushSaveForLifecycle() {
    unawaited(_flushSave());
  }

  /// v983 [F1]: grava AGORA. Mesmo caminho do `_coalescedSave` — antes
  /// este método usava `if` em vez de `while` e `_saveWaiter ??=`, o que
  /// permitia DUAS gravações ao mesmo tempo e completava o completer de
  /// outra chamada antes da hora.
  Future<void> _flushSave() => _coalescedSave();

  Future<void> _saveOrders() async {
    await _coalescedSave();
  }

  Future<void> _saveOrdersNow() async {
    // v983 [F1]: capturar pubkey E ordens de forma SINCRONA, antes de
    // qualquer `await`.
    //
    // Antes `_currentUserPubkey!` era lido DEPOIS do await. Se o usuario
    // trocasse (logout/login) no meio, o storage de B recebia as ordens de A.
    final pubkey = _currentUserPubkey;
    if (pubkey == null || pubkey.isEmpty) return;

    // v983 [B5]: NAO gravar enquanto a leitura do disco daquela pubkey nao
    // terminou.
    //
    // Sem esta trava, um save disparado no meio da carga (ex.: `_debouncedSave`
    // de um sync que chegou antes) grava `_orders` ainda vazio por cima do
    // disco com 56 ordens. A leitura termina depois e repoe em memoria, mas o
    // disco ja perdeu o historico.
    if (_discoCarregando && _bootLoadPubkey == pubkey) {
      // v983 [R4]: ADIAR, nao descartar. O save roda quando a leitura
      // terminar (ver `loadOrdersForUser`).
      _saveAdiadoPelaLeitura = true;
      broLog('v983 [R4]: save adiado - disco ainda carregando para '
          '${pubkey.substring(0, 8)}');
      return;
    }

    final snapshot = List<Order>.from(_orders);

    // v983 [R4]: a trava "nao gravar lista vazia" foi REMOVIDA.
    //
    // Ela bloqueava a remocao legitima da ultima ordem (rascunho, ordem
    // fantasma): o disco ficava com a ordem e ela voltava no proximo boot.
    // A janela que ela cobria (lista vazia no meio da leitura) ja e coberta
    // pela trava acima, que agora ADIA em vez de descartar.

    try {
      // SEGURAN�?�?�A: Filtrar apenas ordens do usu�?¡rio atual antes de salvar
      final userOrders = snapshot.where((o) {
        final isMine = o.userPubkey == pubkey || o.providerId == pubkey;
        if (!isMine) return false;
        // v896 [CRITICO]: NAO excluir ordem reembolsada pelo admin.
        //
        // O v348 excluia daqui as ordens com `disputeProviderPaidBy: 'admin'`
        // (admin reembolsou o provedor numa disputa). Efeito colateral: a
        // ordem era apagada do DISCO e sumia do historico do provedor no
        // proximo boot ? ele perdia o registro de uma ordem que pagou e foi

        // entre o disco e a memoria).
        //
        // O motivo original do v348 era evitar que o provedor "ganhasse"
        // duas vezes (reembolso + sats da ordem). Isso e tratado no calculo
        // de saldo/ganhos, NAO no armazenamento do historico. Historico e
        // registro, nao credito.
        return true;
      }).toList();
      
      final prefs = await SharedPreferences.getInstance();
      // v983 [PERF]: o corte das copias do comprovante e SO do disco.
      // `toJson()` continua completo (as telas usam).
      final ordersJson = json.encode(
        userOrders.map((o) => o.toJsonParaDisco()).toList(),
      );

      // v983 [PERF]: pular gravacao IDENTICA. E isto que reduz o numero de
      // writes, sem atrasar nada (o debounce de 8 s atrasava o aceite).
      if (_lastSavedJson[pubkey] == ordersJson) {
        return;
      }

      // v578: write encrypted-at-rest via OrdersStorage.
      // v983 [F1]: so marcar como gravado se o write deu certo. Antes o app
      // marcava mesmo quando a gravacao falhava, e o proximo save identico
      // era pulado - o estado novo nunca chegava ao disco.
      final ok = await OrdersStorage.write(prefs, pubkey, ordersJson);
      if (ok) {
        _lastSavedJson[pubkey] = ordersJson;
      }
      
      // Log de cada ordem salva
      for (var order in userOrders) {
      }
    } catch (e) {
    }
  }
  
  /// SEGURAN�?�?�A: Salvar APENAS ordens do usu�?¡rio atual no SharedPreferences
  /// Ordens de outros usu�?¡rios (visualizadas no modo provedor) ficam apenas em mem�?³ria
  Future<void> _saveOnlyUserOrders() async {
    // v983 [PERF]: mesmo coalesce do _saveOrders (ver _coalescedSave).
    await _coalescedSave();
  }

  /// Corrigir status de uma ordem manualmente
  /// Usado para corrigir ordens que foram marcadas incorretamente
  Future<bool> fixOrderStatus(String orderId, String newStatus) async {
    final index = _orders.indexWhere((o) => o.id == orderId);
    if (index == -1) {
      return false;
    }
    
    final oldStatus = _orders[index].status;
    _orders[index] = _orders[index].copyWith(status: newStatus);
    
    await _saveOrders();
    _throttledNotify();
    return true;
  }

  /// Cancelar uma ordem pendente
  /// Apenas ordens com status 'pending' podem ser canceladas
  /// SEGURAN�?�?�A: Apenas o dono da ordem pode cancel�?¡-la!
  Future<bool> cancelOrder(String orderId) async {
    final index = _orders.indexWhere((o) => o.id == orderId);
    if (index == -1) {
      return false;
    }
    
    final order = _orders[index];
    
    // VERIFICA�?�?��?�?O DE SEGURAN�?�?�A: Apenas o dono pode cancelar
    if (order.userPubkey != null && 
        _currentUserPubkey != null && 
        order.userPubkey != _currentUserPubkey) {
      return false;
    }
    
    if (order.status != 'pending') {
      return false;
    }
    
    _orders[index] = order.copyWith(status: 'cancelled');
    
    await _saveOrders();
    
    // Publicar cancelamento no Nostr
    // v257: SEMPRE incluir providerId e orderUserPubkey para tags #p corretas
    try {
      final privateKey = _nostrService.privateKey;
      if (privateKey != null) {
        await _nostrOrderService.updateOrderStatus(
          privateKey: privateKey,
          orderId: orderId,
          newStatus: 'cancelled',
          providerId: order.providerId,
          orderUserPubkey: order.userPubkey,
        );
      }
    } catch (e) {
    }
    
    _throttledNotify();
    return true;
  }

  /// Verificar se um pagamento espec�?­fico corresponde a uma ordem pendente
  /// Usa match por valor quando paymentHash n�?£o est�?¡ dispon�?­vel (ordens antigas)
  /// IMPORTANTE: Este m�?©todo deve ser chamado manualmente pelo usu�?¡rio para evitar falsos positivos
  Future<bool> verifyAndFixOrderPayment(String orderId, List<dynamic> breezPayments) async {
    final index = _orders.indexWhere((o) => o.id == orderId);
    if (index == -1) {
      return false;
    }
    
    final order = _orders[index];
    if (order.status != 'pending') {
      return false;
    }
    
    final expectedSats = (order.btcAmount * 100000000).toInt();
    
    // Primeiro tentar por paymentHash (mais seguro)
    if (order.paymentHash != null && order.paymentHash!.isNotEmpty) {
      for (var payment in breezPayments) {
        final paymentHash = payment['paymentHash'] as String?;
        if (paymentHash == order.paymentHash) {
          _orders[index] = order.copyWith(status: 'payment_received');
          await _saveOrders();
          _throttledNotify();
          return true;
        }
      }
    }
    
    // Fallback: verificar por valor (menos seguro, mas �?ºtil para ordens antigas)
    // Tolerar diferen�?§a de at�?© 5 sats (taxas de rede podem variar ligeiramente)
    for (var payment in breezPayments) {
      final paymentAmount = (payment['amount'] is int) 
          ? payment['amount'] as int 
          : int.tryParse(payment['amount']?.toString() ?? '0') ?? 0;
      
      final diff = (paymentAmount - expectedSats).abs();
      if (diff <= 5) {
        _orders[index] = order.copyWith(
          status: 'payment_received',
          metadata: {
            ...?order.metadata,
            'verifiedManually': true,
            'verifiedAt': DateTime.now().toIso8601String(),
            'paymentAmount': paymentAmount,
          },
        );
        await _saveOrders();
        _throttledNotify();
        return true;
      }
    }
    
    return false;
  }

  // Criar ordem LOCAL (N�?�?O publica no Nostr!)
  // A ordem s�?³ ser�?¡ publicada no Nostr AP�?�??S pagamento confirmado
  // Isso evita que Bros vejam ordens sem dep�?³sito
  Future<Order?> createOrder({
    required String billType,
    required String billCode,
    required double amount,
    required double btcAmount,
    required double btcPrice,
    String currency = 'BRL',
  }) async {
    // v709: devedor de cobrança de mediação NÃO cria ordem nova até quitar.
    // (Caso real: e94caad7 recebeu 22.920 sats indevidos, ficou 8 dias online
    // sem pagar e seguiria operando normalmente sem esta trava.)
    if (_hasUnpaidMediationCharge) {
      _error = 'Você tem uma cobrança de mediação pendente de $_unpaidMediationSats sats. Quite-a para criar novas ordens.';
      broLog('⛔ createOrder bloqueado: cobrança de mediação pendente ($_unpaidMediationSats sats)');
      _immediateNotify();
      return null;
    }
    // VALIDA�?�?��?�?O CR�?TICA: Nunca criar ordem com amount = 0
    if (amount <= 0) {
      _error = 'Valor da ordem inv�?¡lido';
      _immediateNotify();
      return null;
    }
    
    if (btcAmount <= 0) {
      _error = 'Valor em BTC inv�?¡lido';
      _immediateNotify();
      return null;
    }
    
    _isLoading = true;
    _error = null;
    _immediateNotify();

    try {
      
      // Calcular taxas (3% provider + 2% platform) — centralizado em AppConfig
      final providerFee = amount * AppConfig.providerFeePercent;
      final platformFee = amount * AppConfig.platformFeePercent;
      final total = amount + providerFee + platformFee;

      // v621: btcAmount DEVE ser SEMPRE a BASE (valor da conta), consistente com
      // `amount`. Alguns fluxos (wallet/lightning/onchain) passavam btcAmount JA com
      // as taxas embutidas (base+5%), fazendo o invoice do Bro (base+3%) e a taxa da
      // plataforma (2%) serem calculados EM CIMA do total — cobrando ~10% do comprador
      // em vez dos 5% acordados. Derivar da base garante: provider=base+3%,
      // plataforma=base+2%, comprador paga base+5% (plataforma absorve roteamento).
      // O caminho de ordem estrangeira (_createForeignOrder) ja passava base — este
      // derive apenas alinha os demais fluxos sem quebrar aquele.
      final double baseBtcAmount = (btcPrice > 0) ? (amount / btcPrice) : btcAmount;
      
      // ðŸ�?�¥ SIMPLIFICADO: Status 'pending' = Aguardando Bro
      // A ordem j�?¡ est�?¡ paga (invoice/endere�?§o j�?¡ foi criado)
      final coordinator = await CoordinatorService().resolveForNewOrder();
      final order = Order(
        id: const Uuid().v4(),
        userPubkey: _currentUserPubkey,
        billType: billType,
        billCode: billCode,
        currency: currency.toUpperCase(),
        amount: amount,
        btcAmount: baseBtcAmount,
        btcPrice: btcPrice,
        providerFee: providerFee,
        platformFee: platformFee,
        total: total,
        status: 'pending',  // â�?�?� Direto para pending = Aguardando Bro
        createdAt: DateTime.now(),
        metadata: {
          'coordinatorPubkey': coordinator['pubkey'] ?? '',
          'coordinatorName': coordinator['name'] ?? 'Bro original',
        },
        localCoordinatorPubkey: coordinator['pubkey'],
      );
      
      // v493: PUBLICAR NO NOSTR com flag de cancelamento.
      // CRITICO: .timeout() em Dart NAO cancela o Future! O loop interno
      // v554: NUNCA deletar a ordem se Nostr publish falhar. Esta funcao e
      // chamada APOS o pagamento ter sido confirmado (ver
      // lightning_payment_screen._handlePaymentSuccess + onchain). Se a ordem
      // for removida porque o relay falhou, o usuario ja pagou e nao tem
      // ordem no app — bug critico de perda de dados. O sistema de
      // republishLocalOrdersToNostr() (chamado em todo sync background)
      // cuida de re-publicar ordens com eventId == null.
      bool published = false;
      final orderId = order.id;

      // Persistir LOCALMENTE imediatamente. Pagamento ja confirmado, ordem precisa existir.
      _orders.insert(0, order);
      await _saveOrders();
      _immediateNotify();

      // v983 [P4]: publicar UMA vez e considerar OK no primeiro relay.
      //

      //
      // O evento chegou no apexcord em 0,17 s. O app esperou os 5 relays
      // (nos.lol morto) e desistiu aos 10 s -> marcou `eventId = null` ->
      // o republicador e o retry publicaram AO MESMO TEMPO. Resultado: a
      // mesma ordem publicada 5x em 25 s, e as 21:01:26 um `pending`
      // republicado DEPOIS do `payment_received` das 21:01:24 (regressao de
      // status nos relays).
      //
      // Agora: `publishOrder` devolve no primeiro OK. O retry em background
      // saiu ? quem cuida de ordem sem eventId e o republicador, que publica
      // o status ATUAL (nunca um snapshot velho).
      try {
        await _publishOrderToNostr(order).timeout(const Duration(seconds: 10));
        final idx = _orders.indexWhere((o) => o.id == orderId);
        if (idx != -1 && _orders[idx].eventId != null) {
          published = true;
          broLog('[createOrder] Ordem ${orderId.substring(0, 8)} publicada no Nostr');
        } else {
          broLog('[createOrder] Ordem ${orderId.substring(0, 8)} publicada localmente, aguardando republish no proximo sync');
        }
      } catch (e) {
        // v983 [P4]: SEM retry aqui. O republicador publica o status ATUAL;
        // um retry com o snapshot desta funcao podia regredir o status.
        broLog('[createOrder] Publish Nostr falhou (ordem mantida localmente, sera republicada): $e');
      }

      _currentOrder = _orders.firstWhere((o) => o.id == orderId);
      await _saveOrders();
      _immediateNotify();
      // ignore: dead_code
      if (!published) {
        broLog('[createOrder] Ordem ${orderId.substring(0, 8)} salva sem eventId (sera republicada)');
      }
      return _currentOrder;
    } catch (e) {
      _error = e.toString();
      return null;
    } finally {
      _isLoading = false;
      _immediateNotify();
    }
  }

  /// v529: Publica cancel best-effort para ordem orfa (publicada em algum relay
  /// mas cujo createOrder falhou/timed out). Sem isso provedores veem duplicatas.
  Future<void> _publishOrphanCancel(String orderId, String? userPubkey) async {
    try {
      final privateKey = _nostrService.privateKey;
      if (privateKey == null) return;
      await _nostrOrderService.updateOrderStatus(
        privateKey: privateKey,
        orderId: orderId,
        newStatus: 'cancelled',
        orderUserPubkey: userPubkey ?? _currentUserPubkey,
      ).timeout(const Duration(seconds: 6));
      broLog('[createOrder] cancel publicado para ordem orfa ' + orderId.substring(0, 8));
    } catch (e) {
      broLog('[createOrder] falha ao publicar cancel orfao ' + orderId.substring(0, 8) + ': ' + e.toString());
    }
  }

  /// CR�?TICO: Publicar ordem no Nostr SOMENTE AP�?�??S pagamento confirmado
  /// Este m�?©todo transforma a ordem de 'draft' para 'pending' e publica no Nostr
  /// para que os Bros possam v�?ª-la e aceitar
  Future<bool> publishOrderAfterPayment(String orderId) async {
    
    final index = _orders.indexWhere((o) => o.id == orderId);
    if (index == -1) {
      return false;
    }
    
    final order = _orders[index];
    
    // Validar que ordem est�?¡ em draft (n�?£o foi publicada ainda)
    if (order.status != 'draft') {
      // Se j�?¡ foi publicada, apenas retornar sucesso
      if (order.status == 'pending' || order.status == 'payment_received') {
        return true;
      }
      return false;
    }
    
    try {
      // Atualizar status para 'pending' (agora vis�?­vel para Bros)
      _orders[index] = order.copyWith(status: 'pending');
      await _saveOrders();
      _throttledNotify();
      
      // AGORA SIM publicar no Nostr
      await _publishOrderToNostr(_orders[index]);
      
      // Pequeno delay para propaga�?§�?£o
      await Future.delayed(const Duration(milliseconds: 500));
      
      return true;
    } catch (e) {
      return false;
    }
  }

  // Listar ordens (para usu�?¡rio normal ou provedor)
  Future<void> fetchOrders({String? status, bool forProvider = false}) async {
    _isLoading = true;
    
    // SEGURAN�?�?�A: Definir modo provedor ANTES de sincronizar
    _isProviderMode = forProvider;
    
    // Se SAINDO do modo provedor (ou em modo usu�?¡rio), limpar ordens de outros usu�?¡rios
    if (!forProvider && _orders.isNotEmpty) {
      final before = _orders.length;
      _orders = _orders.where((o) {
        // REGRA ESTRITA: Apenas ordens deste usu�?¡rio
        final isOwner = o.userPubkey == _currentUserPubkey;
        // Ou ordens que este usu�?¡rio aceitou como provedor
        final isProvider = o.providerId == _currentUserPubkey;
        return isOwner || isProvider;
      }).toList();
      final removed = before - _orders.length;
      if (removed > 0) {
        // Salvar storage limpo
        await _saveOnlyUserOrders();
      }
    }
    
    _throttledNotify();
    
    try {
      if (forProvider) {
        // MODO PROVEDOR: Buscar TODAS as ordens pendentes de TODOS os usu�?¡rios
        // force: true â�?��?� a�?§�?£o expl�?­cita do usu�?¡rio, bypass throttle
        // PERFORMANCE: Timeout de 60s â�?��?� prefetch + parallelization makes it faster
        await syncAllPendingOrdersFromNostr(force: true).timeout(
          const Duration(seconds: 60),
          onTimeout: () {
            broLog('â° fetchOrders: timeout externo de 60s atingido');
          },
        );
      } else {
        // MODO USU�?RIO: Buscar apenas ordens do pr�?³prio usu�?¡rio
        // force: true â�?��?� a�?§�?£o expl�?­cita do usu�?¡rio, bypass throttle
        await syncOrdersFromNostr(force: true).timeout(
          const Duration(seconds: 15),
          onTimeout: () {
          },
        );
      }
    } catch (e) {
    } finally {
      _isLoading = false;
      _throttledNotify();
    }
  }
  
  /// Buscar TODAS as ordens pendentes do Nostr (para modo Provedor/Bro)
  /// SEGURAN�?�?�A: Ordens de outros usu�?¡rios v�?£o para _availableOrdersForProvider
  /// e NUNCA s�?£o adicionadas �?  lista principal _orders!
  Future<void> syncAllPendingOrdersFromNostr({bool force = false}) async {
    // v252: Se sync em andamento e force=true (pull-to-refresh), aguardar sync atual
    // v259: Detectar lock stale no provider sync
    if (_isSyncingProvider && _syncProviderStartedAt != null) {
      final elapsed = DateTime.now().difference(_syncProviderStartedAt!).inSeconds;
      if (elapsed > _maxSyncDurationSeconds) {
        broLog('v259: syncProvider LOCK STALE detectado (${elapsed}s) - resetando');
        _isSyncingProvider = false;
        _syncProviderStartedAt = null;
        _providerSyncCompleter?.complete();
        _providerSyncCompleter = null;
      }
    }
    if (_isSyncingProvider) {
      if (force && _providerSyncCompleter != null) {
        broLog('syncAllPending: sync em andamento, aguardando (pull-to-refresh)...');
        try {
          await _providerSyncCompleter!.future.timeout(const Duration(seconds: 15));
        } catch (_) {
          broLog('syncAllPending: timeout aguardando sync atual');
        }
      }
      // v983 [F5]: o gatilho NAO pode ser descartado.
      //
      // Antes, push/RT que chegava durante um sync do provedor caia aqui e
      // sumia: a ordem nova so aparecia no poll seguinte (45 s). Agora fica
      // marcado e roda UMA vez quando o sync atual terminar.
      _agendarGatilhoDoProvedor();
      return;
    }
    
    _providerSyncCompleter = Completer<void>();
    _isSyncingProvider = true;
    _syncProviderStartedAt = DateTime.now(); // v259: track start time
    
    try {
      // v803: DNS intermitente (errno=7) derruba TODAS as buscas por ate 2min
      // (o app so re-tenta no proximo ciclo de ~20s). Retry rapido com backoff
      // encurta a janela cega: 1a falha -> espera 2s -> 2a tentativa.
      bool isDnsFailure(Object e) {
        final s = e.toString();
        return s.contains('Failed host lookup') || s.contains('errno = 7');
      }

      // A lista não espera relay nenhum: snapshot na tela já, resto por trás.
      unawaited(publishAvailableSnapshot());

      // CORRE�?�?��?�?O v1.0.129: Pre-fetch status updates para que estejam em cache
      // ANTES das 3 buscas paralelas. Sem isso, as 3 fun�?§�?µes chamam
      // _fetchAllOrderStatusUpdates simultaneamente, criando 18+ conex�?µes WebSocket
      // que saturam a rede e causam timeouts.
      try {
        await _nostrOrderService.prefetchStatusUpdates();
      } catch (_) {}
      
      // Helper para busca segura (captura exce�?§�?µes e retorna lista vazia)
      // CORRE�?�?��?�?O v1.0.129: Aumentado de 15s para 30s â�?��?� com runZonedGuarded cada relay
      // tem 8s timeout + 10s zone timeout, 15s era insuficiente para 3 estrat�?©gias
      Future<List<Order>> safeFetch(Future<List<Order>> Function() fetcher, String name) async {
        try {
          return await fetcher().timeout(const Duration(seconds: 30), onTimeout: () {
            broLog('â° safeFetch timeout: $name');
            return <Order>[];
          });
        } catch (e) {
          if (isDnsFailure(e)) {
            broLog('⚠️ safeFetch $name: DNS falhou — retry em 2s (v803)');
            await Future.delayed(const Duration(seconds: 2));
            try {
              return await fetcher().timeout(const Duration(seconds: 30), onTimeout: () => <Order>[]);
            } catch (e2) {
              broLog('⚠️ safeFetch retry $name falhou: $e2');
              return <Order>[];
            }
          }
          broLog('â�? safeFetch error $name: $e');
          return <Order>[];
        }
      }
      
      // Executar buscas EM PARALELO com tratamento de erro individual
      // PERFORMANCE v1.0.219+220: Pular fetchUserOrders se todas ordens s�o terminais
      // (mesma otimiza��o j� aplicada no syncOrdersFromNostr)
      const terminalOnly = ['completed', 'cancelled', 'liquidated'];
      final hasActiveUserOrders = _orders.isEmpty || _orders.any((o) => 
        (o.userPubkey == _currentUserPubkey || o.providerId == _currentUserPubkey) && 
        !terminalOnly.contains(o.status)
      );
      
      if (!hasActiveUserOrders) {
        broLog('? syncProvider: todas ordens do user s�o terminais, pulando fetchUserOrders');
      }
      
      // vSEC-fix (cache inteligente): ordens TERMINAIS já salvas localmente
      // são a fonte de verdade — NÃO re-buscar no relay. Isso (a) evita lentidão
      // (dezenas de fetchOrderFromNostr p/ ordens antigas), (b) evita PERDER o
      // histórico quando o relay já podou o evento original, (c) mantém ordens
      // NOVAS/ativas sendo buscadas normalmente (nada se perde).
      //
      // v909 [CRÍTICO]: o skip criava um CICLO VICIOSO.
      //
      // Medido no aparelho (v909, modo Bro ativo):


      //   [v892] histórico do provedor: 1 na lista
      //
      // O skip tinha 3 IDs mas só 1 estava em memória. As outras 2 tinham sido
      // apagadas do disco pelo ghost-check numa sessão anterior. Como o relay
      // só devolve essas ordens pelo passo 3 (`#d`), e o passo 3 é exatamente
      // o que o skip bloqueia, elas NUNCA voltavam.
      //
      // A premissa do vSEC-fix era "ordem terminal local é fonte de verdade".
      // Isso só vale se a ordem ESTIVER local. Um ID no skip que não está em
      // `_orders` não é fonte de verdade nenhuma — é um buraco.
      //
      // Correção: o skip só inclui ordens que existem em `_orders`. Ordens
      // ausentes voltam a ser buscadas. A economia de rede é preservada
      // (ordens presentes não são re-buscadas) e o buraco fecha.
      const terminalForSkip = ['completed', 'cancelled', 'liquidated', 'disputed'];
      final terminalCachedIds = _orders
          .where((o) => o.providerId == _currentUserPubkey && terminalForSkip.contains(o.status))
          .map((o) => o.id)
          .toSet();

      // R5c: callback de reconcile em background — o serviço já fez o merge
      // aditivo (ordens só do relay em lastRelayReconcileResult); aqui
      // aplicamos o merge ADITIVO na lista visível (ordem que só o relay viu
      // entra na tela na hora, não no próximo poll) e notificamos a UI.
      void onR5bBackgroundReconcile() {
        // v932 [CRITICO]: o reconcile em background chega DEPOIS do sync
        // terminar (medido: 43s). Antes, se _isSyncingProvider ainda fosse
        // true, o merge era adiado para _pendingR5cReconcile ? mas esse flag
        // so e consumido DENTRO do sync, que ja tinha passado. Resultado: as
        // 9 ordens do historico do provedor eram buscadas e JOGADAS FORA.
        //
        // Agora o merge e aplicado SEMPRE. _applyR5cReconcileMerge e aditivo
        // (nunca remove), entao rodar durante o sync e seguro.
        _applyR5cReconcileMerge();
        broLog('\u23F1\uFE0F R5b: reconcile em background aplicado '
            '(${_nostrOrderService.lastRelayReconcileResult?.length ?? 0} ordens do relay) '
            '\u2014 notificando UI');
        notifyListeners();
      }

      // v983 [F4]: o HISTORICO DO PROVEDOR nao segura mais a lista de
      // Disponiveis.
      //
      // Medido: `fetchProviderOrders` levava 38-50 s (relay fallback) e a
      // lista de Disponiveis so era publicada depois dele, porque as tres

      // Disponiveis e a rodinha girava enquanto outro provedor pegava a
      // ordem.
      //
      // Agora o historico do provedor comeca junto, mas e aguardado DEPOIS
      // de a lista de Disponiveis ja estar na tela.
      final providerOrdersFuture = safeFetch(
          () {
            final override = providerHistoryOverrideForV983;
            if (override != null) return override();
            return _currentUserPubkey != null
                ? _nostrOrderService.fetchProviderOrders(_currentUserPubkey!,
                    skipOrderIds: terminalCachedIds,
                    onBackgroundReconcile: onR5bBackgroundReconcile)
                : Future.value(<Order>[]);
          },
          'fetchProviderOrders');

      final results = await Future.wait([
        safeFetch(() {
          final override = pendingOrdersOverrideForV983;
          if (override != null) return override();
          return _nostrOrderService.fetchPendingOrders(
              onBackgroundReconcile: onR5bBackgroundReconcile);
        }, 'fetchPendingOrders'),
        if (hasActiveUserOrders)
          safeFetch(() => _currentUserPubkey != null
              ? _nostrOrderService.fetchUserOrders(_currentUserPubkey!)
              : Future.value(<Order>[]), 'fetchUserOrders')
        else
          Future.value(<Order>[]),
      ]);

      final allPendingOrders = results[0];
      final userOrders = results[1];

      // v697: NÃO oferecer ordem que JÁ tem aceite — era a fábrica de corridas.
      // O evento da ordem (30078) só o CRIADOR pode atualizar p/ 'accepted';
      // se ele está offline, o relay segue mostrando 'pending' e outro provedor
      // aceita de novo (casos 33ed1ced e e32e493e). Cruzar com os aceites
      // (30079) antes de listar como disponível. Falha de rede = fail-open
      // (não esconder ordens por timeout).
      final acceptedElsewhere = <String>{};
      final pendingIds = allPendingOrders.where((o) => o.amount > 0).map((o) => o.id).toList();
      // v983 [P2]: UMA consulta por relay com todos os #d de uma vez.
      //
      // Antes: lotes de 5 em sequencia, cada um com 7 relays x 8 s. Com 16
      // ordens isso somava dezenas de segundos e a lista de Disponiveis so

      //
      // Falha/timeout = fail-open do v697: ordem sem aceite conhecido
      // continua sendo oferecida (nao escondemos ordem por erro de rede).
      if (pendingIds.isNotEmpty) {
        try {
          final acceptsByOrder = await _nostrOrderService
              .fetchAcceptsForOrders(pendingIds)
              .timeout(const Duration(seconds: 10),
                  onTimeout: () => <String, List<String>>{});
          for (final entry in acceptsByOrder.entries) {
            if (entry.value.isNotEmpty) acceptedElsewhere.add(entry.key);
          }
        } catch (e) {
          broLog('v983: checagem de aceites em lote falhou (fail-open): $e');
        }
      }
      _acceptedElsewhereIds = acceptedElsewhere;
      if (acceptedElsewhere.isNotEmpty) {
        broLog('v697: ${acceptedElsewhere.length} ordem(ns) já com aceite — fora das Disponíveis');
      }
      
      
      // PROTE�?�?��?�?O: Se TODAS as buscas retornaram vazio, provavelmente houve timeout/erro
      // N�?£o limpar a lista anterior para n�?£o perder dados
      // v983 [F4]: se as duas buscas rapidas vieram vazias, esperar o
      // historico antes de decidir - senao a protecao "nao limpar a lista"
      // dispararia com o historico ainda em voo.
      var providerOrders = const <Order>[];
      if (allPendingOrders.isEmpty && userOrders.isEmpty) {
        providerOrders = await providerOrdersFuture;
      }

      if (allPendingOrders.isEmpty && userOrders.isEmpty && providerOrders.isEmpty) {
        broLog('âš ï¸ syncProvider: TODAS as buscas retornaram vazio - mantendo dados anteriores');
        // v794: lista mantida nao pode conter zumbis - filtrar blocklist +
        // status terminal antes de sair. e6da82ef: ordem completed ficava
        // visivel indefinidamente porque este early-return preservava a lista crua.
        final before = _availableOrdersForProvider.length;
        if (before > 0) {
          _availableOrdersForProvider.removeWhere((o) =>
              _nostrOrderService.isOrderBlocklisted(o.id) ||
              o.status == 'cancelled' ||
              o.status == 'completed' ||
              o.status == 'liquidated' ||
              o.status == 'disputed');
          if (_availableOrdersForProvider.length != before) {
            broLog('v794: sync vazio - ${before - _availableOrdersForProvider.length} zumbi(s) removido(s) da lista visivel');
            notifyListeners();
          }
        }
        _lastProviderSyncTime = DateTime.now();
        _isSyncingProvider = false;
        _syncProviderStartedAt = null; // v259: clear stale tracker
        _providerSyncCompleter?.complete();
        _providerSyncCompleter = null;
        return;
      }
      
      // SEGURAN�?�?�A: Separar ordens em duas listas:
      // 1. Ordens do usu�?¡rio atual -> _orders
      // 2. Ordens de outros (dispon�?­veis para aceitar) -> _availableOrdersForProvider
      
      // CORRE�?�?��?�?O: Acumular em lista tempor�?¡ria, s�?³ substituir no final
      final newAvailableOrders = <Order>[];
      final seenAvailableIds = <String>{}; // Para evitar duplicatas
      int addedToAvailable = 0;
      int updated = 0;
      
      for (var pendingOrder in allPendingOrders) {
        // Ignorar ordens com amount=0
        if (pendingOrder.amount <= 0) continue;
        
        // DEDUPLICA�?�?��?�?O: Ignorar se j�?¡ vimos esta ordem
        if (seenAvailableIds.contains(pendingOrder.id)) {
          continue;
        }
        seenAvailableIds.add(pendingOrder.id);
        
        // Verificar se �?© ordem do usu�?¡rio atual OU ordem que ele aceitou como provedor
        final isMyOrder = pendingOrder.userPubkey == _currentUserPubkey;
        final isMyProviderOrder = pendingOrder.providerId == _currentUserPubkey;
        
        // Se N�?�?O �?© minha ordem e N�?�?O �?© ordem que aceitei, verificar status
        // Ordens de outros com status final n�?£o interessam
        if (!isMyOrder && !isMyProviderOrder) {
          if (pendingOrder.status == 'cancelled' || pendingOrder.status == 'completed' || 
              pendingOrder.status == 'liquidated' || pendingOrder.status == 'disputed') continue;
        }
        
        if (isMyOrder || isMyProviderOrder) {
          // Ordem do usu�?¡rio OU ordem aceita como provedor: atualizar na lista _orders
          final existingIndex = _orders.indexWhere((o) => o.id == pendingOrder.id);
          if (existingIndex == -1) {
            // SEGURAN�?�?�A CR�?TICA: S�?³ adicionar se realmente �?© minha ordem ou aceitei como provedor
            // NUNCA adicionar ordem de outro usu�?¡rio aqui!
            if (isMyOrder || (isMyProviderOrder && pendingOrder.providerId == _currentUserPubkey)) {
              _orders.add(pendingOrder);
            } else {
            }
          } else {
            final existing = _orders[existingIndex];
            // SEGURAN�?�?�A: Verificar que ordem pertence ao usu�?¡rio atual antes de atualizar
            final isOwnerExisting = existing.userPubkey == _currentUserPubkey;
            final isProviderExisting = existing.providerId == _currentUserPubkey;
            
            if (!isOwnerExisting && !isProviderExisting) {
              continue;
            }
            
            // CORRE�?�?��?�?O: Apenas status FINAIS devem ser protegidos
            // accepted e awaiting_confirmation podem evoluir para completed
            const protectedStatuses = ['cancelled', 'completed', 'liquidated'];
            if (protectedStatuses.contains(existing.status)) {
              continue;
            }
            
            // CORRE�?�?��?�?O: Sempre atualizar se status do Nostr �?© mais recente
            // Mesmo para ordens completed (para que provedor veja completed)
            if (_isStatusMoreRecent(pendingOrder.status, existing.status)) {
              _orders[existingIndex] = existing.copyWith(
                providerId: existing.providerId ?? pendingOrder.providerId,
                status: pendingOrder.status,
                completedAt: pendingOrder.status == 'completed' ? DateTime.now() : existing.completedAt,
              );
              updated++;
            }
          }
        } else {
          // Ordem de OUTRO usu�?¡rio: adicionar apenas �?  lista de dispon�?­veis
          // NUNCA adicionar �?  lista principal _orders!
          
          // CORRE�?�?��?�?O CR�?TICA: Verificar se essa ordem j�?¡ existe em _orders com status avan�?§ado
          // (significa que EU j�?¡ aceitei essa ordem, mas o evento Nostr ainda est�?¡ como pending)
          final existingInOrders = _orders.cast<Order?>().firstWhere(
            (o) => o?.id == pendingOrder.id,
            orElse: () => null,
          );
          
          if (existingInOrders != null) {
            // Snapshot não traz o dono: ordem MINHA não é "disponível" pra mim.
            if (existingInOrders.userPubkey == _currentUserPubkey) continue;
            // Ordem j�?¡ existe - N�?�?O adicionar �?  lista de dispon�?­veis
            const protectedStatuses = ['accepted', 'awaiting_confirmation', 'completed', 'liquidated', 'cancelled', 'disputed'];
            if (protectedStatuses.contains(existingInOrders.status)) {
              continue;
            }
          }
          
          if (acceptedElsewhere.contains(pendingOrder.id)) continue; // v697: já tem aceite — não oferecer
          newAvailableOrders.add(pendingOrder);
          addedToAvailable++;
        }
      }
      
      // v1.0.129+223: SEMPRE atualizar _availableOrdersForProvider
      // A prote��o contra falha de rede j� foi feita acima (return early se TODAS as buscas vazias).
      // Se chegamos aqui, pelo menos uma busca retornou dados ? rede OK ? 0 pendentes � genu�no.
      // BUG ANTERIOR: "if (allPendingOrders.isNotEmpty)" impedia limpeza quando
      // a �nica ordem pendente era aceita, causando gasto duplo.
      {
        final previousCount = _availableOrdersForProvider.length;
        _availableOrdersForProvider = newAvailableOrders;
        
        if (previousCount > 0 && newAvailableOrders.isEmpty) {
          broLog('? Lista de disponiveis limpa: $previousCount -> 0 (todas aceitas/concluidas)');
        } else if (previousCount != newAvailableOrders.length) {
          broLog('Disponiveis: $previousCount -> ${newAvailableOrders.length}');
        }
      }
      
      broLog('ðŸ�?��?? syncProvider: $addedToAvailable dispon�?­veis, $updated atualizadas, _orders total=${_orders.length}');
      
      broLog('syncProvider: pending=${allPendingOrders.length}, '
          'user=${userOrders.length}, provider=${providerOrders.length}');

      // v983 [F4]: publicar a lista AGORA. Antes, o unico notifyListeners
      // do sync vinha no fim, depois do historico do provedor - a tela de
      // Disponiveis ficava com a rodinha girando por dezenas de segundos
      // mesmo com a lista pronta em memoria.
      notifyListeners();

      // v983 [F4]: Disponiveis ja estao na tela. So agora esperamos o
      // historico do provedor.
      if (providerOrders.isEmpty) {
        providerOrders = await _aguardarHistoricoDoProvedor(
          () => providerOrdersFuture,
          publicarDisponiveis: () {},
        );
        if (providerOrders.isNotEmpty) marcarHistoricoDoProvedorAtualizado();
      } else {
        _providerHistoryLoadedThisSession = true;
        marcarHistoricoDoProvedorAtualizado();
      }

      // Processar ordens do pr�?³prio usu�?¡rio (j�?¡ buscadas em paralelo)
      int addedFromUser = 0;
      int addedFromProviderHistory = 0;
      
      // 1. Processar ordens criadas pelo usu�?¡rio
      for (var order in userOrders) {
        final existingIndex = _orders.indexWhere((o) => o.id == order.id);
        if (existingIndex == -1 && order.amount > 0) {
          _orders.add(order);
          addedFromUser++;
        }
      }
      
      // 2. CR�?TICO: Processar ordens onde este usu�?¡rio �?© o PROVEDOR (hist�?³rico de ordens aceitas)
      // Estas ordens foram buscadas em paralelo acima
      
      for (var provOrder in providerOrders) {
        // SEGURANCA: Ignorar ordens proprias (nao sou meu proprio Bro)
        if (provOrder.userPubkey == _currentUserPubkey) {
          continue;
        }
        final existingIndex = _orders.indexWhere((o) => o.id == provOrder.id);
        if (existingIndex == -1 && provOrder.amount > 0) {
          // Nova ordem do hist�?³rico - adicionar
          // NOTA: O status agora j�?¡ vem correto de fetchProviderOrders (que busca updates)
          // S�?³ for�?§ar "accepted" se vier como "pending" E n�?£o houver outro status mais avan�?§ado
          if (provOrder.status == 'pending') {
            // Se status ainda �?© pending, significa que n�?£o houve evento de update
            // Ent�?£o esta �?© uma ordem aceita mas ainda n�?£o processada
            provOrder = provOrder.copyWith(status: 'accepted');
          }
          
          // CORRE�?�?��?�?O BUG: Verificar se esta ordem existe no cache local com status mais avan�?§ado
          // Cen�?¡rio: app reinicia, cache tem 'completed', mas relay n�?£o retornou o evento completed
          // Sem isso, a ordem reaparece como 'awaiting_confirmation'
          // IMPORTANTE: NUNCA sobrescrever status 'cancelled' do relay â�?��?� cancelamento �?© a�?§�?£o expl�?­cita
          final savedOrder = _savedOrdersCache[provOrder.id];
          if (savedOrder != null && 
              provOrder.status != 'cancelled' &&
              _isStatusMoreRecent(savedOrder.status, provOrder.status)) {
            broLog('ðŸ�?�¡ï¸ PROTE�?�?��?�?O: Ordem ${provOrder.id.substring(0, 8)} no cache=${ savedOrder.status}, relay=${provOrder.status} - mantendo cache');
            provOrder = provOrder.copyWith(
              status: savedOrder.status,
              completedAt: savedOrder.completedAt,
            );
          }
          
          _orders.add(provOrder);
          addedFromProviderHistory++;
        } else if (existingIndex != -1) {
          _completarComOHistorico(existingIndex, provOrder);
          // Ordem j�?¡ existe - atualizar se status do Nostr �?© mais avan�?§ado
          var existing = _orders[existingIndex];

            // v806: "Perdida" rápida — o snapshot HTTP (raceWon=false) já sabe o
            // resultado da corrida antes de qualquer fetch de aceites no relay.
            // Marcar lostRace no metadata AGORA (sem tocar no status — o status
            // continua 'accepted' até o gate/sync confirmar; a UI de listas usa
            // lostRace pra badge/exclusão v699/v805).
            // v807: só propagar se a ordem NÃO evoluiu além de 'accepted'.
            // Dinheiro fluindo (awaiting_confirmation/completed) nunca pode ser
            // marcado como perdido — v712 sticky envenenaria o status pra sempre.
            final v807StatusOk = existing.status == 'pending' || existing.status == 'accepted';
            if (provOrder.metadata?['raceWon'] == false &&
                existing.metadata?['lostRace'] != true &&
                v807StatusOk) {
              final mergedMeta = Map<String, dynamic>.from(existing.metadata ?? {});
              mergedMeta['raceWon'] = false;
              mergedMeta['lostRace'] = true;
              if (provOrder.metadata?['acceptsCount'] is int) {
                mergedMeta['acceptsCount'] = provOrder.metadata!['acceptsCount'];
              }
              _orders[existingIndex] = existing.copyWith(metadata: mergedMeta);
              existing = _orders[existingIndex];
              broLog('🏁 [syncProvider v806] lostRace propagado do snapshot para ${existing.id.substring(0, 8)}');
            }

            // v808: CURA do envenenamento pré-v807 (3f49da19) — snapshot
            // canônico dizendo raceWon=true desmente a marca v712 sticky.
            // O guard v807 acima impede nova contaminação; isto cura a
            // existente, destravando billcode/comprovante do vencedor real.
            if (_cureLostRaceFromSnapshot(existingIndex, provOrder)) {
              existing = _orders[existingIndex];
            }

          // v627: HEAL providerId nulo. Esta ordem veio de fetchProviderOrders
          // (== EU sou o accepter), mas o cache local est�?¡ com providerId=null
          // (aceite antigo cujo update local n�?£o persistiu, ou status=accepted
          // herdado do evento republicado pelo buyer). Sem isso a ordem nunca
          // aparece em myAcceptedOrders e o billcode n�?£o roteia.
          // Reatribui `existing` para os copyWith de status abaixo n�?£o
          // re-nulificarem o providerId a partir da refer�?ªncia antiga.
          if (_currentUserPubkey != null &&
              existing.userPubkey != _currentUserPubkey &&
              // FIX 14/dez (DIV-8): exigir userPubkey NÃO-VAZIO. O snapshot da
              // API trazia userPubkey='' e este guard passava ('' != npub),
              // carimbando a npub da COMPRADORA como providerId — a ordem virava

              (existing.userPubkey?.isNotEmpty ?? false) &&
              existing.providerId != _currentUserPubkey) {
            // v631: fetchProviderOrders SÓ retorna ordens com bro_accept MEU →
            // EU sou o provedor. Corrige providerId null OU errado (== userPubkey
            // do comprador por bug de carimbo). Antes só curava null, deixando o
            // valor poluído do comprador passar → ordem sumia de "Minhas".
            existing = existing.copyWith(providerId: _currentUserPubkey);
            _orders[existingIndex] = existing;
            broLog('�?��?��?? [syncProvider] HEAL providerId=me em ${existing.id.substring(0, 8)} (era null)');
          }

          // CORRE�?�?��?�?O: Se Nostr diz 'cancelled', SEMPRE aceitar â�?��?� cancelamento �?© a�?§�?£o expl�?­cita
          if (provOrder.status == 'cancelled' && existing.status != 'cancelled') {
            _orders[existingIndex] = existing.copyWith(status: 'cancelled');
            continue;
          }
          
          // CORRE�?�?��?�?O: Status "accepted" N�?�?O deve ser protegido pois pode evoluir para completed
          // Apenas status finais devem ser protegidos
          const protectedStatuses = ['cancelled', 'completed', 'liquidated'];
          if (protectedStatuses.contains(existing.status)) {
            continue;
          }
          
          // Atualizar se o status do Nostr �?© mais avan�?§ado
          if (_isStatusMoreRecent(provOrder.status, existing.status)) {
            _orders[existingIndex] = existing.copyWith(
              status: provOrder.status,
              completedAt: provOrder.status == 'completed' ? DateTime.now() : existing.completedAt,
            );
          }
        }
      }
      
      
      // 3. CR�?TICO: Buscar updates de status para ordens que este provedor aceitou
      // Isso permite que o Bro veja quando o usu�?¡rio confirmou (status=completed)
      if (_currentUserPubkey != null && _currentUserPubkey!.isNotEmpty) {
        
        // PERFORMANCE: S�?³ buscar updates para ordens com status N�?�?O-FINAL
        // Ordens completed/cancelled/liquidated nao precisam de updates
        // NOTA: 'disputed' NAO e final - pode transicionar para completed via resolucao
        const finalStatuses = ['completed', 'cancelled', 'liquidated'];
        final myOrderIds = _orders
            .where((o) => o.providerId == _currentUserPubkey && !finalStatuses.contains(o.status))
            .map((o) => o.id)
            .toList();
        
        // Tamb�?©m buscar ordens em awaiting_confirmation que podem ter sido atualizadas
        final awaitingOrderIds = _orders
            .where((o) => o.providerId == _currentUserPubkey && o.status == 'awaiting_confirmation')
            .map((o) => o.id)
            .toList();
        
        broLog('ðŸ�?� Provider status check: ${myOrderIds.length} ordens n�?£o-finais, ${awaitingOrderIds.length} aguardando confirma�?§�?£o');
        if (awaitingOrderIds.isNotEmpty) {
          broLog('   Aguardando: ${awaitingOrderIds.map((id) => id.substring(0, 8)).join(", ")}');
        }
        
        if (myOrderIds.isNotEmpty) {
          final providerUpdates = await _nostrOrderService.fetchOrderUpdatesForProvider(
            _currentUserPubkey!,
            orderIds: myOrderIds,
          );
          
          broLog('ðŸ�?� Provider updates encontrados: ${providerUpdates.length}');
          for (final entry in providerUpdates.entries) {
            broLog('   Update: orderId=${entry.key.substring(0, 8)} status=${entry.value['status']}');
          }
          
          int statusUpdated = 0;
          final privateKey = _nostrService.privateKey; // v438: needed for billCode NIP-44 decrypt
          for (final entry in providerUpdates.entries) {
            final orderId = entry.key;
            final update = entry.value;
            final newStatus = update['status'] as String?;

            // v438: Handle billCode_nip44 decryption (provider receives encrypted billCode)
            final billCodeNip44 = update['billCode_nip44'] as String?;
            final billCodeSenderPubkey = update['billCode_senderPubkey'] as String?;

            final existingIndex = _orders.indexWhere((o) => o.id == orderId);
            if (existingIndex == -1) continue;

            final existing = _orders[existingIndex];

            // v1010 (D3): com candidatos por remetente, o código do comprador
            // conhecido é preferido mesmo que um estranho tenha publicado depois.
            final escolhido = NostrOrderService.escolherCodigoDoComprador(
                update, existing.userPubkey);
            final blobDoCodigo = escolhido?.blob ?? billCodeNip44;
            final remetenteDoCodigo = escolhido?.sender ?? billCodeSenderPubkey;
            final escolhidoEhDoComprador = escolhido != null &&
                (existing.userPubkey ?? '').isNotEmpty &&
                escolhido.sender == existing.userPubkey!.toLowerCase();

            // v438: Decrypt billCode_nip44 if present (provider side)
            if (blobDoCodigo != null && blobDoCodigo.isNotEmpty && privateKey != null &&
                !escolhidoEhDoComprador &&
                codigoDeOutraPessoa(existing, remetenteDoCodigo, _currentUserPubkey)) {
              // v1004: só o comprador manda o código da conta.
              broLog('🛡️ v1004: código de ${remetenteDoCodigo!.substring(0, 8)} ignorado em ${orderId.substring(0, 8)} — não é o comprador');
            } else if (blobDoCodigo != null && blobDoCodigo.isNotEmpty && privateKey != null) {
              final senderPub = remetenteDoCodigo ?? existing.userPubkey;
              if (senderPub != null && senderPub.isNotEmpty) {
                try {
                  final decryptedBillCode = _nostrOrderService.decryptNip44(blobDoCodigo, privateKey, senderPub);
                  final meta = Map<String, dynamic>.from(existing.metadata ?? {});
                  meta['billCode_nip44'] = blobDoCodigo;
                  meta['billCode_senderPubkey'] = remetenteDoCodigo;
                  _orders[existingIndex] = _orders[existingIndex].copyWith(
                    billCode: decryptedBillCode,
                    metadata: meta,
                  );
                  broLog('🔐 Provider: billCode NIP-44 decrypted for ${orderId.substring(0, 8)}');
                } catch (e) {
                  broLog('⚠️ Provider: failed to decrypt billCode NIP-44: $e');
                }
              }
            }

            if (newStatus == null) continue; // billCode-only update, no status change

            // Re-read existing after potential billCode update
            final current = _orders[existingIndex];
            broLog('   Comparando: orderId=${orderId.substring(0, 8)} local=${current.status} nostr=$newStatus');
            
            // Verificar se completed e local awaiting_confirmation
            if (newStatus == 'completed' && current.status == 'awaiting_confirmation') {
              _orders[existingIndex] = current.copyWith(
                status: 'completed',
                completedAt: DateTime.now(),
              );
              statusUpdated++;
              broLog('   Atualizado ${orderId.substring(0, 8)} para completed!');
            } else if (_isStatusMoreRecent(newStatus, current.status)) {
              _orders[existingIndex] = current.copyWith(
                status: newStatus,
                completedAt: newStatus == 'completed' ? DateTime.now() : current.completedAt,
              );
              statusUpdated++;
              broLog('   Atualizado ${orderId.substring(0, 8)} para $newStatus');
            } else {
              broLog('   Sem mudanca para ${orderId.substring(0, 8)}: $newStatus nao mais recente que ${current.status}');
            }
          }
          
          broLog('ðŸ�?��?? Provider sync: $statusUpdated ordens atualizadas');
        }
      }
      
      // Ordenar por data (mais recente primeiro)
      _orders.sort((a, b) => b.createdAt.compareTo(a.createdAt));
      
      // v253: AUTO-REPAIR: Republicar status de ordens que existem localmente
      // mas nao foram encontradas em nenhuma busca dos relays (eventos perdidos)
      // v253: AUTO-REPAIR: Republicar status de ordens com eventos perdidos
      // v259: Timeout global no auto-repair para nao travar sync
      try {
        await _autoRepairMissingOrderEvents(
          allPendingOrders: allPendingOrders,
          userOrders: userOrders,
          providerOrders: providerOrders,
        ).timeout(const Duration(seconds: 30), onTimeout: () {
          broLog('v259: AUTO-REPAIR timeout (30s) no provider sync - continuando');
        });
      } catch (e) {
        broLog('v259: AUTO-REPAIR exception no provider sync: \$e');
      }

      // v1000: o AUTO-REPAIR acima republica só o STATUS. O comprovante que
      // sumiu dos relays volta por aqui (ver _reenviarComprovantesSumidos).
      // Sem await: o sync do provedor é o caminho da corrida de aceite.
      unawaited(_reenviarComprovantesSumidos().catchError((Object e) {
        broLog('⚠️ v1000: reenvio de comprovante falhou [provider sync]: $e');
      }));
      
      // v257/v259: Corrigir ordens com userPubkey corrompido (com timeout)
      try {
        await _fixCorruptedUserPubkeys().timeout(const Duration(seconds: 20), onTimeout: () {
          broLog('v259: _fixCorruptedUserPubkeys timeout (20s) - continuando');
        });
      } catch (e) {
        broLog('v259: _fixCorruptedUserPubkeys exception: $e');
      }
      
      // v493: Re-register FCM token periodically (survives server restarts)
      await _ensureFcmTokenRegistered();

      // AUTO-LIQUIDA�?�?��?�?O: Verificar ordens awaiting_confirmation com prazo expirado
      await _checkAutoLiquidation();
      
      // v133: Renovar invoices para ordens liquidadas (provider side)
      await _renewInvoicesForLiquidatedAsProvider();
      
      // v438: Also send encrypted billCode for accepted orders in provider sync
      try {
        // v664: 30s era pouco com relays degradados (fetchAllAccepts 10s +
        // publish paralelo ~20s) — estourava toda hora e o billCode nunca
        // era marcado como enviado (ordem cc8820e0 travada em "aceita").
        await _sendEncryptedBillCodeForAcceptedOrders().timeout(
          const Duration(seconds: 90),
          onTimeout: () {
            broLog('⏱️ _sendEncryptedBillCodeForAcceptedOrders timeout (90s) [provider sync]');
          },
        );
      } catch (e) {
        broLog('⚠️ _sendEncryptedBillCodeForAcceptedOrders exception [provider sync]: $e');
      }

      // SEGURAN�?�?�A: N�?�?O salvar ordens de outros usu�?¡rios no storage local!
      // Apenas salvar as ordens que pertencem ao usu�?¡rio atual
      // As ordens de outros ficam apenas em mem�?³ria (para visualiza�?§�?£o do provedor)
      _debouncedSave();
      _lastProviderSyncTime = DateTime.now();
      _immediateNotify(); // v269: provider sync sempre notifica imediatamente
      // v934: o bloco de _pendingR5cReconcile foi REMOVIDO.
      //
      // Ele existia para re-aplicar o merge quando o reconcile chegasse
      // durante o sync. Mas o reconcile chega 40-50s DEPOIS do sync terminar,
      // entao o flag nunca era setado a tempo e o merge era perdido. Agora
      // onR5bBackgroundReconcile aplica direto (o merge e aditivo e
      // deduplicado por id, seguro durante o sync). O flag ficou orfao.
    } catch (e) {
    } finally {
      _isSyncingProvider = false;
      _syncProviderStartedAt = null; // v259: clear stale tracker
      _providerSyncCompleter?.complete();
      _providerSyncCompleter = null;
    }

    // v983 [F5]: re-executar o gatilho engolido durante o sync atual (uma vez
    // so - o re-run limpa a flag antes de rodar, entao nao vira laco).
    if (_consumirGatilhoDoProvedor()) {
      broLog('v983 [F5]: re-executando sync do provedor agendado');
      unawaited(syncAllPendingOrdersFromNostr(force: true));
    }
  }

  // Buscar ordem espec�?­fica
  Future<Order?> fetchOrder(String orderId) async {
    _isLoading = true;
    _error = null;
    _immediateNotify();

    try {
      final orderData = await _apiService.getOrder(orderId);
      
      if (orderData != null) {
        var order = Order.fromJson(orderData);
        
        // SEGURAN�?�?�A: S�?³ inserir se for ordem do usu�?¡rio atual ou modo provedor ativo
        final isUserOrder = order.userPubkey == _currentUserPubkey;
        final isProviderOrder = order.providerId == _currentUserPubkey;
        
        if (!_isProviderMode && !isUserOrder && !isProviderOrder) {
          return null;
        }
        
        // Atualizar na lista
        final index = _orders.indexWhere((o) => o.id == orderId);
        if (index != -1) {
          order = order.retainingLocalReceiptOf(_orders[index], _currentUserPubkey);
          order = order.retainingLocalCoordinator([_orders[index]], _currentUserPubkey);
          _orders[index] = order;
        } else {
          _orders.insert(0, order);
        }
        
        _currentOrder = order;
        _immediateNotify();
        return order;
      }

      return null;
    } catch (e) {
      _error = e.toString();
      return null;
    } finally {
      _isLoading = false;
      _immediateNotify();
    }
  }

  // Aceitar ordem (provider)
  Future<bool> acceptOrder(String orderId, String providerId) async {
    _isLoading = true;
    _error = null;
    _immediateNotify();

    try {
      final success = await _apiService.acceptOrder(orderId, providerId);
      
      if (success) {
        await fetchOrder(orderId); // Atualizar ordem
      }

      return success;
    } catch (e) {
      _error = e.toString();
      return false;
    } finally {
      _isLoading = false;
      _immediateNotify();
    }
  }

  /// v388: One-time migration � republish active orders with plain text billCode.
  /// Old orders had encrypted billCode in Nostr. Now we publish plain text.
  /// Buyer has plain text locally, so republish pushes it to relays.
  /// v750: FAST-LANE do billCode. NÃO mexe em nenhuma regra de segurança —
  /// chama a MESMA _sendEncryptedBillCodeForAcceptedOrders (janela de
  /// propagação 90s + quórum 2 ciclos ≥30s + cobertura ≥2 relays intactos).
  /// O que mudou é só o GATILHO: antes a entrega só rodava no tick global do
  /// sync (~60s), então o piso real era 2-4min (caso 8dcf5ebf, 07/11: 2min41s).
  /// Com ordem aceita esperando o código, rodamos a cada 10s por até 2min —
  /// o piso vira ~90-120s (a janela de propagação, que é a proteção real
  /// contra entregar pro perdedor da corrida — essa NÃO se toca).
  Timer? _billCodeFastLaneTimer;
  void _scheduleBillCodeFastLane() {
    if (_billCodeFastLaneTimer != null) return; // já rodando
    bool hasWaiting() => _orders.any((o) =>
        o.userPubkey == _currentUserPubkey &&
        o.billCode.isNotEmpty && o.billCode != '[encrypted]' &&
        o.providerId != null && o.providerId!.isNotEmpty &&
        o.providerId != _currentUserPubkey &&
        o.status == 'accepted' &&
        o.metadata?['billCode_nip44_sent'] != true);
    if (!hasWaiting()) return;
    var ticks = 0;
    broLog('⚡ v750: fast-lane do billCode ligada (10s × até 12)');
    _billCodeFastLaneTimer = Timer.periodic(const Duration(seconds: 10), (t) async {
      ticks++;
      if (!hasWaiting() || ticks >= 12) {
        t.cancel();
        _billCodeFastLaneTimer = null;
        return;
      }
      try {
        await _sendEncryptedBillCodeForAcceptedOrders()
            .timeout(const Duration(seconds: 30), onTimeout: () {});
      } catch (_) {}
    });
  }

  /// v1003: ordem -> desde quando a verificação de aceites (v679) vem vazia
  /// e quando foi a última tentativa.
  final Map<String, ({DateTime desde, DateTime ultima})> _aceitesVazios = {};

  bool _verificacaoDeAceitesEmPausa(Order order, DateTime agora) {
    final vazio = _aceitesVazios[order.id];
    if (vazio == null) return false;
    // Ordem nova: o aceite pode só não ter propagado ainda. Nunca espera.
    if (agora.difference(order.createdAt) < const Duration(hours: 24)) {
      return false;
    }
    if (agora.difference(vazio.desde) < const Duration(minutes: 30)) {
      return false;
    }
    return agora.difference(vazio.ultima) < const Duration(minutes: 30);
  }

  @visibleForTesting
  Future<void> debugEnviarBillCodeCifradoForV1003() =>
      _sendEncryptedBillCodeForAcceptedOrders();

  @visibleForTesting
  void debugAceitesVaziosForV1003(String orderId,
          {required DateTime desde, required DateTime ultima}) =>
      _aceitesVazios[orderId] = (desde: desde, ultima: ultima);

  /// v438: Send NIP-44 encrypted billCode to provider after order is accepted.
  /// Buyer-side: for each accepted order with a known providerId that hasn't
  /// had its encrypted billCode sent yet, publish a kind 30080 event with
  /// billCode_nip44 = NIP-44(buyer_priv, provider_pub, billCode).
  /// This is the FALLBACK path (runs on sync). FCM background is the fast path.
  /// Uses metadata flag 'billCode_nip44_sent' to avoid re-sending.
  Future<void> _sendEncryptedBillCodeForAcceptedOrders() async {
    if (_currentUserPubkey == null) return;
    final privateKey = _nostrService.privateKey;
    if (privateKey == null || privateKey.isEmpty) return;

    // v607: Re-publish periodicamente (a cada ~6h) mesmo se ja marcado como
    // 'sent', porque o evento NIP-44 pode nao ter chegado ao relay que o
    // provedor consulta. Sem retry, ordens antigas ficam com billCode='[encrypted]'
    // (placeholder legado pre-v388) no app do provedor para sempre.
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    const resendIntervalMs = 6 * 60 * 60 * 1000; // 6h
    final candidates = _orders.where((o) {
      if (o.userPubkey != _currentUserPubkey) return false;
      if (o.billCode.isEmpty || o.billCode == '[encrypted]') return false;
      if (o.providerId == null || o.providerId!.isEmpty) return false;
      if (o.providerId == _currentUserPubkey) {
        // FIX 14/dez (#6): antes era silencioso. Sem este log era impossível

        broLog('⚠️ ${o.id.substring(0, 8)}: providerId == eu (auto-atribuição inválida) — billcode NÃO enviado');
        return false;
      }
      // v798: trava de ouro — complete/prova do canônico já chegou; nunca
      // mais re-enviar o billCode (nem no retry de 6h da v607).
      if (o.metadata?['billcode_locked'] == true) return false;
      const statusList = ['accepted', 'payment_received', 'processing', 'awaiting_confirmation', 'completed'];
      if (!statusList.contains(o.status)) return false;
      final sent = o.metadata?['billCode_nip44_sent'] == true;
      if (!sent) return true;
      // v607: ja marcado como sent — re-publica se passou 6h desde ultimo envio
      // (apenas para status nao-final accepted/payment_received/processing)
      if (o.status == 'completed' || o.status == 'awaiting_confirmation') return false;
      final lastTs = (o.metadata?['billCode_nip44_sent_at'] as num?)?.toInt() ?? 0;
      return (nowMs - lastTs) > resendIntervalMs;
    }).toList();

    if (candidates.isEmpty) return;
    broLog('🔐 v438: ${candidates.length} order(s) need encrypted billCode delivery');

    for (final order in candidates) {
      try {
        // v1003: ordem com mais de 24 h cujos aceites sumiram dos relays há
        // 30 min ou mais (zumbi: aceite expirado, sem comprovante) é checada


        // então. O fail-closed não muda: sem aceite, nada é revelado.
        if (_verificacaoDeAceitesEmPausa(order, DateTime.now())) continue;
        // v541: ANTI-RACE DEFINITIVO. Antes de revelar o billCode para o
        // provedor, varremos TODOS os relays buscando bro_accept events
        // para esta ordem. Se houver mais de um, o vencedor e o primeiro
        // (menor created_at). Se o providerId atual NAO for o vencedor,
        // NAO revelamos o billCode — o segundo bro perde a corrida.
        // vSEC-latency: fetchAllAcceptsForOrder agora consulta os relays EM
        // PARALELO (antes sequencial ~24s) — então esta checagem deixou de ser
        // o gargalo de >1min no caminho do billCode.
        final allAccepts = await _nostrOrderService
            .fetchAllAcceptsForOrder(order.id)
            .timeout(const Duration(seconds: 10), onTimeout: () => <String>[]);
        // v679: FAIL-CLOSED. Se a verificação de aceites falhar (lista vazia
        // por timeout/relay) ou o providerId local NÃO constar nos aceites da
        // rede, NÃO revelar o billCode neste ciclo (retenta no próximo sync).
        // Caso real 28/out (ordem e32e493e): falha aberta → billCode foi pro
        // provedor que PERDEU a corrida, que pagou o boleto com dinheiro real.
        if (allAccepts.isEmpty) {
          final agoraVazio = DateTime.now();
          final antes = _aceitesVazios[order.id];
          _aceitesVazios[order.id] =
              (desde: antes?.desde ?? agoraVazio, ultima: agoraVazio);
          broLog('🛡️ v679: ${order.id.substring(0, 8)} — verificação de aceites vazia/timeout. NÃO revelando billCode neste ciclo (fail-closed).');
          continue;
        }
        _aceitesVazios.remove(order.id);
        if (!allAccepts.contains(order.providerId)) {
          broLog('🛡️ v679: ${order.id.substring(0, 8)} — providerId local NÃO consta nos aceites da rede. NÃO revelando (fail-closed).');
          continue;
        }
        final canonical = allAccepts.first;
        // v805: WATCHTOWER-ATALHO — o watchtower ouve TODOS os relays o tempo
        // todo e acumula aceites por minutos. Se ele CONHECE a ordem e o
        // canônico dele bate com o providerId local, as janelas de TEMPO de
        // relay (v702 90s de propagação + v712 30s de estabilidade) podem ser
        // puladas: a visão acumulada do servidor é mais forte que o
        // instantâneo parcial dos relays. O quórum de ≥2 relays (v712a) NÃO é
        // pulado — relays continuam sendo a fonte da verdade; o watchtower só
        // acelera o relógio. Se o watchtower estiver fora ou discordar,
        // caímos no caminho lento antigo (nunca pior).
        bool watchtowerShortcut = false;
        try {
          final wt = await ApiService().get('/canonical/${order.id}')
              .timeout(const Duration(seconds: 6), onTimeout: () => null);
          if (wt != null && wt['known'] == true) {
            final wtCanonical = wt['canonical']?.toString() ?? '';
            if (wtCanonical.isNotEmpty && wtCanonical == order.providerId) {
              watchtowerShortcut = true;
              broLog('⚡ v805: ${order.id.substring(0, 8)} — watchtower confirma canônico (${wtCanonical.substring(0, 8)}); pulando janelas de tempo (90s/30s), quórum de relays mantido.');
            } else if (wtCanonical.isNotEmpty && wtCanonical != canonical) {
              broLog('🚨 v758: watchtower DISCORDA — relays dizem ${canonical.substring(0, 8)} mas o servidor (visão acumulada) diz ${wtCanonical.substring(0, 8)}. NÃO revelando agora; curando referência.');
              final idxW = _orders.indexWhere((o) => o.id == order.id);
              if (idxW != -1) {
                _orders[idxW] = _orders[idxW].copyWith(providerId: wtCanonical);
                await _saveOnlyUserOrders();
                _immediateNotify();
              }
              continue;
            }
          }
        } catch (_) { /* servidor fora → caminho lento de relays */ }
        // v805 (meio-termo): o quórum de ≥2 relays vale SEMPRE — o watchtower
        // só pula as janelas de TEMPO (90s/30s), nunca substitui a prova dos
        // relays. Filosofia intacta: relays são a verdade, servidor é cache.
        //
        // FIX 14/dez (DIV-5): exceção para relay rate-limited. O damus aplica
        // 1 MB/min por IP e derruba a cobertura para 1 — o billcode ficava

        // watchtower CONFIRMA o canônico (visão acumulada de todos os relays),
        // 1 relay já é prova suficiente. coverage 0 continua bloqueando:
        // sem NENHUMA resposta não há prova alguma.
        final coverage = _nostrOrderService.lastAcceptsRelayCoverage;
        if (coverage < 1) {
          broLog('🛡️ v712: ${order.id.substring(0, 8)} — nenhum relay respondeu. Adiando (fail-closed).');
          continue;
        }
        if (coverage < 2 && !watchtowerShortcut) {
          broLog('🛡️ v712: ${order.id.substring(0, 8)} — só $coverage relay(s) responderam e o watchtower não confirmou. Adiando (fail-closed).');
          continue;
        }
        if (coverage < 2 && watchtowerShortcut) {
          broLog('⚡ v712: ${order.id.substring(0, 8)} — só $coverage relay(s), mas o watchtower confirma o canônico. Prosseguindo.');
        }
        if (!watchtowerShortcut) {
        // v702: O canônico SEMPRE manda — mesmo com UM aceite visível. O bug:
        // a checagem de vencedor só rodava quando allAccepts.length > 1, então
        // se o aceite do vencedor ainda não tinha propagado pros relays que o
        // app consultou, o código ia pro PERDEDOR (que pagou de verdade —
        // ordem b4a2c42d, 04/11). Agora: alvo = canônico por acceptedAt,
        // sempre, e com janela de propagação antes de decidir.
        final acceptsWithTimes = await _nostrOrderService
            .fetchAllAcceptsWithTimes(order.id)
            .timeout(const Duration(seconds: 10), onTimeout: () => <Map<String, dynamic>>[]);
        if (acceptsWithTimes.isNotEmpty) {
          final newestAcceptTs = (acceptsWithTimes.last['acceptedAt'] as int) * 1000;
          final ageMs = DateTime.now().millisecondsSinceEpoch - newestAcceptTs;
          // Janela de propagação: aceite mais novo com menos de 90s = ainda
          // podem chegar aceites de outros relays. NÃO decide agora.
          if (ageMs < 90000) {
            broLog('⏳ v702: ${order.id.substring(0, 8)} — aceite mais novo tem ${(ageMs / 1000).round()}s (<90s janela de propagação). Adiando entrega pro próximo sync.');
            continue;
          }
        }
        final canonicalSlow = allAccepts.first;
        // v712: QUÓRUM ANTI-PARCIAL — um fetch pode ficar incompleto por
        // MINUTOS sob divergência de relays (caso 58ebf198, 06/11: cada ciclo
        // via um subconjunto DIFERENTE, o "canônico" mudava entre ciclos e o
        // código foi pra dois provedores — perdedor pagou R$ de verdade).
        // Regra: (a) >= 2 relays responderam; (b) o MESMO canônico em dois
        // ciclos com >= 60s entre eles. Qualquer dúvida → adia.
        // (v805: o quórum (a) subiu pro caminho comum — vale nos dois caminhos.)
        if (canonicalSlow != order.providerId) {
          broLog('🏁 v702: ${order.id.substring(0, 8)} — providerId local (${order.providerId!.substring(0, 8)}) ≠ canônico (${canonicalSlow.substring(0, 8)}). Corrigindo referência.');
          final idx = _orders.indexWhere((o) => o.id == order.id);
          if (idx != -1) {
            _orders[idx] = _orders[idx].copyWith(providerId: canonicalSlow);
            await _saveOnlyUserOrders();
            _immediateNotify();
          }
          // Se já revelamos pra OUTRO antes desta correção, é incidente real:
          final sentTo = order.metadata?['billCode_nip44_sent_to'] as String?;
          if (sentTo != null && sentTo.isNotEmpty && sentTo != canonicalSlow) {
            broLog('🚨🚨 v702 INCIDENTE: billCode de ${order.id.substring(0, 8)} foi para $sentTo mas o canônico é $canonicalSlow — MEDIAÇÃO NECESSÁRIA');
          }
          continue; // entrega no próximo ciclo, já com providerId curado
        }
        // v712 (b) / v713: canônico estável em dois ciclos com >= 30s (antes
        // 60s — Carol: provedor quer pagar logo; 30s ainda impede o fetch
        // parcial de decidir sozinho).
        final meta712 = Map<String, dynamic>.from(order.metadata ?? {});
        final pendingCanonical = meta712['billCode_pending_canonical'] as String?;
        final pendingSince = (meta712['billCode_pending_since'] as num?)?.toInt() ?? 0;
        final nowMs712 = DateTime.now().millisecondsSinceEpoch;
        if (pendingCanonical != canonicalSlow) {
          // Canônico MUDOU entre ciclos (fetch parcial!) — recomeça a janela.
          meta712['billCode_pending_canonical'] = canonicalSlow;
          meta712['billCode_pending_since'] = nowMs712;
          final idx712 = _orders.indexWhere((o) => o.id == order.id);
          if (idx712 != -1) {
            _orders[idx712] = _orders[idx712].copyWith(metadata: meta712);
            await _saveOnlyUserOrders();
          }
          broLog('⏳ v712: ${order.id.substring(0, 8)} — canônico ${canonicalSlow.substring(0, 8)} anotado; confirmando estabilidade por 30s antes de revelar.');
          continue;
        }
        if ((nowMs712 - pendingSince) < 30000) {
          // v756: MESMO canônico dentro da janela — NÃO reseta o relógio!
          // (antes o pending_since era regravado a cada passada, e a fast-lane
          // de 10s da v750 faminta a janela de 30s pra sempre — a entrega só
          // saía quando ela expirava. Caso 8e718484: 7min em vez de ~2min.)
          final resta = ((30000 - (nowMs712 - pendingSince)) / 1000).round();
          broLog('⏳ v712: ${order.id.substring(0, 8)} — canônico estável, faltam ${resta}s de janela.');
          continue;
        }
        } // v805: fim do caminho lento (sem watchtower-atalho)

        if (allAccepts.length > 1) {
          broLog('🏁 v541: ordem ${order.id.substring(0, 8)} tem ${allAccepts.length} accepts. Winner=${canonical.substring(0, 8)} (eu já aponto pra ele ✓)');
        }

        final ok = await _nostrOrderService.publishEncryptedBillCode(
          privateKey: privateKey,
          orderId: order.id,
          billCode: order.billCode,
          providerPubkey: canonical, // v702: SEMPRE o canônico
          orderUserPubkey: _currentUserPubkey!,
        );
        if (ok) {
          // Mark as sent + timestamp (v607: timestamp permite retry a cada 6h)
          final idx = _orders.indexWhere((o) => o.id == order.id);
          if (idx != -1) {
            final meta = Map<String, dynamic>.from(_orders[idx].metadata ?? {});
            meta['billCode_nip44_sent'] = true;
            meta['billCode_nip44_sent_at'] = DateTime.now().millisecondsSinceEpoch;
            // v679: registrar PARA QUEM revelamos — a guarda do comprador
            // (_handleConfirmPayment) bloqueia complete vindo de OUTRO provedor
            meta['billCode_nip44_sent_to'] = canonical; // v702: canônico, não o local
            meta.remove('billCode_pending_canonical'); // v712: quórum concluído
            meta.remove('billCode_pending_since');
            _orders[idx] = _orders[idx].copyWith(metadata: meta);
          }
          broLog('🔐 v438: billCode NIP-44 sent for ${order.id.substring(0, 8)}');

          // v541: Nao envia push 'billcode_encrypted' - era notificacao spam.
          // O provedor vai ver o billcode quando abrir o app. Notificacoes
          // uteis sao accepted, payment_received, completed, disputed.
        }
      } catch (e) {
        broLog('⚠️ v438: failed to send encrypted billCode for ${order.id.substring(0, 8)}: $e');
      }
    }
  }

  Future<void> _migrateBillCodeToPlainText() async {
    if (_didMigratePlainTextBillCode) return;
    _didMigratePlainTextBillCode = true;
    
    if (_currentUserPubkey == null) return;
    final privateKey = _nostrService.privateKey;
    if (privateKey == null || privateKey.isEmpty) return;

    final candidates = _orders.where((o) =>
      o.userPubkey == _currentUserPubkey &&
      o.billCode.isNotEmpty &&
      o.billCode != '[encrypted]' &&
      o.providerId != null &&
      o.providerId!.isNotEmpty &&
      (o.status == 'accepted' || o.status == 'awaiting_confirmation' || o.status == 'payment_received')
    ).toList();

    if (candidates.isEmpty) return;
    broLog('v388: Migrating ${candidates.length} orders to plain text billCode');

    for (final order in candidates) {
      try {
        await _nostrOrderService.republishOrderWithStatus(
          privateKey: privateKey,
          order: order,
          newStatus: order.status,
          providerId: order.providerId,
        );
      } catch (_) {}
    }
  }

  /// v261: Re-publica o evento kind 30078 com status terminal no relay.
  /// Isso SUBSTITUI o evento original (status=pending) pelo novo (status=accepted/completed/etc).
  /// Garante que outros provedores NAO vejam a ordem como disponivel,
  /// mesmo se a query de status updates (kind 30079/30080/30081) falhar.
  /// So deve ser chamado pelo DONO da ordem.
  // v811 Fix 4: throttle de re-publicação terminal (orderId|status → timestamp).
  // Sem isso, cada sync re-publicava o 30078 terminal da mesma ordem,
  // alimentando o loop zumbi e o rate-limit do damus.
  final Map<String, DateTime> _terminalRepublishThrottle = {};

  /// v885 [PERF-SYNC-3]: cooldown de republicacao de completion.
  /// Sem isso, toda ordem completed das ultimas 48h era republicada a
  /// CADA sync (~45s) — 69 execucoes e 8 republicacoes da mesma ordem
  /// em 10 min (medicao 28/11, ordem 561f1e17).
  final Map<String, DateTime> _completionRepublishThrottle = {};
  static const int _terminalRepublishCooldownMinutes = 1;

  /// v960: `true` quando republicar `disputed` traria de volta uma disputa
  /// que ja foi resolvida.
  ///

  /// publicava `-> disputed` e logo depois `-> cancelled`. O evento
  /// 'disputed' velho voltava do relay, o guard v811 trocava para
  /// 'cancelled' localmente, e o republish publicava 'disputed' DE NOVO.
  /// Resultado: a ordem aparecia como disputa ABERTA no painel do admin
  /// e o agente de disputas do servidor a analisava como aberta.
  static bool _blocksDisputedRepublish(Order order, String newStatus) {
    if (newStatus != 'disputed') return false;
    return order.metadata?['disputeResolvedAt'] != null ||
        order.metadata?['wasDisputed'] == true;
  }

  @visibleForTesting
  bool debugBlocksDisputedRepublishForV960(Order order, String newStatus) =>
      _blocksDisputedRepublish(order, newStatus);

  /// v999: troca de providerId vinda de update do Nostr só com AUTORIDADE.
  ///
  /// É a regra do v812 com duas correções:
  /// - status terminal SOZINHO deixa de ser autoridade. O app de um provedor



  ///   "terminal" existia para a resolução de disputa, que é publicada pelo
  ///   mediador e continua autorizada.
  /// - "tem comprovante" passa a exigir que o NOVO provedor seja o AUTOR do
  ///   comprovante. O acumulador do fetch cola o comprovante do canônico no
  ///   update mais novo, que pode ser do perdedor.
  ///
  /// Continua igual: primeiro preenchimento (v815b), trava de ouro (v798),
  /// autor = comprador, autor = provedor atual, e quem provou o pagamento

  @visibleForTesting
  static bool trocaDeProvedorAutorizada(Order existing, Map<String, dynamic> update) {
    final novo = update['providerId'] as String?;
    if (novo == null || novo.isEmpty || novo == existing.providerId) return false;
    if (existing.metadata?['billcode_locked'] == true) return false;
    final atual = existing.providerId;
    if (atual == null || atual.isEmpty) return true;
    final autor = update['eventAuthorPubkey'] as String?;
    if (autor != null && autor.isNotEmpty) {
      if (autor == existing.userPubkey || autor == atual) return true;
      if (AppConfig.adminPubkey.isNotEmpty && autor == AppConfig.adminPubkey) {
        return true;
      }
    }
    final temProva = update['proofImage'] != null || update['proofImage_nip44'] != null;
    if (!temProva) return false;
    final autorDaProva = update['proofAuthorPubkey'] as String? ?? autor;
    return autorDaProva == novo;
  }

  Future<void> _republishOrderEventWithTerminalStatus(Order order, String newStatus) async {
    // So re-publicar para status terminal-ish
    const terminalStatuses = ['accepted', 'awaiting_confirmation', 'completed', 'cancelled', 'liquidated', 'disputed'];
    if (!terminalStatuses.contains(newStatus)) return;

    // v960 [CRITICO]: NUNCA republicar 'disputed' quando a ordem JA tem
    // resolucao de disputa.
    //

    // publicava `-> disputed` e logo depois `-> cancelled`. O evento
    // 'disputed' velho voltava do relay, o guard v811 trocava para
    // 'cancelled' localmente, e o republish publicava 'disputed' DE NOVO.
    // Resultado: a ordem aparecia como disputa ABERTA no painel do admin
    // e o agente de disputas do servidor a analisava como aberta.
    if (_blocksDisputedRepublish(order, newStatus)) {
      broLog('[v960] republish disputed BLOQUEADO para '
          '${order.id.substring(0, 8)} — ordem ja resolvida');
      return;
    }
    
    // So re-publicar se EU sou o dono da ordem
    if (order.userPubkey != _currentUserPubkey) return;
    
    // v811 Fix 4: throttle — no máximo 1 re-publicação por orderId+status a
    // cada 60s. Re-publicações repetidas do mesmo status não agregam nada
    // (evento replaceable) e só geram tráfego/ban.
    final throttleKey = '${order.id}|$newStatus';
    final lastRepublish = _terminalRepublishThrottle[throttleKey];
    if (lastRepublish != null &&
        DateTime.now().difference(lastRepublish).inMinutes < _terminalRepublishCooldownMinutes) {
      return;
    }
    _terminalRepublishThrottle[throttleKey] = DateTime.now();
    
    final privateKey = _nostrService.privateKey;
    if (privateKey == null || privateKey.isEmpty) return;
    
    try {
      await _nostrOrderService.republishOrderWithStatus(
        privateKey: privateKey,
        order: order,
        newStatus: newStatus,
        providerId: order.providerId,
      );
    } catch (e) {
      broLog('? [REPUBLISH] Erro: $e');
    }
  }

  /// v259: Atualizar status APENAS localmente, SEM publicar no Nostr.
  /// Usado para wallet payments onde o status local (payment_received) n�o deve
  /// ser publicado no relay, pois a ordem precisa permanecer 'pending' para provedores.
  void updateOrderStatusLocalOnly({
    required String orderId,
    required String status,
  }) {
    final index = _orders.indexWhere((o) => o.id == orderId);
    if (index != -1) {
      final currentStatus = _orders[index].status;
      // v708: cancel respeita a progressao (ver _isStatusMoreRecent).
      if (status == 'cancelled' &&
          !(currentStatus.isEmpty || currentStatus == 'draft' || currentStatus == 'pending')) {
        broLog('⛔ updateOrderStatusLocalOnly: cancel bloqueado em "$currentStatus" (v708)');
        return;
      }
      if (status != 'cancelled' && status != 'disputed' && !_isStatusMoreRecent(status, currentStatus)) {
        broLog('updateOrderStatusLocalOnly: bloqueado $currentStatus -> $status');
        return;
      }
      _orders[index] = _orders[index].copyWith(status: status);
      _debouncedSave();
      _throttledNotify();
      broLog('v259: updateOrderStatusLocalOnly: $orderId -> $status (SEM publicar no Nostr)');
      
      // v437: Adicionar à blocklist para impedir que apareça como disponível
      const terminalStatuses = ['cancelled', 'completed', 'liquidated', 'disputed'];
      if (terminalStatuses.contains(status)) {
        _nostrOrderService.addToBlocklistPublic({orderId});
      }
    }
  }

  /// v337: Atualizar apenas metadata local (sem publicar no Nostr)
  /// MERGE: Mant�m metadata existente e adiciona/sobrescreve as chaves passadas
  void updateOrderMetadataLocal(String orderId, Map<String, dynamic> metadata) {
    final index = _orders.indexWhere((o) => o.id == orderId);
    if (index != -1) {
      final existingMeta = Map<String, dynamic>.from(_orders[index].metadata ?? {});
      existingMeta.addAll(metadata);
      _orders[index] = _orders[index].copyWith(metadata: existingMeta);
      _debouncedSave();
      _throttledNotify();
      broLog('v337: updateOrderMetadataLocal: $orderId metadata atualizado (merge)');
    }
  }

  /// v390: Atualizar status E metadata de uma vez (para resolução de disputa)
  void updateOrderWithMetadata({
    required String orderId,
    required String status,
    required Map<String, dynamic> metadata,
  }) {
    final index = _orders.indexWhere((o) => o.id == orderId);
    if (index != -1) {
      _orders[index] = _orders[index].copyWith(status: status, metadata: metadata);
      _debouncedSave();
      _throttledNotify();
      broLog('v390: updateOrderWithMetadata: $orderId → $status (metadata atualizado)');
    }
  }

  // Atualizar status local E publicar no Nostr
  Future<void> updateOrderStatusLocal(String orderId, String status) async {
    final index = _orders.indexWhere((o) => o.id == orderId);
    if (index != -1) {
      // CORRE�?�?��?�?O v1.0.129: Verificar se o novo status �?© progress�?£o v�?¡lida
      // Exce�?§�?£o: 'cancelled' e 'disputed' sempre s�?£o aceitos (a�?§�?µes expl�?­citas)
      final currentStatus = _orders[index].status;
      // v708: 'cancelled' NAO e mais excecao livre — cancel local direto nao
      // pode mais derrubar disputa, resolucao ou ordem em andamento.
      if (status == 'cancelled' &&
          !(currentStatus.isEmpty || currentStatus == 'draft' || currentStatus == 'pending')) {
        broLog('⛔ updateOrderStatusLocal: cancel bloqueado em status "$currentStatus" (v708)');
        return;
      }
      if (status != 'cancelled' && status != 'disputed' && !_isStatusMoreRecent(status, currentStatus)) {
        broLog('âš ï¸ updateOrderStatusLocal: bloqueado $currentStatus â�?��?? $status (regress�?£o)');
        return;
      }
      _orders[index] = _orders[index].copyWith(status: status);
      await _saveOrders();
      _throttledNotify();
      
      // IMPORTANTE: Publicar no Nostr para sincronizacao P2P
      // v257: SEMPRE incluir providerId e orderUserPubkey para tags #p corretas
      final orderForUpdate = _orders[index];
      final privateKey = _nostrService.privateKey;
      if (privateKey != null) {
        try {
          final success = await _nostrOrderService.updateOrderStatus(
            privateKey: privateKey,
            orderId: orderId,
            newStatus: status,
            providerId: orderForUpdate.providerId,
            orderUserPubkey: orderForUpdate.userPubkey,
            paymentProof: atestadoParaRepublicar(orderForUpdate, _currentUserPubkey), // v1004
          );
          if (success) {
            // v261: Re-publicar o evento 30078 com status terminal para remover da marketplace
            _republishOrderEventWithTerminalStatus(orderForUpdate, status);
          } else {
          }
        } catch (e) {
        }
      } else {
      }
    }
  }

  // Atualizar status
  Future<bool> updateOrderStatus({
    required String orderId,
    required String status,
    String? providerId,
    Map<String, dynamic>? metadata,
    Map<String, dynamic>? nostrExtra, // v630: campos extras publicados no kind 30080 (ex.: disputa)
    String? paymentProof, // v823a: preimage do pagamento ao provedor (prova verificável de entrega)
  }) async {
    _isLoading = true;
    _error = null;
    _immediateNotify();

    try {
      broLog('[updateOrderStatus] orderId=${orderId.length > 8 ? orderId.substring(0, 8) : orderId} status=$status providerId=${providerId != null && providerId.length > 8 ? providerId.substring(0, 8) : providerId}');

      // GUARDA v1.0.129+232: 'completed' S~ pode ser publicado se a ordem est~ num estado avan~ado
      // Isso evita auto-complete indevido quando a ordem ainda est~ em pending/payment_received
      // v708: cancel SO de estados iniciais E nunca com aceite na rede
      // (fail-closed: nao conseguiu verificar os relays, nao cancela).
      if (status == 'cancelled') {
        final existingCancelOrder = getOrderById(orderId);
        final cancelCurrentStatus = existingCancelOrder?.status ?? '';
        if (!(cancelCurrentStatus.isEmpty || cancelCurrentStatus == 'draft' || cancelCurrentStatus == 'pending')) {
          broLog('⛔ BLOQUEADO: cancelled em status "$cancelCurrentStatus" (v708)');
          _isLoading = false;
          _immediateNotify();
          return false;
        }
        try {
          final cancelAccepts = await _nostrOrderService
              .fetchAllAcceptsForOrder(orderId)
              .timeout(const Duration(seconds: 10), onTimeout: () => <String>['__timeout__']);
          if (cancelAccepts.isNotEmpty) {
            broLog('⛔ BLOQUEADO: cancel com aceite na rede (${cancelAccepts.length}) (v708)');
            _isLoading = false;
            _immediateNotify();
            return false;
          }
        } catch (_) {
          _isLoading = false;
          _immediateNotify();
          return false;
        }
      }

      if (status == 'completed') {
        final existingOrder = getOrderById(orderId);
        final currentStatus = existingOrder?.status ?? '';
        final effectiveProviderId = providerId ?? existingOrder?.providerId;
        broLog('[updateOrderStatus] guard: currentStatus="$currentStatus" effectiveProviderId=${effectiveProviderId != null && effectiveProviderId.length > 8 ? effectiveProviderId.substring(0, 8) : effectiveProviderId} orderFound=${existingOrder != null}');
        
        // Se a ordem est� em est�gios iniciais (pending, payment_received) E n�o tem provider,
        // � definitivamente um auto-complete indevido - BLOQUEAR
        const earlyStatuses = ['', 'draft', 'pending', 'payment_received'];
        if (earlyStatuses.contains(currentStatus) && (effectiveProviderId == null || effectiveProviderId.isEmpty)) {
          broLog('?? BLOQUEADO: completed para ${orderId.length > 8 ? orderId.substring(0, 8) : orderId} em status "$currentStatus" sem providerId!');
          _isLoading = false;
          _immediateNotify();
          return false;
        }
      }

      // IMPORTANTE: Publicar no Nostr PRIMEIRO e s�?³ atualizar localmente se der certo
      final privateKey = _nostrService.privateKey;
      bool nostrSuccess = false;
      
      // v252: SEMPRE incluir providerId e userPubkey da ordem existente
      // Sem isso, status updates (ex: 'disputed') ficam sem #p tag e o provedor
      // nao consegue descobrir a ordem em disputa nos relays
      final existingForUpdate = getOrderById(orderId);
      final effectiveProviderIdForUpdate = providerId ?? existingForUpdate?.providerId;
      String? orderUserPubkeyForUpdate = existingForUpdate?.userPubkey;
      
      // v257: SAFEGUARD CRITICO - Se orderUserPubkey == currentUserPubkey
      // E currentUser NAO eh o criador da ordem (eh o provedor),
      // entao userPubkey esta errado e precisa ser corrigido.
      // Isso acontece quando o provedor publicou um update e o userPubkey
      // foi setado como o provedor em vez do criador original.
      if (orderUserPubkeyForUpdate != null &&
          orderUserPubkeyForUpdate == _currentUserPubkey &&
          effectiveProviderIdForUpdate == _currentUserPubkey) {
        broLog('\xe2\x9a\xa0\xef\xb8\x8f [updateOrderStatus] orderUserPubkey == currentUser == providerId! Buscando criador real do Nostr...');
        try {
          final originalOrderData = await _nostrOrderService.fetchOrderFromNostr(orderId).timeout(
            const Duration(seconds: 5),
            onTimeout: () => null,
          );
          if (originalOrderData != null) {
            final realUserPubkey = originalOrderData['userPubkey'] as String?;
            if (realUserPubkey != null && realUserPubkey.isNotEmpty && realUserPubkey != _currentUserPubkey) {
              orderUserPubkeyForUpdate = realUserPubkey;
              broLog('\xe2\x9c\x85 [updateOrderStatus] userPubkey corrigido para ');
              // Corrigir localmente tambem
              final fixIdx = _orders.indexWhere((o) => o.id == orderId);
              if (fixIdx != -1) {
                _orders[fixIdx] = _orders[fixIdx].copyWith(userPubkey: realUserPubkey);
              }
            }
          }
        } catch (e) {
          broLog('\xe2\x9a\xa0\xef\xb8\x8f [updateOrderStatus] Falha ao buscar criador real: ');
        }
      }
      
      if (privateKey != null && privateKey.isNotEmpty) {
        // v823a: sem preimage novo, preservar o do metadata — republicações
        // NUNCA podem apagar o atestado do relay (clobber c2ee78f3, 19/11).
        // v1004: idem para o recibo do provedor (v823b).
        final effectiveProof = paymentProof ??
            (existingForUpdate == null
                ? null
                : atestadoParaRepublicar(existingForUpdate, _currentUserPubkey));
        nostrSuccess = await _nostrOrderService.updateOrderStatus(
          privateKey: privateKey,
          orderId: orderId,
          newStatus: status,
          providerId: effectiveProviderIdForUpdate,
          orderUserPubkey: orderUserPubkeyForUpdate,
          extraContent: nostrExtra,
          paymentProof: effectiveProof,
        );
        
        if (nostrSuccess) {
          broLog('[updateOrderStatus] Nostr publish OK');
        } else {
          broLog('[updateOrderStatus] Nostr publish FALHOU');
          _error = 'Falha ao publicar no Nostr';
          _isLoading = false;
          _immediateNotify();
          return false; // CR�?TICO: Retornar false se Nostr falhar
        }
      } else {
        broLog('[updateOrderStatus] privateKey NULL ou vazio!');
        _error = 'Chave privada indisponivel';
        _isLoading = false;
        _immediateNotify();
        return false;
      }
      
      // S�?³ atualizar localmente AP�?�??S sucesso no Nostr
      final index = _orders.indexWhere((o) => o.id == orderId);
      if (index != -1) {
        // Preservar metadata existente se n�?£o for passado novo
        final existingMetadata = _orders[index].metadata;
        
        // v233: Marcar como resolvida por media��o se transicionando de disputed
        Map<String, dynamic>? newMetadata;
        if (_orders[index].status == 'disputed' && (status == 'completed' || status == 'cancelled')) {
          newMetadata = {
            ...?existingMetadata,
            ...?metadata,
            'wasDisputed': true,
            'disputeResolvedAt': DateTime.now().toIso8601String(),
          };
        } else {
          newMetadata = metadata ?? existingMetadata;
        }
        
        // Usar copyWith para manter dados existentes
        _orders[index] = _orders[index].copyWith(
          status: status,
          providerId: providerId,
          metadata: newMetadata,
          acceptedAt: status == 'accepted' ? DateTime.now() : _orders[index].acceptedAt,
          completedAt: status == 'completed' ? DateTime.now() : _orders[index].completedAt,
        );
        
        // Salvar localmente â�?��?� usar save filtrado para n�?£o vazar ordens de outros
        _debouncedSave();
        
        // v261: Re-publicar o evento 30078 com status terminal para remover da marketplace
        _republishOrderEventWithTerminalStatus(_orders[index], status);
        
      } else {
      }
      
      _isLoading = false;
      _immediateNotify();
      return true;
    } catch (e) {
      _error = e.toString();
      _isLoading = false;
      _immediateNotify();
      return false;
    }
  }

  /// Provedor aceita uma ordem - publica aceita�?§�?£o no Nostr e atualiza localmente
  Future<bool> acceptOrderAsProvider(String orderId) async {
    broLog('ðŸ�?�µ [acceptOrderAsProvider] INICIADO para $orderId');
    // v983 [P3]: horario do TOQUE. E ele que vai no `created_at` do aceite -
    // o vencedor canonico e o menor `acceptedAt`, entao quem tocou primeiro
    // tem que ganhar mesmo que o evento chegue ao relay segundos depois.
    final tapAt = DateTime.now();
    _isLoading = true;
    _error = null;
    _lastAcceptWasRaceLost = false; // v655: reset — só vira true se perder a corrida
    _immediateNotify();

    try {
      // Buscar a ordem localmente primeiro (verificar AMBAS as listas)
      Order? order = getOrderById(orderId);
      broLog('ðŸ�?�µ [acceptOrderAsProvider] getOrderById: ${order != null ? "encontrado (status=${order.status})" : "null"}');
      
      // Tamb�?©m verificar em _availableOrdersForProvider
      if (order == null) {
        final availableOrder = _availableOrdersForProvider.cast<Order?>().firstWhere(
          (o) => o?.id == orderId,
          orElse: () => null,
        );
        if (availableOrder != null) {
          broLog('ðŸ�?�µ [acceptOrderAsProvider] Encontrado em _availableOrdersForProvider (status=${availableOrder.status})');
          order = availableOrder;
          // Adicionar �?  lista _orders para refer�?ªncia futura
          _orders.add(order);
        }
      }
      
      // Se n�?£o encontrou localmente, buscar do Nostr com timeout
      if (order == null) {
        broLog('ðŸ�?�µ [acceptOrderAsProvider] Buscando do Nostr...');
        final orderData = await _nostrOrderService.fetchOrderFromNostr(orderId).timeout(
          const Duration(seconds: 10),
          onTimeout: () {
            broLog('â±ï¸ [acceptOrderAsProvider] timeout ao buscar do Nostr');
            return null;
          },
        );
        if (orderData != null) {
          order = Order.fromJson(orderData);
          // Adicionar �?  lista local para refer�?ªncia futura
          _orders.add(order);
          broLog('ðŸ�?�µ [acceptOrderAsProvider] Encontrado no Nostr (status=${order.status})');
        }
      }
      
      if (order == null) {
        _error = 'Ordem n�?£o encontrada';
        broLog('â�? [acceptOrderAsProvider] Ordem n�?£o encontrada em nenhum lugar');
        _isLoading = false;
        _immediateNotify();
        return false;
      }

      // Pegar chave privada do Nostr
      final privateKey = _nostrService.privateKey;
      if (privateKey == null) {
        _error = 'Chave privada n�?£o dispon�?­vel';
        broLog('â�? [acceptOrderAsProvider] Chave privada null');
        _isLoading = false;
        _immediateNotify();
        return false;
      }

      final providerPubkey = _nostrService.publicKey;
      broLog('ðŸ�?�µ [acceptOrderAsProvider] Publicando aceita�?§�?£o no Nostr (providerPubkey=${providerPubkey?.substring(0, 8)}...)');

      // v770: JAMAIS aceitar a PRÓPRIA ordem. Com o providerId corrompido
      // (zumbi v764), o app da COMPRADORA via a ordem dela como disponível e
      // "aceitava" — gerava invoice de ganho na própria carteira e o
      // pagamento virava AUTO-PAGAMENTO: o provedor real ficava sem receber
      // (caso 7b7542f8, 09/11: 6f3cecb1 pagou R$3 de Pix e recebeu ZERO).
      if (providerPubkey != null && order.userPubkey == providerPubkey) {
        broLog('🚫 v770: RECUSADO — aceite da própria ordem (userPubkey == eu)');
        _error = 'Você não pode aceitar a sua própria ordem';
        _isLoading = false;
        _immediateNotify();
        return false;
      }

      // v1003: ordem da lista rápida do watchtower chega sem comprador (o
      // backend o omite da lista pública). Sem ele o aceite saía com
      // `userPubkey` e `p` vazios. A busca roda junto com o pré-check de
      // corrida abaixo e, depois dele, espera no máximo 500 ms.
      final compradorFuture =
          (order.userPubkey ?? '').isEmpty ? _compradorDaOrdem(orderId) : null;

      // v531: RACE CHECK — antes de publicar, verificar se outro provedor já aceitou.
      // Sem isso, 2 provedores podem aceitar simultaneamente, ambos pagarem,
      // e só um ser reconhecido (o evento 30079 mais recente "vence" nos relays).
      // Kind 30079 é replaceable por #d=${orderId}_accept, então o último
      // provedor a publicar sobrescreve o primeiro, fazendo a ordem "sumir"
      // do dashboard do primeiro após sync.
      //
      // v791: FAIL-CLOSED quando NENHUM relay responde (decisão da Carol).
      // No incidente 73de8b9a (v789) o DNS do aparelho morreu, os relays
      // ficaram inalcançáveis, o race check falhou em silêncio (fail-open)
      // e a provedora perdedora foi parar na tela de billcode sem saber.
      // Agora: 0 relays vivos = bloqueia o aceite com mensagem clara e
      // botão de tentar de novo. Com ≥1 relay vivo, o fluxo antigo segue.
      // v983 [P3]: o probe de relays do v802 saiu do caminho critico.
      //
      // O auditor mediu 4,15 s aqui, ANTES de montar o evento. Somado ao


      //
      // O fail-closed do v791 continua existindo, mas agora e DIAGNOSTICO:
      // se TODOS os relays falharem na publicacao, mostramos a mensagem
      // clara. Nao bloqueia mais o toque.
      try {
        // v802: perRelayTimeout 3s + caller 4s (antes: 8s/6s). O pre-check é
        // o caminho feliz do aceite — relays mortos não podem custar 8s aqui.
        // A agregação v648 (todos os relays) continua; só o teto cai.
        final precheckSw = Stopwatch()..start();
        final precheckOverride = racePrecheckOverrideForV983;
        final existingProvider = precheckOverride != null
            ? await precheckOverride()
            : await _nostrOrderService
                .fetchOrderProviderPubkey(orderId, perRelayTimeout: const Duration(seconds: 3))
                .timeout(const Duration(seconds: 4), onTimeout: () => null);
        precheckSw.stop();
        broLog('⏱️ [ACCEPT] v802 pre-check corrida: ${precheckSw.elapsedMilliseconds}ms');
        if (existingProvider != null && existingProvider != providerPubkey) {
          _error = 'Ordem já foi aceita por outro bro';
          _lastAcceptWasRaceLost = true; // tela mostra "outro levou", não "falha ao publicar"
          broLog('🚫 [acceptOrderAsProvider] RACE: ordem já aceita por ${existingProvider.substring(0, 8)}');
          _availableOrdersForProvider.removeWhere((o) => o.id == orderId);
          _isLoading = false;
          _immediateNotify();
          return false;
        }
      } catch (e) {
        broLog('⚠️ [acceptOrderAsProvider] race check falhou (seguindo mesmo assim): $e');
      }

      // v1003: comprador resolvido (ver compradorFuture acima). Depois do
      // pré-check espera no máximo 500 ms: o aceite não pode atrasar (a

      // aceite segue sem ele e os syncs seguintes preenchem (R5c/histórico).
      if (compradorFuture != null) {
        final comprador = await compradorFuture.timeout(
            const Duration(milliseconds: 500),
            onTimeout: () => null);
        if (comprador == null) {
          broLog('⚠️ v1003: comprador de ${orderId.substring(0, 8)} '
              'desconhecido — o aceite segue sem ele');
        } else if (comprador == providerPubkey) {
          // v770 com o dono vindo do relay: a cópia da lista rápida não
          // tem o comprador e passava pela trava acima.
          broLog('🚫 v770/v1003: RECUSADO — aceite da própria ordem (dono no relay == eu)');
          _error = 'Você não pode aceitar a sua própria ordem';
          _isLoading = false;
          _immediateNotify();
          return false;
        } else {
          order = order.copyWith(userPubkey: comprador);
          final i = _orders.indexWhere((o) => o.id == orderId);
          if (i != -1) _preencherComprador(i, comprador);
          broLog('🔑 v1003: comprador de ${orderId.substring(0, 8)} resolvido antes do aceite');
        }
      }

      // vSEC-fix (UX, problema do "bro encontrado chegar antes"): CONFIRMAÇÃO
      // OTIMISTA. Marcar 'accepted' LOCALMENTE agora — ANTES do publish Nostr.
      // O watchtower vê o bro_accept no relay quase instantaneamente e já manda
      // push "Bro encontrado" pro buyer; sem isto, a UI do provedor ficava
      // segundos atrás (parecendo que "não pegou"). Como o accept vira verdade
      // no publish e há ROLLBACK abaixo em caso de corrida perdida/falha,
      // confirmar otimisticamente alinha a UI do provedor com o que o buyer já vê.
      final optIdx = _orders.indexWhere((o) => o.id == orderId);
      final myProviderIdOpt = (providerPubkey != null && providerPubkey.isNotEmpty)
          ? providerPubkey
          : _currentUserPubkey;
      if (optIdx != -1 && myProviderIdOpt != null) {
        _orders[optIdx] = _orders[optIdx].copyWith(
          status: 'accepted',
          providerId: myProviderIdOpt,
          acceptedAt: DateTime.now(),
        );
        _immediateNotify(); // UI reflete "aceito" IMEDIATAMENTE
      }

      // Publicar aceita�?§�?£o no Nostr
      final publishOverride = acceptPublishOverrideForV983;
      final success = publishOverride != null
          ? await publishOverride()
          : await _nostrOrderService.acceptOrderOnNostr(
              order: order,
              providerPrivateKey: privateKey,
              // v983 [P3]: horario do toque, nao o horario da assinatura.
              acceptedAt: tapAt,
            );

      broLog('ðŸ�?�µ [acceptOrderAsProvider] Resultado da publica�?§�?£o: $success');

      // v575: VERIFY-AFTER-PUBLISH. Relays under load (Damus rate limits, NIP-98
      // verification stalls) sometimes accept and store the event but fail to
      // ACK within our 15s websocket timeout, causing acceptOrderOnNostr to
      // return false even though the watchtower already saw the event and
      // dispatched the 'accepted' push to the buyer. Without this re-check,
      // the user sees "Falha ao publicar" and retries — second attempt
      // creates a duplicate accept (or reuses cached event id) and "works".
      // Side effect today: buyer received a notification while provider's
      // UI showed an error. Now: if our pubkey is on the relay as the
      // accepter, treat as success regardless of the websocket-level outcome.
      bool acceptVerified = success;
      String? raceWinner; // v579: pubkey of provider that won the race (if any)
      if (!success && providerPubkey != null) {
        try {
          final landed = await _nostrOrderService
              .fetchOrderProviderPubkey(orderId)
              .timeout(const Duration(seconds: 6), onTimeout: () => null);
          if (landed != null && landed.toLowerCase() == providerPubkey.toLowerCase()) {
            broLog('✅ [acceptOrderAsProvider] verify-after-publish: event landed despite ACK timeout');
            acceptVerified = true;
          } else if (landed != null) {
            // v579: another provider's accept landed for this orderId — race lost.
            raceWinner = landed;
            broLog('🏁 [acceptOrderAsProvider] race lost: ${landed.substring(0, 8)} accepted first');
          }
        } catch (e) {
          broLog('⚠️ [acceptOrderAsProvider] verify-after-publish failed: $e');
        }
      }

      if (!acceptVerified) {
        // v579: distinguish race-loss from publish failure for clearer UX.
        if (raceWinner != null) {
          _error = '❌ Esta ordem já foi aceita por outro provedor';
          _lastAcceptWasRaceLost = true; // v655: sinaliza p/ pop-up na tela de aceite
          // v627: ROLLBACK do aceite otimista — outro provedor venceu a corrida.
          // Remover de _orders (copyWith não limpa providerId) para não ficar
          // falsamente em "Minhas Ordens".
          _orders.removeWhere((o) => o.id == orderId);
          await _saveOnlyUserOrders();
          _availableOrdersForProvider.removeWhere((o) => o.id == orderId);
          // v792: blocklist também — sem isso a cópia local degradada voltava
          // a aparecer em Disponíveis no próximo reconcile (caso dbc192b0).
          _nostrOrderService.addToBlocklistPublic({orderId});
          // v656: deletar meu accept fantasma dos relays (NIP-09) para não
          // virar ordem fantasma na MINHA lista no próximo sync.
          // v775c (decisão da Carol): a limpeza NIP-09 só roda em estado
          // TERMINAL — nunca durante a ordem ativa nem em disputa (os
          // aceites são a evidência da corrida pra mediação; 5cd0b7f7: os 3
          // sumiram no meio da disputa). E desde a v774 a ordem fantasma nem
          // aparece mais na lista do perdedor, então o delete urgente perdeu
          // a função — virou higiene de fim de ciclo.
          if (const {'completed', 'cancelled', 'liquidated'}.contains(order.status)) {
            _nostrOrderService.deleteAcceptEvent(privateKey: privateKey, orderId: orderId);
          } else {
            broLog('🛡️ v775c: ordem não-terminal (${order.status}) — accept preservado como evidência');
          }
          _isLoading = false;
          _immediateNotify();
          return false;
        }
        // v626: publish NÃO confirmado (ACK/verify deu timeout sob contenção de
        // relay) MAS sem corrida perdida. NÃO abortar: o provedor escolheu
        // aceitar e o evento frequentemente JÁ landou em ≥1 relay (o buyer
        // recebe "bro encontrado"). Se abortássemos, a ordem SUMIA do provedor
        // (não entrava em "Minhas Ordens") e o billcode nunca era solicitado.
        // Solução: persistir o aceite localmente (otimista) e RE-PUBLICAR o
        // evento 30079 em background até confirmar.
        broLog('⚠️ [acceptOrderAsProvider] publish não confirmado (sem corrida) — aceite otimista + republish em background');
        // v983 [DINHEIRO]: FAIL-CLOSED do v791 restaurado.
        //
        // O auditor provou que o v983 tinha virado fail-OPEN: com 0 relays
        // vivos o app marcava `acceptVerified = true`, gravava o aceite
        // otimista e ainda republishava em background. O provedor achava que
        // tinha aceitado sem nada ter chegado ao relay.
        //
        // Regra:
        // - 0 relays vivos -> NAO aceita. Sem estado local, sem garantia,
        //   sem republish. So a mensagem (sem botao novo).
        // - >=1 relay vivo e o OK nao veio -> otimista + republish (como antes).
        var relaysVivos = 0;
        try {
          final alive = await RelayService().probeOrderRelays();
          relaysVivos = alive.values.where((v) => v).length;
        } catch (_) {
          relaysVivos = 0;
        }

        if (relaysVivos == 0) {
          broLog('🚫 [acceptOrderAsProvider] v983 fail-closed: '
              '0 relays vivos — aceite NAO confirmado, estado local revertido');
          _error = '⚠️ Sem conexão com os relays Nostr — '
              'não dá pra garantir que você não perca a corrida. '
              'Verifique sua internet e tente de novo.';
          // Reverter o aceite otimista: nada foi publicado.
          _orders.removeWhere((o) => o.id == orderId);
          await _saveOnlyUserOrders();
          _isLoading = false;
          _immediateNotify();
          return false;
        }

        broLog('⚠️ [acceptOrderAsProvider] publish não confirmado '
            '(sem corrida, $relaysVivos relays vivos) — aceite otimista + republish');
        acceptVerified = true;
        _retryAcceptPublishInBackground(order, privateKey);
      }

      // v541: Post-check removido. Ele chamava fetchOrderProviderPubkey que
      // retornava o PRIMEIRO provedor encontrado nos relays — mas kind 30079
      // com mesma #d mas pubkeys diferentes sao slots replaceable SEPARADOS
      // (relay armazena AMBOS). Entao o post-check retornava qualquer um dos
      // accepts, causando falsos positivos e revertendo aceitacoes validas.
      // O pre-check (linha 2192) ja protege contra a maioria dos casos.
      // Races genuinas sao resolvidas pela escolha do buyer (so um accept
      // vai receber pagamento).
      //
      // vSEC-latency: REMOVI o "post-publish race check" que eu havia
      // adicionado. Ele era REDUNDANTE: quando `success==true` o publish já
      // foi ACK-ed (eu sou o vencedor naquele relay) e o verify-after-publish
      // (quando success==false) já detecta corrida perdida. O check extra
      // adicionava até 6s de relay-query no caminho do aceite SEM ganho real
      // — contribuindo para a UX de "clicar 3 vezes". A proteção anti-race
      // efetiva fica no PRE-check + verify-after-publish + winner canônico
      // (fetchOrderProviderPubkey) usado pelo buyer na hora de revelar o
      // billCode e pagar.

      // v656: PÓS-CHECK CANÔNICO (incidente 0b8eb0f3, 04/11). Quando success==true o relay
      // ACEITOU meu evento — mas outro provedor pode ter aceito ANTES (double-accept).
      // O publish com sucesso NÃO garante que eu venci a corrida. Verificar se meu
      // pubkey é o accept CANÔNICO (menor created_at). Se não for, perdi a corrida:
      // deleto meu accept fantasma (NIP-09) e sinalizo corrida perdida p/ o pop-up.
      // Isso cobre o caso em que o publish teve sucesso mas a ordem era de outro.
      if (providerPubkey != null) {
        try {
          // v802: perRelayTimeout 3s + caller 4s (antes: 8s/6s). Mesma lógica
          // do pre-check — o pós-check roda SEMPRE no caminho de sucesso e
          // não pode somar 6s de relay morto ao aceite.
          final postcheckSw = Stopwatch()..start();
          // v804: FAIL-CLOSED no timeout. Antes: onTimeout retornava o
          // PRÓPRIO pubkey (eu "ganhava" por padrão) — com relays lentos,
          // AMBOS provedores davam timeout e ambos passavam como vencedores
          // (incidente 15/11: dois aceites, nenhum pop-up de perda). Agora
          // timeout = inconclusivo (null): o aceite segue otimista, mas a
          // tela de aceite re-checa a corrida antes de mostrar o billCode.
          final canonical = await _nostrOrderService
              .fetchOrderProviderPubkey(orderId, perRelayTimeout: const Duration(seconds: 3))
              .timeout(const Duration(seconds: 4), onTimeout: () => null);
          postcheckSw.stop();
          broLog('⏱️ [ACCEPT] v804 pós-check canônico: ${postcheckSw.elapsedMilliseconds}ms (${canonical == null ? "inconclusivo — tela re-checa" : "conclusivo"})');
          if (canonical != null &&
              canonical.toLowerCase() != providerPubkey.toLowerCase()) {
            broLog('🏁 [acceptOrderAsProvider] publish ok MAS corrida perdida p/ ${canonical.substring(0, 8)} — deletando accept fantasma');
            _error = '❌ Esta ordem já foi aceita por outro provedor';
            _lastAcceptWasRaceLost = true; // pop-up na tela de aceite
            _orders.removeWhere((o) => o.id == orderId);
            await _saveOnlyUserOrders();
            _availableOrdersForProvider.removeWhere((o) => o.id == orderId);
            // v792: blocklist também — cópia degradada não volta em Disponíveis.
            _nostrOrderService.addToBlocklistPublic({orderId});
            // v775c: mesma regra — delete só em terminal; em disputa ou
            // ativa, o accept fica como evidência (decisão da Carol).
            if (const {'completed', 'cancelled', 'liquidated'}.contains(order.status)) {
              _nostrOrderService.deleteAcceptEvent(privateKey: privateKey, orderId: orderId);
            } else {
              broLog('🛡️ v775c: ordem não-terminal (${order.status}) — accept preservado como evidência');
            }
            _isLoading = false;
            _immediateNotify();
            return false;
          }
        } catch (e) {
          broLog('⚠️ [acceptOrderAsProvider] pós-check canônico falhou (seguindo): $e');
        }
      }

      // CORREÇÃO v1.0.129+223: Remover da lista de disponíveis IMEDIATAMENTE
      // Sem isso, a ordem ficava em _availableOrdersForProvider com status stale
      // e continuava aparecendo na aba "Disponíveis" mesmo após aceita/completada
      _availableOrdersForProvider.removeWhere((o) => o.id == orderId);
      broLog('✅ [acceptOrderAsProvider] Removido de _availableOrdersForProvider');

      // v541: Nao envia push manualmente. O backend watchtower detecta o
      // evento bro_accept no Nostr e envia a notificacao automaticamente.
      // Envio manual aqui causava notificacao em duplicidade.

      // Atualizar localmente
      final index = _orders.indexWhere((o) => o.id == orderId);
      if (index != -1) {
        // v631: FIX sumiço de ordem aceita. providerPubkey vem de
        // _nostrService.publicKey que pode voltar NULL (ex: admin logado via
        // seed recuperada). copyWith(providerId: null) preservava o providerId
        // POLUÍDO do evento do comprador (== userPubkey), então a ordem sumia de
        // "Minhas Ordens" (myAcceptedOrders filtra providerId == eu). Fallback
        // para _currentUserPubkey (a chave canônica, nunca null aqui).
        final myProviderId = (providerPubkey != null && providerPubkey.isNotEmpty)
            ? providerPubkey
            : _currentUserPubkey;
        // vSEC-fix: se o update otimista (logo após o pre-check) já marcou
        // 'accepted', aqui só PERSISTIMOS (sem re-notificar — a UI já está certa).
        final alreadyOptimistic = _orders[index].status == 'accepted' &&
            _orders[index].providerId == myProviderId;
        if (!alreadyOptimistic) {
          _orders[index] = _orders[index].copyWith(
            status: 'accepted',
            providerId: myProviderId,
            acceptedAt: DateTime.now(),
          );
        }
        
        // Salvar localmente (apenas ordens do usu�?¡rio/provedor atual)
        await _saveOnlyUserOrders();
        broLog('â�?�?� [acceptOrderAsProvider] Ordem atualizada localmente: status=accepted, providerId=$providerPubkey');
      } else {
        broLog('âš ï¸ [acceptOrderAsProvider] Ordem n�?£o encontrada em _orders para atualizar (index=-1)');
      }

      return true;
    } catch (e) {
      _error = e.toString();
      broLog('â�? [acceptOrderAsProvider] ERRO: $e');
      return false;
    } finally {
      _isLoading = false;
      _immediateNotify();
      broLog('ðŸ�?�µ [acceptOrderAsProvider] FINALIZADO');
    }
  }

  /// v625: Verifica nos relays se ESTE provedor é o accepter da ordem.
  /// Usado pela UI para confirmar o aceite após um timeout global, evitando
  /// mostrar "erro" quando o evento de aceite JÁ landou em ≥1 relay.
  Future<bool> isOrderAcceptedByMe(String orderId) async {
    final myPub = _nostrService.publicKey?.toLowerCase();
    if (myPub == null || myPub.isEmpty) return false;
    // v626: primeiro checar o estado LOCAL (aceite otimista já persistido).
    // Sob contenção de relay o aceite pode estar salvo localmente antes de
    // confirmar na rede — não precisamos ir aos relays nesse caso.
    final local = _orders.cast<Order?>().firstWhere(
          (o) => o?.id == orderId,
          orElse: () => null,
        );
    if (local != null &&
        local.providerId?.toLowerCase() == myPub &&
        local.status == 'accepted') {
      return true;
    }
    try {
      final accepter = await _nostrOrderService
          .fetchOrderProviderPubkey(orderId)
          .timeout(const Duration(seconds: 6), onTimeout: () => null);
      return accepter != null && accepter.toLowerCase() == myPub;
    } catch (e) {
      broLog('⚠️ [isOrderAcceptedByMe] falhou: $e');
      return false;
    }
  }

  /// v629: Remove imediatamente uma ordem da lista "Disponíveis" quando a tela
  /// de detalhe detecta que ela já foi aceita por OUTRO Bro (providerId válido
  /// ou status avançado). Evita que a ordem stale continue aparecendo até o
  /// próximo sync. Automático — sem ação manual do usuário.
  void markOrderTakenByOther(String orderId) {
    final before = _availableOrdersForProvider.length;
    _availableOrdersForProvider.removeWhere((o) => o.id == orderId);
    _nostrOrderService.addToBlocklistPublic({orderId});
    // v805: persistir lostRace na metadata NA HORA — antes só o sync
    // (_markLostRaces) gravava, e o perdedor ficava com a ordem "aceita"
    // contando como ativa no limite do tier-1 até o próximo sync.
    final idx = _orders.indexWhere((o) => o.id == orderId);
    if (idx != -1 &&
        _orders[idx].providerId != null &&
        _orders[idx].providerId != _currentUserPubkey &&
        _orders[idx].metadata?['lostRace'] != true) {
      _orders[idx] = _orders[idx].copyWith(metadata: {
        ...?_orders[idx].metadata,
        'lostRace': true,
      });
      broLog('🏁 v805: lostRace persistido imediatamente em ${orderId.substring(0, 8)} (gate da corrida)');
      _debouncedSave();
      notifyListeners();
    }
    if (_availableOrdersForProvider.length != before) {
      broLog('🚫 [markOrderTakenByOther] Ordem ${orderId.substring(0, 8)} removida da lista disponível (já aceita por outro Bro)');
      notifyListeners();
    }
  }

  /// v626: Re-publica o evento de aceite (kind 30079) em background quando a
  /// confirmação inicial falhou por contenção de relay (damus 503, ACK lento).
  /// Garante que o buyer receba o aceite e o billcode seja gerado, sem travar
  /// a UI do provedor. Fire-and-forget com backoff; para assim que confirma.
  void _retryAcceptPublishInBackground(Order order, String providerPrivateKey) {
    () async {
      final myPub = _nostrService.publicKey?.toLowerCase();
      for (int attempt = 1; attempt <= 5; attempt++) {
        await Future.delayed(Duration(seconds: 5 * attempt));
        try {
          final ok = await _nostrOrderService.acceptOrderOnNostr(
            order: order,
            providerPrivateKey: providerPrivateKey,
          );
          if (ok) {
            broLog('✅ [accept-republish] aceite confirmado (tentativa $attempt) para ${order.id.substring(0, 8)}');
            return;
          }
          final landed = await _nostrOrderService
              .fetchOrderProviderPubkey(order.id)
              .timeout(const Duration(seconds: 6), onTimeout: () => null);
          if (landed != null && myPub != null && landed.toLowerCase() == myPub) {
            broLog('✅ [accept-republish] aceite já presente no relay (tentativa $attempt)');
            return;
          }
        } catch (e) {
          broLog('⚠️ [accept-republish] tentativa $attempt falhou: $e');
        }
      }
      broLog('⚠️ [accept-republish] esgotou tentativas para ${order.id.substring(0, 8)} — sync/AUTO-REPAIR cobrirá');
    }();
  }

  /// Provedor completa uma ordem - publica comprovante no Nostr e atualiza localmente
  Future<bool> completeOrderAsProvider(String orderId, String proof, {String? providerInvoice, String? e2eId, String? confirmationCode}) async {
    _isLoading = true;
    _error = null;
    _immediateNotify();

    try {
      // Buscar a ordem localmente primeiro
      Order? order = getOrderById(orderId);
      
      // Se n�?£o encontrou localmente, buscar do Nostr
      if (order == null) {
        
        final orderData = await _nostrOrderService.fetchOrderFromNostr(orderId).timeout(
          const Duration(seconds: 10),
          onTimeout: () {
            broLog('[completeOrderAsProvider] timeout ao buscar ordem do Nostr');
            return null;
          },
        );
        if (orderData != null) {
          order = Order.fromJson(orderData);
          // Adicionar �?  lista local para refer�?ªncia futura
          _orders.add(order);
        }
      }
      
      if (order == null) {
        _error = 'Ordem n�?£o encontrada';
        _isLoading = false;
        _immediateNotify();
        return false;
      }

      // Pegar chave privada do Nostr
      final privateKey = _nostrService.privateKey;
      if (privateKey == null) {
        _error = 'Chave privada n�?£o dispon�?­vel';
        _isLoading = false;
        _immediateNotify();
        return false;
      }


      // Publicar conclus�?£o no Nostr
      // v679: BLOQUEIO ANTI-FRAUDE — sem o código de pagamento (billCode em
      // plaintext ou recebido cifrado) o provedor NÃO PODE ter pago a conta.
      // Completar sem ele = comprovante necessariamente falso. Caso real
      // 28/out (e32e493e): o canônico publicou complete SEM ter recebido o
      // billCode (que foi pro perdedor da corrida) e recebeu os sats sem
      // pagar o boleto.
      // v771: quem CRIOU a ordem (comprador) NUNCA conclui como provedor.
      // Com providerId corrompido (zumbi v764: providerId=self), o aparelho do
      // comprador rodava o fluxo de provedor: gerava a invoice de ganho na
      // PRÓPRIA carteira e publicava complete — o pagamento virava
      // auto-pagamento e o provedor real ficava a ver navios (7b7542f8,
      // 09/11: 6f3cecb1 pagou R$3 de Pix e recebeu ZERO; a compradora viu
      // "+756 Depósito" dela mesma). Mesmo espírito da v770 (aceite).
      final myPkComplete = _nostrService.publicKey;
      if (myPkComplete != null && order.userPubkey == myPkComplete) {
        broLog('🚫 v771: complete RECUSADO — eu sou o COMPRADOR desta ordem (userPubkey == eu). Corrupção de providerId, não trabalho meu.');
        _error = 'Esta ordem é sua como cliente — não pode concluir como Bro';
        _isLoading = false;
        _immediateNotify();
        return false;
      }

      final hasPlainBill = order.billCode.isNotEmpty && order.billCode != '[encrypted]';
      final metaBill = order.metadata?['billCode_nip44'] as String?;
      final hasEncryptedBill = metaBill != null && metaBill.isNotEmpty;
      if (!hasPlainBill && !hasEncryptedBill) {
        _error = 'Código de pagamento não recebido ainda. Aguarde o comprador enviar os dados da conta antes de concluir.';
        broLog('🛡️ [completeOrderAsProvider] BLOQUEADO: sem billCode — impossível ter pago (ordem $orderId)');
        _isLoading = false;
        _immediateNotify();
        return false;
      }

      // v563: timeout explícito de 25s. Antes não havia timeout aqui — se um
      // relay travasse, a função podia bloquear 90s+ levando o outer timeout
      // do _uploadReceipt a disparar e fazer o usuário precisar reenviar.
      // v1003: o comprovante só sai cifrado para o comprador. Ordem aceita
      // pela lista rápida do watchtower pode estar sem ele: completar aqui
      // (Disponíveis/memória, depois o 30078 nos relays) antes de publicar.
      if ((order.userPubkey ?? '').isEmpty) {
        // v1004: primeiro o que o aparelho já sabe (o meu aceite assinado);
        // a rede (30078 assinado pelo dono) só se ele não existir.
        final comprador = compradorConhecidoLocal(order, myPkComplete) ??
            await _compradorDaOrdem(orderId);
        if (comprador != null && comprador != myPkComplete) {
          order = order.copyWith(userPubkey: comprador);
          final iComprador = _orders.indexWhere((o) => o.id == orderId);
          if (iComprador != -1) _preencherComprador(iComprador, comprador);
        }
      }
      final success = await _nostrOrderService.completeOrderOnNostr(
        order: order,
        providerPrivateKey: privateKey,
        proofImageBase64: proof,
        providerInvoice: providerInvoice, // Invoice para receber pagamento
        e2eId: e2eId,
        confirmationCode: confirmationCode,
      ).timeout(
        const Duration(seconds: 25),
        onTimeout: () {
          broLog('[completeOrderAsProvider] timeout 25s ao publicar comprovante no Nostr');
          return false;
        },
      );

      // v811 Fix 5b: o publish destrava no primeiro relay OK (v563), mas o
      // 30081 (~80KB) pode ser descartado por size limit nos demais relays —
      // o cliente nunca vê o comprovante e a ordem fica presa em "bro
      // encontrado". A verificação de visibilidade + retry roda em background
      // dentro do service (Fix 5); aqui apenas LOGAMOS o resultado para
      // diagnóstico — o fluxo de dinheiro (status local awaiting_confirmation)
      // segue imediato.
      if (success) {
        broLog('[v811] completeOrderAsProvider: publish OK para ${orderId.substring(0, 8)} — verificação de visibilidade do 30081 em background.');
      }

      if (!success) {
        // v1004: uma mensagem só, que a pessoa entende. Sem comprador não há
        // cifra e o comprovante não sai em texto claro (v1003) — fica no log.
        if ((order.userPubkey ?? '').isEmpty) {
          broLog('⛔ v1004: comprovante de ${orderId.substring(0, 8)} não '
              'publicado — comprador não encontrado (aceite, código e relays)');
        }
        _error = 'Erro ao enviar o comprovante. Tente de novo.';
        _isLoading = false;
        _immediateNotify();
        return false;
      }

      // CORRE��O v1.0.129+223: Remover da lista de dispon�veis (defesa em profundidade)
      _availableOrdersForProvider.removeWhere((o) => o.id == orderId);
      
      // Atualizar localmente
      final index = _orders.indexWhere((o) => o.id == orderId);
      if (index != -1) {
        _orders[index] = _orders[index].copyWith(
          status: 'awaiting_confirmation',
          metadata: {
            ...(_orders[index].metadata ?? {}),
            // CORRIGIDO: Salvar imagem completa em base64, não truncar!
            'paymentProof': proof,
            'proofImage': proof,
            'proofSentAt': DateTime.now().toIso8601String(),
            // v517: MUST set completedAt locally so _renewInvoicesForLiquidatedAsProvider
            // can tell if the order is >30min old and needs a fresh invoice.
            'completedAt': DateTime.now().toIso8601String(),
            if (e2eId != null && e2eId.isNotEmpty) 'e2eId': e2eId,
            if (providerInvoice != null) 'providerInvoice': providerInvoice,
          },
        );
        // v406: Cache write-once para provider side também
        cacheProofImage(orderId, proof);
        
        // Salvar localmente usando _saveOrders() com filtro de segurança�?§a
        await _saveOrders();
        
      }

      // v541: Nao envia push manualmente. Watchtower detecta o evento
      // bro_payment_proof (kind 30080) no Nostr e envia 'Comprovante recebido!'
      // automaticamente. Envio manual aqui causava notificacao em duplicidade.

      return true;
    } catch (e) {
      _error = e.toString();
      return false;
    } finally {
      _isLoading = false;
      _immediateNotify();
    }
  }


  /// v1002: início do laço da correção v257 em andamento (null = parado).
  DateTime? _correcaoDeUserPubkeysDesde;

  /// v1002: ordem -> quando buscá-la de novo depois de uma busca sem
  /// resultado.
  final Map<String, DateTime> _proximaCorrecaoDeUserPubkey = {};

  /// v1002: espera depois de uma busca sem resultado na correção v257.
  static const Duration esperaCorrecaoDeUserPubkey = Duration(hours: 1);

  /// v1003: ordens já conferidas por [_curarProvedorPeloPagamento] nesta
  /// sessão (uma busca por ordem).
  final Set<String> _provedorConferidoNestaSessao = {};

  /// v1003: provedor errado em ordem concluída que ESTE aparelho pagou.
  ///


  /// provedor local (bug que o v999 fechou para casos novos). O dinheiro foi
  /// para o canônico, mas o histórico mostrava o perdedor, e o próprio
  /// iPhone republicava 'completed' com o perdedor (09/12, 17:35 e 18:10).
  ///
  /// Só corrige com prova: o hash do pagamento deste aparelho é o
  /// `payment_hash` da invoice publicada por exatamente um autor. Candidatas
  /// só as ordens em que o autor do comprovante difere do provedor local.
  Future<void> _curarProvedorPeloPagamento() async {
    final eu = _currentUserPubkey;
    if (eu == null || eu.isEmpty) return;
    final candidatas = _orders.where((o) {
      if (o.status != 'completed' || o.userPubkey != eu) return false;
      if (_provedorConferidoNestaSessao.contains(o.id)) return false;
      final autorDaProva = o.metadata?['proofImage_senderPubkey'];
      final atual = o.providerId ?? '';
      return autorDaProva is String &&
          _hex64.hasMatch(autorDaProva) &&
          atual.isNotEmpty &&
          autorDaProva != atual;
    }).take(5).toList();
    if (candidatas.isEmpty) return;

    var mudou = false;
    for (final o in candidatas) {
      _provedorConferidoNestaSessao.add(o.id);
      // Prova do pagamento: a preimage guardada, que só existe quando ESTE
      // aparelho liquidou o pagamento (v823a). O hash da tentativa
      // (ProviderPaymentGuard) NÃO serve: é a última invoice que o app
      // TENTOU pagar — pode ter ficado pendente ou falhado, e o v766 grava o
      // hash da invoice que IA pagar quando acha um pagamento antigo pela
      // descrição. Com ele a cura podia "corrigir" para quem não recebeu.
      final hashPago = _hashDoPreimage(o.metadata?['paymentPreimage']);
      if (hashPago == null) continue;
      List<({String autor, String invoice})> invoices;
      try {
        invoices = await _nostrOrderService
            .fetchInvoicesDaOrdem(o.id)
            .timeout(const Duration(seconds: 15), onTimeout: () => const []);
      } catch (_) {
        continue;
      }
      final recebedores = <String>{
        for (final inv in invoices)
          if (hashDePagamentoDaInvoice(inv.invoice) == hashPago) inv.autor,
      };
      if (recebedores.length != 1) continue;
      final quemRecebeu = recebedores.single;
      if (quemRecebeu == o.providerId || quemRecebeu == eu) continue;
      final i = _orders.indexWhere((x) => x.id == o.id);
      if (i == -1) continue;
      final antes = _orders[i].providerId ?? '';
      _orders[i] = _orders[i].copyWith(providerId: quemRecebeu);
      mudou = true;
      broLog('🩹 v1003: ${o.id.substring(0, 8)} — provedor corrigido para '
          '${quemRecebeu.substring(0, 8)} (era '
          '${antes.length >= 8 ? antes.substring(0, 8) : antes}): o pagamento '
          'deste aparelho foi para a invoice dele');
      // A republicação do 'completed' com o provedor errado já estava nos
      // relays: corrige lá também (o perdedor via a ordem como dele).
      final pk = _nostrService.privateKey;
      if (pk != null && pk.isNotEmpty) {
        unawaited(_nostrOrderService
            .updateOrderStatus(
              privateKey: pk,
              orderId: o.id,
              newStatus: 'completed',
              providerId: quemRecebeu,
              orderUserPubkey: eu,
              paymentProof: o.metadata?['paymentPreimage'] as String?,
            )
            .catchError((_) => false));
      }
    }
    if (mudou) {
      await _saveOrders();
      _throttledNotify();
    }
  }

  /// v1003: ordens já republicadas sem o `metadata` nesta sessão.
  final Set<String> _metadataLimpoNestaSessao = {};

  /// v1003: republica, sem o `metadata`, as minhas ordens cujo evento nos
  /// relays ainda expõe o comprovante ([NostrOrderService.ordensComMetadataNoRelay]).
  /// O 30078 é substituível pelo `d`: a versão nova troca a antiga nos
  /// relays. Usa o republicador de status (v261, já sem `metadata`) com o
  /// status local; ordem pendente ou sem status confiável fica de fora.
  /// No máximo 3 por rodada e uma tentativa por ordem por sessão.
  Future<void> _limparMetadataPublicado() async {
    final eu = _currentUserPubkey;
    if (eu == null || eu.isEmpty) return;
    const comStatusParaRepublicar = {
      'accepted', 'awaiting_confirmation', 'completed', 'cancelled',
      'liquidated', 'disputed',
    };
    final alvo = <Order>[];
    for (final id in _nostrOrderService.ordensComMetadataNoRelay) {
      if (alvo.length >= 3) break;
      if (_metadataLimpoNestaSessao.contains(id)) continue;
      final i = _orders.indexWhere((o) => o.id == id);
      if (i == -1) continue;
      final o = _orders[i];
      if (o.userPubkey != eu || !comStatusParaRepublicar.contains(o.status)) {
        continue;
      }
      alvo.add(o);
    }
    for (final o in alvo) {
      _metadataLimpoNestaSessao.add(o.id);
      broLog('🧹 v1003: ${o.id.substring(0, 8)} — republicando a ordem sem '
          'o metadata (comprovante exposto no relay)');
      await _republishOrderEventWithTerminalStatus(o, o.status);
    }
  }

  @visibleForTesting
  Future<void> debugLimparMetadataPublicadoForV1003() =>
      _limparMetadataPublicado();

  static String? _hashDoPreimage(Object? preimage) {
    if (preimage is! String) return null;
    final hex = preimage.trim().toLowerCase();
    if (!_hex64.hasMatch(hex)) return null;
    final bytes = <int>[
      for (var k = 0; k < 64; k += 2)
        int.parse(hex.substring(k, k + 2), radix: 16),
    ];
    return crypto.sha256.convert(bytes).toString();
  }

  @visibleForTesting
  Future<void> debugCurarProvedorPeloPagamentoForV1003() =>
      _curarProvedorPeloPagamento();

  /// v257: Corrigir ordens com userPubkey corrompido e republicar nos relays
  /// Quando o provedor publicou um update, o userPubkey no content/tag ficou errado
  /// (apontava para o provedor em vez do criador da ordem).
  /// Este metodo busca o criador real no Nostr e republica o evento corrigido.
  Future<void> _fixCorruptedUserPubkeys() async {
    if (_ordersNeedingUserPubkeyFix.isEmpty) return;
    if (_currentUserPubkey == null) return;
    
    final privateKey = _nostrService.privateKey;
    if (privateKey == null) return;

    // v1002: medido em 09/12 no iPhone — 719 buscas sem resultado em 25 min
    // (até 7 relays cada). As mesmas ~26 ordens eram buscadas a cada ciclo,
    // e o timeout de 20 s de quem chama não para o laço: 2 a 3 laços rodavam
    // ao mesmo tempo. Agora um laço por vez (o limite de 10 min só protege
    // contra um laço travado) e ordem não encontrada espera 1 h.
    final agora = DateTime.now();
    final desde = _correcaoDeUserPubkeysDesde;
    if (desde != null && agora.difference(desde) < const Duration(minutes: 10)) {
      return;
    }
    final orderIdsToFix = _ordersNeedingUserPubkeyFix.where((id) {
      final proxima = _proximaCorrecaoDeUserPubkey[id];
      return proxima == null || !agora.isBefore(proxima);
    }).toList();
    if (orderIdsToFix.isEmpty) return;
    _correcaoDeUserPubkeysDesde = agora;
    try {
      await _corrigirUserPubkeys(orderIdsToFix, privateKey);
    } finally {
      if (identical(_correcaoDeUserPubkeysDesde, agora)) {
        _correcaoDeUserPubkeysDesde = null;
      }
    }
  }

  Future<void> _corrigirUserPubkeys(
      List<String> orderIdsToFix, String privateKey) async {
    broLog('v257-FIX:  ordens com userPubkey corrompido');
    
    int fixed = 0;
    
    for (final orderId in orderIdsToFix) {
      // v1002: sucesso tira a ordem do conjunto; qualquer outro desfecho
      // espera [esperaCorrecaoDeUserPubkey].
      _proximaCorrecaoDeUserPubkey[orderId] =
          DateTime.now().add(esperaCorrecaoDeUserPubkey);
      try {
        // Buscar a ordem original no Nostr para obter o userPubkey correto
        final originalData = await _nostrOrderService.fetchOrderFromNostr(orderId).timeout(
          const Duration(seconds: 5),
          onTimeout: () => null,
        );
        
        if (originalData == null) {
          broLog('v257-FIX:  - nao encontrado no Nostr');
          continue;
        }
        
        final realUserPubkey = originalData['userPubkey'] as String?;
        if (realUserPubkey == null || realUserPubkey.isEmpty || realUserPubkey == _currentUserPubkey) {
          broLog('v257-FIX:  - userPubkey do Nostr tambem invalido');
          continue;
        }
        
        // Corrigir localmente
        final idx = _orders.indexWhere((o) => o.id == orderId);
        if (idx != -1) {
          final order = _orders[idx];
          _orders[idx] = order.copyWith(userPubkey: realUserPubkey);
          broLog('v257-FIX:  userPubkey corrigido para ');
          
          // Republicar evento com tags corretas
          final success = await _nostrOrderService.updateOrderStatus(
            privateKey: privateKey,
            orderId: orderId,
            newStatus: order.status,
            providerId: order.providerId,
            orderUserPubkey: realUserPubkey,
            paymentProof: atestadoParaRepublicar(order, _currentUserPubkey), // v1004
          );
          
          if (success) {
            fixed++;
            _ordersNeedingUserPubkeyFix.remove(orderId);
            broLog('v257-FIX:  republicado com sucesso');
          }
        }
        
        // Delay entre correcoes
        await Future.delayed(const Duration(milliseconds: 300));
      } catch (e) {
        broLog('v257-FIX:  erro: ');
      }
    }
    
    if (fixed > 0) {
      broLog('v257-FIX:  ordens corrigidas e republicadas');
      await _saveOrders();
    }
  }

  /// v253: AUTO-REPAIR: Republicar status de ordens perdidas nos relays
  /// Quando uma ordem existe localmente com status terminal (disputed, completed, etc)
  /// mas NAO foi encontrada em nenhuma busca dos relays, republicar o status update
  /// para que o outro lado (provedor ou usuario) possa descobri-la na proxima sync
  /// 
  /// v256: Roda APENAS UMA VEZ por sessao para evitar spam nos relays.
  /// SEGURANCA NIP-33: Cada d-tag e unica por usuario+ordem, entao o auto-repair
  /// apenas substitui o PROPRIO evento do usuario, sem afetar eventos do outro lado.
  Future<void> _autoRepairMissingOrderEvents({
    required List<Order> allPendingOrders,
    required List<Order> userOrders,
    required List<Order> providerOrders,
  }) async {
    if (_currentUserPubkey == null || _currentUserPubkey!.isEmpty) return;
    
    // v256: So reparar UMA VEZ por sessao para evitar spam nos relays
    if (_autoRepairDoneThisSession) {
      broLog('AUTO-REPAIR: ja executado nesta sessao, pulando');
      return;
    }
    
    final privateKey = _nostrService.privateKey;
    if (privateKey == null) return;
    
    // Coletar todos os IDs encontrados nos relays
    final relayOrderIds = <String>{};
    for (final o in allPendingOrders) relayOrderIds.add(o.id);
    for (final o in userOrders) relayOrderIds.add(o.id);
    for (final o in providerOrders) relayOrderIds.add(o.id);
    
    // Encontrar ordens locais com status NAO-draft que NAO foram encontradas nos relays
    // v255: disputed permite repair SEM providerId (ordens criadas antes do fix v252)
    const repairableStatuses = ['disputed', 'completed', 'liquidated', 'accepted', 'awaiting_confirmation', 'payment_received'];
    
    final ordersToRepair = _orders.where((o) {
      // So reparar ordens que pertencem a este usuario (como criador ou provedor)
      final isOwner = o.userPubkey == _currentUserPubkey;
      final isProvider = o.providerId == _currentUserPubkey;
      if (!isOwner && !isProvider) return false;


      // perdedor "adotou" a disputa publicando 'disputed' como provedor).
      if (!isOwner && o.metadata?['lostRace'] == true) return false;
      
      // So reparar status reparaveis
      if (!repairableStatuses.contains(o.status)) return false;
      
      // So reparar se NAO foi encontrada nos relays
      if (relayOrderIds.contains(o.id)) return false;
      
      // v255: Para disputed, permitir repair MESMO sem providerId
      if (o.status == 'disputed') return true;
      
      // Para outros status, exigir providerId (houve interacao real)
      if (o.providerId == null || o.providerId!.isEmpty) return false;
      
      return true;
    }).toList();
    
    if (ordersToRepair.isEmpty) {
      _autoRepairDoneThisSession = true;
      return;
    }
    
    broLog('AUTO-REPAIR: ${ordersToRepair.length} ordens com eventos perdidos nos relays');

    // v625: marcar a sessão como FEITA agora, ANTES do batch. Se o timeout
    // global (30s) abortar o loop no meio (relays lentos / damus 503), a flag
    // continua setada e o auto-repair NÃO re-executa a cada sync. Sem isso ele
    // republicava as mesmas ordens indefinidamente, saturando os relays e
    // deixando TODO o app lento (aceite, pagamento, etc). As ordens que
    // sobrarem são reparadas na próxima sessão (reabertura do app).
    _autoRepairDoneThisSession = true;

    // v259: Limitar batch size para nao travar sync com dezenas de publishes
    final batch = ordersToRepair.length > _maxRepairBatchSize 
        ? ordersToRepair.sublist(0, _maxRepairBatchSize)
        : ordersToRepair;
    if (ordersToRepair.length > _maxRepairBatchSize) {
      broLog('AUTO-REPAIR: limitado a $_maxRepairBatchSize de ${ordersToRepair.length} (v259 batch limit)');
    }
    
    // v958 [PERF]: reparos em PARALELO.
    //
    // Antes era um `for` sequencial com 500ms de delay entre cada ordem.
    // Medido no aparelho: 3 ordens levavam 30-45s CADA (publicacao em 5
    // relays), e o timeout global de 30s abortava no meio. O sync inteiro
    // ficava em ~52s e o usuario perdia a corrida de aceite.
    //
    // Agora as 3 do batch rodam juntas. O tempo cai para o MAIOR delas.
    final results = await Future.wait(
      batch.map((order) async {
        try {
          String? effectiveProviderId = order.providerId;
          if (effectiveProviderId == null || effectiveProviderId.isEmpty) {
            effectiveProviderId = order.metadata?['providerId'] as String?;
            effectiveProviderId ??= order.metadata?['provider_id'] as String?;
            if (effectiveProviderId != null && effectiveProviderId.isNotEmpty) {
              broLog('AUTO-REPAIR: providerId recuperado de metadata: ${effectiveProviderId.substring(0, 16)}');
              final idx = _orders.indexWhere((o) => o.id == order.id);
              if (idx != -1) {
                _orders[idx] = _orders[idx].copyWith(providerId: effectiveProviderId);
              }
            }
          }

          if (effectiveProviderId != null &&
              effectiveProviderId == _currentUserPubkey &&
              order.userPubkey == _currentUserPubkey) {
            broLog('AUTO-REPAIR: SKIP self-reference! orderId=${order.id.substring(0, 8)}');
            return false;
          }

          broLog('Reparando: orderId=${order.id.substring(0, 8)} status=${order.status}');
          // v983 [F3]: NAO esperar a publicacao.
          //
          // Medido no aparelho (build 984): esta rotina era a maior rajada
          // restante da manutencao - 14.220 ms no primeiro ciclo, 5 ms nos
          // seguintes. Mesmo defeito da republicacao de `completed`:
          // `updateOrderStatus` espera o relay mais lento (15 s de prazo) e
          // repete uma vez quando ele nao responde.
          //
          // O reparo e IDEMPOTENTE: republica o status que a ordem ja tem
          // localmente, em evento replaceable (#d unico). Nao move dinheiro.
          // A flag `_autoRepairDoneThisSession` ja foi marcada acima, entao
          // disparar sem esperar nao vira tempestade.
          final publicar = republishPublishOverrideForV983 ??
              (({required String orderId, String? paymentProof}) =>
                  _nostrOrderService.updateOrderStatus(
                    privateKey: privateKey,
                    orderId: orderId,
                    newStatus: order.status,
                    providerId: effectiveProviderId,
                    orderUserPubkey: order.userPubkey,
                    paymentProof: paymentProof,
                  ));
          unawaited(publicar(
                  orderId: order.id,
                  // v1004: o reparo não pode apagar a prova de entrega.
                  paymentProof: atestadoParaRepublicar(order, _currentUserPubkey))
              .then((ok) => broLog(ok
                  ? 'Reparada: orderId=${order.id.substring(0, 8)}'
                  : 'Falha ao reparar: orderId=${order.id.substring(0, 8)}'))
              .catchError((Object e) => broLog('AUTO-REPAIR exception: $e')));
          return true;
        } catch (e) {
          broLog('AUTO-REPAIR exception: $e');
          return false;
        }
      }),
    );
    final repaired = results.where((r) => r).length;

    _autoRepairDoneThisSession = true;
    broLog('AUTO-REPAIR concluido: $repaired/${batch.length} reparadas (de ${ordersToRepair.length} total, flag sessao ativado)');
  }

  /// Verifica ordens em 'awaiting_confirmation' com prazo de 36h expirado
  /// e executa auto-liquida�?§�?£o em background durante o sync
  /// v493: Re-register FCM token with backend periodically
  /// Ensures token survives server restarts (BRIX does this in _poll, we do it in sync)
  Future<void> _ensureFcmTokenRegistered() async {
    // Throttle: max once per hour
    if (_lastFcmReRegisterTime != null) {
      final elapsed = DateTime.now().difference(_lastFcmReRegisterTime!).inSeconds;
      if (elapsed < _fcmReRegisterIntervalSeconds) return;
    }
    
    try {
      // iOS: APNS must be ready before FCM can provide a token
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        final apns = await FirebaseMessaging.instance.getAPNSToken();
        if (apns == null) return; // APNS not ready yet, retry next sync
      }
      final token = await FirebaseMessaging.instance.getToken();
      if (token == null || token.isEmpty) return;
      
      final ok = await _apiService.registerPushToken(token);
      if (ok) {
        _lastFcmReRegisterTime = DateTime.now();
        broLog('[FCM] Token re-registered in sync');
      } else {
        broLog('[FCM] Token re-registration failed');
      }
    } catch (e) {
      broLog('[FCM] Token re-registration error: $e');
    }
  }

  Future<void> _checkAutoLiquidation() async {
    if (_currentUserPubkey == null || _currentUserPubkey!.isEmpty) return;
    
    // Check if background task is already running auto-liquidation (lock with 2min TTL)
    final prefs = await SharedPreferences.getInstance();
    final lockTime = prefs.getInt('bg_auto_liq_lock');
    if (lockTime != null) {
      final elapsed = DateTime.now().millisecondsSinceEpoch - lockTime;
      if (elapsed < 120000) {
        broLog('[AutoLiquidation] Background task is running, skipping foreground check');
        return;
      }
    }
    
    // v550: Lembretes progressivos (24h / 30h / 35h) antes do deadline de 36h.
    // Cobre ambos os cenarios: provedor pendente de comprovante e usuario
    // pendente de confirmacao. Idempotente via SharedPreferences.
    try {
      final ordersAsMap = _orders.map((o) => o.toJson()).toList();
      await OrderReminderService().checkAndNotify(
        orders: ordersAsMap,
        currentPubkey: _currentUserPubkey!,
      );
    } catch (e) {
      broLog('[Reminder] erro no foreground: $e');
    }
    
    final localNow = DateTime.now();
    var now = localNow;
    // vSEC (clock skew): se o relógio local está ADIANTADO >15min em relação
    // à rede (created_at dos eventos Nostr vistos no sync), usar o tempo da
    // REDE. Liquidar cedo demais (relógio adiantado) é o pior cenário — o
    // usuário perde injustamente o prazo de 36h p/ confirmar. Relógio
    // atrasado apenas adia a liquidação (direção segura), então não corrigimos.
    if (_lastNetworkTimeSec > 0) {
      final networkNow = DateTime.fromMillisecondsSinceEpoch(_lastNetworkTimeSec * 1000);
      if (localNow.difference(networkNow) > const Duration(minutes: 15)) {
        broLog('[AutoLiquidation] ⚠️ relógio local adiantado >15min vs rede — usando tempo da rede');
        now = networkNow;
      }
    }
    const deadline = Duration(hours: 36);
    
    // Filtrar ordens do provedor atual em awaiting_confirmation
    final expiredOrders = _orders.where((order) {
      if (order.status != 'awaiting_confirmation') return false;
      // Verificar se a ordem �?© do provedor atual
      final providerId = order.providerId ?? order.metadata?['providerId'] ?? order.metadata?['provider_id'] ?? '';
      final isProvider = providerId.isNotEmpty && providerId == _currentUserPubkey;
      final isCreator = order.userPubkey == _currentUserPubkey;
      if (!isProvider && !isCreator) return false;
      // J�?¡ foi auto-liquidada?
      if (order.metadata?['autoLiquidated'] == true) return false;
      
      // Determinar quando o comprovante foi enviado
      final proofTimestamp = order.metadata?['receipt_submitted_at'] 
          ?? order.metadata?['proofReceivedAt']
          ?? order.metadata?['proofSentAt']
          ?? order.metadata?['completedAt'];
      
      if (proofTimestamp == null) return false;
      
      try {
        final proofTime = DateTime.parse(proofTimestamp.toString());
        return now.difference(proofTime) > deadline;
      } catch (_) {
        return false;
      }
    }).toList();
    
    for (final order in expiredOrders) {
      broLog('[AutoLiquidation] Ordem ${order.id} expirou 36h - auto-liquidando...');
      final proof = order.metadata?['paymentProof'] ?? '';
      await autoLiquidateOrder(order.id, proof.toString());
    }
    
    if (expiredOrders.isNotEmpty) {
      broLog('[AutoLiquidation] ${expiredOrders.length} ordens auto-liquidadas em background');
    }
  }

  /// v584: Reenvia ao cliente um invoice fresco de cobran�?§a (sem mexer no
  /// bro_complete original). Usa kind 30081 com d-tag `${orderId}_invoice_refresh`,
  /// preservando o complete que cont�?©m o proof.
  /// Resolve o caso do leandrogehlen (issue #6): provedor pode forçar a
  /// recobran�?§a se desconfia que o cliente nunca recebeu o invoice original.
  Future<bool> republishInvoiceForOrder(String orderId, String newInvoice) async {
    try {
      final order = getOrderById(orderId);
      if (order == null) {
        broLog('[republishInvoice] ordem $orderId n�?£o encontrada');
        return false;
      }
      // v768: SÓ O PROVEDOR republica invoice. O content leva providerId =
      // pubkey do ASSINANTE — se o COMPRADOR chama (ex.: auto-heal de ordem
      // travada), publica providerId=comprador e envenena o
      // fetchOrderCompleteEvent (o refresh vira o "completer" mais novo e a
      // guarda de corrida bloqueia pagamento legítimo — 7b7542f8, 09/11).
      final myPk = _nostrService.publicKey;
      if (myPk == null || order.providerId != myPk) {
        broLog('[republishInvoice] RECUSADO: signatário não é o provedor da ordem (provider-only)');
        return false;
      }
      // v820d: perdedor de corrida não republica invoice. O app do perdedor
      // pode se auto-atribuir providerId — e um refresh dele vira ruído na
      // hora do pagamento (caso 98bc3e84, 17/11: perdedor republicou invoice
      // 1h40 após perder, 67s antes do comprador confirmar).
      if (order.metadata?['lostRace'] == true) {
        broLog('[republishInvoice] RECUSADO: ordem com lostRace — perdedor não publica invoice (v820d)');
        return false;
      }
      final userPubkey = order.userPubkey;
      if (userPubkey == null || userPubkey.isEmpty) {
        broLog('[republishInvoice] ordem sem userPubkey');
        return false;
      }
      final privKey = _nostrService.privateKey;
      if (privKey == null) {
        broLog('[republishInvoice] chave privada indispon�?­vel');
        return false;
      }
      final ok = await _nostrOrderService.publishInvoiceRefresh(
        orderId: orderId,
        providerPrivateKey: privKey,
        providerInvoice: newInvoice,
        orderUserPubkey: userPubkey,
      );
      if (ok) {
        // Atualizar metadata local com novo invoice
        final idx = _orders.indexWhere((o) => o.id == orderId);
        if (idx != -1) {
          _orders[idx] = _orders[idx].copyWith(
            metadata: {
              ...(_orders[idx].metadata ?? {}),
              'providerInvoice': newInvoice,
              'invoiceRefreshedAt': DateTime.now().toIso8601String(),
            },
          );
          await _saveOrders();
          _immediateNotify();
        }
      }
      return ok;
    } catch (e) {
      broLog('[republishInvoice] erro: $e');
      return false;
    }
  }

  /// Auto-liquida�?§�?£o quando usu�?¡rio n�?£o confirma em 36h
  /// Marca a ordem como 'liquidated' e notifica o usu�?¡rio
  Future<bool> autoLiquidateOrder(String orderId, String proof) async {
    _isLoading = true;
    _error = null;
    _immediateNotify();

    try {
      
      // Buscar a ordem localmente primeiro
      Order? order = getOrderById(orderId);
      
      if (order == null) {
        _error = 'Ordem n�?£o encontrada';
        _isLoading = false;
        _immediateNotify();
        return false;
      }

      // v674: GUARDA ANTI-LIQUIDACAO-INJUSTA — antes de liquidar, conferir o
      // status REAL no Nostr. Caso real 20/out (ordem 053f0b91): o app do
      // provedor perdeu o update 'completed' no caos de relays e liquidou uma
      // ordem CONCLUIDA — o comprador recebeu push de "auto-liquidada" de
      // madrugada de uma ordem que já tinha terminado. Se a rede diz que o
      // status é terminal, corrige o local e NÃO liquida.
      try {
        final remote = await _nostrOrderService.fetchOrderFromNostr(orderId)
            .timeout(const Duration(seconds: 20), onTimeout: () => null);
        final remoteStatus = remote?['status']?.toString() ?? '';
        const terminalRemoto = {'completed', 'cancelled', 'liquidated', 'disputed'};
        if (terminalRemoto.contains(remoteStatus)) {
          broLog('[AutoLiquidation] ordem ${orderId.substring(0, 8)} já é $remoteStatus na rede — NÃO liquidando (corrigindo local)');
          final idx = _orders.indexWhere((o) => o.id == orderId);
          if (idx != -1 && _orders[idx].status != remoteStatus) {
            _orders[idx] = _orders[idx].copyWith(status: remoteStatus);
            await _saveOrders();
          }
          _isLoading = false;
          _immediateNotify();
          return false;
        }
      } catch (e) {
        // Relay fora: segue o fluxo local (o provedor não pode ficar sem
        // receber por relay caído), mas loga alto p/ diagnóstico.
        broLog('[AutoLiquidation] AVISO: não consegui confirmar status na rede ($e) — prosseguindo');
      }

      // Publicar no Nostr com status 'liquidated'
      final privateKey = _nostrService.privateKey;
      if (privateKey == null) {
        _error = 'Chave privada n�?£o dispon�?­vel';
        _isLoading = false;
        _immediateNotify();
        return false;
      }

      // Usar a fun�?§�?£o existente de updateOrderStatus com status 'liquidated'
      final success = await _nostrOrderService.updateOrderStatus(
        privateKey: privateKey,
        orderId: orderId,
        newStatus: 'liquidated',
        providerId: _currentUserPubkey,
        orderUserPubkey: order.userPubkey,
        paymentProof: atestadoParaRepublicar(order, _currentUserPubkey), // v1004
      );

      if (!success) {
        _error = 'Falha ao publicar auto-liquida�?§�?£o no Nostr';
        _isLoading = false;
        _immediateNotify();
        return false;
      }

      // Atualizar localmente
      final index = _orders.indexWhere((o) => o.id == orderId);
      if (index != -1) {
        _orders[index] = _orders[index].copyWith(
          status: 'liquidated',
          metadata: {
            ...(_orders[index].metadata ?? {}),
            'autoLiquidated': true,
            'liquidatedAt': DateTime.now().toIso8601String(),
            'reason': 'Usu�?¡rio n�?£o confirmou em 36h',
          },
        );
        
        await _saveOrders();
      }

      return true;
    } catch (e) {
      _error = e.toString();
      return false;
    } finally {
      _isLoading = false;
      _immediateNotify();
    }
  }

  /// v132: Verifica ordens 'liquidated' do USU�RIO que ainda n�o foram pagas
  /// e dispara auto-pagamento via callback (setado pelo main.dart)
  // v677: intenção de ordem pendente — pagamento de depósito confirmado COM
  // O APP FECHADO. payment_screen salva a intenção ao criar o invoice;
  // lightning_payment_screen limpa ao criar a ordem; se o app morrer no meio,
  // a recuperação abaixo cria+publica a ordem sozinha no próximo start.
  static const String _pendingOrderIntentKey = 'pending_order_intent';
  bool _recoveryAttempted = false;

  static Future<void> savePendingOrderIntent(Map<String, dynamic> intent) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_pendingOrderIntentKey, jsonEncode(intent));
  }

  static Future<void> clearPendingOrderIntent() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_pendingOrderIntentKey);
  }

  Future<void> recoverPendingOrderIntent(
      Future<Map<String, dynamic>> Function(String paymentHash) statusChecker) async {
    if (_recoveryAttempted) return;
    _recoveryAttempted = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_pendingOrderIntentKey);
      if (raw == null || raw.isEmpty) return;
      Map<String, dynamic> intent;
      try {
        intent = jsonDecode(raw) as Map<String, dynamic>;
      } catch (_) {
        await prefs.remove(_pendingOrderIntentKey);
        return;
      }
      final hash = intent['paymentHash']?.toString() ?? '';
      if (hash.isEmpty) {
        await prefs.remove(_pendingOrderIntentKey);
        return;
      }
      // Já existe ordem local com esse pagamento? (foi criada antes de sair)
      // v779 (M3): intent de OUTRA conta e descartado. Sem esse check, um
      // intent salvo pela conta A sobrevive a logout/troca de seed e a
      // recuperacao cria a ordem na conta errada (dinheiro do B vira ordem do A).
      final intentCreator = intent['creatorPubkey']?.toString() ?? '';
      final me = _currentUserPubkey ?? _nostrService.publicKey ?? '';
      if (intentCreator.isNotEmpty && me.isNotEmpty && intentCreator != me) {
        await prefs.remove(_pendingOrderIntentKey);
        broLog('[Recover] v779-M3: intent de outra conta (${intentCreator.substring(0, 8)}) - descartado');
        return;
      }
      if (_orders.any((o) => o.paymentHash == hash)) {
        await prefs.remove(_pendingOrderIntentKey);
        return;
      }
      // O pagamento realmente entrou?
      Map<String, dynamic> st;
      try {
        st = await statusChecker(hash);
      } catch (_) {
        _recoveryAttempted = false; // carteira não pronta — tenta de novo
        return;
      }
      if (st['paid'] != true) {
        // Limpa intents velhas (invoice morto, usuário desistiu há dias)
        final created = DateTime.tryParse(intent['createdAt']?.toString() ?? '');
        if (created != null && DateTime.now().difference(created).inDays >= 2) {
          await prefs.remove(_pendingOrderIntentKey);
          broLog('[Recover] intenção expirada (>2d sem pagamento) — descartada');
        }
        return;
      }
      broLog('[Recover] Pagamento confirmado com app fechado — criando ordem...');
      final order = await createOrder(
        billType: intent['billType']?.toString() ?? 'pix',
        billCode: intent['billCode']?.toString() ?? '',
        amount: (intent['billAmount'] as num?)?.toDouble() ?? 0,
        btcAmount: (intent['btcAmount'] as num?)?.toDouble() ?? 0,
        btcPrice: (intent['btcPrice'] as num?)?.toDouble() ?? 0,
      );
      if (order == null) {
        _recoveryAttempted = false; // tenta de novo no próximo start
        return;
      }
      try {
        await setOrderPaymentHash(order.id, hash, intent['invoice']?.toString() ?? '');
      } catch (_) {}
      try {
        await updateOrderStatus(orderId: order.id, status: 'payment_received');
      } catch (_) {}
      await prefs.remove(_pendingOrderIntentKey);
      broLog('[Recover] Ordem ${order.id.substring(0, 8)} recuperada e publicada');
    } catch (e) {
      broLog('[Recover] erro: $e');
    }
  }

  bool _isAutoPayingLiquidations = false;

  @visibleForTesting
  Future<void> debugAutoPayLiquidatedOrders() => _autoPayLiquidatedOrders();

  /// v1003: ordem -> quando o AutoPay pode tentar de novo depois de falhar.
  final Map<String, DateTime> _autoPayProximaTentativa = {};
  final Map<String, int> _autoPayFalhasSeguidas = {};

  Duration _registrarFalhaDoAutoPay(String orderId) {
    const esperas = [
      Duration(minutes: 1),
      Duration(minutes: 5),
      Duration(minutes: 15),
      Duration(minutes: 30),
    ];
    final falhas = (_autoPayFalhasSeguidas[orderId] ?? 0) + 1;
    _autoPayFalhasSeguidas[orderId] = falhas;
    final espera = esperas[(falhas - 1).clamp(0, esperas.length - 1)];
    _autoPayProximaTentativa[orderId] = DateTime.now().add(espera);
    return espera;
  }

  @visibleForTesting
  void debugLiberarEsperaDoAutoPayForV1003() => _autoPayProximaTentativa.clear();

  @visibleForTesting
  Future<void> debugCheckAutoLiquidationForV1001() => _checkAutoLiquidation();

  /// v1004: ordem criada antes da prova de entrega dos dois lados (v823,
  /// 19/11/2026) nunca é paga automaticamente. Naquela época o app falhava
  /// em pagar e em registrar pagamentos; essas ordens provavelmente já foram


  static final DateTime corteDoAutoPay = DateTime(2026, 11, 19);

  @visibleForTesting
  static bool antesDoCorteDoAutoPay(Order o) =>
      o.createdAt.isBefore(corteDoAutoPay);
  
  Future<void> _autoPayLiquidatedOrders() async {
    if (onAutoPayLiquidation == null) return;
    if (_isAutoPayingLiquidations) return;
    if (_currentUserPubkey == null || _currentUserPubkey!.isEmpty) return;
    
    _isAutoPayingLiquidations = true;
    
    try {
      // Encontrar ordens liquidadas onde EU sou o USU�RIO (n�o o provedor)
      // e que ainda n�o tiveram auto-pagamento completado
      // v584: tamb�m varremos status='completed' e 'awaiting_confirmation'.
      // O bug do leandrogehlen (order 92a2fdeb) mostrou que o cliente pode
      // marcar a ordem como 'completed' sem nunca ter passado por 'liquidated',
      // deixando o provedor sem receber sats. Mantemos autoPaymentCompleted
      // como guarda contra pagar duas vezes.
      const autopayEligibleStatuses = {
        'liquidated',
        'completed',
        'awaiting_confirmation',
      };
      // v622: Reabilitar ordens marcadas 'stale' pelo antigo corte de 48h.
      // Essas nunca foram pagas de verdade — só puladas por idade — deixando
      // o provedor sem sats (ex: order 9f3986a6). Limpamos os flags para que
      // voltem a ser elegíveis; pagar invoice expirado agora é evitado no
      // onAutoPayLiquidation (checa expiry e pula silenciosamente).
      bool clearedAnyStale = false;
      for (int i = 0; i < _orders.length; i++) {
        final m = _orders[i].metadata;
        if (m != null && m['autoPaymentReconciledStale'] == true) {
          final cleaned = Map<String, dynamic>.from(m);
          cleaned.remove('autoPaymentReconciledStale');
          cleaned['autoPaymentCompleted'] = false;
          _orders[i] = _orders[i].copyWith(metadata: cleaned);
          clearedAnyStale = true;
        }
      }
      if (clearedAnyStale) await _saveOrders();
      final unpaidLiquidated = _orders.where((order) {
        if (!autopayEligibleStatuses.contains(order.status)) return false;
        // v1004: ordem anterior à prova de entrega nunca é paga sozinha.
        if (antesDoCorteDoAutoPay(order)) return false;
        // Sou o criador da ordem (usu�rio que precisa pagar)
        if (order.userPubkey != _currentUserPubkey) return false;
        // Sou o provedor? Ent�o n�o preciso pagar a mim mesmo
        final providerId = order.providerId ?? order.metadata?['providerId'] ?? order.metadata?['provider_id'] ?? '';
        if (providerId == _currentUserPubkey) return false;
        if (providerId.toString().isEmpty) return false; // sem provedor identificado
        // J� paguei?
        if (order.metadata?['autoPaymentCompleted'] == true) return false;
        // v584: pra status != 'liquidated', exigir alguma evid�ncia que o
        // provedor agiu (proof ou invoice candidato) pra n�o disparar
        // pagamento por transi��o de estado antiga/corrompida.
        if (order.status != 'liquidated') {
          final meta = order.metadata ?? const {};
          final hasProof = (meta['proofImage'] != null && meta['proofImage'].toString().isNotEmpty)
              || (meta['proofImage_nip44'] != null && meta['proofImage_nip44'].toString().isNotEmpty)
              || (meta['paymentProof'] != null && meta['paymentProof'].toString().isNotEmpty);
          final hasInvoiceCandidate = (meta['providerInvoice'] != null && meta['providerInvoice'].toString().isNotEmpty);
          if (!hasProof) return false; // v727: SÓ comprovante autoriza pagamento (invoice sozinha NÃO — caso 43b789c7: canônico pago sem ninguém ter pago o Pix)
        }
        // vSEC-autopay: awaiting_confirmation NUNCA paga antes de 36h. O
        // comprovante recém-chegado deve esperar a confirmação manual do
        // comprador. Só depois de 36h (quando _checkAutoLiquidation já
        // deveria ter liquidado) o autopay pode agir como rede de segurança.
        // Bug real 90800cdf: proof chegou e o autopay pagou em 355ms, sem
        // dar janela de revisão manual.
        if (order.status == 'awaiting_confirmation') {
          final proofTs = order.metadata?['receipt_submitted_at']
              ?? order.metadata?['proofReceivedAt']
              ?? order.metadata?['proofSentAt']
              ?? order.metadata?['completedAt'];
          if (proofTs == null) return false; // sem âncora de tempo → não paga
          try {
            final proofTime = DateTime.parse(proofTs.toString());
            // Mesma proteção contra clock skew de _checkAutoLiquidation:
            // relógio local adiantado >15min vs rede → usar tempo da rede.
            var now = DateTime.now();
            if (_lastNetworkTimeSec > 0) {
              final networkNow = DateTime.fromMillisecondsSinceEpoch(
                  _lastNetworkTimeSec * 1000);
              if (now.difference(networkNow) > const Duration(minutes: 15)) {
                now = networkNow;
              }
            }
            if (now.difference(proofTime) < const Duration(hours: 36)) {
              return false; // ainda dentro da janela de confirmação manual
            }
          } catch (_) {
            return false; // timestamp inválido → fail-closed, não paga
          }
        }
        // v622: REMOVIDO o corte de 48h que abandonava o provedor.
        // Antes: ordens > 48h eram marcadas 'reconciled/stale' e nunca mais
        // pagas → provedor ficava sem sats (ex: order 9f3986a6). A proteção
        // contra o bug da carol (retentar invoice EXPIRADO toda madrugada →
        // notificação "Pagamento falhou") agora é feita no onAutoPayLiquidation:
        // ele decodifica o invoice e PULA silenciosamente se estiver expirado,
        // sem tentar pagar. Assim a ordem permanece elegível e auto-cura assim
        // que o provedor republica um invoice fresco (renovação a cada 30min).
        return true;
      }).toList();
      
      if (unpaidLiquidated.isEmpty) {
        // Persistir as marcações stale acima (se houver) sem chamar pagamento
        await _saveOrders();
        return;
      }
      
      final agoraAutoPay = DateTime.now();
      // v1003: ordem que falhou espera antes de tentar de novo (1, 5, 15,
      // 30 min). Medido em 09/12 no iPhone: 4 ordens sem invoice do
      // provedor (eventos apagados dos relays) eram tentadas a cada ciclo,
      // ~8 s e 7 relays por ordem, o dia inteiro. As regras de quem pode ser
      // pago não mudam; só a frequência.
      final devidas = unpaidLiquidated.where((o) {
        final proxima = _autoPayProximaTentativa[o.id];
        return proxima == null || !agoraAutoPay.isBefore(proxima);
      }).toList();
      if (devidas.isEmpty) return;
      broLog('[AutoPay] ${devidas.length} de ${unpaidLiquidated.length} ordens liquidadas pendentes de pagamento');
      for (final order in devidas) {
        try {
          broLog('[AutoPay] Pagando ordem ${order.id.substring(0, 8)}...');
          final success = await onAutoPayLiquidation!(order.id, order);
          
          if (success) {
            _autoPayProximaTentativa.remove(order.id);
            _autoPayFalhasSeguidas.remove(order.id);
            // Marcar como paga localmente
            final index = _orders.indexWhere((o) => o.id == order.id);
            if (index != -1) {
              _orders[index] = _orders[index].copyWith(
                metadata: {
                  ...(_orders[index].metadata ?? {}),
                  'autoPaymentCompleted': true,
                  'autoPaymentAt': DateTime.now().toIso8601String(),
                },
              );
            }
            broLog('[AutoPay] ? Ordem ${order.id.substring(0, 8)} paga com sucesso');
          } else {
            final espera = _registrarFalhaDoAutoPay(order.id);
            broLog('[AutoPay] ?? Ordem ${order.id.substring(0, 8)} falhou no pagamento '
                '(próxima tentativa em ${espera.inMinutes} min)');
          }
        } catch (e) {
          _registrarFalhaDoAutoPay(order.id);
          broLog('[AutoPay] ? Erro ao pagar ${order.id.substring(0, 8)}: $e');
        }
      }
      
      await _saveOrders();
    } catch (e) {
      broLog('[AutoPay] Erro geral: $e');
    } finally {
      _isAutoPayingLiquidations = false;
    }
  }

  // v688: tenta o canal redundante do backend quando o billCode não chega
  // pelos relays (o comprador posta o blob NIP-44 no backend; o provedor
  // busca aqui). Throttle de 30s por ordem. Retorna true se achou.
  final Map<String, int> _billcodeFallbackTried = {};

  Future<bool> fetchBillcodeFallbackOnce(String orderId) async {
    // v712: perdedor de corrida NUNCA busca o código — nem pelo fallback
    // (o watchtower pode ter o blob endereçado a outro, mas se chegou aqui
    // por engano, não mostramos). A tela de detalhe já esconde a seção de
    // pagamento; isto é a segunda tranca.
    final order = getOrderById(orderId);
    if (order?.metadata?['lostRace'] == true) {
      broLog('🛡️ v712: fallback de billCode bloqueado — corrida perdida em ${orderId.substring(0, 8)}');
      return false;
    }
    final last = _billcodeFallbackTried[orderId] ?? 0;
    if (DateTime.now().millisecondsSinceEpoch - last < 30000) return false;
    _billcodeFallbackTried[orderId] = DateTime.now().millisecondsSinceEpoch;
    try {
      final res = await _nostrOrderService.fetchBillcodeFallback(orderId);
      if (res == null) return false;
      final idx = _orders.indexWhere((o) => o.id == orderId);
      if (idx == -1) return false;
      final meta = Map<String, dynamic>.from(_orders[idx].metadata ?? {});
      final existing = (meta['billCode'] as String?) ?? '';
      if (existing.isNotEmpty && existing != '[encrypted]') return true; // já tem
      final buyer = _orders[idx].userPubkey?.toLowerCase();
      final sender = res['senderPubkey']?.toLowerCase();
      final myPriv = nostrPrivateKey;
      final blob = res['blob'];
      if (buyer == null || buyer.isEmpty || buyer != sender ||
          myPriv == null || blob == null) {
        return false;
      }
      final plain = _nostrOrderService.decryptNip44(blob, myPriv, buyer);
      if (plain.isEmpty) return false;
      meta['billCode_nip44'] = blob;
      meta['billCode'] = plain;
      _orders[idx] = _orders[idx].copyWith(metadata: meta);
      await _saveOrders();
      notifyListeners();
      broLog('✅ v688: billCode via canal redundante (backend) p/ ${orderId.substring(0, 8)}');
      return true;
    } catch (e) {
      broLog('⚠️ v688 fetchBillcodeFallbackOnce: $e');
      return false;
    }
  }

  // v680: Auto-pagamento de COBRANÇAS DE MEDIAÇÃO do admin (resolução de bug
  // ou injustiça real em ordens concluídas — ex.: corrida entregou sats
  // indevidamente). NÃO é "chargeback" bancário: ninguém paga por fraude de
  // terceiros; é a plataforma corrigindo o que o nosso código errou.
  // O mediador abre o caso na tela de admin (invoice assinado pela chave admin
  // com #p=destinatário); aqui, no sync, o app do devedor encontra e paga
  // sozinho — ninguém precisa pedir nada a ninguém. A validação (assinatura
  // admin, valor, expiração, teto de sanidade) acontece no callback do
  // main.dart — reutilizado do reembolso de disputa.
  bool _isPayingMediationCharges = false;

  // v699: corrida perdida no SYNC (não só ao abrir a ordem) — se EU aceitei
  // mas NÃO sou o canônico (acceptedAt imutável, v679), a ordem nunca foi
  // minha. Sem isso, ela aparecia em "Minhas" como CONCLUÍDA quando o vencedor
  // concluía (caso real: Fábio, ordem feeb44a9, 03/11 — ele não pagou nada e a
  // ordem fantasma constava como concluída na lista dele).
  bool _markingLostRaces = false;

  /// v716: cura providerId gravado ERRADO antes da v714 (aceite tardio
  /// sobrescrevia). Se há comprovante na metadata, o provedor É o autor
  /// assinante do comprovante — regra v713/v714. Caso real 58ebf198:
  /// mostrava c4bc52b5 (iPhone da Carol, aceite tardio) mas quem pagou e
  /// comprovou foi 95a800b7.
  @visibleForTesting
  Future<void> debugHealProviderIdFromProofForV1008() =>
      _healProviderIdFromProof();

  Future<void> _healProviderIdFromProof() async {
    const terminal = {'completed', 'liquidated', 'cancelled'};
    final account = _currentUserPubkey;
    if (account == null || account.isEmpty) return;

    for (final order in List<Order>.of(_orders)) {
      if (terminal.contains(order.status) ||
          order.metadata?['billcode_locked'] == true) continue;
      if (order.status != 'awaiting_confirmation' &&
          order.metadata?['proofReceivedAt'] == null &&
          order.metadata?['proofImage_senderPubkey'] == null) continue;

      try {
        final proof = await _nostrOrderService.fetchProofFromRelay(order.id)
            .timeout(const Duration(seconds: 6));
        final sender = proof?['senderPubkey'];
        if (sender == null || sender.isEmpty || proof?['conflict'] != null ||
            sender == order.providerId) continue;

        final acceptance = await (apiGetCanonicoForTest ?? ApiService().get)(
                '/canonical/${Uri.encodeComponent(order.id)}')
            .timeout(const Duration(seconds: 6));
        if (acceptance?['known'] != true || acceptance?['canonical'] != sender) continue;

        // Sync or an account switch may have replaced the order during either lookup.
        if (_currentUserPubkey != account) return;
        final index = _orders.indexWhere((current) => identical(current, order));
        if (index < 0 || order.metadata?['billcode_locked'] == true) continue;
        final healed = order.copyWith(providerId: sender, metadata: {
          ...?order.metadata,
          'proofImage_senderPubkey': sender,
          'proofSenderHealedAt': DateTime.now().toIso8601String(),
        });
        _orders[index] = healed;
        _immediateNotify();
        await _saveOnlyUserOrders();
        if (_currentUserPubkey == account && healed.userPubkey == account &&
            _orders.any((current) => identical(current, healed))) {
          await _publishOrderToNostr(healed);
        }
      } catch (e) {
        broLog('Provider reconciliation deferred for ${order.id}: $e');
      }
    }
  }

  // v808: CURA pública do lostRace envenenado — o relay prova que EU sou o
  // canônico (accepts.first == meu pk, com accepts não-vazio e cobertura de
  // relay suficiente). Usada pela tela de detalhe quando o banner "Perdida"
  // conflita com a prova do relay. Sticky v712 preservado: sem prova
  // POSITIVA (accepts vazio / cobertura < 2), NÃO cura.
  Future<bool> cureLostRaceViaRelay(String orderId) async {
    if (_currentUserPubkey == null || _currentUserPubkey!.isEmpty) return false;
    final idx = _orders.indexWhere((o) => o.id == orderId);
    if (idx == -1) return false;
    if (_orders[idx].metadata?['lostRace'] != true) return false;
    final accepts = await _nostrOrderService.fetchAllAcceptsForOrder(orderId)
        .timeout(const Duration(seconds: 8), onTimeout: () => <String>[]);
    if (accepts.isEmpty) return false; // fail-open: sem dados, não cura
    if (_nostrOrderService.lastAcceptsRelayCoverage < 2) return false; // fetch parcial
    if (accepts.first != _currentUserPubkey) return false; // perdi de verdade
    final curedMeta = Map<String, dynamic>.from(_orders[idx].metadata ?? {});
    curedMeta.remove('lostRace');
    curedMeta.remove('lostRaceTo');
    curedMeta['raceWon'] = true;
    curedMeta['raceChecked'] = true;
    _orders[idx] = _orders[idx].copyWith(metadata: curedMeta);
    broLog('💊 [v808] lostRace CURADO por relay canônico (tela de detalhe) em ${orderId.substring(0, 8)}');
    await _saveOrders();
    notifyListeners();
    return true;
  }

  // v808: hook de teste — mesma lógica da cura pública.
  @visibleForTesting
  Future<bool> debugCureLostRaceViaAcceptsForV808(String orderId) =>
      cureLostRaceViaRelay(orderId);

  Future<void> _markLostRaces() async {
    if (_markingLostRaces) return;
    if (_currentUserPubkey == null || _currentUserPubkey!.isEmpty) return;
    _markingLostRaces = true;
    try {
      final candidates = _orders.where((o) =>
        o.providerId == _currentUserPubkey &&
        o.userPubkey != _currentUserPubkey &&
        (o.status == 'accepted' || o.status == 'awaiting_confirmation' || o.status == 'completed') &&
        // v808: ordens envenenadas com lostRace TAMBÉM são candidatas — é
        // justamente elas que a cura precisa re-checar contra o relay.
        (o.metadata?['raceChecked'] != true || o.metadata?['lostRace'] == true)).toList();
      for (final o in candidates.take(5)) {
        try {
          final accepts = await _nostrOrderService.fetchAllAcceptsForOrder(o.id)
              .timeout(const Duration(seconds: 8), onTimeout: () => <String>[]);
          if (accepts.isEmpty) continue; // fail-open: sem dados, não marca
          if (!accepts.contains(_currentUserPubkey)) continue; // nem aceitei — nada a marcar
          final idx = _orders.indexWhere((x) => x.id == o.id);
          if (idx == -1) continue;
          if (accepts.first != _currentUserPubkey) {
            _orders[idx] = _orders[idx].copyWith(metadata: {
              ...(_orders[idx].metadata ?? {}),
              'lostRace': true,
              'lostRaceTo': accepts.first,
            });
            broLog('🏁 v699: corrida PERDIDA em ${o.id.substring(0, 8)} (canônico=${accepts.first.substring(0, 8)}) — sai das Minhas');
          } else if (_orders[idx].metadata?['lostRace'] == true) {
            // v808: CURA — o relay prova que EU sou o canônico (accepts.first
            // == meu pk, com accepts não-vazio). Desmente a marca v712 sticky
            // envenenada antes do v807 (3f49da19): remove lostRace e destrava
            // billcode/comprovante do vencedor real.
            final curedMeta = Map<String, dynamic>.from(_orders[idx].metadata ?? {});
            curedMeta.remove('lostRace');
            curedMeta.remove('lostRaceTo');
            curedMeta['raceWon'] = true;
            curedMeta['raceChecked'] = true;
            _orders[idx] = _orders[idx].copyWith(metadata: curedMeta);
            broLog('💊 [v808] lostRace CURADO por relay canônico (accepts.first==meu pk) em ${o.id.substring(0, 8)}');
          } else {
            _orders[idx] = _orders[idx].copyWith(metadata: {
              ...(_orders[idx].metadata ?? {}),
              'raceChecked': true,
            });
          }
        } catch (_) {}
      }
      if (candidates.isNotEmpty) {
        await _saveOrders();
        notifyListeners();
      }
    } finally {
      _markingLostRaces = false;
    }
  }

  // v709: cobrança de mediação não paga — trava criação de ordens + aviso
  bool _hasUnpaidMediationCharge = false;
  int _unpaidMediationSats = 0;
  bool get hasUnpaidMediationCharge => _hasUnpaidMediationCharge;
  int get unpaidMediationSats => _unpaidMediationSats;

  Future<void> _autoPayMediationCharges() async {
    if (onAutoPayDisputeReimbursement == null) return;
    if (_isPayingMediationCharges) return;
    if (_currentUserPubkey == null || _currentUserPubkey!.isEmpty) return;
    _isPayingMediationCharges = true;
    try {
      final charges = await _nostrOrderService.fetchMyMediationCharges(_currentUserPubkey!);
      var unpaidSats = 0;
      for (final cb in charges) {
        final orderId = cb['orderId'] as String;
        final order = getOrderById(orderId);
        if (order == null) continue; // não tenho essa ordem — ignora
        final meta = order.metadata ?? const {};
        // v682: checa também a flag antiga (adminChargebackPaid) por segurança
        if (meta['mediationChargePaid'] == true || meta['adminChargebackPaid'] == true) continue;
        broLog('[Mediacao] Cobrança de mediação p/ ordem ${orderId.substring(0, 8)} (${cb['amountSats']} sats) — pagando...');
        final ok = await onAutoPayDisputeReimbursement!(orderId, order);
        if (ok) {
          final idx = _orders.indexWhere((o) => o.id == orderId);
          if (idx != -1) {
            _orders[idx] = _orders[idx].copyWith(metadata: {
              ...(_orders[idx].metadata ?? {}),
              'mediationChargePaid': true,
              'mediationChargePaidAt': DateTime.now().toIso8601String(),
            });
            await _saveOrders();
          }
          broLog('[Mediacao] ✅ Cobrança da ordem ${orderId.substring(0, 8)} paga');
          // v709: recibo NO RELAY — o pagamento vira auditável sem precisar
          // olhar a carteira da admin (era invisível: Lightning não passa
          // pelo Nostr; a confirmação dependia de checagem manual).
          final pk = _nostrService.privateKey;
          final adminPk = cb['adminPubkey']?.toString() ?? '';
          if (pk != null && pk.isNotEmpty && adminPk.isNotEmpty) {
            _nostrOrderService.publishMediationChargePaid(
              privateKey: pk,
              orderId: orderId,
              adminPubkey: adminPk,
              amountSats: (cb['amountSats'] as num?)?.toInt() ?? 0,
            ).then((ok2) => broLog('[Mediacao] recibo publicado nos relays: $ok2'));
          }
        } else {
          // v709: falha NÃO é mais silenciosa — marca dívida pendente (trava
          // createOrder + aviso na home até quitar).
          unpaidSats += (cb['amountSats'] as num?)?.toInt() ?? 0;
          broLog('[Mediacao] ⚠️ FALHA ao pagar cobrança da ordem ${orderId.substring(0, 8)} — marcando dívida pendente');
        }
      }
      final hadFlag = _hasUnpaidMediationCharge;
      _hasUnpaidMediationCharge = unpaidSats > 0;
      _unpaidMediationSats = unpaidSats;
      if (_hasUnpaidMediationCharge != hadFlag) _immediateNotify();
    } catch (e) {
      broLog('[Mediacao] Erro geral: $e');
    } finally {
      _isPayingMediationCharges = false;
    }
  }

  // Auto-pagamento EM BACKGROUND do reembolso de disputa resolvida a favor do
  // provedor. Roda no sync (não depende do comprador abrir a tela da ordem).
  //
  // SEGURANÇA: só paga invoice publicado pelo ADMIN. fetchDisputeResolution e
  // fetchAdminReimbursementInvoice verificam a assinatura do evento e exigem
  // pubkey == AppConfig.adminPubkey, então ninguém além do admin consegue
  // redirecionar o invoice de uma ordem (completada ou não). O callback em
  // main.dart ainda valida valor > 0, não-expirado e um teto de sanidade.
  bool _isAutoPayingDisputes = false;

  Future<void> _autoPayDisputeReimbursements() async {
    if (onAutoPayDisputeReimbursement == null) return;
    if (_isAutoPayingDisputes) return;
    if (_currentUserPubkey == null || _currentUserPubkey!.isEmpty) return;

    _isAutoPayingDisputes = true;
    try {
      // Candidatas: ordens onde EU sou o comprador, ainda não reembolsadas, e
      // que passaram por disputa. Filtro barato por flags locais; a confirmação
      // (resolved_provider, assinada pelo admin) é feita via Nostr abaixo.
      final candidates = _orders.where((order) {
        if (order.userPubkey != _currentUserPubkey) return false;
        final providerId = order.providerId ?? order.metadata?['providerId'] ?? order.metadata?['provider_id'] ?? '';
        if (providerId.toString().isEmpty) return false;
        if (providerId == _currentUserPubkey) return false;
        final meta = order.metadata ?? const {};
        // Não cobrar retroativamente ao redescobrir uma disputa encerrada.
        if (meta['disputeProviderPaid'] == true) return false;
        // v720: NÃO depender da marca local de disputa — o app do comprador
        // pode nunca ter ficado sabendo dela (caso REAL 4f486f3d: disputa
        // publicada via kind1, app antigo não sincronizou o canal novo, a
        // resolução resolved_provider ficou SEM EFEITO e o provedor que pagou
        // o Pix de R$10 nunca recebeu — descoberto 06/11 via email dele).
        // Qualquer ordem minha, não-terminal, recente e com provedor pode ter
        // resolução publicada — fetchDisputeResolution responde rápido se não.
        const terminal = ['completed', 'liquidated', 'cancelled'];
        if (terminal.contains(order.status)) return false;
        if (DateTime.now().difference(order.createdAt).inDays > 30) return false;
        return true;
      }).toList();

      if (candidates.isEmpty) return;

      broLog('[DisputeAutoPay] ${candidates.length} ordem(ns) disputada(s) candidata(s) a reembolso');

      for (final order in candidates) {
        try {
          // Confirmar via Nostr (assinatura + pubkey==admin já validados dentro)
          final resolution = await _nostrOrderService.fetchDisputeResolution(order.id);
          if (resolution == null) continue;
          if (resolution['resolution'] != 'resolved_provider') {
            // Resolvida a favor do comprador → nada a pagar.
            continue;
          }

          // v678: a taxa da plataforma (2%, paga pelo comprador) TAMBÉM é
          // devida quando a disputa resolve a favor do provedor. Antes ela só
          // saía no fluxo de confirmação manual da tela — ordens resolvidas
          // via disputa NUNCA pagavam (caso real: ordem 7ca88f64, resolvida
          // 22/out, taxa nunca entrou na carteira da plataforma). Guarda
          // isFeePaid impede duplicidade.
          if (!PlatformFeeService.isFeePaid(order.id)) {
            try {
              await requestOrderPlatformFee(order);
            } catch (e) {
              broLog('[DisputeAutoPay] erro ao pagar taxa: $e');
            }
          }
          broLog('[DisputeAutoPay] Ordem ${order.id.substring(0, 8)} resolvida p/ provedor — pagando reembolso ao admin...');
          final success = await onAutoPayDisputeReimbursement!(order.id, order);
          if (success) {
            final index = _orders.indexWhere((o) => o.id == order.id);
            if (index != -1) {
              _orders[index] = _orders[index].copyWith(
                metadata: {
                  ...(_orders[index].metadata ?? {}),
                  'disputeProviderPaid': true,
                  'disputeProviderPaidAt': DateTime.now().toIso8601String(),
                  'wasDisputed': true,
                },
              );
            }
            broLog('[DisputeAutoPay] ✅ Reembolso da ordem ${order.id.substring(0, 8)} pago');
          } else {
            broLog('[DisputeAutoPay] ⏳ Reembolso da ordem ${order.id.substring(0, 8)} não concluído (tentará no próximo sync)');
          }
        } catch (e) {
          broLog('[DisputeAutoPay] Erro na ordem ${order.id.substring(0, 8)}: $e');
        }
      }
      await _saveOrders();
    } catch (e) {
      broLog('[DisputeAutoPay] Erro geral: $e');
    } finally {
      _isAutoPayingDisputes = false;
    }
  }

  // v801: autopay do VENCEDOR pós-resolução (regra da dona: sem botão).
  bool _isAutoPayingDisputeWinners = false;

  /// Varre ordens onde EU sou o comprador, a disputa foi resolvida a favor do
  /// provedor (resolved_provider) e o pagamento ainda não saiu — e paga a
  /// invoice do provedor SOZINHA no sync. Idempotente: ProviderPaymentGuard
  /// (v634) + disputeProviderPaid no metadata + AlreadyExists = sucesso.
  /// O botão "Pagar provedor" na tela vira redundância, não o caminho.
  Future<void> _autoPayDisputeWinners() async {
    if (onAutoPayDisputeWinner == null) return;
    if (_isAutoPayingDisputeWinners) return;
    if (_currentUserPubkey == null || _currentUserPubkey!.isEmpty) return;

    _isAutoPayingDisputeWinners = true;
    try {
      // Candidatas: minhas, com flag disputePaymentPending (setada quando a
      // resolução resolved_provider é aplicada — v444 sync, L5346/L5489) e
      // ainda não pagas. O fetchDisputeResolution dentro do callback revalida
      // a resolução assinada pelo admin (fail-closed).
      final candidates = _orders.where((order) {
        if (order.userPubkey != _currentUserPubkey) return false;
        final meta = order.metadata ?? const {};
        if (meta['disputePaymentPending'] != true) return false;
        if (meta['disputeProviderPaid'] == true) return false;
        if (order.status != 'completed') return false;
        return true;
      }).toList();

      if (candidates.isEmpty) return;

      broLog('[WinnerAutoPay] ${candidates.length} ordem(ns) com pagamento pós-resolução pendente');

      for (final order in candidates) {
        try {
          final success = await onAutoPayDisputeWinner!(order.id, order);
          final index = _orders.indexWhere((o) => o.id == order.id);
          if (success) {
            if (index != -1) {
              _orders[index] = _orders[index].copyWith(
                metadata: {
                  ...(_orders[index].metadata ?? {}),
                  'disputeProviderPaid': true,
                  'disputeProviderPaidAt': DateTime.now().toIso8601String(),
                  'disputePaymentPending': false,
                },
              );
            }
            broLog('[WinnerAutoPay] ✅ Provedor da ordem ${order.id.substring(0, 8)} pago (pós-resolução)');
          } else {
            broLog('[WinnerAutoPay] ⏳ Ordem ${order.id.substring(0, 8)} não concluída (tentará no próximo sync)');
          }
        } catch (e) {
          broLog('[WinnerAutoPay] Erro na ordem ${order.id.substring(0, 8)}: $e');
        }
      }
      await _saveOrders();
    } catch (e) {
      broLog('[WinnerAutoPay] Erro geral: $e');
    } finally {
      _isAutoPayingDisputeWinners = false;
    }
  }

  /// v820f: candidatas à reconciliação de pagamento ao provedor — 'completed'
  /// minhas, sem marca de pagamento, dentro da janela de 5 dias (mesmo padrão
  /// v622 das taxas: limita dupla cobrança se o tracking local se perdeu numa
  /// reinstalação), fora do cooldown de 10min entre tentativas. Extraído p/ teste.
  List<Order> _computeReconcilePayCandidates() {
    final now = DateTime.now();
    return _orders.where((order) {
      if (order.status != 'completed') return false;
      if (order.userPubkey != _currentUserPubkey) return false;
      final meta = order.metadata ?? const <String, dynamic>{};

      // v976: SEM janela de tempo e SEM descarte por `providerPaidAt`.
      //
      // O bug do v968 gravava `providerPaidAt` com o pagamento ainda em
      // `pending` ? o provedor nao recebia e a ordem ficava presa para sempre

      // criei, a cada sync, e a decisao sai de `decidirPagamentoDoProvedor`.
      //
      // `providerPaidVerifiedAt` evita reconsultar o que ja foi provado.
      if (meta['providerPaidVerifiedAt'] != null) return false;

      // Resolvidas por disputa tem pagadores proprios (winner/reimbursement).
      if (meta['wasDisputed'] == true) return false;

      // Cooldown de 10 min entre tentativas (nao martelar a carteira/relays).
      // v1003: 6 h quando ESTE aparelho nunca tentou pagar a ordem. Sem
      // tentativa local a decisão (v977) só pode ser "jaPago" ou "esperar" —
      // nunca paga — e cada verificação lista o histórico INTEIRO da
      // carteira. Medido em 09/12 no iPhone: 36 ordens antigas reverificadas
      // a cada 10 min, todas "esperar" (3 listagens a cada ~50 s).
      final lastStr = meta['reconcilePaymentLastAttempt']?.toString();
      if (lastStr != null) {
        final last = DateTime.tryParse(lastStr);
        final semTentativaLocal =
            (ProviderPaymentGuard.attemptHashFor(order.id) ?? '').isEmpty;
        final espera = semTentativaLocal
            ? const Duration(hours: 6)
            : const Duration(minutes: 10);
        if (last != null && now.difference(last) < espera) return false;
      }
      return true;
    }).toList();
  }

  /// v977: liga a regra no app. Le o historico da carteira, a preimage do
  /// relay e o registro local de tentativa, e devolve a decisao.
  ///
  /// ## Por que existe
  ///
  /// O v976 criou `decidirPagamentoDoProvedor` mas NUNCA a chamou ? o handler
  /// do ReconcilePay continuava usando `verifySettledProviderPayment`, sem
  /// conferir preimage e sem trava. Os 12 testes verificavam uma funcao que o
  /// app nao executava.
  ///
  /// Aqui a ligacao fica num metodo testavel (nao num closure do main.dart).
  Future<DecisaoPagamentoProvedor> decidirPagamentoProvedorParaOrdem({
    required String orderId,
    required Order order,
    required Future<List<Map<String, dynamic>>> Function() consultarHistorico,
    required Future<bool> Function() preimageNoRelay,
  }) async {
    // 1. Preimage no relay.
    var preimageValida = false;
    try {
      preimageValida = await preimageNoRelay();
    } catch (_) {
      preimageValida = false;
    }

    // 2. Historico da carteira.
    List<Map<String, dynamic>> historico = const [];
    var historicoOk = false;
    try {
      historico = await consultarHistorico();
      historicoOk = true;
    } catch (_) {
      historicoOk = false;
    }

    // 3. Registro local de tentativa (a trava).
    final tentativaLocal = ProviderPaymentGuard.attemptHashFor(orderId);

    return decidirPagamentoDoProvedor(
      historico: historico,
      orderId: orderId,
      preimageValida: preimageValida,
      historicoOk: historicoOk,
      tentativaLocalHash: tentativaLocal,
      tentativasLocais: ProviderPaymentGuard.attemptHashesFor(orderId),
      bloquearReenvio: ProviderPaymentGuard.hasIncompleteHistory(orderId) ||
          ProviderPaymentGuard.isPaid(orderId),
    );
  }

  /// Uma cobrança renovada não é uma nova obrigação. A ausência de uma
  /// tentativa no histórico não é evidência de falha. A descrição curta pode
  /// impedir um reenvio, mas sozinha não identifica uma ordem para dar baixa.
  static DecisaoPagamentoProvedor decidirPagamentoDoProvedor({
    required List<Map<String, dynamic>> historico,
    required String orderId,
    required bool preimageValida,
    required bool historicoOk,
    required String? tentativaLocalHash,
    Iterable<String> tentativasLocais = const [],
    bool bloquearReenvio = false,
    String? hashInvoiceAtual,
    bool permitirPrimeiroEnvio = false,
  }) {
    if (preimageValida) return DecisaoPagamentoProvedor.jaPago;
    if (!historicoOk || orderId.trim().isEmpty) {
      return DecisaoPagamentoProvedor.esperar;
    }

    final tentativas = {
      ...tentativasLocais,
      if (tentativaLocalHash != null) tentativaLocalHash,
    }.map((h) => h.trim().toLowerCase()).where((h) => h.isNotEmpty).toSet();
    final atual = hashInvoiceAtual?.trim().toLowerCase() ?? '';
    final shortId = orderId.length > 8 ? orderId.substring(0, 8) : orderId;
    final falhas = <String>{};
    var incerto = bloquearReenvio;
    for (final p in historico) {
      final hash = p['paymentHash']?.toString().trim().toLowerCase() ?? '';
      final vinculado = hash.isNotEmpty &&
          (tentativas.contains(hash) || hash == atual);
      if (p['type'] != 'sent') {
        if (vinculado) incerto = true;
        continue;
      }
      if (!vinculado &&
          !(p['description']?.toString() ?? '').contains(shortId)) {
        continue;
      }
      final st = (p['status']?.toString().trim().toLowerCase() ?? '')
          .replaceFirst(RegExp(r'^paymentstatus\.'), '');
      final pre = p['preimage']?.toString().trim() ?? '';
      if ((p['error']?.toString() ?? '').isNotEmpty ||
          p['pending'] == true || p['mayStillSucceed'] == true) {
        incerto = true;
      } else if (vinculado && (st == 'completed' || st == 'complete') &&
          PaymentProof.verifyPreimage(preimageHex: pre, paymentHashHex: hash)) {
        return DecisaoPagamentoProvedor.jaPago;
      } else if (st == 'failed' && pre.isEmpty && p['paid'] != true) {
        if (vinculado) falhas.add(hash);
      } else {
        // Pendente, status desconhecido, descrição ambígua ou prova ausente.
        // Continuar: uma tentativa mais antiga pode trazer a prova válida.
        incerto = true;
      }
    }

    if (incerto || !falhas.containsAll(tentativas) ||
        (tentativas.isEmpty && !(permitirPrimeiroEnvio && atual.isNotEmpty))) {
      return DecisaoPagamentoProvedor.esperar;
    }
    return DecisaoPagamentoProvedor.pagarDeNovo;
  }

  @visibleForTesting
  List<String> debugComputeReconcilePayCandidatesForV820f() =>
      _computeReconcilePayCandidates().map((o) => o.id).toList();

  /// v820f: reconciliação de pagamento ao provedor em ordens CONCLUÍDAS.
  /// A regra que a dona pediu: completou mas NÃO há evidência de envio
  /// liquidado na carteira → o pagamento acontece aqui, com as mesmas travas
  /// dos outros autopays (invoice de quem PROVOU — v723, teto de valor,
  /// anti double-pay com evidência — v820e). Máx 3 por passe.
  bool _isReconcilingCompletedUnpaid = false;
  Future<void> _reconcileCompletedUnpaidOrders() async {
    if (onReconcileProviderPayment == null) return;
    if (_isReconcilingCompletedUnpaid) return;
    if (_currentUserPubkey == null || _currentUserPubkey!.isEmpty) return;

    _isReconcilingCompletedUnpaid = true;
    try {
      final candidates = _computeReconcilePayCandidates();
      // v976: diagnostico ? sem isso nao da para saber se a reconciliacao
      // rodou e nao achou candidata, ou se nunca rodou.
      broLog('[ReconcilePay] rodou: ${candidates.length} candidata(s) '
          'de ${_orders.where((o) => o.status == 'completed').length} '
          'ordem(ns) completed');
      if (candidates.isEmpty) return;
      final batch = candidates.take(3).toList();
      final now = DateTime.now();
      broLog('[ReconcilePay] ${batch.length} ordem(ns) completed a verificar pagamento (${candidates.length} candidatas)');

      for (final order in batch) {
        final idx = _orders.indexWhere((o) => o.id == order.id);
        if (idx != -1) {
          _orders[idx] = _orders[idx].copyWith(metadata: {
            ...?_orders[idx].metadata,
            'reconcilePaymentLastAttempt': now.toIso8601String(),
          });
        }
        try {
          final success = await onReconcileProviderPayment!(order.id, order);
          if (success) {
            final i2 = _orders.indexWhere((o) => o.id == order.id);
            if (i2 != -1) {
              _orders[i2] = _orders[i2].copyWith(metadata: {
                ...?_orders[i2].metadata,
                'providerPaidAt': now.toIso8601String(),
                'providerPaidVia': 'v820f_reconcile',
              });
            }
            broLog('[ReconcilePay] ✅ ${order.id.substring(0, 8)} paga/confirmada na reconciliação');
          } else {
            broLog('[ReconcilePay] ⏳ ${order.id.substring(0, 8)} não concluída (tenta no próximo ciclo)');
          }
        } catch (e) {
          broLog('[ReconcilePay] erro na ordem ${order.id.substring(0, 8)}: $e');
        }
      }
      await _saveOrders();
    } catch (e) {
      broLog('[ReconcilePay] erro geral: $e');
    } finally {
      _isReconcilingCompletedUnpaid = false;
    }
  }

  // v622: Reconciliação de taxa da plataforma.
  bool _isReconcilingFees = false;

  /// v991: quando a ordem foi concluída, para a janela do FeeReconcile.
  /// `updatedAt` não entra: muda a cada republicação e trazia ordem antiga
  /// de volta para a janela de 5 dias.
  static DateTime referenciaDaTaxa(Order order) {
    var referencia = order.completedAt ?? order.createdAt;
    for (final chave in const ['completedAt', 'autoPaymentAt']) {
      final data = DateTime.tryParse(order.metadata?[chave]?.toString() ?? '');
      if (data != null) {
        referencia = data;
        break;
      }
    }
    // v992: carimbo "agora" gravado ao redescobrir pagamento antigo não rejuvenesce a ordem.
    final limite = order.createdAt.add(const Duration(days: 7));
    return referencia.isAfter(limite) ? limite : referencia;
  }

  /// Recuperar a confirmação de uma taxa não é iniciar outra cobrança.
  /// Sem prova por ordem, o estado permanece desconhecido. A primeira
  /// tentativa continua na finalização, nunca na leitura do histórico.
  Future<void> _reconcilePlatformFees() async {
    final owner = _currentUserPubkey;
    if (_disposed || _isReconcilingFees || owner == null || owner.isEmpty ||
        AppConfig.platformLightningAddress.isEmpty ||
        !PlatformFeeService.hasWalletHistoryFetcher) return;
    final epoch = _receiptSessionEpoch;
    _isReconcilingFees = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_disposed || _receiptSessionEpoch != epoch || _currentUserPubkey != owner) return;
      final now = DateTime.now();
      Map<String, String> candidates(Set<String> claims) {
        final byRef = <String, String>{};
        final duplicates = <String>{};
        final ids = <String>{};
        final repeatedIds = <String>{};
        for (final order in _orders) {
          if (order.userPubkey != owner || order.id.isEmpty) continue;
          if (!ids.add(order.id)) repeatedIds.add(order.id);
          // Somente o identificador financeiro, nunca a associação da UI.
          final raw = order.metadata?['feePaymentHash'];
          final remote = Order.validReceiptLink(raw)?.toLowerCase();
          final local = PlatformFeeService.pendingPrimaryReference(prefs, owner, order.id);
          if (local != null && raw != null && local != remote) {
            // Não escolher entre versões conflitantes nem reutilizar as
            // referências dessas versões para confirmar outra ordem.
            final invalid = {local, if (remote != null) remote};
            claims.addAll(invalid);
            duplicates.addAll(invalid);
            continue;
          }
          final ref = remote ?? local;
          if (ref == null) continue;
          if (!claims.add(ref)) duplicates.add(ref);
          final provider = order.providerId ?? order.metadata?['providerId'] ??
              order.metadata?['provider_id'] ?? '';
          if (provider.toString().isEmpty || provider == owner) continue;
          if (order.status != 'completed' && !(order.status == 'liquidated' &&
              order.metadata?['autoPaymentCompleted'] == true)) continue;
          if (PlatformFeeService.isFeePaid(order.id) ||
              PlatformFeeService.isLegacyTestOrder(order.id) ||
              now.difference(referenciaDaTaxa(order)) > const Duration(days: 5)) continue;
          byRef[ref] = order.id;
        }
        byRef.removeWhere((ref, id) => duplicates.contains(ref) || repeatedIds.contains(id));
        return byRef;
      }
      // Mesmo a ordem já baixada pode reivindicar outro identificador da
      // mesma saída (hash e id nativo). Não oferecê-la a uma segunda ordem.
      final claims = <String>{};
      final before = candidates(claims);
      if (before.isEmpty) return;
      final settled = await PlatformFeeService.settledFeeReferences(claims);
      if (settled.isEmpty || _disposed || _receiptSessionEpoch != epoch ||
          _currentUserPubkey != owner) return;
      final currentClaims = <String>{};
      final current = candidates(currentClaims);
      if (currentClaims.length != claims.length || !claims.containsAll(currentClaims)) return;
      await PlatformFeeService.rememberConfirmedFees([
        for (final ref in settled)
          if (before.containsKey(ref) && before[ref] == current[ref]) before[ref]!,
      ]);
    } catch (_) {
      // Sem transação confirmada nesta leitura; nada a cobrar.
    } finally {
      _isReconcilingFees = false;
    }
  }

  @visibleForTesting
  Future<void> debugReconcileFeesForTest() => _reconcilePlatformFees();

  /// v133: Renova invoices para ordens liquidadas onde EU sou o PROVEDOR
  /// Gera nova invoice e publica no Nostr para o usu�rio poder pagar
  bool _isRenewingInvoices = false;

  Future<void> _renewInvoicesForLiquidatedAsProvider() async {
    if (onGenerateProviderInvoice == null) return;
    if (_isRenewingInvoices) return;
    if (_currentUserPubkey == null || _currentUserPubkey!.isEmpty) return;

    _isRenewingInvoices = true;

    try {
      // v447: Also renew invoices for 'awaiting_confirmation' orders where invoice is likely expired (>2h old)
      final unpaidAsProvider = _orders.where((order) {
        if (order.status != 'liquidated' && order.status != 'awaiting_confirmation') return false;
        final providerId = order.providerId ?? order.metadata?['providerId'] ?? order.metadata?['provider_id'] ?? '';
        if (providerId != _currentUserPubkey) return false;
        // v820d: perdedor de corrida NÃO renova invoice — o refresh do
        // perdedor é ruído venenoso na frente do comprador (caso 98bc3e84,
        // 17/11: perdedor republicou invoice 1h40 após perder a corrida).
        if (order.metadata?['lostRace'] == true) return false;
        // v517: Allow re-refresh every 30min instead of 2h. If the first refreshed
        // invoice also fails (buyer kept timing out), next sync will publish a new one.
        final refreshedAtStr = order.metadata?['invoiceRefreshedAt']?.toString();
        if (refreshedAtStr != null) {
          try {
            final refreshedAt = DateTime.parse(refreshedAtStr);
            if (DateTime.now().difference(refreshedAt).inMinutes < 30) return false;
          } catch (_) {}
        }
        if (order.metadata?['providerPaymentReceived'] == true) return false;
        if (order.metadata?['autoPaymentCompleted'] == true) return false;
        // v517: Refresh much faster (30min) and fall back to proofSentAt/createdAt
        // when completedAt is missing (older local orders that predate v517 fix).
        if (order.status == 'awaiting_confirmation') {
          final completedAtStr = order.metadata?['completedAt']?.toString()
              ?? order.metadata?['proofSentAt']?.toString()
              ?? order.createdAt.toIso8601String();
          try {
            final completedTime = DateTime.parse(completedAtStr);
            if (DateTime.now().difference(completedTime).inMinutes < 30) return false;
          } catch (_) { return false; }
        }
        return true;
      }).toList();

      if (unpaidAsProvider.isEmpty) return;

      broLog('[InvoiceRefresh] ${unpaidAsProvider.length} ordens precisam de invoice refresh');

      final privateKey = _nostrService.privateKey;
      if (privateKey == null) return;

      for (final order in unpaidAsProvider) {
        try {
          final baseSats = (order.btcAmount * 100000000).round();
          if (baseSats <= 0) continue;
          // v449: Include 3% provider fee in invoice
          final providerFeeSats = (baseSats * AppConfig.providerFeePercent).round();
          final amountSats = baseSats + (providerFeeSats < 1 && baseSats > 0 ? 1 : providerFeeSats);

          broLog('[InvoiceRefresh] Gerando invoice de $amountSats sats ($baseSats base + $providerFeeSats fee) para ${order.id.substring(0, 8)}...');
          final invoice = await onGenerateProviderInvoice!(amountSats, order.id);
          if (invoice == null || invoice.isEmpty) {
            broLog('[InvoiceRefresh] ?? Falha ao gerar invoice para ${order.id.substring(0, 8)}');
            continue;
          }

          final success = await _nostrOrderService.publishInvoiceRefresh(
            orderId: order.id,
            providerPrivateKey: privateKey,
            providerInvoice: invoice,
            orderUserPubkey: order.userPubkey ?? '',
          );

          if (success) {
            final index = _orders.indexWhere((o) => o.id == order.id);
            if (index != -1) {
              _orders[index] = _orders[index].copyWith(
                metadata: {
                  ...(_orders[index].metadata ?? {}),
                  'providerInvoice': invoice,
                  'invoiceRefreshed': true,
                  'invoiceRefreshedAt': DateTime.now().toIso8601String(),
                },
              );
            }
            broLog('[InvoiceRefresh] ? Invoice refreshed para ${order.id.substring(0, 8)}');
            // v622: "cutução" — acordar o app do comprador para pagar o invoice
            // fresco AGORA, em vez de esperar o próximo poll (15min). O push
            // order_update (silencioso) dispara sync → _autoPayLiquidatedOrders
            // no lado dele. Sem notificação visível (seria spam a cada 30min).
            final buyerPubkey = order.userPubkey ?? '';
            if (buyerPubkey.isNotEmpty && buyerPubkey != _currentUserPubkey) {
              _apiService.notifyUser(
                targetPubkey: buyerPubkey,
                type: 'order_update',
                subtype: 'autopay_nudge',
                orderId: order.id,
              ).then((ok) {
                broLog('[InvoiceRefresh] Cutução p/ comprador ${buyerPubkey.substring(0, 8)}: ${ok ? "enviado" : "falhou"}');
              }).catchError((_) => null);
            }
          }
        } catch (e) {
          broLog('[InvoiceRefresh] ⚠️ Erro para ${order.id.substring(0, 8)}: $e');
        }
      }

      await _saveOrders();
    } catch (e) {
      broLog('[InvoiceRefresh] Erro geral: $e');
    } finally {
      _isRenewingInvoices = false;
    }
  }

  Future<Map<String, dynamic>?> validateBoleto(String code) async {
    _isLoading = true;
    _error = null;
    _immediateNotify();

    try {
      final result = await _apiService.validateBoleto(code);
      return result;
    } catch (e) {
      _error = e.toString();
      return null;
    } finally {
      _isLoading = false;
      _immediateNotify();
    }
  }

  // Decodificar PIX
  Future<Map<String, dynamic>?> decodePix(String code) async {
    _isLoading = true;
    _error = null;
    _immediateNotify();

    try {
      final result = await _apiService.decodePix(code);
      return result;
    } catch (e) {
      _error = e.toString();
      return null;
    } finally {
      _isLoading = false;
      _immediateNotify();
    }
  }

  // Converter pre�?§o
  Future<Map<String, dynamic>?> convertPrice(double amount) async {
    try {
      final result = await _apiService.convertPrice(amount: amount);
      return result;
    } catch (e) {
      _error = e.toString();
      return null;
    }
  }

  // Refresh
  Future<void> refresh() async {
    await fetchOrders();
  }

  // Get order by ID (retorna Order object)
  Order? getOrderById(String orderId) {
    try {
      return _orders.firstWhere(
        (o) => o.id == orderId,
        orElse: () => throw Exception('Ordem n�?£o encontrada'),
      );
    } catch (e) {
      return null;
    }
  }

  /// Ordem para a tela do provedor (ex.: toque no aviso com a lista vazia).
  /// Memória primeiro; senão snapshot HTTP e relay AO MESMO TEMPO, vale o
  /// primeiro que achar. [getOrder] só pergunta ao relay e espera o mais lento.
  Future<Map<String, dynamic>?> getOrderForProvider(String orderId) async {
    Map<String, dynamic>? inMemory() {
      for (final o in [..._orders, ..._availableOrdersForProvider]) {
        if (o.id == orderId) return o.toJson();
      }
      return null;
    }

    final cached = inMemory();
    if (cached != null) return cached;

    final found = Completer<Map<String, dynamic>?>();
    void offer(Map<String, dynamic>? order) {
      if (order != null && !found.isCompleted) found.complete(order);
    }

    unawaited(Future.wait([
      publishAvailableSnapshot().then((_) => offer(inMemory())),
      getOrder(orderId).then(offer),
    ]).then((_) {
      if (!found.isCompleted) found.complete(null);
    }));
    return found.future;
  }

  // Get order (alias para fetchOrder)
  Future<Map<String, dynamic>?> getOrder(String orderId) async {
    try {
      
      // Primeiro, tentar encontrar na lista em mem�?³ria (mais r�?¡pido)
      final localOrder = _orders.cast<Order?>().firstWhere(
        (o) => o?.id == orderId,
        orElse: () => null,
      );
      
      if (localOrder != null) {
        broLog('ðŸ�?� getOrder($orderId): encontrado em _orders (status=${localOrder.status})');
        return localOrder.toJson();
      }
      
      // Tamb�?©m verificar nas ordens dispon�?­veis para provider
      final availableOrder = _availableOrdersForProvider.cast<Order?>().firstWhere(
        (o) => o?.id == orderId,
        orElse: () => null,
      );
      
      if (availableOrder != null) {
        broLog('ðŸ�?� getOrder($orderId): encontrado em _availableOrdersForProvider (status=${availableOrder.status})');
        return availableOrder.toJson();
      }
      
      // Tentar buscar do Nostr (mais confi�?¡vel que backend)
      broLog('ðŸ�?� getOrder($orderId): n�?£o encontrado localmente, buscando no Nostr...');
      try {
        final nostrOrder = await _nostrOrderService.fetchOrderFromNostr(orderId).timeout(
          const Duration(seconds: 10),
          onTimeout: () {
            broLog('â±ï¸ getOrder: timeout ao buscar do Nostr');
            return null;
          },
        );
        if (nostrOrder != null) {
          broLog('â�?�?� getOrder($orderId): encontrado no Nostr');
          return nostrOrder;
        }
      } catch (e) {
        broLog('âš ï¸ getOrder: erro ao buscar do Nostr: $e');
      }
      
      // NOTA: Backend API em http://10.0.2.2:3002 s�?³ funciona no emulator
      // Em dispositivo real, n�?£o tentar â�?��?� causaria timeout desnecess�?¡rio
      broLog('âš ï¸ getOrder($orderId): n�?£o encontrado em nenhum lugar');
      return null;
    } catch (e) {
      _error = e.toString();
      return null;
    }
  }

  // Update order (alias para updateOrderStatus)
  Future<bool> updateOrder(String orderId, {required String status, Map<String, dynamic>? metadata}) async {
    return await updateOrderStatus(
      orderId: orderId,
      status: status,
      metadata: metadata,
    );
  }

  // Set current order
  void setCurrentOrder(Order order) {
    _currentOrder = order;
    _throttledNotify();
  }

  // Clear current order
  void clearCurrentOrder() {
    _currentOrder = null;
    _throttledNotify();
  }

  // Clear error
  void clearError() {
    _error = null;
    _immediateNotify();
  }

  // Clear all orders (memory only)
  void clear() {
    _orders = [];
    _availableOrdersForProvider = [];  // Limpar tamb�?©m lista de dispon�?­veis
    _currentOrder = null;
    _error = null;
    _isInitialized = false;
    _immediateNotify();
  }

  // Clear orders from memory only (for logout - keeps data in storage)
  Future<void> clearAllOrders() async {
    // v983: flush antes de zerar a pubkey (ver clearOrders).
    await _flushSave();
    _orders = [];
    _availableOrdersForProvider = [];  // Limpar tamb�?©m lista de dispon�?­veis
    _currentOrder = null;
    _error = null;
    _currentUserPubkey = null;
    _isInitialized = false;
    _immediateNotify();
  }

  // Permanently delete all orders (for testing/reset)
  Future<void> permanentlyDeleteAllOrders() async {
    _orders = [];
    _availableOrdersForProvider = [];  // Limpar tamb�?©m lista de dispon�?­veis
    _currentOrder = null;
    _error = null;
    _isInitialized = false;
    
    // Limpar do SharedPreferences
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_ordersKey);
    } catch (e) {
    }
    
    _immediateNotify();
  }

  /// Reconciliar ordens pendentes com pagamentos j�?¡ recebidos no Breez
  /// Esta fun�?§�?£o verifica os pagamentos recentes do Breez e atualiza ordens pendentes
  /// que possam ter perdido a atualiza�?§�?£o de status (ex: app fechou antes do callback)
  /// 
  /// IMPORTANTE: Usa APENAS paymentHash para identifica�?§�?£o PRECISA
  /// O fallback por valor foi DESATIVADO porque causava falsos positivos
  /// (mesmo pagamento usado para m�?ºltiplas ordens diferentes)
  /// 
  /// @param breezPayments Lista de pagamentos do Breez SDK (obtida via listPayments)
  Future<int> reconcilePendingOrdersWithBreez(List<dynamic> breezPayments) async {
    
    // Buscar ordens pendentes
    final pendingOrders = _orders.where((o) => o.status == 'pending').toList();
    
    if (pendingOrders.isEmpty) {
      return 0;
    }
    
    
    int reconciled = 0;
    
    // Criar set de paymentHashes j�?¡ usados (para evitar duplica�?§�?£o)
    final Set<String> usedHashes = {};
    
    // Primeiro, coletar hashes j�?¡ usados por ordens que j�?¡ foram pagas
    for (final order in _orders) {
      if (order.status != 'pending' && order.paymentHash != null) {
        usedHashes.add(order.paymentHash!);
      }
    }
    
    for (var order in pendingOrders) {
      
      // �?šNICO M�?�?�TODO: Match por paymentHash (MAIS SEGURO)
      if (order.paymentHash != null && order.paymentHash!.isNotEmpty) {
        // Verificar se este hash n�?£o foi usado por outra ordem
        if (usedHashes.contains(order.paymentHash)) {
          continue;
        }
        
        for (var payment in breezPayments) {
          final paymentHash = payment['paymentHash'] as String?;
          if (paymentHash == order.paymentHash) {
            final paymentAmount = (payment['amount'] is int) 
                ? payment['amount'] as int 
                : int.tryParse(payment['amount']?.toString() ?? '0') ?? 0;
            
            
            // Marcar hash como usado
            usedHashes.add(paymentHash!);
            
            await updateOrderStatus(
              orderId: order.id,
              status: 'payment_received',
              metadata: {
                'reconciledAt': DateTime.now().toIso8601String(),
                'reconciledFrom': 'breez_payments_hash_match',
                'paymentAmount': paymentAmount,
                'paymentHash': paymentHash,
              },
            );
            
            // Republicar no Nostr
            final updatedOrder = _orders.firstWhere((o) => o.id == order.id);
            await _publishOrderToNostr(updatedOrder);
            
            reconciled++;
            break;
          }
        }
      } else {
        // Ordem SEM paymentHash - N�?�?O fazer fallback por valor
        // Isso evita falsos positivos onde m�?ºltiplas ordens s�?£o marcadas com o mesmo pagamento
      }
    }
    
    return reconciled;
  }

  /// Reconciliar ordens na inicializa�?§�?£o - DESATIVADO
  /// NOTA: Esta fun�?§�?£o foi desativada pois causava falsos positivos de "payment_received"
  /// quando o usu�?¡rio tinha saldo de outras transa�?§�?µes na carteira.
  /// A reconcilia�?§�?£o correta deve ser feita APENAS via evento do SDK Breez (PaymentSucceeded)
  /// que traz o paymentHash espec�?­fico da invoice.
  Future<void> reconcileOnStartup(int currentBalanceSats) async {
    // N�?£o faz nada - reconcilia�?§�?£o autom�?¡tica por saldo �?© muito propensa a erros
    return;
  }

  /// Callback chamado quando o Breez SDK detecta um pagamento recebido
  /// Este �?© o m�?©todo SEGURO de atualiza�?§�?£o - baseado no evento real do SDK
  /// IMPORTANTE: Usa APENAS paymentHash para identifica�?§�?£o PRECISA
  /// O fallback por valor foi DESATIVADO para evitar falsos positivos
  Future<void> onPaymentReceived({
    required String paymentId,
    required int amountSats,
    String? paymentHash,
  }) async {
    // v823b: atestado de RECEBIMENTO (lado provedor) roda SEMPRE — casa por
    // hash contra as invoices que EU gerei como provedor, sem interferir no
    // matcher de depósitos (ordens pending) abaixo.
    if (paymentHash != null && paymentHash.isNotEmpty) {
      try {
        await _attestProviderPayment(paymentHash: paymentHash, amountSats: amountSats);
      } catch (e) {
        broLog('⚠️ v823b: atestado falhou (não bloqueia): $e');
      }
    }

    // Buscar ordens pendentes
    final pendingOrders = _orders.where((o) => o.status == 'pending').toList();
    
    if (pendingOrders.isEmpty) {
      return;
    }
    
    
    // �?šNICO M�?�?�TODO: Match EXATO por paymentHash (mais seguro)
    if (paymentHash != null && paymentHash.isNotEmpty) {
      for (final order in pendingOrders) {
        if (order.paymentHash == paymentHash) {
          
          await updateOrderStatus(
            orderId: order.id,
            status: 'payment_received',
            metadata: {
              'paymentId': paymentId,
              'paymentHash': paymentHash,
              'amountReceived': amountSats,
              'receivedAt': DateTime.now().toIso8601String(),
              'source': 'breez_sdk_event_hash_match',
            },
          );
          
          // Republicar no Nostr com novo status
          final updatedOrder = _orders.firstWhere((o) => o.id == order.id);
          await _publishOrderToNostr(updatedOrder);
          
          return;
        }
      }
    }
    
    // N�?�?O fazer fallback por valor - isso causa falsos positivos
    // Se o paymentHash n�?£o corresponder, o pagamento n�?£o �?© para nenhuma ordem nossa
  }

  /// Atualizar o paymentHash de uma ordem (chamado quando a invoice �?© gerada)
  /// v823b: guardar o hash da invoice que EU (provedor) gerei pra ordem.
  /// Sem isso, casar o recebimento com a ordem exigiria decodificar bolt11
  /// em runtime — com o hash guardado é comparação de string.
  Future<void> setProviderInvoiceHash(String orderId, String paymentHash) async {
    if (paymentHash.isEmpty) return;
    final idx = _orders.indexWhere((o) => o.id == orderId);
    if (idx == -1) return;
    _orders[idx] = _orders[idx].copyWith(metadata: {
      ...?_orders[idx].metadata,
      'providerInvoiceHash': paymentHash,
    });
    await _saveOrders();
  }

  /// v823b: ordens minhas como provedor cuja invoice tem ESTE hash e ainda
  /// não atestei recebimento. Extraído p/ teste.
  List<Order> _attestableOrdersFor(String paymentHash) {
    if (_currentUserPubkey == null || _currentUserPubkey!.isEmpty) {
      return const [];
    }
    return _orders.where((o) =>
        o.providerId == _currentUserPubkey &&
        o.metadata?['paymentReceiptPublished'] != true &&
        o.metadata?['providerInvoiceHash'] == paymentHash).toList();
  }

  @visibleForTesting
  List<String> debugAttestableOrdersForV823b(String paymentHash) =>
      _attestableOrdersFor(paymentHash).map((o) => o.id).toList();

  /// v823b: publica o RECIBO assinado do pagamento do provedor.
  /// O evento é um order_update com o MESMO status (não é transição) e
  /// paymentProof='received:<hash>' — qualquer um (suporte, mediadora, o
  /// comprador) verifica no relay que a ponta recebedora confirmou a entrega.
  /// Acende também providerPaymentReceived (o filtro do renew loop estava
  /// morto: a flag era lida e nunca escrita).
  Future<void> _attestProviderPayment({required String paymentHash, required int amountSats}) async {
    final candidates = _attestableOrdersFor(paymentHash);
    if (candidates.isEmpty) return;
    final privKey = _nostrService.privateKey;
    if (privKey == null || privKey.isEmpty) return;
    for (final order in candidates) {
      try {
        final ok = await _nostrOrderService.updateOrderStatus(
          privateKey: privKey,
          orderId: order.id,
          newStatus: order.status, // NÃO é transição — recibo informativo
          providerId: _currentUserPubkey,
          orderUserPubkey: order.userPubkey,
          paymentProof: 'received:$paymentHash',
          extraContent: {
            'receiptOf': 'provider_payment',
            'receivedSats': amountSats,
            'receivedAt': DateTime.now().toIso8601String(),
          },
        );
        if (ok) {
          final idx = _orders.indexWhere((o) => o.id == order.id);
          if (idx != -1) {
            _orders[idx] = _orders[idx].copyWith(metadata: {
              ...?_orders[idx].metadata,
              'paymentReceiptPublished': true,
              'providerPaymentReceived': true,
              'providerPaymentReceivedAt': DateTime.now().toIso8601String(),
            });
          }
          broLog('🧾 v823b: recibo publicado — ${order.id.substring(0, 8)} recebeu $amountSats sats (hash ${paymentHash.substring(0, 8)}...)');
        }
      } catch (e) {
        broLog('⚠️ v823b: falha ao publicar recibo de ${order.id.substring(0, 8)}: $e');
      }
    }
    if (candidates.isNotEmpty) await _saveOrders();
  }

  Future<void> setOrderPaymentHash(String orderId, String paymentHash, String invoice) async {
    final index = _orders.indexWhere((o) => o.id == orderId);
    if (index == -1) {
      return;
    }
    
    _orders[index] = _orders[index].copyWith(
      paymentHash: paymentHash,
      invoice: invoice,
    );
    
    await _saveOrders();
    
    // Republicar no Nostr com paymentHash
    await _publishOrderToNostr(_orders[index]);
    
    _throttledNotify();
  }

  /// Salvar paymentHash localmente SEM publicar no Nostr (para wallet payments)
  /// Garante que a transação aparece no histórico mesmo se Nostr estiver lento
  void setOrderPaymentHashLocal(String orderId, String paymentHash, String invoice) {
    if (paymentHash.isEmpty || invoice.isEmpty) {
      broLog('❌ setOrderPaymentHashLocal: paymentHash ou invoice vazio - ignorando');
      return;
    }
    
    final index = _orders.indexWhere((o) => o.id == orderId);
    if (index == -1) {
      broLog('⚠️ setOrderPaymentHashLocal: ordem $orderId não encontrada');
      return;
    }
    
    _orders[index] = _orders[index].copyWith(
      paymentHash: paymentHash,
      invoice: invoice,
    );
    
    _debouncedSave();
    _throttledNotify();
    broLog('✅ setOrderPaymentHashLocal: $orderId paymentHash=$paymentHash (local only)');
  }

  /// Operação ATÔMICA: salvar paymentHash + status localmente em uma única escrita
  /// Evita estado inconsistente se o app crashar entre as duas operações
  void setOrderPaymentHashAndStatusLocal({
    required String orderId,
    required String paymentHash,
    required String invoice,
    required String status,
  }) {
    if (paymentHash.isEmpty || invoice.isEmpty) {
      broLog('❌ setOrderPaymentHashAndStatusLocal: paymentHash ou invoice vazio');
      return;
    }
    
    final index = _orders.indexWhere((o) => o.id == orderId);
    if (index == -1) {
      broLog('⚠️ setOrderPaymentHashAndStatusLocal: ordem $orderId não encontrada');
      return;
    }
    
    _orders[index] = _orders[index].copyWith(
      paymentHash: paymentHash,
      invoice: invoice,
      status: status,
    );
    
    _saveOnlyUserOrders();
    _immediateNotify();
    broLog('✅ setOrderPaymentHashAndStatusLocal: $orderId -> $status, hash=$paymentHash (atômico, save imediato)');
  }

  // ==================== NOSTR INTEGRATION ====================
  
  /// Publicar ordem no Nostr (background)
  Future<void> _publishOrderToNostr(Order order) async {
    try {
      final privateKey = _nostrService.privateKey;
      if (privateKey == null) {
        broLog('⚠️ _publishOrderToNostr: privateKey is null for ${order.id.substring(0, 8)}');
        return;
      }
      
      broLog('📡 _publishOrderToNostr: publishing ${order.id.substring(0, 8)} (status=${order.status}, billCode=${order.billCode.isNotEmpty ? "SET" : "EMPTY"})');
      final eventId = await _nostrOrderService.publishOrder(
        order: order,
        privateKey: privateKey,
      );
      
      if (eventId != null) {
        broLog('✅ _publishOrderToNostr: ${order.id.substring(0, 8)} published, eventId=${eventId.substring(0, 8)}');
        // Atualizar ordem com eventId
        final index = _orders.indexWhere((o) => o.id == order.id);
        if (index != -1) {
          _orders[index] = _orders[index].copyWith(eventId: eventId);
          await _saveOrders();
        }
      } else {
        broLog('❌ _publishOrderToNostr: ${order.id.substring(0, 8)} FAILED — all relays returned null');
      }
    } catch (e) {
      broLog('❌ _publishOrderToNostr: ${order.id.substring(0, 8)} exception: $e');
    }
  }

  /// Buscar ordens pendentes de todos os usu�?¡rios (para providers verem)
  Future<List<Order>> fetchPendingOrdersFromNostr() async {
    try {
      final orders = await _nostrOrderService.fetchPendingOrders();
      return orders;
    } catch (e) {
      return [];
    }
  }

  /// Buscar hist�?³rico de ordens do usu�?¡rio atual do Nostr
  /// PERFORMANCE: Throttled â�?��?� ignora chamadas se sync j�?¡ em andamento ou muito recente
  /// [force] = true bypassa cooldown (para a�?§�?µes expl�?­citas do usu�?¡rio)
  /// [invalidateCache] = true so no pull-to-refresh explicito (v983 [P6]).
  /// Push e sync automatico NAO zeram o cache de status: o cache de 40 s
  /// existia mas era invalidado em 203 de 205 buscas.
  /// v983 [F3]: cronometra uma rotina de manutencao (diagnostico).
  Future<void> _cronV983(String nome, Future<void> Function() fn) async {
    if (!NostrOrderService.debugPerfLogForV983) return fn();
    final sw = Stopwatch()..start();
    try {
      await fn();
    } finally {
      sw.stop();
      broLog('[PERF-MAINT] $nome=${sw.elapsedMilliseconds}ms');
    }
  }

  Future<void> syncOrdersFromNostr({
    bool force = false,
    bool invalidateCache = false,
    // v1003: `false` = se já houver sync em andamento, NÃO agendar o re-run
    // do v806. Só o polling de 15 s da tela da ordem usa: o sync do iPhone
    // leva 12-24 s, então cada polling caía no meio de um sync e o re-run
    // imediato emendava os syncs sem parar enquanto a tela ficava aberta
    // (09/12: 94 re-runs em 30 min). Gatilhos RT/FCM continuam agendando.
    bool queueIfBusy = true,
  }) async {
    // PERFORMANCE: N�?£o sincronizar se j�?¡ tem sync em andamento
    // v259: Detectar lock stale (sync travou e nunca liberou o lock)
    if (_isSyncingUser) {
      if (_syncUserStartedAt != null) {
        final elapsed = DateTime.now().difference(_syncUserStartedAt!).inSeconds;
        if (elapsed > _maxSyncDurationSeconds) {
          broLog('v259: syncUser LOCK STALE detectado (${elapsed}s) - resetando');
          _isSyncingUser = false;
          _syncUserStartedAt = null;
        } else {
          broLog('syncOrdersFromNostr: sync em andamento (${elapsed}s), ignorando');
          // v806: em vez de descartar, agendar re-execução ao final do sync atual.
          // Evento RT/FCM (comprovante, aceite) não pode ser engolido.
          if (queueIfBusy) _userSyncQueued = true;
          return;
        }
      } else {
        broLog('syncOrdersFromNostr: sync em andamento, ignorando');
        // v806: idem — agendar re-execução ao final do sync atual.
        if (queueIfBusy) _userSyncQueued = true;
        return;
      }
    }
    
    // PERFORMANCE: N�?£o sincronizar se �?ºltimo sync foi h�?¡ menos de N segundos
    // Ignorado quando force=true (a�?§�?£o expl�?­cita do usu�?¡rio)
    if (!force && _lastUserSyncTime != null) {
      final elapsed = DateTime.now().difference(_lastUserSyncTime!).inSeconds;
      if (elapsed < _minSyncIntervalSeconds) {
        broLog('â­ï¸ syncOrdersFromNostr: �?ºltimo sync h�?¡ ${elapsed}s (m�?­n: ${_minSyncIntervalSeconds}s), ignorando');
        return;
      }
    }
    
    // Tentar pegar a pubkey do NostrService se n�?£o temos
    if (_currentUserPubkey == null || _currentUserPubkey!.isEmpty) {
      _currentUserPubkey = _nostrService.publicKey;
    }
    
    if (_currentUserPubkey == null || _currentUserPubkey!.isEmpty) {
      return;
    }
    
    _isSyncingUser = true;
    _syncUserStartedAt = DateTime.now(); // v259: track start time
    
    // v507: When force=true (push notification or pull-to-refresh),
    // invalidate the relay status cache so we get fresh data
    //
    // v983 [P6]: SO no pull-to-refresh explicito.
    //
    // O auditor mediu 203 invalidacoes em 205 buscas: o cache de 40 s nunca
    // servia. Todo push (aceite, comprovante, race_lost, proof_ready) chamava
    // `force: true` e zerava o cache, forcando a busca geral de 8 MB de novo.
    //
    // Push agora usa a busca DIRECIONADA da ordem do push (`#d`), que ja
    // existe. O cache so cai quando o usuario pede do zero.
    if (force && invalidateCache) {
      _nostrOrderService.invalidateStatusCache();
    }
    
    try {
      // PERFORMANCE v1.0.129+218: Se TODAS as ordens locais s�o terminais,
      // pular fetchUserOrders (que abre 9+ WebSocket connections).
      // Novas ordens do usu�rio aparecem via syncAllPendingOrdersFromNostr.
      // S� buscar do Nostr se: sem ordens locais (primeira vez) OU tem ordens ativas.
      // v820c: o fetch MIRADO (aceites/completes — o que destrava o fluxo)
      // dispara em PARALELO com a fase pesada abaixo. Antes era sequencial:
      // fase pesada (13s em PC, 30-60s+ em celular comum) e SÓ DEPOIS o
      // mirado (~8s). Qualquer interrupção no meio = passe inteiro perdido.
      //
      // v989: sync que começa DURANTE a leitura do disco (a Home chama aos
      // ~1,6 s; o disco termina depois) rodava com a lista VAZIA: buscava
      // status de 0 ordens, e o sync do `loadOrdersForUser` ficava na fila
      // até este acabar (busca fria de ~30 s). Primeiro sync com dados no
      // aparelho (988): +64 s. Agora espera a leitura e segue com as ordens.
      final leituraDoDisco = _bootLoadFuture;
      if (_discoCarregando && leituraDoDisco != null) {
        broLog('v989: sync esperando a leitura do disco');
        try {
          await leituraDoDisco.timeout(const Duration(seconds: 10));
        } catch (_) {}
      }
      final idsDoSync = _computeSyncOrderIdsForV809();
      debugOnSyncOrderIdsForV989?.call(idsDoSync);
      final orderUpdatesFutureV820c = _nostrOrderService.fetchOrderUpdatesForUser(
        _currentUserPubkey!,
        orderIds: idsDoSync,
        // v983 [F2a]: terminais com comprovante guardado saem do `#d`.
        idsResolvidosParaD: _computeIdsResolvidosParaD(),
      );

      const terminalOnly = ['completed', 'cancelled', 'liquidated'];
      final hasActiveOrders = _orders.isEmpty || _orders.any((o) => !terminalOnly.contains(o.status));

      List<Order> nostrOrders;
      if (hasActiveOrders) {
        nostrOrders = await _nostrOrderService.fetchUserOrders(_currentUserPubkey!);
      } else {
        broLog('? syncOrdersFromNostr: todas ${_orders.length} ordens s�o terminais, pulando fetchUserOrders (9 WebSockets economizados)');
        nostrOrders = [];
      }
      
      // Mesclar ordens do Nostr com locais
      int added = 0;
      int updated = 0;
      int skipped = 0;
      for (var nostrOrder in nostrOrders) {
        // VALIDA�?�?��?�?O: Ignorar ordens com amount=0 vindas do Nostr
        // (j�?¡ s�?£o filtradas em eventToOrder, mas double-check aqui)
        if (nostrOrder.amount <= 0) {
          skipped++;
          continue;
        }
        
        // SEGURAN�?�?�A CR�?TICA: Verificar se a ordem realmente pertence ao usu�?¡rio atual
        // Ordem pertence se: userPubkey == atual OU providerId == atual (aceitou como Bro)
        final isMyOrder = nostrOrder.userPubkey == _currentUserPubkey;
        final isMyProviderOrder = nostrOrder.providerId == _currentUserPubkey;
        
        if (!isMyOrder && !isMyProviderOrder) {
          skipped++;
          continue;
        }
        
        final existingIndex = _orders.indexWhere((o) => o.id == nostrOrder.id);
        if (existingIndex == -1) {
          // Ordem n�?£o existe localmente, adicionar
          // CORRE�?�?��?�?O: Adicionar TODAS as ordens do usu�?¡rio incluindo completed para hist�?³rico!
          // S�?³ ignoramos cancelled pois s�?£o ordens canceladas pelo usu�?¡rio
          if (nostrOrder.status != 'cancelled') {
            _orders.add(nostrOrder);
            added++;
          }
        } else {
          // Ordem j�?¡ existe, mesclar dados preservando os locais que n�?£o s�?£o 0
          final existing = _orders[existingIndex];
          
          // CORRE�?�?��?�?O: Se Nostr diz 'cancelled', SEMPRE aceitar â�?��?� cancelamento �?© a�?§�?£o expl�?­cita
          // Isso corrige o bug onde auto-complete sobrescreveu cancelled com completed
          if (nostrOrder.status == 'cancelled' && existing.status != 'cancelled') {
            _orders[existingIndex] = existing.copyWith(status: 'cancelled');
            updated++;
            continue;
          }
          
          // REGRA CR�?TICA: Apenas status FINAIS n�?£o podem reverter
          // accepted e awaiting_confirmation podem evoluir para completed
          final protectedStatuses = ['cancelled', 'completed', 'liquidated'];
          if (protectedStatuses.contains(existing.status)) {
            // v404: CORREÇÃO — Ainda mesclar metadata para ordens terminais
            // Antes, ordens completed nunca recebiam proofImage do Nostr
            // porque o continue pulava TODO o processamento incluindo merge de metadata
            if (nostrOrder.metadata != null && nostrOrder.metadata!.isNotEmpty) {
              final existingMeta = existing.metadata ?? <String, dynamic>{};
              // Só mesclar se Nostr tem dados que faltam localmente (proofImage, etc)
              final hasNewProof = nostrOrder.metadata!.containsKey('proofImage') &&
                  nostrOrder.metadata!['proofImage'] != null &&
                  !nostrOrder.metadata!['proofImage'].toString().startsWith('[encrypted:') &&
                  (existingMeta['proofImage'] == null || existingMeta['proofImage'].toString().startsWith('[encrypted:'));
              final hasNewNip44 = nostrOrder.metadata!.containsKey('proofImage_nip44') &&
                  !existingMeta.containsKey('proofImage_nip44');
              if (hasNewProof || hasNewNip44) {
                final mergedMetadata = <String, dynamic>{
                  ...existingMeta,
                  ...nostrOrder.metadata!,
                };
                // v406: GUARD — Preservar proofImage decriptografado existente
                final _ep = existingMeta['proofImage'] as String?;
                if (_ep != null && _ep.isNotEmpty && !_ep.startsWith('[encrypted:')) {
                  mergedMetadata['proofImage'] = _ep;
                  if (existingMeta['paymentProof'] != null) {
                    mergedMetadata['paymentProof'] = existingMeta['paymentProof'];
                  }
                }
                _orders[existingIndex] = existing.copyWith(metadata: mergedMetadata);
                updated++;
                broLog('🔄 syncOrdersFromNostr: metadata atualizado para ordem completed ${existing.id.substring(0, 8)}');
              }
            }
            continue;
          }
          
          // Se Nostr tem status mais recente, atualizar apenas o status
          // MAS manter amount/btcAmount/billCode locais se Nostr tem 0
          if (_isStatusMoreRecent(nostrOrder.status, existing.status) || 
              existing.amount == 0 && nostrOrder.amount > 0) {
            
            // NOTA: O bloqueio de "completed" indevido �?© feito no NostrOrderService._applyStatusUpdate()
            // que verifica se o evento foi publicado pelo PROVEDOR ou pelo PR�?�??PRIO USU�?RIO.
            // Aqui apenas aplicamos o status que j�?¡ foi filtrado pelo NostrOrderService.
            String statusToUse = nostrOrder.status;
            
            // v811 Fix 1b: se a ordem local já tem resolução de disputa
            // (wasDisputed/disputeResolvedAt), um evento 30078 velho 'disputed'
            // NÃO pode reverter o status resolvido (cancelled/completed).
            if (statusToUse == 'disputed' &&
                (existing.metadata?['disputeResolvedAt'] != null ||
                 existing.metadata?['wasDisputed'] == true)) {
              broLog('⚖️ v811: evento disputed velho ignorado para ${existing.id.substring(0, 8)} — ordem já resolvida.');
              statusToUse = existing.status;
            }
            
            // v406: PROTEÇÃO ABSOLUTA — Mesclar metadata preservando proofImage decriptografado
            // O spread ...?nostrOrder.metadata sobrescrevia proofImage local decriptografado
            // com versão encriptada ou null do Nostr. Agora protege explicitamente.
            final mergedMetadata = <String, dynamic>{
              ...?existing.metadata,
              ...?nostrOrder.metadata,
            };
            // v811 Fix 2: o spread acima sobrescreve chaves de lost-race com
            // valores do evento Nostr (que frequentemente não as traz). Se o
            // evento não trouxer a chave, preservar o valor local (veredito da
            // corrida é local-first; servidor não pode apagar).
            for (final raceKey in ['lostRace', 'lostRaceTo', 'raceChecked', 'raceWon']) {
              if (existing.metadata?.containsKey(raceKey) == true &&
                  nostrOrder.metadata?.containsKey(raceKey) != true) {
                mergedMetadata[raceKey] = existing.metadata![raceKey];
              }
            }
            // GUARD: Se existing tinha proofImage decriptografado, NUNCA substituir
            final _existProof = existing.metadata?['proofImage'] as String?;
            if (_existProof != null && _existProof.isNotEmpty && !_existProof.startsWith('[encrypted:')) {
              mergedMetadata['proofImage'] = _existProof;
              if (existing.metadata?['paymentProof'] != null) {
                mergedMetadata['paymentProof'] = existing.metadata!['paymentProof'];
              }
            }
            
            _orders[existingIndex] = existing.copyWith(
              status: _isStatusMoreRecent(statusToUse, existing.status) 
                  ? statusToUse 
                  : existing.status,
              // Preservar dados locais se Nostr tem 0
              amount: nostrOrder.amount > 0 ? nostrOrder.amount : existing.amount,
              btcAmount: nostrOrder.btcAmount > 0 ? nostrOrder.btcAmount : existing.btcAmount,
              btcPrice: nostrOrder.btcPrice > 0 ? nostrOrder.btcPrice : existing.btcPrice,
              total: nostrOrder.total > 0 ? nostrOrder.total : existing.total,
              billCode: nostrOrder.billCode.isNotEmpty ? nostrOrder.billCode : existing.billCode,
              providerId: nostrOrder.providerId ?? existing.providerId,
              eventId: nostrOrder.eventId ?? existing.eventId,
              metadata: mergedMetadata.isNotEmpty ? mergedMetadata : null,
            );
            // v406: Cache proof após merge
            final proofForCache = mergedMetadata['proofImage'] as String?;
            if (proofForCache != null && proofForCache.isNotEmpty && !proofForCache.startsWith('[encrypted:')) {
              cacheProofImage(existing.id, proofForCache);
            }
            updated++;
          }
        }
      }
      
      // NOVO: Buscar atualiza�?§�?µes de status (aceites e comprovantes de Bros)
      // CORRE�?�?��?�?O v1.0.128: fetchOrderUpdatesForUser agora tamb�?©m busca eventos do pr�?³prio usu�?¡rio (kind 30080)
      // para recuperar status 'completed' ap�?³s reinstala�?§�?£o do app
      // PERFORMANCE v1.0.129+218: Buscar updates APENAS para ordens NAO-TERMINAIS
      // Ordens completed/cancelled/liquidated ja tem status final
      // v820c: o fetch mirado já roda desde o topo do sync (paralelo à fase
      // pesada) — aqui só aguardamos o resultado dele.
      final orderUpdates = await orderUpdatesFutureV820c;
      
      broLog('ðŸ�??¡ syncOrdersFromNostr: ${orderUpdates.length} updates recebidos');
      int statusUpdated = 0;
      for (final entry in orderUpdates.entries) {
        final orderId = entry.key;
        final update = entry.value;
        
        final existingIndex = _orders.indexWhere((o) => o.id == orderId);
        if (existingIndex != -1) {
          final existing = _orders[existingIndex];
          final newStatus = update['status'] as String;
          final newProviderId = update['providerId'] as String?;
          // v999: troca de providerId SÓ com autoridade (ver
          // trocaDeProvedorAutorizada). Calculada uma vez e usada nos dois
          // caminhos abaixo e no copyWith final.
          final trocaProvedor = trocaDeProvedorAutorizada(existing, update);
          
          // PROTE�?�?��?�?O CR�?TICA: Status finais NUNCA podem regredir
          // Isso evita que 'completed' volte para 'awaiting_confirmation'
            // v936: 'disputed' FORA daqui. Disputa ABERTA nao e status final ?
            // ela ainda vai ser resolvida. Com 'disputed' nesta lista, a ordem
            // caia no caminho abaixo, que troca providerId SEM a checagem de
            // autoridade da v812 (so respeita a trava de ouro). Era a protecao

            // A entrada veio da premissa da v893, que foi revertida no v935.
          // v962b: 'disputed' NAO reabre ordem cancelada PELA MEDIACAO.
          // Aqui a ordem esta disponivel, entao da para ver o metadata.
          // Cancelamento MANUAL do comprador continua aceitando a disputa
          // (caso de dinheiro apontado pelo auditor).
          //
          // v964: a decisao vive em `_blocksDisputedOverResolvedCancel` e o
          // caminho de producao passa por ela. O auditor provou (M1) que
          // tirar esta chamada nao fazia teste nenhum falhar.
          if (_blocksDisputedOverResolvedCancel(existing, newStatus)) {
            broLog('[v962b] disputed ignorado para '
                '${orderId.length >= 8 ? orderId.substring(0, 8) : orderId} '
                '? cancelada pela mediacao');
            continue;
          }

          const protectedStatuses = ['completed', 'cancelled', 'liquidated'];
          if (protectedStatuses.contains(existing.status) && !_isStatusMoreRecent(newStatus, existing.status)) {
            // v809: o 30081 (comprovante) pode chegar DEPOIS do 30080 (completed).
            // Antes este early-continue descartava o proof de ordem já terminal —
            // a ordem ficava "concluída sem comprovante" (caso 3f49da19).
            // Aplicar SÓ o metadata do proof (mesmo padrão v806 proof-only),
            // sem tocar em status/providerId. Lógica extraída p/
            // _applyTerminalProofOnly (testável via debugApplyTerminalProofForV809).
            final antesDaProva = _orders[existingIndex];
            if (_applyTerminalProofOnly(existingIndex, update)) {
              // v1000: só conta (e acorda a UI) se a ordem mudou de fato.
              if (!identical(_orders[existingIndex], antesDaProva)) {
                statusUpdated++;
              }
              continue;
            }
            // Apenas atualizar providerId se necessário, sem mudar status
            // v798: trava de ouro — com prova do canônico recebida, providerId
            // está congelado; update do Nostr não pode re-corromper.
            // v999: e só com AUTORIDADE. Este caminho trocava sem checar nada:


            // espalhou o provedor errado.
            if (trocaProvedor) {
              _orders[existingIndex] = existing.copyWith(
                providerId: newProviderId,
              );
            } else if (newProviderId != null &&
                newProviderId != existing.providerId) {
              final autor = update['eventAuthorPubkey'] as String? ?? '?';
              broLog('🛡️ v999: providerId de ${existing.id.substring(0, 8)} mantido — '
                  '${newProviderId.length >= 8 ? newProviderId.substring(0, 8) : newProviderId} '
                  'veio de ${autor.length >= 8 ? autor.substring(0, 8) : autor} sem autoridade'
                  '${existing.metadata?['billcode_locked'] == true ? ' (trava de ouro)' : ''}.');
            }
            continue;
          }
          
          // SEMPRE atualizar providerId se vier do Nostr e for diferente
          // v798: exceto com trava de ouro ativa — providerId congelado.
          // v812: troca de providerId só com AUTORIDADE — sem isso, o update
          // auto-atribuído do PERDEDOR da corrida (accepted providerId=si)
          // roubava a referência local e o complete do pagador real virava

          // sempre autorizado.
          // v999: a regra mora em trocaDeProvedorAutorizada. Status terminal
          // sozinho deixou de ser autoridade (qualquer provedor publica um) e
          // "prova" passou a exigir que o NOVO provedor seja o autor dela.
          bool needsUpdate = false;
          if (newProviderId != null && newProviderId != existing.providerId) {
            if (trocaProvedor) {
              needsUpdate = true;
            } else if (existing.metadata?['billcode_locked'] == true) {
              broLog('🔒 v798: troca de providerId de ${existing.id.substring(0, 8)} BLOQUEADA pela trava de ouro (${newProviderId.length >= 8 ? newProviderId.substring(0, 8) : newProviderId} ignorado).');
            } else {
              final author = update['eventAuthorPubkey'] as String?;
              broLog('🛡️ v812: providerId de ${existing.id.substring(0, 8)} NÃO trocado por ${newProviderId.length >= 8 ? newProviderId.substring(0, 8) : newProviderId} — update sem autoridade (autor ${author != null && author.length >= 8 ? author.substring(0, 8) : "?"}).');
            }
          }
          
          String statusToUse = newStatus;
          
          // GUARDA v1.0.129+232: N�o aplicar 'completed' de sync se n�o h� providerId
          // EXCE��O v233: Se a ordem est� 'disputed', permitir (resolu��o de disputa pelo admin)
          if (statusToUse == 'completed') {
            final effectiveProviderId = newProviderId ?? existing.providerId;
            if (effectiveProviderId == null || effectiveProviderId.isEmpty) {
              if (existing.status != 'disputed') {
                broLog('syncOrdersFromNostr: BLOQUEADO completed sem providerId');
                continue;
              } else {
                broLog('syncOrdersFromNostr: permitido completed de disputed (resolu��o de disputa)');
              }
            }
          }
          
          // Verificar se o novo status �?© mais avan�?§ado
          if (_isStatusMoreRecent(statusToUse, existing.status)) {
            needsUpdate = true;
          }
          
          // v806: update SÓ-DE-COMPROVANTE — o 30081 (proof) chegou sem
          // avanço de status (ordem já 'accepted', providerId igual). Antes
          // o needsUpdate ficava false e o comprovante era DESCARTADO — a
          // tela ficava presa em "bro encontrado" até um ciclo que trouxesse
          // mudança de status. Aplicar o proof agora.
          if (!needsUpdate) {
            final hasProofData = update['proofImage'] != null ||
                update['proofImage_nip44'] != null ||
                update['providerInvoice'] != null;
            if (hasProofData) {
              final existingProof = existing.metadata?['proofImage'] as String?;
              final hasDecryptedProof = existingProof != null &&
                  existingProof.isNotEmpty &&
                  !existingProof.startsWith('[encrypted:');
              if (!hasDecryptedProof) {
                needsUpdate = true;
                broLog('📥 v806: update só-de-comprovante para ${existing.id.substring(0, 8)} — aplicando proof sem mudança de status');
              }
              // v1007: invoice NOVA do provedor (invoice_refresh) precisa ser
              // aplicada mesmo com o comprovante já decifrado. Antes o sync
              // descartava e o comprador pagava a invoice antiga (expirada).
              final novaInvoice = update['providerInvoice'] as String?;
              final invoiceAtual = existing.metadata?['providerInvoice'] as String?;
              if (novaInvoice != null &&
                  novaInvoice.isNotEmpty &&
                  novaInvoice != invoiceAtual) {
                needsUpdate = true;
                broLog('🔄 v1007: invoice atualizada para ${existing.id.substring(0, 8)} — aplicando sem mudança de status');
              }
            }
          }
          
          if (needsUpdate) {
            final isStatusAdvancing = _isStatusMoreRecent(statusToUse, existing.status);
            // TRACKING v233: Marcar ordem como 'wasDisputed' quando transiciona de disputed para completed/cancelled
            final wasDisputeResolution = existing.status == 'disputed' && 
                (statusToUse == 'completed' || statusToUse == 'cancelled') && isStatusAdvancing;
            
            Map<String, dynamic>? updatedMetadata;
            if (wasDisputeResolution) {
              updatedMetadata = {
                ...?existing.metadata,
                'wasDisputed': true,
                'disputeResolvedAt': DateTime.now().toIso8601String(),
                // v338: Marcar pagamento pendente se resolu��o foi a favor do provedor
                if (statusToUse == 'completed') 'disputePaymentPending': true,
              };
              broLog('?? syncOrdersFromNostr: ordem ${existing.id.substring(0, 8)} resolvida de disputa ? $statusToUse');
            } else if (update['proofImage'] != null || update['providerInvoice'] != null || update['proofImage_nip44'] != null) {
              // v403: CORREÇÃO CRÍTICA — preservar dados NIP-44 para descriptografia on-demand
              // Antes, apenas proofImage (marcador [encrypted:nip44v2]) era armazenado,
              // mas proofImage_nip44 e senderPubkey eram descartados, impossibilitando
              // a descriptografia do comprovante na UI
              final proofImageNip44 = update['proofImage_nip44'] as String?;
              final senderPubkey = update['eventAuthorPubkey'] as String? ?? update['providerId'] as String?;
              
              // Tentar descriptografar NIP-44 on-the-fly
              //
              // v983 [CPU]: com cache por (ordem, texto cifrado) e trava de
              // destinatário.
              //
              // O auditor mediu 171 descriptografias/h contra 1/h no v982, e
              // 86 falhas/h. Cada NIP-44 custa ~90 ms no isolate da UI. As
              // falhas eram ordens onde EU não sou o destinatário: o
              // ciphertext é NIP-44 entre comprador e provedor, e tentar
              // decifrar com a minha chave sempre falha.
              String? decryptedProofImage;
              if (proofImageNip44 != null && proofImageNip44.isNotEmpty) {
                final privateKey = _nostrService.privateKey;
                final eu = _currentUserPubkey;
                // Só tento se sou parte da ordem (comprador ou provedor).
                final souParte = eu != null &&
                    (existing.userPubkey == eu ||
                        existing.providerId == eu ||
                        senderPubkey == eu);
                if (privateKey != null && senderPubkey != null && souParte) {
                  // v983 [MEM]: hash do ciphertext na chave. A chave crua
                  // tinha ~90 KB (o ciphertext inteiro) x 200 entradas.
                  final cacheKey =
                      '${existing.id}|${proofImageNip44.hashCode}';
                  final doCache = _proofDecryptCache[cacheKey];
                  if (doCache != null) {
                    decryptedProofImage = doCache;
                  } else {
                    try {
                      decryptedProofImage = _nostrOrderService.decryptNip44(
                        proofImageNip44, privateKey, senderPubkey,
                      );
                      broLog('🔓 syncOrdersFromNostr: proofImage descriptografado para ${existing.id.substring(0, 8)}');
                      _proofDecryptCache[cacheKey] = decryptedProofImage;
                      if (_proofDecryptCache.length > 200) {
                        _proofDecryptCache.remove(_proofDecryptCache.keys.first);
                      }
                      // v406: Salvar no cache write-once para NUNCA perder
                      cacheProofImage(existing.id, decryptedProofImage!);
                    } catch (e) {
                      // Falhou: guardar o fracasso para não tentar de novo
                      // a cada ciclo (eram 86 falhas/h).
                      _proofDecryptCache[cacheKey] = '';
                      broLog('⚠️ syncOrdersFromNostr: falha ao descriptografar proofImage: $e');
                    }
                  }
                  if (decryptedProofImage != null && decryptedProofImage.isEmpty) {
                    decryptedProofImage = null;
                  }
                }
              }
              
              // v404: NÃO sobrescrever proofImage decriptografado com marcador [encrypted:]
              final existingProof = existing.metadata?['proofImage'] as String?;
              final isExistingDecrypted = existingProof != null && 
                  existingProof.isNotEmpty && 
                  !existingProof.startsWith('[encrypted:');

              // v620: Ancorar o timer de auto-liquidação (36h) no timestamp REAL do
              // evento Nostr (created_at), NÃO no horário de sync. Antes usávamos
              // DateTime.now(), que reescrevia a âncora a cada sync — o relógio de 36h
              // "andava pra frente" e podia atrasar (ou nunca disparar) a liquidação.
              // created_at é determinístico, então o mesmo evento sempre resolve o
              // mesmo horário. Mesmo padrão de nostr_order_service.dart (v584).
              final proofCreatedAtSec = update['created_at'] as int?;
              final proofTimeIso = proofCreatedAtSec != null
                  ? DateTime.fromMillisecondsSinceEpoch(proofCreatedAtSec * 1000).toIso8601String()
                  : DateTime.now().toIso8601String();

              updatedMetadata = {
                ...?existing.metadata,
                if (decryptedProofImage != null) 'proofImage': decryptedProofImage,
                if (decryptedProofImage != null) 'paymentProof': decryptedProofImage,
                // Só sobrescrever proofImage se NÃO temos versão decriptografada
                if (decryptedProofImage == null && !isExistingDecrypted && update['proofImage'] != null) 
                  'proofImage': update['proofImage'],
                if (update['providerInvoice'] != null) 'providerInvoice': update['providerInvoice'],
                // Preservar dados NIP-44 para fallback de descriptografia na UI
                if (proofImageNip44 != null) 'proofImage_nip44': proofImageNip44,
                if (senderPubkey != null) 'proofImage_senderPubkey': senderPubkey,
                if (update['encryption'] != null) 'encryption': update['encryption'],
                // v620: timestamp do evento (determinístico) em vez de DateTime.now().
                // receipt_submitted_at é a âncora primária da auto-liquidação; preservar
                // valor canônico já existente se houver.
                'proofReceivedAt': proofTimeIso,
                'receipt_submitted_at': existing.metadata?['receipt_submitted_at'] ?? proofTimeIso,
              };
              // v798: TRAVA DE OURO — chegou comprovante (prova de pagamento)
              // de uma ordem accepted/awaiting_confirmation. A partir daqui o
              // billCode já foi revelado e o provedor pagou de verdade: NUNCA
              // mais re-entregar billcode nem trocar providerId (incidente
              // 5095634d, 14/11: republish pro perdedor 74min depois do
              // complete re-corrompeu tudo). O lock grava QUEM é o canônico;
              // todos os pontos de entrega/troca checam esta flag.
              // v999: o autor DA PROVA (o evento mais novo pode ser de um
              // perdedor carregando o comprovante acumulado do canônico).
              // billcode_locked_to só aparece em log, mas é o que se lê num
              // diagnóstico — não pode apontar o provedor errado.
              final lockAuthor = update['proofAuthorPubkey'] as String? ??
                  update['eventAuthorPubkey'] as String? ?? newProviderId ?? '';
              if (lockAuthor.isNotEmpty &&
                  (existing.status == 'accepted' || existing.status == 'awaiting_confirmation')) {
                updatedMetadata['billcode_locked'] = true;
                updatedMetadata['billcode_locked_to'] = lockAuthor;
                updatedMetadata['billcode_locked_at'] = DateTime.now().toIso8601String();
                broLog('🔒 v798: TRAVA DE OURO em ${existing.id.substring(0, 8)} — comprovante do provedor ${lockAuthor.substring(0, 8)} recebido; billCode/providerId congelados.');
              }
              // vSEC: alimentar a referência de tempo da rede (anti clock-skew
              // na auto-liquidação) com o created_at deste evento.
              _noteNetworkTime(proofCreatedAtSec);
            } else {
              updatedMetadata = existing.metadata;
            }
            
            _orders[existingIndex] = existing.copyWith(
              status: isStatusAdvancing ? statusToUse : existing.status,
              // v798: trava de ouro — providerId congelado quando o lock existe
              // (o lock é gravado com o autor da prova, que é o canônico).
              // v999: e só troca com autoridade. Antes, um update sem
              // autoridade que avançava o STATUS (ou trazia o comprovante
              // acumulado) trocava o providerId aqui mesmo, por fora da
              // checagem do v812.
              providerId: trocaProvedor ? newProviderId : existing.providerId,
              metadata: updatedMetadata,
            );
            // v406: Cache proof após Phase 2 update
            final p2proof = updatedMetadata?['proofImage'] as String?;
            if (p2proof != null && p2proof.isNotEmpty && !p2proof.startsWith('[encrypted:')) {
              cacheProofImage(existing.id, p2proof);
            }
            statusUpdated++;
            
            // v806: comprovante aplicado sem avanço de status — avisar a UI
            // na hora (a tela do comprador sai de "bro encontrado" e mostra
            // o comprovante sem esperar o próximo ciclo de 15s).
            if (!isStatusAdvancing) {
              _immediateNotify();
            }
            
            // v261: Re-publicar o evento 30078 com status terminal para remover da marketplace
            if (isStatusAdvancing) {
              _republishOrderEventWithTerminalStatus(_orders[existingIndex], statusToUse);
            }
          }
        }
      }
      
      if (statusUpdated > 0) {
        _immediateNotify(); // v269: notificar UI imediatamente quando status muda
      }
      
      // v444: FIX — Fetch dispute resolutions for orders stuck in 'disputed' status.
      // The main sync queries kinds [30079, 30080, 30081] but dispute resolutions
      // use kind 1 with tag #t: bro-resolucao, so they're never fetched by the sync loop.
      // This check finds disputed orders and fetches their resolutions individually.
      try {
        final disputedOrders = _orders.where((o) => o.status == 'disputed').toList();
        if (disputedOrders.isNotEmpty) {
          broLog('⚖️ syncOrdersFromNostr: ${disputedOrders.length} ordens em disputa, verificando resoluções...');
          for (final order in disputedOrders) {
            // v811 Fix 1: guard anti-loop — se esta disputa JÁ foi resolvida
            // (metadata de resolução presente), NUNCA re-processar. Antes, um
            // evento 30078 velho 'disputed' chegava no sync e re-disparava
            // fetchDisputeResolution + republish terminal a cada ciclo,
            // revertendo a ordem resolvida (loop zumbi da af95b3ab).
            if (order.metadata?['disputeResolvedAt'] != null ||
                order.metadata?['wasDisputed'] == true) {
              // v812: auto-cura — o guard v811 parava o loop mas deixava a
              // ordem PRESA em 'disputed' (estado herdado da v810, ex.:
              // af95b3ab). Se o metadata já diz que a disputa foi resolvida
              // mas o status ainda é 'disputed', derivar o status terminal
              // do metadata (sem rede, sem re-processar a resolução):
              // disputePaymentPending=true → completed; senão → cancelled.
              if (order.status == 'disputed') {
                final cured = (order.metadata?['disputePaymentPending'] == true)
                    ? 'completed'
                    : 'cancelled';
                final idx = _orders.indexWhere((o) => o.id == order.id);
                if (idx != -1) {
                  _orders[idx] = _orders[idx].copyWith(status: cured);
                  broLog('⚖️ v812: auto-cura ${order.id.substring(0, 8)}: disputed → $cured (metadata já tinha resolução).');
                  statusUpdated++;
                  _republishOrderEventWithTerminalStatus(_orders[idx], cured);
                }
              } else {
                broLog('⚖️ v811: disputa ${order.id.substring(0, 8)} já resolvida localmente — skip (anti-loop).');
              }
              continue;
            }
            try {
              final resolution = await _nostrOrderService.fetchDisputeResolution(order.id)
                  .timeout(const Duration(seconds: 10), onTimeout: () => null);
              if (resolution != null) {
                final resolutionType = resolution['resolution'] as String?;
                String? newStatus;
                if (resolutionType == 'resolved_user') {
                  newStatus = 'cancelled'; // User wins — provider is cancelled
                } else if (resolutionType == 'resolved_provider') {
                  newStatus = 'completed'; // Provider wins — order is completed
                }
                if (newStatus != null) {
                  final idx = _orders.indexWhere((o) => o.id == order.id);
                  if (idx != -1) {
                    _orders[idx] = _orders[idx].copyWith(
                      status: newStatus,
                      metadata: {
                        ...?_orders[idx].metadata,
                        'wasDisputed': true,
                        'disputeResolvedAt': DateTime.now().toIso8601String(),
                        if (newStatus == 'completed') 'disputePaymentPending': true,
                      },
                    );
                    broLog('⚖️ Disputa resolvida via sync: ${order.id.substring(0, 8)} → $newStatus ($resolutionType)');
                    statusUpdated++;
                    // v801: publicar 30078 terminal — sem isso a ordem ficava
                    // 'disputed' nos relays (ou pior: republicada como PENDING
                    // pelo republish de eventId NULL) e continuava visível na
                    // marketplace mesmo após a resolução da mediadora. O
                    // terminal assinado por nós mata o zumbi em todos os
                    // relays. Idempotente (d-tag substituível).
                    _republishOrderEventWithTerminalStatus(_orders[idx], newStatus);
                  }
                }
              }
            } catch (e) {
              broLog('⚠️ fetchDisputeResolution error for ${order.id.substring(0, 8)}: $e');
            }
          }
          if (statusUpdated > 0) {
            _immediateNotify();
          }
        }
      } catch (e) {
        broLog('⚠️ dispute resolution sync exception: $e');
      }

      // v820c: PERSISTIR AGORA — antes da cauda de manutenção (billcode 90s,
      // repairs, nudges, renovações de invoice...). O sync era tudo-ou-nada:
      // o save só acontecia no FIM; um passe interrompido na cauda perdia o
      // status já aplicado e o usuário nunca via o botão destravar (disputa
      // 27c916e7, 17/11). Aplicou → salvou. A cauda pode morrer à vontade.
      try {
        await _saveOnlyUserOrders();
      } catch (e) {
        broLog('⚠️ v820c: save cedo falhou (não bloqueia): $e');
      }
      _throttledNotify();

      // v388: One-time migration of old encrypted billCode to plain text
      await _migrateBillCodeToPlainText();

      // v438: Send NIP-44 encrypted billCode for accepted orders (buyer side)
      try {
        // v664: 30s → 90s (mesmo motivo do provider sync — relays degradados).
        await _sendEncryptedBillCodeForAcceptedOrders().timeout(
          const Duration(seconds: 90),
          onTimeout: () {
            broLog('⏱️ _sendEncryptedBillCodeForAcceptedOrders timeout (90s)');
          },
        );
      } catch (e) {
        broLog('⚠️ _sendEncryptedBillCodeForAcceptedOrders exception: $e');
      }

      // v750: fast-lane — ordem recém-aceita não espera o próximo tick global
      _scheduleBillCodeFastLane();
      
      // AUTO-LIQUIDA��O v234: Tamb�m verificar no sync do usu�rio
      await _checkAutoLiquidation();
      
      // v132: Auto-pagamento de ordens liquidadas sem pagamento
      await _autoPayLiquidatedOrders();
      
      // Auto-pagamento em background do reembolso de disputa (resolved_provider)
      // v817: cada seção de manutenção em seu próprio try — um relay morto
      // (socket que não responde, ex.: apexcord fora 17/11) NUNCA mais mata
      // nem pendura o sync inteiro (o sync morria aqui e os status — incluindo
      // aceites — não aplicavam: ordem presa em "aguardando Bro", 906b67c1).
      try {
        await _autoPayDisputeReimbursements();
      } catch (e) {
        broLog('⚠️ sync: _autoPayDisputeReimbursements falhou (não bloqueia): $e');
      }

      // v801: auto-pagamento do VENCEDOR pós-resolução (sem botão)
      try {
        await _autoPayDisputeWinners();
      } catch (e) {
        broLog('⚠️ sync: _autoPayDisputeWinners falhou (não bloqueia): $e');
      }
      
      // v680: Auto-pagamento de cobranças de mediação do admin (resoluções)
      try {
        await _autoPayMediationCharges();
      } catch (e) {
        broLog('⚠️ sync: _autoPayMediationCharges falhou (não bloqueia): $e');
      }

      // v820f: reconciliar ordens 'completed' SEM pagamento liquidado ao
      // provedor — a ordem nem devia aparecer concluída sem isso; como já
      // aconteceu (98bc3e84), o pagamento acontece aqui, sozinho.
      try {
        await _reconcileCompletedUnpaidOrders();
      } catch (e) {
        broLog('⚠️ sync: _reconcileCompletedUnpaidOrders falhou (não bloqueia): $e');
      }

      // v699: marcar corridas perdidas (tira ordem fantasma das Minhas)
      // v983 [F3]: medir cada rotina (a rajada de ~4 s depois do
      // `[ReconcilePay] rodou`).
      final swLost = Stopwatch()..start();
      _markLostRaces();
      swLost.stop();

      // v716: curar providerId corrompido por aceite tardio (pre-v714)
      final swHeal = Stopwatch()..start();
      _healProviderIdFromProof();
      swHeal.stop();

      if (NostrOrderService.debugPerfLogForV983) {
        broLog('[PERF-MAINT] _markLostRaces=${swLost.elapsedMilliseconds}ms '
            '_healProviderIdFromProof=${swHeal.elapsedMilliseconds}ms');
      }
      
      // v957 [PERF]: manutencao em PARALELO.
      //
      // Antes eram 20 awaits SEQUENCIAIS com timeouts que somavam ~4 min no
      // pior caso (90+30+20+30+15+15+15+10). O usuario via "Sincronizando"

      // provedor aceitou 37s antes).
      //
      // As operacoes abaixo sao INDEPENDENTES entre si. Rodar em paralelo
      // corta o tempo para o MAIOR delas, nao a soma.
      //
      // NAO entram aqui as de DINHEIRO (_checkAutoLiquidation,
      // _autoPayLiquidatedOrders, _autoPayDispute*, _reconcileCompletedUnpaid)
      // - essas continuam sequenciais acima.
      // v960: _reconcilePlatformFees e de DINHEIRO (paga a taxa da
      // plataforma), entao NAO entra no grupo paralelo junto com as outras
      // rotinas de dinheiro. Mas tambem nao pode rodar ANTES do grupo: ela
      // tem um laco sequencial com 4 awaits por ordem, e somar o tempo dela
      // ao do grupo traria de volta o "Sincronizando" longo do v957.
      //
      // Solucao: disparar o grupo de manutencao primeiro e rodar a rotina de
      // dinheiro em paralelo COM ELE (sao independentes entre si).
      final swMaint = Stopwatch()..start();
      final manutencao = Future.wait([
        _cronV983('_renewInvoices', () => _renewInvoicesForLiquidatedAsProvider()).catchError((e) {
          broLog('sync: _renewInvoices falhou: $e');
        }),
        _cronV983('_autoRepairMissingOrderEvents', () =>
            _autoRepairMissingOrderEvents(
              allPendingOrders: <Order>[],
              userOrders: nostrOrders,
              providerOrders: <Order>[],
            )).timeout(const Duration(seconds: 30), onTimeout: () {
          broLog('v259: AUTO-REPAIR timeout (30s)');
        }).catchError((e) {
          broLog('v259: AUTO-REPAIR exception: $e');
        }),
        _cronV983('_fixCorruptedUserPubkeys', () => _fixCorruptedUserPubkeys())
            .timeout(const Duration(seconds: 20), onTimeout: () {
          broLog('v259: _fixCorruptedUserPubkeys timeout (20s)');
        }).catchError((e) {
          broLog('v259: _fixCorruptedUserPubkeys exception: $e');
        }),
        _cronV983('_republishUnpublished', () => _republishUnpublishedPendingOrders())
            .timeout(const Duration(seconds: 30), onTimeout: () {
          broLog('_republishUnpublishedPendingOrders timeout (30s)');
        }).catchError((e) {
          broLog('_republishUnpublishedPendingOrders exception: $e');
        }),
        _cronV983('_republishUnconfirmed', () => _republishUnconfirmedCompletions())
            .timeout(const Duration(seconds: 15), onTimeout: () {
          broLog('_republishUnconfirmedCompletions timeout (15s)');
        }).catchError((e) {
          broLog('_republishUnconfirmedCompletions exception: $e');
        }),
        _cronV983('_curarProvedor', () => _curarProvedorPeloPagamento())
            .timeout(const Duration(seconds: 30), onTimeout: () {
          broLog('v1003: _curarProvedorPeloPagamento timeout (30s)');
        }).catchError((e) {
          broLog('v1003: _curarProvedorPeloPagamento exception: $e');
        }),
        _cronV983('_limparMetadata', () => _limparMetadataPublicado())
            .timeout(const Duration(seconds: 30), onTimeout: () {
          broLog('v1003: _limparMetadataPublicado timeout (30s)');
        }).catchError((e) {
          broLog('v1003: _limparMetadataPublicado exception: $e');
        }),
        _cronV983('_handleRepublishReq', () => _handleIncomingRepublishRequests())
            .timeout(const Duration(seconds: 15), onTimeout: () {
          broLog('_handleIncomingRepublishRequests timeout (15s)');
        }).catchError((e) {
          broLog('_handleIncomingRepublishRequests exception: $e');
        }),
        _autoNudgeStuckOrders()
            .timeout(const Duration(seconds: 15), onTimeout: () {
          broLog('_autoNudgeStuckOrders timeout (15s)');
        }).catchError((e) {
          broLog('_autoNudgeStuckOrders exception: $e');
        }),
        _autoNudgeMissingBillCode()
            .timeout(const Duration(seconds: 10), onTimeout: () {
          broLog('_autoNudgeMissingBillCode timeout (10s)');
        }).catchError((e) {
          broLog('_autoNudgeMissingBillCode exception: $e');
        }),
      ]);

      // v1000: rotinas que buscam nos relays mas NÃO seguram o sync (o
      // "Sincronizando" longo do v957). Cada uma tem trava própria contra
      // execução dupla e relê a ordem depois de cada espera.
      // 1. Ordem presa em status de build de teste (R3) que o próprio
      //    comprador já concluiu.
      unawaited(_recuperarOrdensComStatusLegado().catchError((Object e) {
        broLog('v1000: recuperação de status legado exception: $e');
      }));
      // 2. Provedor reenvia o próprio comprovante que sumiu dos relays.
      unawaited(_reenviarComprovantesSumidos().catchError((Object e) {
        broLog('v1000: reenvio de comprovante exception: $e');
      }));

      // v960: a rotina de dinheiro roda em paralelo com a manutencao, mas
      // esperamos as duas antes de seguir. Se ela falhar, nao derruba o sync.
      await Future.wait([
        manutencao,
        _reconcilePlatformFees().catchError((e) {
          broLog('sync: _reconcilePlatformFees falhou: $e');
        }),
      ]);
      swMaint.stop();
      if (NostrOrderService.debugPerfLogForV983) {
        broLog('[PERF-MAINT] grupo paralelo + taxa = '
            '${swMaint.elapsedMilliseconds}ms');
      }

      // Ordenar por data (mais recente primeiro)
      _orders.sort((a, b) => b.createdAt.compareTo(a.createdAt));
      
      // SEGURAN�?�?�A CR�?TICA: Salvar apenas ordens do usu�?¡rio atual!
      // Isso evita que ordens de outros usu�?¡rios sejam persistidas localmente
      _debouncedSave();
      _lastUserSyncTime = DateTime.now();
      if (!_hasCompletedInitialSync) {
        _hasCompletedInitialSync = true;
      }
      // v552: limpar expectations cujo target ja foi alcancado pelo relay
      _reconcileSyncExpectations();
      _throttledNotify();
      
    } catch (e) {
    } finally {
      _isSyncingUser = false;
      _syncUserStartedAt = null; // v259: clear stale tracker
    }

    // v806: re-executar sync engolido durante o sync atual (uma vez, sem loop
    // infinito — o re-run limpa a flag antes de rodar).
    if (_userSyncQueued) {
      _userSyncQueued = false;
      broLog('🔁 v806: re-executando sync de usuário engolido durante sync anterior');
      unawaited(syncOrdersFromNostr(force: true));
    }

    // v521: authoritative ghost-order cleanup runs AFTER every sync, not only on login.
    // Fire-and-forget so it doesn't block the UI.
    if (_currentUserPubkey != null && _currentUserPubkey!.isNotEmpty) {
      final me = _currentUserPubkey!;
      unawaited(_removeGhostsAgainstNostr(me));
    }
  }

  /// v983 [P5]: insere uma ORDEM NOVA recebida em tempo real (kind 30078).
  ///
  /// ## Por que isto existe
  ///
  /// O [RT] assinava só `#p`/`authors` = eu, então ordem nova de outro
  /// usuário só aparecia no próximo poll. A lista de Disponíveis esperava

  /// perdia a corrida com o app aberto.
  ///
  /// Aqui validamos o evento e inserimos direto na lista — SEM sync.
  ///
  /// Validações (todas obrigatórias):
  /// - não é minha ordem;
  /// - status `pending` ou `payment_received`;
  /// - valor > 0;
  /// - não está na blocklist;
  /// - não está já na lista (dedup por id).
  void onRealtimeNewOrder(Map<String, dynamic> event) {
    try {
      final content = jsonDecode(event['content'] as String) as Map<String, dynamic>;
      if (content['type'] != 'bro_order') return;

      final orderId = content['orderId']?.toString() ?? '';
      if (orderId.isEmpty) return;

      // v983 [SEGURANÇA]: mesmas regras do caminho normal (eventToOrder).
      //
      // 1. O SIGNER é o dono. `content.userPubkey` é texto livre e pode
      //    ser forjado; se declarar outro dono, rejeita (v565, ~L2528).
      final signer = event['pubkey']?.toString() ?? '';
      if (signer.isEmpty) return;
      final claimed = content['userPubkey']?.toString() ?? '';
      if (claimed.isNotEmpty && claimed != signer) {
        broLog('🚫 v983 [RT]: spoofed 30078 rejeitado — '
            'signer=${signer.length >= 8 ? signer.substring(0, 8) : signer} '
            'claim=${claimed.length >= 8 ? claimed.substring(0, 8) : claimed}');
        return;
      }
      final userPubkey = signer;

      // 2. Não é minha ordem (eu não aceito a própria ordem — v770).
      if (userPubkey == _currentUserPubkey) return;

      final status = content['status']?.toString() ?? 'pending';
      if (status != 'pending' && status != 'payment_received') return;

      final amount = (content['amount'] as num?)?.toDouble() ?? 0;
      if (amount <= 0) return;

      // 3. Ordem pending com mais de 7 dias não entra (mesmo `maxOrderAge`
      //    do fetchPendingOrders, ~L3945). Republicação de ordem velha
      //    não pode reaparecer em Disponíveis.
      final criadaEm = DateTime.tryParse(content['createdAt']?.toString() ?? '') ??
          DateTime.now();
      if (status == 'pending' &&
          DateTime.now().difference(criadaEm) > const Duration(days: 7)) {
        broLog('⏰ v983 [RT]: ordem ${orderId.substring(0, 8)} expirada '
            '(${DateTime.now().difference(criadaEm).inDays} dias) — não entra');
        return;
      }

      if (_nostrOrderService.isOrderBlocklisted(orderId)) return;
      if (_availableOrdersForProvider.any((o) => o.id == orderId)) return;
      if (_orders.any((o) => o.id == orderId)) return;

      final order = Order(
        id: orderId,
        billType: content['billType']?.toString() ?? 'pix',
        billCode: content['billCode']?.toString() ?? '',
        amount: amount,
        btcAmount: (content['btcAmount'] as num?)?.toDouble() ?? 0,
        btcPrice: (content['btcPrice'] as num?)?.toDouble() ?? 0,
        providerFee: (content['providerFee'] as num?)?.toDouble() ?? 0,
        platformFee: (content['platformFee'] as num?)?.toDouble() ?? 0,
        total: (content['total'] as num?)?.toDouble() ?? amount,
        status: status,
        createdAt: criadaEm,
        userPubkey: userPubkey,
        eventId: event['id']?.toString(),
      );

      _availableOrdersForProvider.insert(0, order);
      broLog('⚡ v983 [RT]: ordem nova ${orderId.substring(0, 8)} inserida em Disponíveis (sem sync)');
      notifyListeners();
    } catch (e) {
      broLog('v983 [RT]: falha ao inserir ordem nova: $e');
    }
  }

  /// v437: Provider auto-nudge — detecta ordens presas em awaiting_confirmation
  /// e publica bro_republish_request para o customer re-publicar o completed.
  /// Totalmente automático, roda a cada sync. Throttle de 30min por ordem.
  Future<void> _autoNudgeStuckOrders() async {
    final privateKey = _nostrService.privateKey;
    if (privateKey == null || privateKey.isEmpty) return;
    if (_currentUserPubkey == null || _currentUserPubkey!.isEmpty) return;

    final now = DateTime.now();
    final stuckThreshold = now.subtract(const Duration(minutes: 10));
    final cutoff = now.subtract(const Duration(hours: 48));

    // Ordens onde sou provider, status awaiting_confirmation, > 10min, < 48h
    final stuck = _orders.where((o) {
      if (o.status != 'awaiting_confirmation') return false;
      if (o.providerId != _currentUserPubkey) return false;
      // v790: userPubkey vazio (snapshot) não pode passar — crasharia no
      // publishRepublishRequest e no log de sucesso abaixo.
      if (o.userPubkey == null || o.userPubkey!.isEmpty) return false;
      if (o.userPubkey == _currentUserPubkey) return false; // Não nudge a si mesmo
      if (o.createdAt.isBefore(cutoff)) return false;
      if (o.createdAt.isAfter(stuckThreshold)) return false; // Muito recente
      // Throttle: não nudge se já fez nos últimos 30min
      final lastNudge = _nudgedOrders[o.id];
      if (lastNudge != null && now.difference(lastNudge).inMinutes < _nudgeCooldownMinutes) return false;
      return true;
    }).toList();

    if (stuck.isEmpty) return;

    broLog('🔔 _autoNudgeStuckOrders: ${stuck.length} ordens presas, enviando republish request');

    for (final order in stuck) {
      try {
        final success = await _nostrOrderService.publishRepublishRequest(
          privateKey: privateKey,
          orderId: order.id,
          customerPubkey: order.userPubkey!,
        );
        if (success) {
          _nudgedOrders[order.id] = now;
          broLog('✅ Nudge enviado para ${order.id.substring(0, 8)} → customer ${order.userPubkey!.substring(0, 8)}');
        }
      } catch (e) {
        broLog('⚠️ Nudge falhou para ${order.id.substring(0, 8)}: $e');
      }
    }
  }

  /// v582: Provider-side fast nudge para o caso "billCode ausente após aceitar".
  /// Quando aceitamos uma ordem mas o billCode encriptado nunca chega via
  /// `accept_relay` push, ficamos presos em "Obtendo dados de pagamento".
  /// A cada sync, se >20s desde o accept e ainda sem billCode, pedimos para
  /// o buyer republicar. Cooldown de 60s (mais agressivo que o nudge geral)
  /// porque o usuário está olhando para um spinner.
  final Map<String, DateTime> _billCodeNudges = {};

  /// v582: Versão manual disparada por botão na UI (escape hatch).
  Future<bool> requestBillCodeAgain(String orderId) async {
    final privateKey = _nostrService.privateKey;
    if (privateKey == null || privateKey.isEmpty) return false;
    final order = _orders.firstWhere(
      (o) => o.id == orderId,
      orElse: () => Order(id: '', billType: '', billCode: '', amount: 0, btcAmount: 0, btcPrice: 0, providerFee: 0, platformFee: 0, total: 0, status: '', createdAt: DateTime.now()),
    );
    if (order.id.isEmpty) return false;
    if (order.userPubkey == null || order.userPubkey!.isEmpty) return false;
    try {
      final ok = await _nostrOrderService.publishRepublishRequest(
        privateKey: privateKey,
        orderId: order.id,
        customerPubkey: order.userPubkey!,
      );
      if (ok) _billCodeNudges[order.id] = DateTime.now();
      return ok;
    } catch (e) {
      broLog('⚠️ requestBillCodeAgain exception: $e');
      return false;
    }
  }

  Future<void> _autoNudgeMissingBillCode() async {
    if (_currentUserPubkey == null) return;
    final privateKey = _nostrService.privateKey;
    if (privateKey == null || privateKey.isEmpty) return;

    final now = DateTime.now();
    final stuck = _orders.where((o) {
      if (o.status != 'accepted') return false;
      if (o.providerId != _currentUserPubkey) return false;
      if (o.userPubkey == null || o.userPubkey!.isEmpty) return false;
      if (o.userPubkey == _currentUserPubkey) return false;
      if (o.billCode.isNotEmpty) return false; // já temos o código
      final accepted = o.acceptedAt;
      if (accepted == null) return false;
      // janela: entre 8s e 1h depois do accept (v583: era 20s, baixado para
      // detectar billCode ausente mais rápido — provider detail screen
      // polla a cada 10s, então primeiro nudge sai em ~10s pós-accept)
      final age = now.difference(accepted);
      if (age.inSeconds < 8 || age.inMinutes > 60) return false;
      // throttle: 15s entre nudges para o mesmo orderId (v583: era 60s)
      final last = _billCodeNudges[o.id];
      if (last != null && now.difference(last).inSeconds < 15) return false;
      return true;
    }).toList();

    if (stuck.isEmpty) return;
    broLog('🟧 _autoNudgeMissingBillCode: ${stuck.length} ordens sem billCode, pedindo republish');

    for (final order in stuck) {
      try {
        final ok = await _nostrOrderService.publishRepublishRequest(
          privateKey: privateKey,
          orderId: order.id,
          customerPubkey: order.userPubkey!,
        );
        if (ok) {
          _billCodeNudges[order.id] = now;
          broLog('✅ billCode nudge enviado para ${order.id.substring(0, 8)}');
        }
      } catch (e) {
        broLog('⚠️ billCode nudge falhou para ${order.id.substring(0, 8)}: $e');
      }
    }
  }

  /// v437: Customer auto-respond — detecta bro_republish_request do provider
  /// e re-publica o completed para ordens que já estão completed localmente.
  @visibleForTesting
  Future<void> debugHandleRepublishRequestsForV1004() =>
      _handleIncomingRepublishRequests();

  Future<void> _handleIncomingRepublishRequests() async {
    final requests = _nostrOrderService.pendingRepublishRequests;
    if (requests.isEmpty) return;

    final privateKey = _nostrService.privateKey;
    if (privateKey == null || privateKey.isEmpty) {
      _nostrOrderService.clearRepublishRequests();
      return;
    }

    broLog('📩 _handleIncomingRepublishRequests: ${requests.length} pedidos recebidos');

    // v811 Fix 3: processar no máximo 2 pedidos por ciclo. Cada pedido pode
    // disparar fetchAllAcceptsForOrder (timeout 10s) + publish; o loop
    // sequencial completo estourava o timeout externo de 15s (chamada em
    // syncOrders), derrubando o sync inteiro. O restante fica na fila para o
    // próximo ciclo (removeRepublishRequests remove só os processados).
    final batch = requests.take(2).toList();

    for (final orderId in batch) {
      final order = _orders.firstWhere(
        (o) => o.id == orderId,
        orElse: () => Order(id: '', billType: '', billCode: '', amount: 0, btcAmount: 0, btcPrice: 0, providerFee: 0, platformFee: 0, total: 0, status: '', createdAt: DateTime.now()),
      );
      if (order.id.isEmpty) continue;

      // Só re-publicar se somos o criador da ordem
      if (order.userPubkey != _currentUserPubkey) continue;

      // v774 (auditoria M2): o request tem que ter sido assinado pelo
      // PROVEDOR da ordem. Antes, qualquer pubkey publicava
      // bro_republish_request e disparava re-envio do billcode (spam +
      // vazamento de timing de quem é o comprador). Autor desconhecido ou
      // ≠ providerId → ignora.
      final reqAuthor = _nostrOrderService.pendingRepublishRequestAuthors[orderId];
      if (reqAuthor == null || reqAuthor != order.providerId) {
        broLog('🛡️ v774: republish request de ${reqAuthor?.substring(0, 8) ?? "desconhecido"} ignorado — não é o provedor da ordem ${orderId.substring(0, 8)}');
        // v983 [P6]: marcar como rejeitado. Sem isto o sync re-adicionava o
        // pedido a cada ~23 s e este log repetia a noite toda.
        _nostrOrderService.markRepublishRequestRejected(orderId);
        continue;
      }

      // v582: Se a ordem está accepted SEM billCode entregue, re-enviar
      // o billCode encriptado direto (provider está preso em "Obtendo dados").
      // v798 (incidente 5095634d): este ramo era a PORTA DO VAZAMENTO —
      // entregava pro providerId LOCAL sem verificar o canônico. Com o
      // providerId local corrompido pro perdedor, o perdedor nudgava (v774
      // passava, pois reqAuthor == providerId local) e recebia o billcode
      // DEPOIS de o canônico já ter pago e completado. Agora:
      // (a) trava de ouro (billcode_locked) bloqueia qualquer re-envio;
      // (b) verificação canônica fail-closed antes de qualquer entrega.
      if (order.status == 'accepted' &&
          order.providerId != null &&
          order.providerId!.isNotEmpty &&
          order.billCode.isNotEmpty) {
        // v798 (a): trava de ouro — complete/prova do canônico já chegou.
        if (order.metadata?['billcode_locked'] == true) {
          final lockedTo = order.metadata?['billcode_locked_to']?.toString() ?? '';
          broLog('🔒 v798: re-envio de billCode de ${orderId.substring(0, 8)} BLOQUEADO — trava de ouro ativa (canônico=${lockedTo.isNotEmpty ? lockedTo.substring(0, 8) : "?"}).');
          continue;
        }
        try {
          // v798 (b): verificação canônica — mesmo padrão fail-closed da v438.
          final allAccepts = await _nostrOrderService
              .fetchAllAcceptsForOrder(order.id)
              .timeout(const Duration(seconds: 10), onTimeout: () => <String>[]);
          if (allAccepts.isEmpty) {
            broLog('🛡️ v798: ${orderId.substring(0, 8)} — aceites vazios/timeout no re-envio v582. NÃO entregando (fail-closed).');
            continue;
          }
          final canonical = allAccepts.first;
          final coverage = _nostrOrderService.lastAcceptsRelayCoverage;
          if (coverage < 2) {
            broLog('🛡️ v798: ${orderId.substring(0, 8)} — só $coverage relay(s) responderam no re-envio. Adiando (fail-closed).');
            continue;
          }
          if (canonical != order.providerId) {
            // providerId local ≠ canônico: curar a referência e NÃO entregar
            // neste ciclo — o pipeline v438 entrega com as proteções completas
            // (janela de propagação, quórum 30s, watchtower).
            broLog('🚨 v798: ${orderId.substring(0, 8)} — providerId local (${order.providerId!.substring(0, 8)}) ≠ canônico (${canonical.substring(0, 8)}) no re-envio. Curando referência; entrega fica pro pipeline v438.');
            final idxH = _orders.indexWhere((o) => o.id == order.id);
            if (idxH != -1) {
              _orders[idxH] = _orders[idxH].copyWith(providerId: canonical);
              await _saveOnlyUserOrders();
              _immediateNotify();
            }
            continue;
          }
          final ok = await _nostrOrderService.publishEncryptedBillCode(
            privateKey: privateKey,
            orderId: order.id,
            billCode: order.billCode,
            providerPubkey: canonical, // v798: SEMPRE o canônico
            orderUserPubkey: _currentUserPubkey!,
          );
          broLog('${ok ? "✅" : "⚠️"} v582 re-send billCode nip44 para ${orderId.substring(0, 8)} (ok=$ok, canônico)');
          // Marca como sent independente de ok — próximo sync tenta de novo.
          final idx = _orders.indexWhere((o) => o.id == order.id);
          if (idx != -1) {
            final meta = Map<String, dynamic>.from(_orders[idx].metadata ?? {});
            meta['billCode_nip44_sent'] = true;
            meta['billCode_nip44_sent_to'] = canonical; // v798: auditoria
            meta['billCode_nip44_sent_at'] = DateTime.now().millisecondsSinceEpoch;
            _orders[idx] = _orders[idx].copyWith(metadata: meta);
          }
        } catch (e) {
          broLog('⚠️ v582 re-send billCode exception: $e');
        }
        continue;
      }

      // Só re-publicar se a ordem está completed localmente
      if (order.status != 'completed') {
        broLog('⏭️ Nudge para ${orderId.substring(0, 8)}: status local é ${order.status}, ignorando');
        continue;
      }

      try {
        await _nostrOrderService.updateOrderStatus(
          privateKey: privateKey,
          orderId: order.id,
          newStatus: 'completed',
          providerId: order.providerId,
          orderUserPubkey: order.userPubkey,

          paymentProof: atestadoParaRepublicar(order, _currentUserPubkey),
        );
        broLog('✅ Re-publicado completed via nudge para ${orderId.substring(0, 8)}');
      } catch (e) {
        broLog('⚠️ Falha re-publish via nudge para ${orderId.substring(0, 8)}: $e');
      }
    }

    // v811 Fix 3: remover da fila apenas os pedidos processados neste ciclo;
    // os demais (além do batch de 2) permanecem para o próximo ciclo.
    // v1004: e marcar como atendidos — o mesmo pedido não volta.
    _nostrOrderService.markRepublishRequestsHandled(batch);
    _nostrOrderService.removeRepublishRequests(batch);
  }

  /// v436: Re-publicar confirmações de ordens completed que falharam no Nostr
  /// Quando o usuário confirma (paga invoice) mas o publish Nostr falha,
  /// o provedor nunca recebe a atualização. Essa função re-publica
  /// v437: Re-publica ordens 'pending' que foram criadas localmente
  /// mas cuja publicação Nostr falhou (sem eventId e sem providerId).
  Future<void> _republishUnpublishedPendingOrders() async {
    final privateKey = _nostrService.privateKey;
    if (privateKey == null || privateKey.isEmpty) return;

    // Diagnóstico: listar TODAS as ordens não-terminais
    final nonTerminal = _orders.where((o) => !['completed', 'cancelled', 'liquidated', 'disputed'].contains(o.status)).toList();
    broLog('🔍 _republishUnpublished: ${nonTerminal.length} ordens não-terminais de ${_orders.length} total');
    for (final o in nonTerminal) {
      // v790: userPubkey vazio (snapshot R5b) crashava aqui a cada sync.
      broLog('🔍  order ${o.id.substring(0, 8)}: status=${o.status}, eventId=${o.eventId != null && o.eventId!.isNotEmpty ? "SET" : "NULL"}, userPubkey=${(o.userPubkey != null && o.userPubkey!.length >= 8) ? o.userPubkey!.substring(0, 8) : (o.userPubkey == null ? "null" : "empty")}, currentUser=${_currentUserPubkey?.substring(0, 8) ?? "null"}, providerId=${o.providerId ?? "null"}');
    }

    // v437: Re-publicar ordens ativas sem eventId (publish falhou na criação)
    // v801: 'disputed' e ordens já resolvidas por mediação NUNCA republicam
    // (mesmo filtro do republishLocalOrdersToNostr — zumbi pós-disputa).
    final candidates = _orders.where((o) =>
      !['completed', 'cancelled', 'liquidated', 'disputed'].contains(o.status) &&
      o.status != 'disputed' &&
      (o.metadata?['wasDisputed'] != true) &&
      (o.metadata?['disputeResolvedAt'] == null) &&
      (o.eventId == null || o.eventId!.isEmpty) &&
      o.userPubkey == _currentUserPubkey
    ).toList();

    if (candidates.isEmpty) return;
    broLog('🔄 _republishUnpublishedPendingOrders: ${candidates.length} ordens sem eventId para publicar');

    for (final candidate in candidates) {
      // v983 [P4]: reler a ordem do estado ATUAL antes de publicar.
      //
      // A lista `candidates` foi capturada antes do loop. Se o status mudou
      // no meio (ex.: `pending` -> `payment_received`), publicar o objeto
      // capturado regride o status nos relays. Foi o que aconteceu com a

      // `payment_received` das 21:01:24.
      final idxNow = _orders.indexWhere((o) => o.id == candidate.id);
      if (idxNow == -1) continue;
      final order = _orders[idxNow];

      // v983 [P4]: nao republicar ordem recem-criada (o publish inicial
      // ainda pode estar em voo) nem ordem que ja ganhou eventId.
      if (order.eventId != null && order.eventId!.isNotEmpty) continue;
      if (DateTime.now().difference(order.createdAt).inSeconds < 60) {
        broLog('⏳ v983: ${order.id.substring(0, 8)} criada ha <60s — publish inicial ainda em voo, pulando');
        continue;
      }

      try {
        final publishedEventId = await _nostrOrderService.republishOrderWithStatus(
          privateKey: privateKey,
          order: order,
          newStatus: order.status,
          providerId: order.providerId,
        );
        if (publishedEventId != null) {
          broLog('✅ Ordem ${order.id.substring(0, 8)} publicada (status=${order.status})');
          // v663: GRAVAR o eventId — sem isso a ordem ficava eventId=NULL pra
          // sempre e era republicada a cada sync em loop infinito (floodeava
          // os relays até rate-limit ban — ex.: Damus baniu o app).
          final idx = _orders.indexWhere((o) => o.id == order.id);
          if (idx != -1) {
            _orders[idx] = _orders[idx].copyWith(eventId: publishedEventId);
            await _saveOnlyUserOrders();
          }
        } else {
          broLog('❌ Ordem ${order.id.substring(0, 8)} publish FALHOU');
        }
      } catch (e) {
        broLog('⚠️ Retry publish ${order.id.substring(0, 8)} falhou: $e');
      }
    }
  }

  /// v436: Garante que o counterparty receba a confirmação de completed.
  /// o status completed para todas as ordens recentes onde somos o criador.
  /// v983 [F4]: publica a lista de Disponiveis e so entao espera o
  /// historico do provedor - e so UMA vez por sessao.
  ///
  /// Medido: `fetchProviderOrders` levava 38-50 s no fallback de relay. Como
  /// as tres buscas estavam no mesmo `Future.wait`, a lista de Disponiveis so

  /// a rodinha girava enquanto outro provedor pegava a ordem.
  ///
  /// Depois da primeira carga o historico continua sendo buscado, mas em
  /// segundo plano: o sync nao espera por ele. As ordens que ele trouxer
  /// entram pelo merge aditivo do R5b (`onBackgroundReconcile`), que ja
  /// notifica a UI.
  @visibleForTesting
  Future<List<Order>> _aguardarHistoricoDoProvedor(
    Future<List<Order>> Function() historico, {
    required void Function() publicarDisponiveis,
  }) async {
    publicarDisponiveis();
    if (_providerHistoryLoadedThisSession) {
      // v983 [N1]: NAO disparar de novo. Antes o future era criado e o
      // resultado descartado - o fallback de relay (38-50 s) rodava todo
      // ciclo e podia sobrepor. O historico agora so e buscado quando a
      // tela de historico pedir (`forceProviderHistoryForV983`).
      //
      // Recebe uma FACTORY, nao um Future: assim "nao disparar" e observavel
      // no teste (o future nem chega a ser criado).
      return const [];
    }
    final ordens = await historico();
    if (ordens.isNotEmpty) _providerHistoryLoadedThisSession = true;
    return ordens;
  }

  @visibleForTesting
  Future<List<Order>> debugAguardarHistoricoDoProvedorForV983(
    Future<List<Order>> Function() historico, {
    required void Function() publicarDisponiveis,
  }) =>
      _aguardarHistoricoDoProvedor(historico,
          publicarDisponiveis: publicarDisponiveis);

  /// v983 [F3]: busca as provas de entrega de varias ordens AO MESMO TEMPO.
  ///
  /// Medido no aparelho (build 984, tela apagada): 3 ordens completed sem
  /// prova local, cada uma pagando `fetchProofFromRelay` com timeout de 6 s,
  /// davam **16.793 ms** em sequencia - a maior rajada da thread da tela em
  /// todo o ciclo de manutencao (as outras 9 rotinas somavam 9-532 ms).
  ///
  /// Em paralelo o custo passa a ser o da busca mais lenta, nao a soma.
  /// `null` = nao precisou buscar (ja havia prova local) ou a busca falhou.
  @visibleForTesting
  Future<List<Map<String, String>?>> _buscarProvasEmParalelo(
    List<Order> ordens,
  ) =>
      Future.wait(ordens.map((o) async {
        final temLocal =
            (o.metadata?['paymentProof'] as String?)?.isNotEmpty == true ||
            (o.metadata?['proofImage'] as String?)?.isNotEmpty == true ||
            o.metadata?['proofReceivedAt'] != null;
        if (temLocal) return null;
        try {
          final override = proofFetchOverrideForV983;
          if (override != null) return await override(o.id);
          return await _nostrOrderService
              .fetchProofFromRelay(o.id)
              .timeout(const Duration(seconds: 6), onTimeout: () => null);
        } catch (_) {
          return null;
        }
      }));

  /// v983 [F3]: roda o auto-repair para teste.
  @visibleForTesting
  Future<void> debugAutoRepairForV983() => _autoRepairMissingOrderEvents(
        allPendingOrders: const [],
        userOrders: const [],
        providerOrders: const [],
      );

  /// v983 [F3]: roda a republicacao de `completed` para teste.
  @visibleForTesting
  Future<void> debugRepublishUnconfirmedForV983() =>
      _republishUnconfirmedCompletions();

  @visibleForTesting
  Future<List<Map<String, String>?>> debugBuscarProvasEmParaleloForV983(
    List<Order> ordens,
  ) =>
      _buscarProvasEmParalelo(ordens);

  Future<void> _republishUnconfirmedCompletions() async {
    final privateKey = _nostrService.privateKey;
    if (privateKey == null || privateKey.isEmpty) return;
    if (_currentUserPubkey == null || _currentUserPubkey!.isEmpty) return;
    
    // Encontrar ordens onde: somos o criador, status local é completed, últimas 48h
    final cutoff = DateTime.now().subtract(const Duration(hours: 48));
    final candidates = _orders.where((o) {
      if (o.status != 'completed') return false;
      if (o.userPubkey != _currentUserPubkey) return false; // Só ordens que criamos
      if (o.createdAt.isBefore(cutoff)) return false; // Só recentes
      return true;
    }).toList();
    
    if (candidates.isEmpty) return;

    // v885 [PERF-SYNC-3]: cooldown por ordem. Antes, TODA ordem completed das
    // ultimas 48h era republicada a CADA sync (a cada ~45s). Medicao 28/11:
    // 69 execucoes em ~10 min, 8 republicacoes da mesma ordem (561f1e17).
    // Isso e parte do aquecimento e do trafego de relay.
    //
    // Agora: no maximo 1 republicacao por ordem a cada 30 min. O evento
    // replaceable (#d unico) ja garante que republicar nao duplica no relay ?
    // o problema era o volume de escritas, nao a corretude.
    final now = DateTime.now();
    final toRepublish = candidates.where((o) {
      final last = _completionRepublishThrottle[o.id];
      if (last != null && now.difference(last).inMinutes < 30) return false;
      return true;
    }).toList();

    if (toRepublish.isEmpty) return;

    broLog('🔄 _republishUnconfirmedCompletions: ${toRepublish.length} de ${candidates.length} ordens completed para re-publicar');

    // v983 [F3]: buscar as provas EM PARALELO.
    final swProva = Stopwatch()..start();
    final provas = await _buscarProvasEmParalelo(toRepublish);
    swProva.stop();
    final swPub = Stopwatch()..start();

    for (var oi = 0; oi < toRepublish.length; oi++) {
      final order = toRepublish[oi];
      _completionRepublishThrottle[order.id] = now;
                try {
        // v779 (M1): validar PROVA antes de republicar completion. Sem prova,
        // a republicacao e amplificador: um 'completed' sem comprovante
        // espalhado pros relays na frente do counterparty. Fail-closed: sem
        // prova local E sem prova no relay, NAO republica (fica local;
        // re-publica quando a prova chegar via sync/watchtower).
        final hasLocalProof =
            (order.metadata?['paymentProof'] as String?)?.isNotEmpty == true ||
            (order.metadata?['proofImage'] as String?)?.isNotEmpty == true ||
            order.metadata?['proofReceivedAt'] != null;
        // v983 [F3]: prova ja buscada em paralelo acima.
        final relayProof = provas[oi];
        final proofAuthor = relayProof?['senderPubkey']?.toString() ?? '';
        if (!hasLocalProof && proofAuthor.isEmpty) {
          broLog('v779-M1: ${order.id.substring(0, 8)} SEM prova (local+relay) - completion NAO republicada');
          continue;
        }
        // v983 [F3]: NAO esperar a publicacao.
        //
        // Medido no aparelho (build 984): depois de paralelizar a busca de
        // prova (20 ms), o custo virou a PUBLICACAO - 14.601 ms para 2
        // ordens. `updateOrderStatus` espera o relay mais lento (15 s de
        // prazo) e ainda repete uma vez quando o relay nao responde.
        //
        // A republicacao de `completed` e manutencao IDEMPOTENTE: o evento e
        // replaceable (#d unico) e a ordem ja esta concluida localmente. Nao
        // ha dinheiro em jogo - so o anuncio do comprovante. Segurar a
        // thread da tela por 15 s para reanunciar nao paga.
        //
        // O throttle de 30 min por ordem ja foi marcado acima, entao disparar
        // sem esperar nao vira tempestade de publicacoes.
        final publicar = republishPublishOverrideForV983 ??
            (({required String orderId, String? paymentProof}) =>
                _nostrOrderService.updateOrderStatus(
                  privateKey: privateKey,
                  orderId: orderId,
                  newStatus: 'completed',
                  providerId: order.providerId,
                  orderUserPubkey: order.userPubkey,
                  paymentProof: paymentProof,
                ));
        unawaited(publicar(
              orderId: order.id,
              paymentProof: order.metadata?['paymentPreimage'] as String?,
            )
            .then((ok) => broLog(ok
                ? '✅ Re-publicado completed para ${order.id.substring(0, 8)}'
                : '⚠️ Re-publicacao de ${order.id.substring(0, 8)} sem OK de relay'))
            .catchError((Object e) => broLog(
                '⚠️ Falha ao re-publicar completed para ${order.id.substring(0, 8)}: $e')));
      } catch (e) {
        broLog('⚠️ Falha ao re-publicar completed para ${order.id.substring(0, 8)}: $e');
      }
    }
    swPub.stop();
    if (NostrOrderService.debugPerfLogForV983) {
      broLog('[PERF-F3] prova=${swProva.elapsedMilliseconds}ms '
          'publicacao=${swPub.elapsedMilliseconds}ms '
          '(${toRepublish.length} ordens)');
    }
  }

  /// Verificar se um status �?© mais recente que outro
  @visibleForTesting
  bool debugIsStatusMoreRecentForV962(String novo, String atual) =>
      _isStatusMoreRecent(novo, atual);

  /// v962b: `true` quando um evento 'disputed' NAO pode ser aplicado porque
  /// a ordem foi cancelada PELA MEDIACAO (nao pelo comprador).
  ///
  /// O auditor apontou o caso de dinheiro que a regra ampla quebrava:
  ///
  /// - Comprador cancela ANTES de o sync mostrar o aceite.
  /// - O app do provedor ignora esse cancelamento (regra do v708) e o
  ///   provedor paga o boleto.
  /// - Se a disputa do provedor for ignorada, os sats do comprador ficam
  ///   livres (ordem encerrada nao trava saldo) e o provedor nao recebe ?
  ///   nem pela mediacao, porque a busca de resolucao so roda para ordens
  ///   em disputa.
  ///
  /// Por isso o bloqueio vale SO quando a ordem ja tem resolucao de
  /// disputa (`disputeResolvedAt` ou `wasDisputed`). Cancelamento manual
  /// continua aceitando a disputa.
  static bool _blocksDisputedOverResolvedCancel(Order order, String newStatus) {
    if (newStatus != 'disputed') return false;
    if (order.status != 'cancelled') return false;
    return order.metadata?['disputeResolvedAt'] != null ||
        order.metadata?['wasDisputed'] == true;
  }

  @visibleForTesting
  bool debugBlocksDisputedOverResolvedCancelForV962(
          Order order, String newStatus) =>
      _blocksDisputedOverResolvedCancel(order, newStatus);

  /// v1000: status gravados por um build de TESTE que a linha principal não
  /// tem. 'accept_expired' veio do R3 (v816, branch test/r3-perf-integration:
  /// "aceite expira em 1h sem prova"). O iPhone rodou esse build e a ordem

  ///
  /// Nada no app atual tira a ordem desse status: `_isStatusMoreRecent`
  /// recusa qualquer status novo quando não conhece o atual. Com hash de
  /// pagamento e sem status terminal, ela trava o saldo para sempre
  /// (`committedSats`).
  static const Set<String> statusLegados = {'accept_expired'};

  DateTime? _ultimaRecuperacaoDeLegado;
  Future<void>? _recuperacaoDeLegadoEmCurso;

  /// v1000: as rotinas v1000 rodam sem segurar o sync. O teste espera as que
  /// estão em andamento para conferir o resultado (e não passar à toa).
  @visibleForTesting
  Future<void> debugAguardarRotinasV1000() async {
    final emCurso = [_recuperacaoDeLegadoEmCurso, _reenvioDeComprovanteEmCurso]
        .whereType<Future<void>>()
        .toList();
    await Future.wait(emCurso.map((f) => f.catchError((Object _) {})));
  }

  /// v1000: uma execução por vez; quem chega no meio recebe a que já roda.
  Future<void> _recuperarOrdensComStatusLegado() {
    final emCurso = _recuperacaoDeLegadoEmCurso;
    if (emCurso != null) return emCurso;
    final f = _recuperarOrdensComStatusLegadoAgora()
        .whenComplete(() => _recuperacaoDeLegadoEmCurso = null);
    _recuperacaoDeLegadoEmCurso = f;
    return f;
  }

  /// v1000: leva para `completed` a ordem com status legado que o PRÓPRIO
  /// comprador já concluiu (30080 'completed' assinado por ele).
  ///
  /// É o que o sync normal faria se o evento ainda estivesse na janela de 14
  /// dias. Sem conclusão assinada pelo comprador, a ordem fica como está
  /// (travada). Voltar para 'accepted' traria o comprovante antigo do
  /// provedor como `awaiting_confirmation` com a data dele, e a
  /// auto-liquidação de 36h pagaria na hora, sem o comprador decidir.
  Future<void> _recuperarOrdensComStatusLegadoAgora() async {
    final eu = _currentUserPubkey;
    if (eu == null || eu.isEmpty) return;
    final ids = _orders
        .where((o) => statusLegados.contains(o.status) && o.userPubkey == eu)
        .map((o) => o.id)
        .toSet()
        .toList();
    if (ids.isEmpty) return;
    final agora = DateTime.now();
    final ultima = _ultimaRecuperacaoDeLegado;
    if (ultima != null &&
        agora.difference(ultima) < const Duration(minutes: 10)) {
      return;
    }
    _ultimaRecuperacaoDeLegado = agora;

    final conclusoes =
        await _nostrOrderService.fetchConclusoesDoComprador(eu, ids);
    var mudou = false;
    for (final id in ids) {
      final idx = _orders.indexWhere((o) => o.id == id);
      if (idx == -1) continue;
      final atual = _orders[idx];
      if (!statusLegados.contains(atual.status)) continue;
      final ts = conclusoes[id];
      if (ts == null) {
        broLog('v1000: ${id.substring(0, 8)} com status legado '
            '"${atual.status}" e sem conclusão do comprador nos relays — '
            'continua travada');
        continue;
      }
      final concluidaEm = DateTime.fromMillisecondsSinceEpoch(ts * 1000);
      _orders[idx] = atual.copyWith(
        status: 'completed',
        completedAt: atual.completedAt ?? concluidaEm,
        metadata: {
          ...?atual.metadata,
          'statusLegadoRecuperado': atual.status,
        },
      );
      mudou = true;
      broLog('v1000: ${id.substring(0, 8)} "${atual.status}" -> completed '
          '(concluída pelo comprador em ${concluidaEm.toIso8601String()})');
    }
    if (mudou) {
      await _saveOrders();
      _throttledNotify();
    }
  }

  /// v1000: comprovante que SUMIU dos relays é reenviado pelo provedor.
  ///
  /// O comprador só vê o comprovante pelo 30081 do provedor. Quando ele some
  /// dos relays (relay fora do ar, base perdida, evento quebrado), a ordem
  /// fica em "aguardando confirmação" sem foto e nada reenvia: o provedor
  /// guarda o comprovante no aparelho, e o AUTO-REPAIR (v253) republica só o

  /// (NIP-40 de 30 dias antes da v864) e o Android seguia sem a foto em 09/12.
  ///
  /// Devolve o comprovante a reenviar, ou null se a ordem não se qualifica.
  @visibleForTesting
  static String? comprovanteParaReenviar(Order o, String eu,
      {String? doCache, DateTime? agora}) {
    if (o.providerId != eu) return null;
    // O mediador nunca age como provedor: o 30081 dele trocaria o Bro.
    if (eu == AppConfig.adminPubkey) return null;
    final dono = o.userPubkey;
    // Sem o comprador não há como cifrar: o comprovante sairia em claro.
    if (dono == null || dono.isEmpty || dono == eu) return null;
    if (o.status != 'awaiting_confirmation' && o.status != 'liquidated') {
      return null;
    }
    final m = o.metadata ?? const <String, dynamic>{};
    // Perdedor de corrida nunca publica comprovante (v820d/v993).
    if (m['lostRace'] == true) return null;
    if (m['providerPaymentReceived'] == true ||
        m['autoPaymentCompleted'] == true) {
      return null;
    }
    // v1001: o MEU aceite assinado nomeia o comprador. Ordem que diz outro
    // veio de um 30078 que não é o que eu aceitei: nunca cifro para ele.
    final doMeuAceite = m['compradorNoMeuAceite'];
    if (doMeuAceite is String && doMeuAceite.isNotEmpty && doMeuAceite != dono) {
      return null;
    }
    // Janela de 30 dias desde o envio: cada conferência baixa o 30081
    // (~90 KB). Ordem parada há mais tempo não justifica o tráfego...
    if ((agora ?? DateTime.now()).difference(_enviadoEm(o)) >
        const Duration(days: 30)) {
      // v1001: ...a não ser que o comprador AINDA espere o comprovante e eu
      // saiba quem ele é: enviei daqui (`proofSentAt`) ou o meu aceite

      // relays (NIP-40 de 30 dias antes da v864) e o comprador esperava havia
      // 81 dias. Conferência de ordem antiga visível: a cada 7 dias.
      final seiQuemE = m['proofSentAt'] != null || doMeuAceite == dono;
      if (o.status != 'awaiting_confirmation' || !seiQuemE) return null;
    }
    for (final v in [m['proofImage'], m['paymentProof'], doCache]) {
      if (v is String &&
          v.isNotEmpty &&
          !v.startsWith('[encrypted:') &&
          // Acima do limite do NIP-44 a cifra falha; o reenvio não publica
          // em texto claro, então nem confere.
          v.length <= 0xFFFF &&
          ProofPayload.isImageBase64(v)) {
        return v;
      }
    }
    return null;
  }

  Future<void>? _reenvioDeComprovanteEmCurso;

  /// v1000: quando o comprovante foi enviado (para a janela de 30 dias).
  static DateTime _enviadoEm(Order o) {
    final m = o.metadata ?? const <String, dynamic>{};
    return DateTime.tryParse(m['proofSentAt']?.toString() ?? '') ??
        DateTime.tryParse(m['completedAt']?.toString() ?? '') ??
        o.createdAt;
  }

  /// v1000: quando conferir de novo cada ordem (gravado na ordem, vale entre
  /// aberturas do app).
  static const String chaveProximaConferenciaDoComprovante =
      'comprovanteProximaConferencia';

  @visibleForTesting
  Future<void> debugReenviarComprovantesForV1000() =>
      _reenviarComprovantesSumidos();

  void _marcarProximaConferencia(String orderId, Duration daqui) {
    final i = _orders.indexWhere((x) => x.id == orderId);
    if (i == -1) return;
    _orders[i] = _orders[i].copyWith(metadata: {
      ...?_orders[i].metadata,
      chaveProximaConferenciaDoComprovante:
          DateTime.now().add(daqui).toIso8601String(),
    });
  }

  /// v1000: uma execução por vez (sync do usuário e do provedor chamam);
  /// quem chega no meio recebe a que já roda.
  Future<void> _reenviarComprovantesSumidos() {
    final emCurso = _reenvioDeComprovanteEmCurso;
    if (emCurso != null) return emCurso;
    final f = _reenviarComprovantesSumidosAgora()
        .whenComplete(() => _reenvioDeComprovanteEmCurso = null);
    _reenvioDeComprovanteEmCurso = f;
    return f;
  }

  /// v1000: confere até 2 ordens por vez e republica o MEU 30081 quando
  /// nenhum relay que respondeu o tem. Comprovante visível: próxima conferência
  /// em 24 h (7 dias se tiver mais de 30 dias). Reenviado, sem resposta ou
  /// falha: em 30 min.
  ///
  /// Vai o MESMO comprovante e a invoice mais recente do provedor
  /// (`providerInvoice`, mantida pela renovação v447). Sem invoice_refresh:
  /// um refresh com invoice velha passaria na frente da nova no
  /// `fetchOrderCompleteEvent`.
  Future<void> _reenviarComprovantesSumidosAgora() async {
    final eu = _currentUserPubkey;
    final privateKey = _nostrService.privateKey;
    if (eu == null || eu.isEmpty || privateKey == null || privateKey.isEmpty) {
      return;
    }
    final agora = DateTime.now();
    final lote = <String>[];
    for (final o in _orders) {
      if (lote.length >= 2) break;
      final proxima = DateTime.tryParse(
          o.metadata?[chaveProximaConferenciaDoComprovante]?.toString() ??
              '');
      if (proxima != null && agora.isBefore(proxima)) continue;
      if (comprovanteParaReenviar(o, eu,
              doCache: _proofImageCache[o.id], agora: agora) !=
          null) {
        lote.add(o.id);
      }
    }
    if (lote.isEmpty) return;
    for (final id in lote) {
      final curto = id.substring(0, 8);
      final visivel = await _nostrOrderService.meuComprovanteNosRelays(id, eu);
      if (visivel == true) {
        // v1001: ordem de mais de 30 dias (só reenviada quando o comprador
        // ainda espera) é conferida a cada 7 dias, não todo dia.
        final i = _orders.indexWhere((x) => x.id == id);
        final antiga = i != -1 &&
            agora.difference(_enviadoEm(_orders[i])) > const Duration(days: 30);
        _marcarProximaConferencia(
            id, antiga ? const Duration(days: 7) : const Duration(hours: 24));
        continue;
      }
      if (visivel == null) {
        _marcarProximaConferencia(id, const Duration(minutes: 30));
        continue;
      }
      // Veto do watchtower (v758): se ele sabe que o canônico é outro, não
      // publico. Desconhecido ou fora do ar segue (o comprovante é meu).
      var vetado = false;
      try {
        final wt = await ApiService()
            .get('/canonical/$id')
            .timeout(const Duration(seconds: 6), onTimeout: () => null);
        final canon = wt != null && wt['known'] == true
            ? wt['canonical']?.toString() ?? ''
            : '';
        if (canon.isNotEmpty && canon != eu) {
          vetado = true;
          broLog('v1000: comprovante de $curto NÃO reenviado — canônico '
              'é ${canon.substring(0, 8)}');
        }
      } catch (_) {}
      if (vetado) {
        _marcarProximaConferencia(id, const Duration(hours: 24));
        continue;
      }
      // A renovação de invoice (v447) e a marcação de corrida perdida (v699)
      // rodam em paralelo e podem ter mudado a ordem nas esperas acima. Com a
      // renovação em andamento, a invoice nova pode já estar no relay e ainda
      // não gravada aqui: um 30081 agora levaria a velha com horário mais novo
      // (o comprador pega o evento mais novo). Fica para o próximo sync.
      if (_isRenewingInvoices) continue;
      final i = _orders.indexWhere((x) => x.id == id);
      if (i == -1) continue;
      final atual = _orders[i];
      final prova = comprovanteParaReenviar(atual, eu,
          doCache: _proofImageCache[id], agora: DateTime.now());
      if (prova == null) continue;
      broLog('v1000: comprovante de $curto sumiu dos relays — reenviando');
      final ok = await _nostrOrderService
          .completeOrderOnNostr(
            order: atual,
            providerPrivateKey: privateKey,
            proofImageBase64: prova,
            providerInvoice: atual.metadata?['providerInvoice'] as String?,
            e2eId: atual.metadata?['e2eId'] as String?,
            publicarInvoiceRefresh: false,
          )
          .timeout(const Duration(seconds: 30), onTimeout: () => false);
      _marcarProximaConferencia(id, const Duration(minutes: 30));
      broLog(ok
          ? 'v1000: comprovante de $curto reenviado'
          : 'v1000: falha ao reenviar comprovante de $curto');
    }
    await _saveOrders();
  }

  /// v1000: este aparelho enviou o comprovante da ordem como provedor.
  static bool _enviouComprovanteDaqui(Order o) {
    final m = o.metadata;
    if (m == null) return false;
    if (m['proofSentAt'] != null) return true;
    for (final k in const ['proofImage', 'paymentProof']) {
      final v = m[k];
      if (v is String && ProofPayload.isImagePayload(v)) return true;
    }
    return false;
  }

  /// v1000: uma entrada por id, na posição da primeira. Fica a cópia de
  /// status mais avançado; comprovante que só a outra cópia tem é mantido.
  ///

  /// travado contava 2 × 28.318 sats.
  List<Order> _semOrdensRepetidas(List<Order> lista) {
    final posicao = <String, int>{};
    final saida = <Order>[];
    final grupos = <String, List<Order>>{};
    for (final o in lista) {
      final i = posicao[o.id];
      if (i == null) {
        posicao[o.id] = saida.length;
        saida.add(o);
        continue;
      }
      final atual = saida[i];
      // Só aloca grupo a partir da segunda ocorrência.
      final grupo = grupos[o.id];
      if (grupo == null) {
        grupos[o.id] = [atual, o];
      } else {
        grupo.add(o);
      }
      final novaVence = _isStatusMoreRecent(o.status, atual.status);
      saida[i] = novaVence
          ? _comComprovanteDe(o, atual)
          : _comComprovanteDe(atual, o);
    }
    for (final entry in grupos.entries) {
      final i = posicao[entry.key]!;
      saida[i] = _comVinculoDeReciboUnico(saida[i], entry.value)
          .retainingLocalCoordinator(entry.value, _currentUserPubkey);
    }
    return saida;
  }

  /// v1012 (C65): depois de escolher status/comprovantes como antes, só
  /// recupera o vínculo local de recibo quando o ganhador não tem metadata de
  /// taxa nem referência local, o dono ativo é o mesmo e há UMA única
  /// referência válida no grupo (mesmo id/dono). Conflito (2+ referências,
  /// inclusive local x metadata na mesma cópia), metadata já presente no
  /// ganhador ou cópia de outra conta não recupera. Não altera metadata nem
  /// pagamento.
  Order _comVinculoDeReciboUnico(Order ganhador, List<Order> copias) {
    final ativo = _currentUserPubkey;
    if (ativo == null || ativo.isEmpty) return ganhador;
    if (ganhador.userPubkey != ativo) return ganhador;
    final mdGanhador = ganhador.metadata?['feePaymentHash'];
    if (mdGanhador != null && mdGanhador.toString().isNotEmpty) {
      return ganhador;
    }
    if (ganhador.feeReferenceForReceipt != null) return ganhador;
    final refs = <String>{};
    Order? origem;
    for (final c in copias) {
      if (identical(c, ganhador)) continue;
      if (c.userPubkey != ativo) continue;
      final md = Order.validReceiptLink(c.metadata?['feePaymentHash']);
      final local = Order.validReceiptLink(c.feeReferenceForReceipt);
      // Conflito local x metadata na própria cópia: não importa nada.
      if (md != null && local == null) return ganhador;
      if (md != null) refs.add(md);
      if (local != null) {
        refs.add(local);
        origem ??= c;
      }
    }
    if (refs.length != 1 || origem == null) return ganhador;
    return ganhador.retainingLocalReceiptOf(origem, ativo);
  }

  @visibleForTesting
  List<Order> debugSemOrdensRepetidasForC65(List<Order> lista) =>
      _semOrdensRepetidas(lista);

  static Order _comComprovanteDe(Order fica, Order sai) {
    final deSai = sai.metadata;
    if (deSai == null || deSai.isEmpty) return fica;
    final meta = <String, dynamic>{...?fica.metadata};
    var mudou = false;
    for (final k in const [
      'proofImage',
      'paymentProof',
      'proofImage_nip44',
      'proofImage_senderPubkey',
      'encryption',
    ]) {
      final v = deSai[k];
      if (v is! String || v.isEmpty) continue;
      final atual = meta[k];
      final vazio = atual is! String || atual.isEmpty;
      final soMarcador = atual is String &&
          atual.startsWith('[encrypted:') &&
          !v.startsWith('[encrypted:');
      if (vazio || soMarcador) {
        meta[k] = v;
        mudou = true;
      }
    }
    return mudou ? fica.copyWith(metadata: meta) : fica;
  }

  bool _isStatusMoreRecent(String newStatus, String currentStatus) {
    // CORRE�?�?��?�?O: Apenas status FINAIS n�?£o podem regredir
    // accepted e awaiting_confirmation PODEM evoluir para completed/liquidated
    // CORRE�?�?��?�?O CR�?TICA: 'cancelled' �?© estado TERMINAL absoluto
    // Nada pode sobrescrever cancelled (exceto disputed)
    // v962b: 'disputed' NAO reabre ordem cancelada PELA MEDIACAO.
    //

    // de 07/11 14:20 continua nos relays. A cada sync ele voltava, esta
    // funcao dizia "disputed vence cancelled", o status local virava
    // 'disputed', o guard v811 trocava para 'cancelled' e o republish
    // publicava 'cancelled' de novo ? a cada ~1,5 min, para sempre.
    //
    // A resolucao da disputa (07/11 13:28) e ANTERIOR ao evento 'disputed'
    // (14:20): o provedor reabriu a disputa DEPOIS de ela ser resolvida.
    //
    // ATENCAO: esta funcao NAO recebe a ordem, entao nao consegue ver se o
    // cancelamento veio da mediacao. A regra "cancelada pela mediacao nao
    // reabre" fica em `_blocksDisputedOverResolvedCancel`, chamada nos
    // pontos onde a ordem esta disponivel. Aqui mantemos a regra antiga
    // porque o cancelamento MANUAL do comprador PRECISA aceitar a disputa
    // do provedor (cenario de dinheiro: comprador cancela antes do sync
    // mostrar o aceite, provedor paga o boleto, e sem a disputa os sats do
    // comprador ficam livres e o provedor nao recebe).
    if (currentStatus == 'cancelled') {
      return newStatus == 'disputed';
    }
    // Se o novo status �?© 'cancelled', SEMPRE aceitar (cancelamento �?© a�?§�?£o expl�?­cita do usu�?¡rio)
    if (newStatus == 'cancelled') {
      // v708: cancel SO de estados iniciais. Antes: "sempre aceitar" — um
      // cancel sobrescrevia disputa RESOLVIDA e ordem em andamento (caso
      // 33ed1ced: provedor pagou o boleto, mediacao deu ganho a ele, e o
      // usuario cancelou 4h depois ficando com os sats).
      return currentStatus.isEmpty || currentStatus == 'draft' || currentStatus == 'pending';
    }
    // CORRE��O v349: disputed pode transicionar para completed/cancelled (resolu��o)
    if (currentStatus == 'disputed') {
      // v719: disputed → cancelled VOLTA a valer — é o fluxo resolved_user da
      // mediação (33ed1ced). O cancel MANUAL segue bloqueado nas pontas (v708).
      return newStatus == 'completed' || newStatus == 'cancelled';
    }
    // Status finais N�O regridem  completed/liquidated � definitivo
    const finalStatuses = ['completed', 'liquidated'];
    if (finalStatuses.contains(currentStatus)) {
      return false;
    }
    // disputed vence sobre status N�O-FINAIS
    if (newStatus == 'disputed') {
      return currentStatus != 'disputed';
    }
    
    // Ordem de progress�?£o de status (SEM cancelled - tratado separadamente acima):
    // draft -> pending -> payment_received -> accepted -> processing -> awaiting_confirmation -> completed/liquidated
    const statusOrder = [
      'draft',
      'pending', 
      'payment_received', 
      'accepted', 
      'processing',
      'awaiting_confirmation',  // Bro enviou comprovante, aguardando valida�?§�?£o do usu�?¡rio
      'completed',
      'liquidated',  // Auto-liquida�?§�?£o ap�?³s 36h
    ];
    final newIndex = statusOrder.indexOf(newStatus);
    final currentIndex = statusOrder.indexOf(currentStatus);
    
    // Se algum status n�?£o est�?¡ na lista, considerar como n�?£o sendo mais recente
    if (newIndex == -1 || currentIndex == -1) return false;
    
    return newIndex > currentIndex;
  }

  /// Republicar ordens locais que n�?£o t�?ªm eventId no Nostr
  /// �?štil para migrar ordens criadas antes da integra�?§�?£o Nostr
  /// SEGURAN�?�?�A: S�?³ republica ordens que PERTENCEM ao usu�?¡rio atual!
  /// v951: exp?e os candidatos a republica??o para teste.
  ///
  /// O filtro ? a parte que importa: ordem terminal N?O pode voltar como
  /// PENDING para os provedores.
  @visibleForTesting
  List<Order> debugRepublishCandidatesForV951() =>
      _republishCandidates();

  /// v951: filtro de candidatos a republica??o (extra?do para teste).
  List<Order> _republishCandidates() {
    if (_currentUserPubkey == null || _currentUserPubkey!.isEmpty) {
      return const [];
    }
    return _orders.where((order) {
      if (order.userPubkey != _currentUserPubkey) return false;
      if (order.status == 'disputed') return false;
      final meta = order.metadata ?? const {};
      if (meta['wasDisputed'] == true ||
          meta['disputeResolvedAt'] != null) {
        return false;
      }
      const terminal = {'completed', 'cancelled', 'liquidated'};
      if (terminal.contains(order.status)) return false;
      if (order.eventId == null || order.eventId!.isEmpty) return true;
      return false;
    }).toList();
  }

  Future<int> republishLocalOrdersToNostr() async {
    final privateKey = _nostrService.privateKey;
    if (privateKey == null) {
      return 0;
    }
    
    if (_currentUserPubkey == null || _currentUserPubkey!.isEmpty) {
      return 0;
    }
    
    int republished = 0;
    
    // PERFORMANCE: Coletar ordens a republicar e fazer em paralelo
    final ordersToRepublish = _republishCandidates();
    
    if (ordersToRepublish.isEmpty) return 0;
    
    final results = await Future.wait(
      ordersToRepublish.map((order) => _nostrOrderService.publishOrder(
        order: order,
        privateKey: privateKey,
      ).catchError((_) => null)),
    );
    
    for (int i = 0; i < results.length; i++) {
      final eventId = results[i];
      if (eventId != null) {
        final order = ordersToRepublish[i];
        final index = _orders.indexWhere((o) => o.id == order.id);
        if (index != -1) {
          _orders[index] = order.copyWith(
            eventId: eventId,
            userPubkey: _currentUserPubkey,
          );
          republished++;
        }
      }
    }
    
    if (republished > 0) {
      await _saveOrders();
      _throttledNotify();
    }
    
    return republished;
  }

  // ==================== AUTO RECONCILIATION ====================

  /// Reconcilia�?§�?£o autom�?¡tica de ordens baseada em pagamentos do Breez SDK
  /// 
  /// Esta fun�?§�?£o analisa TODOS os pagamentos (recebidos e enviados) e atualiza
  /// os status das ordens automaticamente:
  /// 
  /// 1. Pagamentos RECEBIDOS â�?��?? Atualiza ordens 'pending' para 'payment_received'
  ///    (usado quando o Bro paga via Lightning - menos comum no fluxo atual)
  /// 
  /// 2. Pagamentos ENVIADOS â�?��?? Atualiza ordens 'awaiting_confirmation' para 'completed'
  ///    (quando o usu�?¡rio liberou BTC para o Bro ap�?³s confirmar prova de pagamento)
  /// 
  /// A identifica�?§�?£o �?© feita por:
  /// - paymentHash (se dispon�?­vel) - mais preciso
  /// - Valor aproximado + timestamp (fallback)
  Future<Map<String, int>> autoReconcileWithBreezPayments(List<Map<String, dynamic>> breezPayments) async {
    
    int pendingReconciled = 0;
    int completedReconciled = 0;
    
    // Separar pagamentos por dire�?§�?£o
    final receivedPayments = breezPayments.where((p) {
      final type = p['type']?.toString() ?? '';
      final direction = p['direction']?.toString() ?? '';
      return direction == 'RECEBIDO' || type.toLowerCase().contains('receive');
    }).toList();
    
    final sentPayments = breezPayments.where((p) {
      final type = p['type']?.toString() ?? '';
      final direction = p['direction']?.toString() ?? '';
      return direction == 'ENVIADO' || type.toLowerCase().contains('send');
    }).toList();
    
    
    // ========== RECONCILIAR PAGAMENTOS RECEBIDOS ==========
    // (ordens pending que receberam pagamento)
    final pendingOrders = _orders.where((o) => o.status == 'pending').toList();
    
    for (final order in pendingOrders) {
      final expectedSats = (order.btcAmount * 100000000).toInt();
      
      // Tentar match por paymentHash primeiro (mais seguro)
      if (order.paymentHash != null && order.paymentHash!.isNotEmpty) {
        for (final payment in receivedPayments) {
          final paymentHash = payment['paymentHash']?.toString();
          if (paymentHash == order.paymentHash) {
            await updateOrderStatus(
              orderId: order.id,
              status: 'payment_received',
              metadata: {
                'reconciledAt': DateTime.now().toIso8601String(),
                'reconciledFrom': 'auto_reconcile_received',
                'paymentHash': paymentHash,
              },
            );
            pendingReconciled++;
            break;
          }
        }
      }
    }
    
    // ========== RECONCILIAR PAGAMENTOS ENVIADOS ==========
    // DESATIVADO: Esta se�?§�?£o auto-completava ordens sem confirma�?§�?£o do usu�?¡rio.
    // Matchava por valor aproximado (5% toler�?¢ncia), o que causava falsos positivos.
    // A confirma�?§�?£o de pagamento DEVE ser feita MANUALMENTE pelo usu�?¡rio.
    
    
    if (pendingReconciled > 0 || completedReconciled > 0) {
      await _saveOrders();
      _throttledNotify();
    }
    
    return {
      'pendingReconciled': pendingReconciled,
      'completedReconciled': completedReconciled,
    };
  }

  /// Callback chamado quando o Breez SDK detecta um pagamento ENVIADO
  /// DESATIVADO v1.0.129+232: Este callback causava auto-complete indevido!
  /// A ordem DEVE ser completada APENAS via _handleConfirmPayment (tela de ordem)
  /// O problema: qualquer pagamento enviado (inclusive para outros fins) podia
  /// ser matchado por valor e auto-completar uma ordem sem confirma��o do usu�rio.
  Future<void> onPaymentSent({
    required String paymentId,
    required int amountSats,
    String? paymentHash,
  }) async {
    broLog('OrderProvider.onPaymentSent: $amountSats sats (hash: ${paymentHash ?? "N/A"})');
    broLog('onPaymentSent: Auto-complete DESATIVADO (v1.0.129+232)');
    broLog('   Ordens s� podem ser completadas via confirma��o manual do usu�rio');
    // N�O fazer nada - a confirma��o � feita via _handleConfirmPayment na tela de ordem
    // que j� chama updateOrderStatus('completed') ap�s o pagamento ao provedor ser confirmado
  }

  /// RECONCILIA�?�?��?�?O FOR�?�?�ADA - Analisa TODAS as ordens e TODOS os pagamentos
  /// Use quando ordens antigas n�?£o est�?£o sendo atualizadas automaticamente
  /// 
  /// Esta fun�?§�?£o �?© mais agressiva que autoReconcileWithBreezPayments:
  /// - Verifica TODAS as ordens n�?£o-completed (incluindo pending antigas)
  /// - Usa match por valor com toler�?¢ncia maior (10%)
  /// - Cria lista de pagamentos usados para evitar duplica�?§�?£o
  Future<Map<String, dynamic>> forceReconcileAllOrders(List<Map<String, dynamic>> breezPayments) async {
    
    int updated = 0;
    final usedPaymentIds = <String>{};
    final reconciliationLog = <Map<String, dynamic>>[];
    
    broLog('ðŸ�?��? forceReconcileAllOrders: ${breezPayments.length} pagamentos');
    
    // Separar por tipo
    final receivedPayments = breezPayments.where((p) {
      final type = p['type']?.toString() ?? '';
      final direction = p['direction']?.toString() ?? '';
      final isReceived = direction == 'RECEBIDO' || 
                         type.toLowerCase().contains('receive') ||
                         type.toLowerCase().contains('received');
      return isReceived;
    }).toList();
    
    final sentPayments = breezPayments.where((p) {
      final type = p['type']?.toString() ?? '';
      final direction = p['direction']?.toString() ?? '';
      final isSent = direction == 'ENVIADO' || 
                     type.toLowerCase().contains('send') ||
                     type.toLowerCase().contains('sent');
      return isSent;
    }).toList();
    
    
    // CORRE�?�?��?�?O CR�?TICA: Para pagamentos ENVIADOS (que marcam como completed),
    // s�?³ verificar ordens que EU CRIEI (sou o userPubkey)
    final currentUserPubkey = _nostrService.publicKey;
    
    // Buscar TODAS as ordens n�?£o finalizadas
    final ordersToCheck = _orders.where((o) => 
      o.status != 'completed' && 
      o.status != 'cancelled'
    ).toList();
    
    for (final order in ordersToCheck) {
      final sats = (order.btcAmount * 100000000).toInt();
      final isMine = order.userPubkey == currentUserPubkey;
    }
    
    // ========== VERIFICAR CADA ORDEM ==========
    
    for (final order in ordersToCheck) {
      final expectedSats = (order.btcAmount * 100000000).toInt();
      final orderId = order.id.substring(0, 8);
      
      
      // Determinar qual lista de pagamentos verificar baseado no status
      List<Map<String, dynamic>> paymentsToCheck;
      String newStatus;
      
      if (order.status == 'pending' || order.status == 'payment_received') {
        // Para ordens pending - procurar em pagamentos RECEBIDOS
        // (no fluxo atual do Bro, isso �?© menos comum)
        paymentsToCheck = receivedPayments;
        newStatus = 'payment_received';
      } else {
        // DESATIVADO: N�?£o auto-completar ordens accepted/awaiting_confirmation
        // Usu�?¡rio deve confirmar recebimento MANUALMENTE
        continue;
      }
      
      // Procurar pagamento correspondente
      bool found = false;
      for (final payment in paymentsToCheck) {
        final paymentId = payment['id']?.toString() ?? '';
        
        // Pular se j�?¡ foi usado
        if (usedPaymentIds.contains(paymentId)) continue;
        
        final paymentAmount = (payment['amount'] is int) 
            ? payment['amount'] as int 
            : int.tryParse(payment['amount']?.toString() ?? '0') ?? 0;
        
        final status = payment['status']?.toString() ?? '';
        
        // S�?³ considerar pagamentos completados
        if (!status.toLowerCase().contains('completed') && 
            !status.toLowerCase().contains('complete') &&
            !status.toLowerCase().contains('succeeded')) {
          continue;
        }
        
        // Toler�?¢ncia de 10% para match (mais agressivo)
        final tolerance = (expectedSats * 0.10).toInt().clamp(100, 10000);
        final diff = (paymentAmount - expectedSats).abs();
        
        
        if (diff <= tolerance) {
          
          // Marcar pagamento como usado
          usedPaymentIds.add(paymentId);
          
          // Uma associação manual por valor não prova que faltou a taxa.
          // Preservar o estado anterior sem enviar nem fabricar confirmação.
          
          // Atualizar ordem
          await updateOrderStatus(
            orderId: order.id,
            status: newStatus,
            metadata: {
              ...?order.metadata,
              'reconciledAt': DateTime.now().toIso8601String(),
              'reconciledFrom': 'force_reconcile',
              'paymentAmount': paymentAmount,
              'paymentId': paymentId,
            },
          );
          
          reconciliationLog.add({
            'orderId': order.id,
            'oldStatus': order.status,
            'newStatus': newStatus,
            'paymentAmount': paymentAmount,
            'expectedAmount': expectedSats,
            'platformFeeSent': order.metadata?['platformFeeSent'],
          });
          
          updated++;
          found = true;
          break;
        }
      }
      
      if (!found) {
      }
    }
    
    
    if (updated > 0) {
      await _saveOrders();
      _throttledNotify();
    }
    
    return {
      'updated': updated,
      'log': reconciliationLog,
    };
  }

  /// For�?§ar status de uma ordem espec�?­fica para 'completed'
  /// Use quando voc�?ª tem certeza que a ordem foi paga mas o sistema n�?£o detectou
  Future<bool> forceCompleteOrder(String orderId) async {
    final index = _orders.indexWhere((o) => o.id == orderId);
    if (index == -1) {
      return false;
    }
    
    final order = _orders[index];
    
    // A ação corrige apenas o estado. Não cria uma nova cobrança.
    
    _orders[index] = order.copyWith(
      status: 'completed',
      completedAt: DateTime.now(),
      metadata: {
        ...?order.metadata,
        'forcedCompleteAt': DateTime.now().toIso8601String(),
        'forcedBy': 'user_manual',
      },
    );
    
    await _saveOrders();
    
    // Republicar no Nostr
    await _publishOrderToNostr(_orders[index]);
    
    _throttledNotify();
    return true;
  }

  // ==================== v552: Sync expectations (FCM push -> spinner UX) ====================

  /// Returns true if this order is currently waiting for a relay sync to
  /// confirm a status transition that was just announced via FCM push.
  bool isSyncing(String orderId) => _syncExpectations.containsKey(orderId);

  /// Returns the status the UI is waiting for, or null if not syncing.
  String? expectedStatusForSyncing(String orderId) =>
      _syncExpectations[orderId]?.expectedStatus;

  /// Marks an order as syncing toward [expectedStatus]. Triggered by an FCM
  /// push (see main.dart onMessage). Schedules a [_syncExpectationTimeout]
  /// timer that auto-clears the expectation if the relay does not deliver
  /// the matching event in time. Idempotent: re-marking the same order
  /// resets the timer.
  ///
  /// IMPORTANT: this method does NOT trigger a fetch by itself. The fetch
  /// is already triggered by OrderRealtimeService.onOrderEvent (wired in
  /// main.dart Builder) and by foreground polling.
  void markSyncing(String orderId, String expectedStatus) {
    if (orderId.isEmpty || expectedStatus.isEmpty) return;

    // If the order is already at or past the expected status, no need to
    // signal syncing — the relay already delivered (or local state is
    // ahead of the push).
    final existing = getOrderById(orderId);
    if (existing != null) {
      if (existing.status == expectedStatus ||
          _isStatusMoreRecent(existing.status, expectedStatus)) {
        return;
      }
    }

    // Cancel any previous timer for this order before replacing.
    _syncExpectations[orderId]?.timer?.cancel();
    // vSEC: se o mapa estiver cheio, remover a entrada MAIS ANTIGA antes de
    // adicionar — bound de memória/timers em caso de flood de pushes.
    if (_syncExpectations.length >= _syncExpectationsMaxSize &&
        !_syncExpectations.containsKey(orderId)) {
      String? oldestId;
      DateTime? oldestAt;
      _syncExpectations.forEach((id, e) {
        if (oldestAt == null || e.triggeredAt.isBefore(oldestAt!)) {
          oldestAt = e.triggeredAt;
          oldestId = id;
        }
      });
      if (oldestId != null) {
        _syncExpectations[oldestId]?.timer?.cancel();
        _syncExpectations.remove(oldestId);
      }
    }
    final exp = _SyncExpectation(
      expectedStatus: expectedStatus,
      triggeredAt: DateTime.now(),
    );
    exp.timer = Timer(_syncExpectationTimeout, () {
      if (_syncExpectations[orderId] == exp) {
        _syncExpectations.remove(orderId);
        _throttledNotify();
      }
    });
    _syncExpectations[orderId] = exp;
    _throttledNotify();
  }

  /// Internal: clears expectations whose target was reached after a sync.
  /// Called at the end of every sync cycle.
  /// v553: also RESETS the timeout timer when partial progress is detected
  /// (status advanced but didn't yet reach the expected target). Prevents
  /// the spinner from disappearing mid-flight on slow relay deliveries
  /// (e.g. pending -> accepted -> awaiting_confirmation can take >20s).
  void _reconcileSyncExpectations() {
    if (_syncExpectations.isEmpty) return;
    final toClear = <String>[];
    _syncExpectations.forEach((orderId, exp) {
      final order = getOrderById(orderId);
      if (order == null) return;
      // Clear when actual status reached the expectation OR went past it
      // (e.g. expected 'awaiting_confirmation' but already 'completed').
      if (order.status == exp.expectedStatus ||
          _isStatusMoreRecent(order.status, exp.expectedStatus)) {
        toClear.add(orderId);
        return;
      }
      // Partial progress: status changed since last reconcile but still
      // behind the expectation. Reset the timer so the spinner stays.
      if (exp.lastSeenStatus != order.status) {
        exp.lastSeenStatus = order.status;
        exp.timer?.cancel();
        exp.timer = Timer(_syncExpectationTimeout, () {
          if (_syncExpectations[orderId] == exp) {
            _syncExpectations.remove(orderId);
            _throttledNotify();
          }
        });
      }
    });
    for (final id in toClear) {
      _syncExpectations[id]?.timer?.cancel();
      _syncExpectations.remove(id);
    }
  }

  /// Maps an FCM order_update subtype to the Order.status the app expects
  /// to see in the next sync. Returns null for unknown subtypes.
  static String? expectedStatusForSubtype(String subtype) {
    switch (subtype) {
      case 'accepted':
        return 'accepted';
      case 'awaiting_confirmation':
      case 'payment_submitted':
        return 'awaiting_confirmation';
      case 'completed':
        return 'completed';
      case 'cancelled':
        return 'cancelled';
      case 'disputed':
        return 'disputed';
      case 'liquidated':
        return 'liquidated';
      default:
        return null;
    }
  }

  @override
  void dispose() {
    // v552: cancel sync expectation timers to prevent leaks.
    for (final exp in _syncExpectations.values) {
      exp.timer?.cancel();
    }
    _syncExpectations.clear();
    _disposed = true;
    _receiptSessionEpoch++;
    _uninstallReceiptObserver();
    feeLinkRevision.dispose();
    _saveDebounceTimer?.cancel();
    _notifyDebounceTimer?.cancel();
    super.dispose();
  }
}

/// v552: Tracks an in-flight sync expectation triggered by an FCM push.
class _SyncExpectation {
  final String expectedStatus;
  final DateTime triggeredAt;
  Timer? timer;
  // v553: tracks the last order.status observed during reconcile, so we
  // can detect partial progress and reset the timer accordingly.
  String? lastSeenStatus;
  _SyncExpectation({required this.expectedStatus, required this.triggeredAt});
}

/// v976: o que fazer com uma ordem marcada como "provedor pago".
enum DecisaoPagamentoProvedor {
  /// Algum pagamento da ordem liquidou: o provedor recebeu.
  jaPago,

  /// Algum pagamento esta em transito: esperar, nao pagar de novo.
  esperar,

  /// Nenhum pagamento da ordem liquidou nem esta pendente: pagar.
  pagarDeNovo,
}
