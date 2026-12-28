import 'dart:async';
import 'dart:convert';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:nostr/nostr.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:bro_app/services/event_signature_cache.dart';
import 'package:bro_app/services/log_utils.dart';
import '../config.dart';

/// Real-time Nostr WebSocket subscription for order events.
/// Maintains persistent connections to relays and triggers callbacks
/// when new order events arrive (accept, payment, billCode, complete, dispute).
class OrderRealtimeService {
  static final OrderRealtimeService _instance = OrderRealtimeService._internal();
  factory OrderRealtimeService() => _instance;
  OrderRealtimeService._internal();

  // v793: espelha NostrOrderService._relays (ordens operam em apexcord/fly —
  // damus 521 e nos.lol instáveis deixaram o RT cego pros eventos nossos).
  // Fonte única: AppConfig.orderRelays (em TEST_ENV vira só o relay local).
  static List<String> get _relays => AppConfig.orderRelays;

  final Map<String, WebSocketChannel> _connections = {};
  final Set<String> _processedEventIds = {};
  String? _pubkey;
  bool _isRunning = false;
  Timer? _reconnectTimer;
  Timer? _cleanupTimer;
  int _eventsThisSecond = 0;
  int _lastSecond = 0;
  static const int _maxEventsPerSecond = 20;

  // Callback when a new order event arrives — triggers sync
  void Function()? onOrderEvent;

  /// v983 [P5]: callback de ORDEM NOVA (kind 30078) de outro usuário.
  ///
  /// Recebe o evento cru. O provider valida (não é minha, valor > 0, não
  /// está na blocklist) e insere direto na lista de Disponíveis — sem
  /// disparar o sync completo, que leva 40–50 s.
  void Function(Map<String, dynamic> event)? onNewOrderEvent;

  // v552: Callback when an order_update FCM push arrives.
  // Carries the orderId + subtype so the OrderProvider can mark the order
  // as "syncing" with an expected target status, allowing the UI to show
  // a spinner/placeholder while the relay sync catches up.
  void Function(String orderId, String subtype)? onOrderPush;

  // Nostr event kinds for orders
  static const int _kindOrder = 30078;
  static const int _kindAccept = 30079;
  static const int _kindPaymentProof = 30080;
  static const int _kindComplete = 30081;

  /// v983 [P5]: assinar ordens NOVAS (kind 30078) de outros usuários.
  ///
  /// Ligado só quando o modo Bro está ativo — quem não é provedor não
  /// precisa receber todas as ordens do mundo. Sem isto, ordem nova só
  /// aparecia no próximo poll (40–50 s) e o provedor perdia a corrida.
  bool watchNewOrders = false;

  /// v983 [P5]: backoff exponencial por relay morto.
  ///
  /// Antes o `_checkReconnect` tentava reconectar a nos.lol a cada 30 s,
  /// para sempre (45 reconexões medidas no log). Agora cada relay tem o seu
  /// contador de falhas e o intervalo dobra até 10 min.
  final Map<String, int> _reconnectFailures = {};
  final Map<String, DateTime> _nextReconnectAt = {};
  static const Duration _maxReconnectBackoff = Duration(minutes: 10);

  /// v983 [RT]: expoe o estado do backoff para teste.
  @visibleForTesting
  int debugReconnectFailuresForV983(String relay) =>
      _reconnectFailures[relay] ?? 0;

  @visibleForTesting
  DateTime? debugNextReconnectForV983(String relay) => _nextReconnectAt[relay];

  @visibleForTesting
  void debugResetBackoffForV983() {
    _reconnectFailures.clear();
    _nextReconnectAt.clear();
  }

  @visibleForTesting
  void debugCheckReconnectForV983() => _checkReconnect();

  @visibleForTesting
  void debugHandleMessageForV983(String relay, dynamic message) =>
      _handleMessage(relay, message);

  @visibleForTesting
  void debugSetRunningForV983(String pubkey) {
    _pubkey = pubkey;
    _isRunning = true;
  }

  @visibleForTesting
  void debugClearConnectionsForV983() => _connections.clear();

  /// v983: simula uma falha de conexao (o `onError` do stream).
  @visibleForTesting
  void debugSimulateFailureForV983(String relay) {
    _connections.remove(relay);
  }

