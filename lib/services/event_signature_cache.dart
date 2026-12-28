import 'dart:convert';

import 'package:nostr/nostr.dart';

/// v983 [P1]: verificação de assinatura de evento Nostr com cache.
///
/// ## O problema medido no aparelho (03/12)
///
/// `_fetchAllOrderStatusUpdates` baixava ~1.162 eventos por ciclo (8,2 MB) e
/// cada um passava por `Event.fromJson(verify: true)` — Schnorr em Dart puro
/// (`bip340` com BigInt) **no isolate da UI**. A ~10 ms por evento no celular,
/// isso dá ~11 s de CPU bloqueada por ciclo, a cada ~30 s. O aparelho ficava a
/// 100% de um núcleo e esquentava.
///
/// Como o `since` só avança com EOSE e o timeout de 5 s estourava antes de
/// terminar, o ciclo seguinte baixava e verificava **tudo de novo**. Laço
/// fechado.
///
/// ## O que este cache faz
///
/// 1. **Recalcula o `id`** (sha256 do `[0,pubkey,created_at,kind,tags,content]`)
///    — barato — e rejeita se não bater. Isso amarra o conteúdo ao id: um
///    evento com o mesmo id e conteúdo adulterado é rejeitado.
/// 2. Se `id`+`sig` já foram verificados nesta sessão, **aceita sem Schnorr**.
/// 3. Senão, faz a verificação completa (`Event.fromJson(verify: true)`) e
///    guarda.
///
/// A segurança é a mesma: a assinatura foi checada uma vez para aquele par
/// `id`+`sig`, e o `id` é recalculado a cada vez. O que se economiza é só o
/// Schnorr repetido do MESMO evento.
class EventSignatureCache {
  EventSignatureCache({this.maxEntries = 5000});

  /// Instância de produção. Os testes criam a sua própria.
  static final EventSignatureCache instance = EventSignatureCache();

  /// Teto de pares `id -> sig` guardados. Ao estourar, o mais antigo sai.
  final int maxEntries;

  /// `id -> sig` já verificados. `Map` do Dart preserva ordem de inserção,
  /// então a primeira chave é a mais antiga (evicção barata).
  final Map<String, String> _verified = {};

  /// v983 [B3]: `id -> impressao do CONTEUDO` que gerou aquele id.
  ///
  /// ## O que o profiler mostrou (build 986, `flutter run --profile`)
  ///
  /// `verify` = **15.881 ticks inclusivos (36% da CPU do app)**. Dentro dele,
  /// `getEventId` (sha256 do `[0,pubkey,created_at,kind,tags,content]`) =
  /// **8.400 amostras (~19%)**, com `processBlock`/`shiftl32`/`rotr32` do
  /// pointycastle em Dart puro.
  ///
  /// O comentario original dizia "recalcular o id e barato". Nao e: o mesmo
  /// evento chega de varios relays e e reprocessado em varios caminhos, e
  /// cada passada pagava o sha256 inteiro.
  ///
  /// ## A regra
  ///
  /// Guarda o id junto com uma impressao barata do conteudo que o gerou. Se a
  /// impressao bater, o id e reaproveitado. Se o conteudo mudou, o id e
  /// recalculado - a garantia "conteudo amarrado ao id" continua valendo.
  ///
  /// A impressao usa o PROPRIO `content` (comparacao de string em Dart e
  /// `length` + memcmp, muito mais barato que sha256) e o `created_at`.
  ///
  /// `identityHashCode` NAO serve: cada ciclo faz `jsonDecode` de novo, entao
  /// o `Map` e as `tags` sao objetos NOVOS a cada vez e o hash de identidade
  /// muda sempre - o cache nunca acertaria entre ciclos.
  final Map<String, String> _idFingerprint = {};

  /// Quantas vezes `verify` foi CHAMADO. Serve para provar que o app usa o
  /// cache (e não `Event.fromJson` direto) — o contador de Schnorr sozinho
  /// não distingue "cache funcionando" de "cache ignorado".
  int verifyCalls = 0;

  /// Quantas verificações Schnorr de verdade rodaram. Injetável para teste.
  int schnorrChecks = 0;

  /// Quantas vezes o cache evitou o Schnorr.
  int cacheHits = 0;

