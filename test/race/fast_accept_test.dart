/// Aceite rápido: o provedor que toca no aviso precisa ver a ordem e entrar na
/// corrida sem esperar relay lento.
///
/// Rede real só em loopback: um relay WebSocket local com atraso configurável
/// e o snapshot HTTP stubado via `apiGetOverride`.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nostr/nostr.dart' show Event, Keychain;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:bro_app/main.dart' show broNavigatorKey;
import 'package:bro_app/models/order.dart';
import 'package:bro_app/providers/order_provider.dart';
import 'package:bro_app/services/nostr_order_service.dart';
import 'package:bro_app/services/nostr_service.dart';
import 'package:bro_app/services/notification_service.dart';

/// Relay local. [reqDelay] nulo = aceita a conexão e nunca responde.
class _Relay {
  _Relay({this.served = const [], this.reqDelay = Duration.zero});

  final List<Map<String, dynamic>> served;
  final Duration? reqDelay;
  final List<Map<String, dynamic>> published = [];
  final Completer<void> firstPublish = Completer<void>();
  late final HttpServer _server;

  String get url => 'ws://127.0.0.1:${_server.port}';

  Future<void> start() async {
    _server = await HttpServer.bind('127.0.0.1', 0);
    _server.listen((req) async {
      final ws = await WebSocketTransformer.upgrade(req);
      ws.listen((raw) async {
        final msg = jsonDecode(raw as String) as List;
        if (msg[0] == 'EVENT') {
          published.add(msg[1] as Map<String, dynamic>);
          if (!firstPublish.isCompleted) firstPublish.complete();
          ws.add(jsonEncode(['OK', msg[1]['id'], true, '']));
          return;
        }
        if (msg[0] != 'REQ' || reqDelay == null) return;
        await Future.delayed(reqDelay!);
        for (final filter in msg.skip(2).cast<Map<String, dynamic>>()) {
          final kinds = (filter['kinds'] as List?) ?? const [];
          final dTags = (filter['#d'] as List?) ?? const [];
          for (final e in served) {
            final d = (e['tags'] as List).firstWhere((t) => t[0] == 'd')[1];
            if (kinds.contains(e['kind']) && dTags.contains(d)) {
              ws.add(jsonEncode(['EVENT', msg[1], e]));
            }
          }
        }
        ws.add(jsonEncode(['EOSE', msg[1]]));
      });
    });
    addTearDown(() => _server.close(force: true));
    NostrOrderService.relaysOverride = [url];
    NostrOrderService.applyRelaysOverride();
  }
}

Map<String, dynamic> _snapshotRow(String id) => {
      'id': id,
      'amountBrl': 50.0,
      'amountSats': 10000,
      'createdAt': DateTime.now().millisecondsSinceEpoch ~/ 1000,
      'status': 'pending',
      'acceptedAt': null,
    };

void _stubApi(List<String> ids) {
  NostrOrderService.apiGetOverride = (path) async => {
        'success': true,
        'orders': path.contains('provider=') ? [] : ids.map(_snapshotRow).toList(),
      };
}

Map<String, dynamic> _orderEvent(String id, Keychain owner) => Event.from(
      kind: 30078,
      tags: [
        ['d', id],
        ['t', 'bro-order'],
      ],
      content: jsonEncode({
        'type': 'bro_order',
        'orderId': id,
        'userPubkey': owner.public,
        'amount': 50.0,
        'status': 'pending',
      }),
      privkey: owner.private,
    ).toJson();

Map<String, dynamic> _acceptEvent(String id, Keychain provider) => Event.from(
      kind: 30079,
      tags: [
        ['d', '${id}_accept'],
        ['t', 'bro-accept'],
      ],
      content: jsonEncode({
        'type': 'bro_accept',
        'orderId': id,
        'providerId': provider.public,
        'acceptedAt': DateTime.now().toUtc().toIso8601String(),
      }),
      privkey: provider.private,
    ).toJson();