  /// v983 [P5]: liga/desliga a assinatura de ordens novas.
  void setWatchNewOrders(bool value) {
    if (watchNewOrders == value) return;
    watchNewOrders = value;
    broLog('[RT] watchNewOrders = $value');
    // Reassinar para aplicar/remover o filtro 3.
    if (_isRunning) {
      for (final url in _connections.keys.toList()) {
        try { _connections[url]?.sink.close(); } catch (_) {}
        _connections.remove(url);
      }
      for (final url in _relays) {
        _connectAndSubscribe(url);
      }
    }
  }

  /// Start listening for real-time order events
  void start(String pubkey, {void Function()? onEvent}) {
    if (_isRunning && _pubkey == pubkey) return;

    _pubkey = pubkey;
    onOrderEvent = onEvent;
    _isRunning = true;

    broLog('[RT] OrderRealtimeService starting for ${pubkey.substring(0, 16)}...');

    // Connect to all relays
    for (final url in _relays) {
      _connectAndSubscribe(url);
    }

    // Reconnect check every 30s
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      _checkReconnect();
    });

    // Cleanup old event IDs every 5 min to prevent memory leak
    _cleanupTimer?.cancel();
    _cleanupTimer = Timer.periodic(const Duration(minutes: 5), (_) {
      if (_processedEventIds.length > 500) {
        // Keep last 200 IDs instead of clearing all — prevents re-notification
        final keep = _processedEventIds.toList().sublist(_processedEventIds.length - 200);
        _processedEventIds.clear();
        _processedEventIds.addAll(keep);
        broLog('[RT] Trimmed processedEventIds to ${_processedEventIds.length}');
      }
    });
  }

  /// Stop listening
  void stop() {
    _isRunning = false;
    _reconnectTimer?.cancel();
    _cleanupTimer?.cancel();
    for (final channel in _connections.values) {
      try { channel.sink.close(); } catch (_) {}
    }
    _connections.clear();
    _processedEventIds.clear();
    broLog('[RT] OrderRealtimeService stopped');
  }

  void _connectAndSubscribe(String url) {
    if (_connections.containsKey(url)) return;
    if (_pubkey == null) return;

    try {
      final channel = WebSocketChannel.connect(Uri.parse(url));
      _connections[url] = channel;

      // v860: `WebSocketChannel.connect` NÃO lança de forma síncrona — a falha
      // chega como erro ASSÍNCRONO. Sem este `ready` aguardado, um relay morto
      // (damus 503, nos.lol timeout) gerava "Unhandled Exception:
      // WebSocketException" no logcat a cada tentativa de reconexão (a cada
      // 30s), poluindo o log e mascarando erros reais.
      // NÃO re-lançar: o erro já é tratado aqui e o `onError` do stream cobre
      // o resto. Re-lançar dentro do catchError vira Unhandled Exception.
      unawaited(channel.ready.catchError((Object e) {
        broLog('[RT] Falha ao conectar em $url: $e');
        _connections.remove(url);
      }));

      channel.stream.listen(
        (message) => _handleMessage(url, message),
        onError: (error) {
          broLog('[RT] Error on $url: $error');
          _connections.remove(url);
        },
        onDone: () {
          _connections.remove(url);
        },
      );

      // Subscribe to order events where I'm tagged (#p = my pubkey)
      final subId = 'rt_orders_${DateTime.now().millisecondsSinceEpoch}';
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

      // Filter 1: Events tagged to me (I'm buyer or provider)
      final filter1 = {
        'kinds': [_kindAccept, _kindPaymentProof, _kindComplete],
        '#p': [_pubkey],
        'since': now - 300, // Last 5 min to catch very recent + future
      };

      // Filter 2: Events authored by me (to see confirmations)
      final filter2 = {
        'kinds': [_kindAccept, _kindPaymentProof, _kindComplete],
        'authors': [_pubkey],
        'since': now - 300,
      };

      channel.sink.add(jsonEncode(['REQ', '${subId}_1', filter1]));
      channel.sink.add(jsonEncode(['REQ', '${subId}_2', filter2]));

      // v983 [P5]: Filter 3 — ORDENS NOVAS de outros usuários.
      //
      // ## O que o auditor mediu
      //
      // O [RT] assinava só `#p`/`authors` = eu. Ordem nova (kind 30078) de
      // outro usuário NÃO chegava em tempo real — só no próximo ciclo de
      // poll (40–50 s, porque a lista esperava o histórico do provedor).

      //
      // Só assina quando o modo Bro está ativo: quem não é provedor não
      // precisa receber todas as ordens do mundo.
      if (watchNewOrders) {
        final filter3 = {
          'kinds': [_kindOrder],
          '#t': ['bro-order'],
          'since': now - 60,
        };
        channel.sink.add(jsonEncode(['REQ', '${subId}_3', filter3]));
      }
    } catch (e) {
      broLog('[RT] Failed to connect to $url: $e');
    }
  }

  void _handleMessage(String relayUrl, dynamic message) {
    try {
      final data = jsonDecode(message);
      if (data is! List || data.isEmpty) return;

      final type = data[0];

      // v983 [RT]: o relay PROVOU que esta vivo (mandou algo). So aqui o
      // backoff dele zera - antes o `_checkReconnect` zerava a cada 30 s
      // enquanto a conexao que ia falhar ainda estava na lista, e o
      // contador nunca subia (91 reconexoes em 5,6 h, sempre "tentativa 1").
      if (type == 'EVENT' || type == 'EOSE' || type == 'OK' || type == 'NOTICE') {
        _reconnectFailures.remove(relayUrl);
        _nextReconnectAt.remove(relayUrl);
      }

      if (type == 'EVENT' && data.length >= 3) {
        // Rate limit: max events per second to prevent relay flooding
        final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        if (nowSec == _lastSecond) {
          _eventsThisSecond++;
          if (_eventsThisSecond > _maxEventsPerSecond) return;
        } else {
          _lastSecond = nowSec;
          _eventsThisSecond = 1;
        }

        final eventData = data[2] as Map<String, dynamic>;
        final eventId = eventData['id'] as String?;
        if (eventId == null) return;

        // Dedup — only process each event once
        if (_processedEventIds.contains(eventId)) return;
        _processedEventIds.add(eventId);

        // Don't process events authored by me (I already know about them)
        final author = eventData['pubkey'] as String?;
        if (author == _pubkey) return;

        // v448: Skip old events — only notify for events created in last 10 min
        final createdAt = eventData['created_at'] as int? ?? 0;
        final nowSec2 = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        final eventAge = nowSec2 - createdAt;
        final isRecentEvent = eventAge < 600; // 10 minutes

        // Verify event signature
        // v983 [P1]: via cache — id recalculado, Schnorr só 1x por par.
        if (!EventSignatureCache.instance.verify(eventData)) {
          broLog('[RT] REJECTED event with invalid signature');
          return;
        }

        // Parse content to determine event type
        String? eventType;
        String? orderId;
        String? status;
        try {
          final content = jsonDecode(eventData['content'] as String);
          eventType = content['type'] as String?;
          orderId = content['orderId'] as String?;
          status = content['status'] as String?;
        } catch (_) {}

        final kind = eventData['kind'] as int?;
        broLog('[RT] New order event from $relayUrl: kind=$kind type=$eventType orderId=${orderId?.substring(0, 8) ?? "?"} age=${eventAge}s');

        // v983 [P5]: ORDEM NOVA (kind 30078) de outro usuário.
        //
        // Antes o [RT] só assinava `#p`/`authors` = eu, então ordem nova só
        // aparecia no próximo poll (40–50 s). Aqui entregamos o evento cru
        // para o provider inserir na lista na hora — SEM sync completo.
        if (kind == _kindOrder) {
          if (!isRecentEvent) return;
          if (eventType != 'bro_order') return;
          if (status != 'pending' && status != 'payment_received') return;
          onNewOrderEvent?.call(eventData);
          return;
        }

        // Trigger sync callback (always — to update order data)
        onOrderEvent?.call();

        // v450: NÃO mostrar notificação local quando o app está aberto.
        // O usuário já está vendo os dados na tela via sync.
        // Notificações chegam via FCM quando o app está em background.
      }
    } catch (_) {}
  }

  void _showNotificationForEvent(int? kind, String? eventType, String? status, String? orderId) {
    if (orderId == null) return;

    String? title;
    String? body;
    String? dedupType;
    final oid = orderId.length >= 8 ? orderId.substring(0, 8) : orderId;

    if (eventType == 'bro_billcode_encrypted') {
      title = '🔐 Código PIX recebido';
      body = 'Novo código de pagamento disponível';
      dedupType = 'billcode';
    } else if (kind == _kindAccept || status == 'accepted') {
      title = '🤝 Ordem aceita!';
      body = 'Um Bro aceitou sua ordem';
      dedupType = 'accepted';
    } else if (status == 'payment_received' || status == 'processing') {
      title = '📸 Comprovante recebido!';
      body = 'Verifique o comprovante e confirme';
      dedupType = 'payment_received';
    } else if (kind == _kindComplete && status != 'completed') {
      // v728: kind 30081 = COMPROVANTE chegou (a ordem NÃO concluiu — falta o
      // usuário confirmar). Antes caía como "Ordem concluída!" e a Carol via
      // notificação de concluída faltando a confirmação (43b789c7, 06/11).
      title = '📸 Comprovante recebido!';
      body = 'Verifique o comprovante e confirme';
      dedupType = 'payment_received';
    } else if (status == 'completed') {
      title = '✅ Ordem concluída!';
      body = 'Troca finalizada com sucesso';
      dedupType = 'completed';
    } else if (status == 'disputed') {
      title = '⚠️ Disputa aberta';
      body = 'Uma disputa foi aberta na sua ordem';
      dedupType = 'disputed';
    } else if (status == 'cancelled') {
      title = '❌ Ordem cancelada';
      body = 'Uma ordem foi cancelada';
      dedupType = 'cancelled';
    }

    if (title != null && body != null && dedupType != null) {
      _showLocalNotificationDeduped(orderId.hashCode, title, body, 'rt_order:$oid', '$dedupType:$oid');
    }
  }

  Future<void> _showLocalNotificationDeduped(int id, String title, String body, String payload, String dedupKey) async {
    try {
      // v448: SharedPreferences dedup — survives app restart
      final prefs = await SharedPreferences.getInstance();
      final notifiedJson = prefs.getString('bro_notified_transitions') ?? '[]';
      final notified = Set<String>.from(jsonDecode(notifiedJson) as List);
      if (notified.contains(dedupKey)) {
        broLog('[RT] Notification dedup skipped: $dedupKey');
        return;
      }
      notified.add(dedupKey);
      if (notified.length > 300) {
        final keep = notified.toList().sublist(notified.length - 300);
        notified.clear();
        notified.addAll(keep);
      }
      await prefs.setString('bro_notified_transitions', jsonEncode(notified.toList()));

      final plugin = FlutterLocalNotificationsPlugin();
      await plugin.show(
        id,
        title,
        body,
        const NotificationDetails(
          android: AndroidNotificationDetails(
            'bro_orders_rt', 'Order Updates',
            importance: Importance.high,
            priority: Priority.high,
          ),
          iOS: DarwinNotificationDetails(),
        ),
        payload: payload,
      );
    } catch (_) {}
  }

  void _checkReconnect() {
    if (!_isRunning || _pubkey == null) return;

    final now = DateTime.now();
    for (final url in _relays) {
      if (_connections.containsKey(url)) {
        // v983 [RT]: NAO zerar aqui.
        //
        // O auditor mediu 91 reconexoes em 5,6 h, sempre "tentativa 1": a
        // conexao que vai falhar fica em `_connections` ate o `onError`
        // chegar, entao este `continue` zerava o contador a cada ciclo de
        // 30 s e o backoff nunca subia.
        //
        // O contador so zera quando o relay PROVA que esta vivo: mensagem
        // recebida ou EOSE (ver `_handleMessage`).
        continue;
      }

      // v983 [P5]: backoff exponencial. Antes reconectava a nos.lol a cada
      // 30 s para sempre (45 reconexões medidas no log). Agora 30 s, 1 min,
      // 2 min, 4 min, 8 min, 10 min (teto).
      final next = _nextReconnectAt[url];
      if (next != null && now.isBefore(next)) continue;

      final fails = (_reconnectFailures[url] ?? 0) + 1;
      _reconnectFailures[url] = fails;
      final backoffSec = (30 * (1 << (fails - 1).clamp(0, 5))).clamp(30, 600);
      _nextReconnectAt[url] = now.add(Duration(seconds: backoffSec));

      broLog('[RT] Reconnecting to $url (tentativa $fails, próxima em ${backoffSec}s)');
      _connectAndSubscribe(url);
    }
  }
}
