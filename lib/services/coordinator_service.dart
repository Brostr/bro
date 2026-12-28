import 'dart:async';
import 'dart:convert';
import 'package:nostr/nostr.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:bro_app/services/log_utils.dart';
import 'package:bro_app/config.dart';

/// Representa um "cartão de visita" (anúncio kind 30082) de um coordinator.
class CoordinatorCard {
  final String pubkey;
  final String name;
  final String fee; // ex: "0.02"
  final String lnAddress; // ex: "coordinator@coinos.io"
  final List<String> relays;
  final int createdAt;

  /// v857: endereço da FUNDAÇÃO que recebe a fatia obrigatória da taxa do
  /// coordinator. Anunciado no cartão (tag `foundation`).
  ///
  /// v876 [SEGURANÇA]: este campo é **apenas informativo**. O destino real da
  /// fatia da fundação é SEMPRE `AppConfig.platformLightningAddress`.
  ///
  /// Motivo: o cartão é um evento Nostr público (kind 30082) que qualquer um
  /// publica. Um coordinator malicioso anuncia `ln`=ele e `foundation`=ele e
  /// captura 100% da taxa — os 20% da fundação viram inexigíveis. Ver
  /// `PlatformFeeService.resolveFeeSplit`.
  final String foundationLnAddress;

  const CoordinatorCard({
    required this.pubkey,
    required this.name,
    required this.fee,
    required this.lnAddress,
    required this.relays,
    required this.createdAt,
    this.foundationLnAddress = '',
  });

  /// v857: fração da taxa que fica com a FUNDAÇÃO (desenvolvimento do código).
  /// Decisão da Carol (26/11): o coordinator fica com 80% do que recebe.
  static const double foundationShare = 0.20;

  /// Fração que fica com o coordinator.
  static const double coordinatorShare = 1.0 - foundationShare;

  Map<String, dynamic> toJson() => {
        'pubkey': pubkey,
        'name': name,
        'fee': fee,
        'lnAddress': lnAddress,
        'relays': relays,
        'createdAt': createdAt,
        if (foundationLnAddress.isNotEmpty) 'foundationLnAddress': foundationLnAddress,
      };

  // Um campo só com espaços não é um destino. Normalizar na entrada faz
  // tela, ordem e cálculo tratarem a ausência da mesma forma.
  static String _readDestination(Object? value) =>
      value is String && value.trim().isNotEmpty ? value : '';

  factory CoordinatorCard.fromJson(Map<String, dynamic> j) => CoordinatorCard(
        pubkey: j['pubkey'] as String? ?? '',
        name: j['name'] as String? ?? 'Coordinator',
        fee: j['fee'] as String? ?? '',
        lnAddress: _readDestination(j['lnAddress']),
        relays: (j['relays'] as List?)?.map((e) => e.toString()).toList() ?? const [],
        createdAt: j['createdAt'] as int? ?? 0,
        foundationLnAddress: j['foundationLnAddress'] as String? ?? '',
      );
}

/// Serviço que lê os anúncios de coordinators (kind 30082, tag bro-coordinator)
/// dos relays Nostr e guarda a lista + a escolha do usuário.
///
/// A descoberta não autoriza a seleção. Só chaves homologadas podem
/// identificar o coordenador de uma ordem ou participar do repasse.
class CoordinatorService {
  static final CoordinatorService _instance = CoordinatorService._internal();
  factory CoordinatorService() => _instance;
  CoordinatorService._internal();

  static const int kindCoordinatorAnnounce = 30082;
  static const int kindCoordinatorReputation = 30083;
  static const String _selectedKey = 'selected_coordinator_pubkey'; // '' = Automático
  static const String _cachedListKey = 'coordinator_cards_cache';

  // Mesmos relays que o app já usa (a cópia caseira do PC antigo é bônus —
  // o celular lê dos públicos, onde o coordinator também publica o cartão).
  final List<String> _relays = [
    'wss://relay.damus.io',
    'wss://nos.lol',
    'wss://relay.primal.net',
  ];