Order _order(String id, {String? userPubkey}) => Order(
      id: id,
      userPubkey: userPubkey,
      billType: 'pix',
      billCode: '',
      amount: 50.0,
      btcAmount: 0.0001,
      btcPrice: 500000.0,
      providerFee: 0,
      platformFee: 0,
      total: 50.0,
      status: 'pending',
      createdAt: DateTime.now(),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Keychain me;
  late OrderProvider provider;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    me = Keychain.generate();
    NostrService().setKeys(me.private, me.public);
    provider = OrderProvider()..debugSetCurrentUserPubkeyForR5c(me.public);
  });

  tearDown(() {
    NostrOrderService.apiGetOverride = null;
    NostrOrderService.relaysOverride = null;
    NostrOrderService.applyRelaysOverride();
  });

  group('lista', () {
    test('snapshot aparece enquanto o sync ainda espera um relay mudo', () async {
      await _Relay(reqDelay: null).start();
      _stubApi(['fast-list-1']);

      var syncDone = false;
      unawaited(provider
          .syncAllPendingOrdersFromNostr(force: true)
          .whenComplete(() => syncDone = true));
      await Future.delayed(const Duration(milliseconds: 500));

      expect(provider.availableOrdersForProvider.map((o) => o.id), ['fast-list-1']);
      expect(syncDone, isFalse, reason: 'a lista não pode ter esperado o sync');
    });

    test('ordem minha não vira disponível, nem duplica a que já está na lista', () async {
      _stubApi(['fast-mine', 'fast-other']);
      provider.debugSeedOrdersForR5c([_order('fast-mine', userPubkey: me.public)]);

      await provider.publishAvailableSnapshot();
      await provider.publishAvailableSnapshot();

      expect(provider.availableOrdersForProvider.map((o) => o.id), ['fast-other']);
    });

    test('API fora do ar não apaga o que já está na tela', () async {
      _stubApi(['fast-keep']);
      await provider.publishAvailableSnapshot();
      NostrOrderService.apiGetOverride = (_) async => null;
      await provider.publishAvailableSnapshot();

      expect(provider.availableOrdersForProvider.map((o) => o.id), ['fast-keep']);
    });

    test('ordem que o relay já sabe aceita não pisca de volta no próximo ciclo', () async {
      await _Relay(served: [_acceptEvent('fast-taken', Keychain.generate())]).start();
      _stubApi(['fast-taken', 'fast-free']);

      await provider.syncAllPendingOrdersFromNostr(force: true);
      expect(provider.availableOrdersForProvider.map((o) => o.id), ['fast-free']);

      await provider.publishAvailableSnapshot();
      expect(provider.availableOrdersForProvider.map((o) => o.id), ['fast-free']);
    }, timeout: const Timeout(Duration(seconds: 90)));
  });

  group('abrir pelo aviso', () {
    test('ordem vem do snapshot sem esperar relay mudo', () async {
      await _Relay(reqDelay: null).start();
      _stubApi(['fast-open']);

      final order = await provider
          .getOrderForProvider('fast-open')
          .timeout(const Duration(seconds: 1));
      expect(order?['id'], 'fast-open');
    });

    test('API fora do ar: ordem vem do relay', () async {
      await _Relay(served: [_orderEvent('fast-relay', Keychain.generate())]).start();
      NostrOrderService.apiGetOverride = (_) async => null;

      final order = await provider.getOrderForProvider('fast-relay');
      expect(order?['id'], 'fast-relay');
    });

    testWidgets('toque em "nova ordem" abre a tela do provedor com a ordem', (tester) async {
      RouteSettings? opened;
      await tester.pumpWidget(MaterialApp(
        navigatorKey: broNavigatorKey,
        home: const SizedBox(),
        onGenerateRoute: (settings) {
          opened = settings;
          return MaterialPageRoute(builder: (_) => const SizedBox());
        },
      ));

      NotificationService().openNewOrder('fast-tap');
      await tester.pump();

      expect(opened?.name, '/provider-order-detail');
      expect(opened?.arguments, {'orderId': 'fast-tap'});
    });
  });

  group('corrida perdida', () {
    test('outro já aceitou: avisa corrida perdida e não publica', () async {
      final relay = _Relay(served: [_acceptEvent('fast-lost', Keychain.generate())]);
      await relay.start();
      _stubApi(['fast-lost']);
      await provider.publishAvailableSnapshot();

      expect(await provider.acceptOrderAsProvider('fast-lost'), isFalse);
      expect(provider.lastAcceptWasRaceLost, isTrue);
      expect(relay.published, isEmpty);
    });
  });
}