  /// v983 [B3]: quantas vezes o cache evitou o sha256 do `getEventId`.
  int idCacheHits = 0;

  /// Quantos eventos foram rejeitados (id adulterado ou assinatura inválida).
  int rejected = 0;

  int get size => _verified.length;

  void clear() {
    _verified.clear();
    _idFingerprint.clear();
    verifyCalls = 0;
    schnorrChecks = 0;
    cacheHits = 0;
    idCacheHits = 0;
    rejected = 0;
  }

  /// `true` se o evento é autêntico.
  ///
  /// Nunca lança: evento malformado é rejeitado.
  bool verify(Map<String, dynamic> eventData) {
    verifyCalls++;
    final id = eventData['id'];
    final sig = eventData['sig'];
    final pubkey = eventData['pubkey'];
    final createdAt = eventData['created_at'];
    final kind = eventData['kind'];
    final rawTags = eventData['tags'];
    final content = eventData['content'];

    if (id is! String ||
        sig is! String ||
        pubkey is! String ||
        createdAt is! int ||
        kind is! int ||
        rawTags is! List ||
        content is! String) {
      rejected++;
      return false;
    }

    // 1. Recalcular o id (sha256) — amarra o conteúdo ao id.
    //
    // v983 [B3]: com cache por impressao do conteudo. O profiler mostrou que
    // este sha256 era ~19% da CPU do app.
    // v983 [B1 - SEGURANCA]: a impressao tem que conter TUDO o que entra no
    // id: pubkey, created_at, kind, tags e content.
    //
    // O auditor provou que faltavam `pubkey` e `tags`: um evento ja
    // verificado, reenviado com OUTRA pubkey ou apontando para OUTRA ordem
    // (tag `d`), passava sem recalcular o id e sem Schnorr. Na pratica, um
    // relay malicioso fazia o app aceitar um `completed` "do comprador" e
    // acionar o pagamento automatico.
    //
    // `jsonEncode(rawTags)` compara as tags por igualdade exata (ordem e
    // conteudo). Nao usar `hashCode` - colisao aqui e furo de seguranca.
    final tagsJson = jsonEncode(rawTags);
    final fingerprint = '$pubkey|$createdAt|$kind|$tagsJson|$content';
    final String computed;
    if (_idFingerprint[id] == fingerprint) {
      computed = id;
      idCacheHits++;
    } else {
      try {
        final tags = rawTags
            .map((e) => (e as List).map((x) => x as String).toList())
            .toList();
        computed = Event.partial(
          pubkey: pubkey,
          createdAt: createdAt,
          kind: kind,
          tags: tags,
          content: content,
        ).getEventId();
      } catch (_) {
        rejected++;
        return false;
      }
      if (computed == id) {
        _idFingerprint[id] = fingerprint;
        while (_idFingerprint.length > maxEntries) {
          _idFingerprint.remove(_idFingerprint.keys.first);
        }
      }
    }

    if (computed != id) {
      rejected++;
      return false;
    }

    // 2. Já verificamos este par id+sig nesta sessão?
    if (_verified[id] == sig) {
      cacheHits++;
      return true;
    }

    // 3. Schnorr de verdade (uma vez por par id+sig).
    //
    // v983 [R4 - CPU]: `Event.fromJson(verify: true)` faz a verificacao
    // COMPLETA - inclusive recalcular o id (sha256) e a multiplicacao de
    // curva. Como o passo 1 ja recalculou o id e comparou com o declarado,
    // aqui basta a assinatura.
    //
    // Medido com o profiler (build 988): 9.554 de 11.888 amostras com
    // `verify` tinham `verify` DUPLO na pilha
    // (`verify <- isValid <- Event <- Event.fromJson <- verify`), e o BigInt
    // da curva era 55% da CPU do app.
    schnorrChecks++;
    try {
      final ev = Event.fromJson(eventData, verify: false);
      if (ev.isValid() != true) {
        rejected++;
        return false;
      }
    } catch (_) {
      rejected++;
      return false;
    }

    _remember(id, sig);
    return true;
  }

  void _remember(String id, String sig) {
    _verified[id] = sig;
    while (_verified.length > maxEntries) {
      _verified.remove(_verified.keys.first);
    }
  }
}