  // O serviço sobrevive ao logout. Não manter uma segunda cópia da escolha
  // depois que o app limpa as preferências da sessão anterior.
  SharedPreferences? _prefs;

  /// Só chave homologada e não vazia pode ser escolhida/roteada.
  static bool isApproved(String pubkey) =>
      pubkey.trim().isNotEmpty &&
      AppConfig.approvedCoordinatorPubkeys.contains(pubkey);

  // ── Persistência da escolha ──────────────────────────────────────────
  Future<void> loadSelection() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _prefs = prefs;
      final stored = prefs.get(_selectedKey);
      // Uma escolha que nunca foi válida não deve ser ativada sozinha
      // por uma eventual homologação em uma versão futura.
      if (stored != null && stored != selectedPubkey) {
        await prefs.setString(_selectedKey, '');
      }
    } catch (e) {
      _prefs = null;
      broLog('⚠️ CoordinatorService.loadSelection: $e');
    }
  }

  Future<void> setSelection(String pubkey) async {
    // Chave não homologada é rejeitada sem substituir escolha válida.
    if (pubkey.isNotEmpty && !isApproved(pubkey)) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      _prefs = prefs;
      await prefs.setString(_selectedKey, pubkey);
    } catch (e) {
      broLog('⚠️ CoordinatorService.setSelection: $e');
    }
  }

  /// Leitura do cache em memória. Uma chave vazia significa Automático.
  String get selectedPubkey {
    final stored = _prefs?.get(_selectedKey);
    return stored is String && isApproved(stored) ? stored : '';
  }

  bool get isAutomatic => selectedPubkey.isEmpty;

  /// Resolve o coordinator que vai processar a próxima ordem.
  /// Retorna {pubkey, name} — pubkey '' e name 'Bro original' quando Automático.
  /// Usado para gravar o coordinator NA ORDEM (metadata) na criação.
  Future<Map<String, String>> resolveForNewOrder() async {
    await loadSelection();
    if (isAutomatic) return {'pubkey': '', 'name': 'Bro original'};
    var cards = await loadCachedCards();
    var card = selectedCard(cards);
    if (card == null && !isAutomatic) {
      cards = await fetchCoordinatorCards();
      card = selectedCard(cards);
    }
    if (card != null && card.lnAddress.trim().isNotEmpty) {
      return {'pubkey': card.pubkey, 'name': card.name};
    }
    return {'pubkey': '', 'name': 'Bro original'};
  }

  /// Retorna o cartão do coordinator escolhido (null se Automático).
  /// Usado pela Etapa 2 (roteamento da taxa).
  CoordinatorCard? selectedCard(List<CoordinatorCard> cards) {
    final selected = selectedPubkey;
    if (selected.isEmpty) return null;
    for (final c in cards) {
      if (c.pubkey == selected) return c;
    }
    return null;
  }

  // ── Cache local da lista (para a tela abrir rápido) ─────────────────
  Future<List<CoordinatorCard>> loadCachedCards() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_cachedListKey);
      if (raw == null) return [];
      final list = (jsonDecode(raw) as List)
          .map((e) => CoordinatorCard.fromJson(e as Map<String, dynamic>))
          .toList();
      return _sortCards(list);
    } catch (e) {
      broLog('⚠️ CoordinatorService.loadCachedCards: $e');
      return [];
    }
  }

  Future<void> _cacheCards(List<CoordinatorCard> cards) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
          _cachedListKey, jsonEncode(cards.map((c) => c.toJson()).toList()));
    } catch (e) {
      broLog('⚠️ CoordinatorService._cacheCards: $e');
    }
  }

  /// Ordena: mais antigo (criação) primeiro; empate → mantém estável.
  /// A reputação (kind 30083) ainda não é usada — entra em fase posterior.
  List<CoordinatorCard> _sortCards(List<CoordinatorCard> cards) {
    final sorted = [...cards];
    sorted.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return sorted;
  }

  // ── Busca dos cartões nos relays ─────────────────────────────────────
  /// Busca os anúncios kind 30082 com tag bro-coordinator nos relays públicos.
  /// Retorna a lista (ordenada) e atualiza o cache. Falha tolerante: se um
  /// relay falhar, segue para o próximo.
  Future<List<CoordinatorCard>> fetchCoordinatorCards() async {
    final Map<String, CoordinatorCard> byPubkey = {};

    final filter = {
      'kinds': [kindCoordinatorAnnounce],
      '#t': ['bro-coordinator'],
      'limit': 50,
    };

    for (final relay in _relays) {
      try {
        final channel = WebSocketChannel.connect(Uri.parse(relay));
        final subId = 'coord_${DateTime.now().millisecondsSinceEpoch % 100000}';
        channel.sink.add(jsonEncode(['REQ', subId, filter]));

        await for (final msg in channel.stream.timeout(
          const Duration(seconds: 8),
          onTimeout: (sink) => sink.close(),
        )) {
          final data = jsonDecode(msg.toString());
          if (data is List && data.length >= 3 && data[0] == 'EVENT') {
            final eventData = data[2] as Map<String, dynamic>;
            final card = _parseCard(eventData);
            if (card != null) {
              final existing = byPubkey[card.pubkey];
              if (existing == null || card.createdAt > existing.createdAt) {
                byPubkey[card.pubkey] = card;
              }
            }
          }
          if (data is List && data.isNotEmpty && data[0] == 'EOSE') break;
        }
        try {
          channel.sink.close();
        } catch (_) {}
      } catch (e) {
        broLog('⚠️ CoordinatorService.fetch relay $relay: $e');
      }
    }

    final cards = _sortCards(byPubkey.values.toList());
    await _cacheCards(cards);
    broLog('🧭 CoordinatorService: ${cards.length} coordinator(s) descoberto(s)');
    return cards;
  }

  // ── Reputação (kind 30083) ───────────────────────────────────────────
  /// Conta as atestações de reputação (kind 30083) por coordinator.
  /// Retorna um mapa pubkey → {completed, disputed, total}.
  /// Atestações "completed" pesam positivo; "disputed"/"timeout" negativo.
  /// Falha tolerante por relay.
  Future<Map<String, Map<String, int>>> fetchReputations() async {
    final Map<String, Map<String, int>> rep = {};
    // DEDUP por (coordinator, ordem): a mesma atestação chega de vários relays;
    // sem isso cada ordem contava várias vezes (bug do "12").
    final Set<String> seenOrders = {};

    void bump(String pubkey, String orderId, String result) {
      if (pubkey.length != 64) return;
      final key = '$pubkey:$orderId';
      if (orderId.isNotEmpty && !seenOrders.add(key)) return; // já contada
      final entry = rep.putIfAbsent(pubkey, () => {'completed': 0, 'disputed': 0, 'total': 0});
      entry['total'] = (entry['total'] ?? 0) + 1;
      if (result == 'completed') entry['completed'] = (entry['completed'] ?? 0) + 1;
      if (result == 'disputed' || result == 'timeout') entry['disputed'] = (entry['disputed'] ?? 0) + 1;
    }

    // FILTRO: só atestações do Bro (tag bro-coordinator-reputation). Sem isso o
    // kind 30083 — usado por outros projetos (bitvid, dating, etc) — inflava a
    // contagem com eventos que não são do Bro.
    final filter = {
      'kinds': [kindCoordinatorReputation],
      '#t': ['bro-coordinator-reputation'],
      'limit': 200,
    };

    for (final relay in _relays) {
      try {
        final channel = WebSocketChannel.connect(Uri.parse(relay));
        final subId = 'rep_${DateTime.now().millisecondsSinceEpoch % 100000}';
        channel.sink.add(jsonEncode(['REQ', subId, filter]));

        await for (final msg in channel.stream.timeout(
          const Duration(seconds: 8),
          onTimeout: (sink) => sink.close(),
        )) {
          final data = jsonDecode(msg.toString());
          if (data is List && data.length >= 3 && data[0] == 'EVENT') {
            final eventData = data[2] as Map<String, dynamic>;
            _parseReputation(eventData, bump);
          }
          if (data is List && data.isNotEmpty && data[0] == 'EOSE') break;
        }
        try { channel.sink.close(); } catch (_) {}
      } catch (e) {
        broLog('⚠️ CoordinatorService.fetchReputations relay $relay: $e');
      }
    }
    return rep;
  }

  // v651: marco de corte da reputação. As atestações criadas ANTES deste
  // timestamp são do bug antigo (o coordinator atestava toda ordem que via,
  // inflando a contagem). Só contamos atestações criadas DEPOIS da correção.
  // (Gerado em 2026-08-25 ~09:43 UTC; as 13 atestações erradas são anteriores.)
  static const int _reputationCutoffSecs = 1787662900;

  void _parseReputation(Map<String, dynamic> eventData, void Function(String, String, String) bump) {
    try {
      if ((eventData['kind'] as int?) != kindCoordinatorReputation) return;
      final tags = eventData['tags'];
      if (tags is! List) return;
      // FILTRO: exigir a tag do Bro. Eventos 30083 de outros projetos não têm
      // essa tag e são descartados aqui (defesa extra além do filtro do relay).
      final isBro = tags.any((t) => t is List && t.length >= 2 && t[0] == 't' && t[1] == 'bro-coordinator-reputation');
      if (!isBro) return;
      // SEGURANÇA: verificar assinatura antes de confiar na atestação
      try {
        Event.fromJson(eventData, verify: true);
      } catch (_) {
        return;
      }
      // v651: ignorar atestações antigas (do bug) — só contam as pós-correção.
      final createdAt = eventData['created_at'] as int? ?? 0;
      if (createdAt < _reputationCutoffSecs) return;
      String subjectPubkey = '';
      String result = '';
      String orderId = '';
      for (final t in tags) {
        if (t is! List || t.length < 2) continue;
        if (t[0] == 'p') subjectPubkey = t[1].toString();
        if (t[0] == 'result') result = t[1].toString();
        if (t[0] == 'order') orderId = t[1].toString();
      }
      if (subjectPubkey.isEmpty) return;
      bump(subjectPubkey, orderId, result);
    } catch (e) {
      broLog('⚠️ CoordinatorService._parseReputation: $e');
    }
  }

  CoordinatorCard? _parseCard(Map<String, dynamic> eventData) {
    try {
      if ((eventData['kind'] as int?) != kindCoordinatorAnnounce) return null;
      final tags = eventData['tags'];
      if (tags is! List) return null;
      // Só cartões marcados como bro-coordinator
      final isBro = tags.any((t) => t is List && t.length >= 2 && t[0] == 't' && t[1] == 'bro-coordinator');
      if (!isBro) return null;

      // SEGURANÇA: verificar assinatura antes de confiar em qualquer tag
      try {
        Event.fromJson(eventData, verify: true);
      } catch (_) {
        return null;
      }

      final pubkey = eventData['pubkey'] as String? ?? '';
      if (pubkey.length != 64) return null;
      final createdAt = eventData['created_at'] as int? ?? 0;

      String name = 'Coordinator';
      String fee = '';
      String ln = '';
      String foundationLn = '';
      final List<String> relays = [];
      for (final t in tags) {
        if (t is! List || t.length < 2) continue;
        switch (t[0]) {
          case 'name':
            name = t[1].toString();
            break;
          case 'fee':
            fee = t[1].toString();
            break;
          case 'ln':
            ln = CoordinatorCard._readDestination(t[1]);
            break;
          case 'foundation':
            // v857: endereço da fundação anunciado pelo coordinator.
            foundationLn = t[1].toString();
            break;
          case 'relay':
            relays.add(t[1].toString());
            break;
        }
      }
      // Sem endereço Lightning não serve para rotear taxa — mas ainda listamos
      // (a Etapa 2 só habilita a escolha se lnAddress não estiver vazio).
      return CoordinatorCard(
        pubkey: pubkey,
        name: name,
        fee: fee,
        lnAddress: ln,
        relays: relays,
        createdAt: createdAt,
        foundationLnAddress: foundationLn,
      );
    } catch (e) {
      broLog('⚠️ CoordinatorService._parseCard: $e');
      return null;
    }
  }
}
