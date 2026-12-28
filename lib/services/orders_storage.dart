/// v578 (Phase 3): Encryption-at-rest wrapper around the
/// `orders_<pubkey>` SharedPreferences blob.
///
/// Threat: SharedPreferences XML lives at
/// `/data/data/app.bro.mobile/shared_prefs/...xml` (or iOS plist). It is
/// readable by:
///  - adb backup (when user enables it / on rooted devices)
///  - local malware with READ_EXTERNAL_STORAGE on legacy devices
///  - device-state extraction tools
///  - leaked Google Drive / iTunes backups
///
/// Plaintext orders include billCode (PIX), counterparty pubkeys, amounts,
/// and proof-of-payment image keys. Encrypting at rest with a key held in
/// FlutterSecureStorage (Keystore-backed on Android, Keychain on iOS)
/// raises the bar significantly: an attacker now needs both the prefs
/// file AND keystore extraction (rooted device or known device exploit),
/// not just the prefs file.
///
/// Design:
///  - One symmetric 32-byte key per install, generated on first use,
///    persisted in FlutterSecureStorage under `orders_at_rest_key_v1`.
///  - Crypto: ChaCha20 (RFC 7539) + HMAC-SHA256, same primitives already
///    used by Nip44Service. No new deps.
///  - On-disk format: `enc1:` prefix + base64( nonce(12) || ciphertext || hmac(32) )
///  - Plaintext detection: legacy values start with `[` (JSON array) — base64
///    alphabet never contains `[`. So legacy values pass through on read,
///    and the very next save re-writes encrypted.
///  - Decrypt failure → return null (treated as "no local cache"). Caller
///    re-syncs from Nostr. Never overwrites the ciphertext on failure so
///    a key-rotation scenario can be debugged.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart' as cg;
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:pointycastle/export.dart';
import 'secure_storage_factory.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'log_utils.dart';

/// v983 [PERF]: cifra em isolate separado.
///
/// O auditor mediu 4.975 KB por save e ~3 s cada, 4 saves por ciclo de sync
/// (20 saves / 62,9 s de CPU em 5 min). O ChaCha20 + HMAC + base64 em Dart
/// puro rodava na UI isolate, na mesma thread que desenha a tela.
///
/// Esta funcao e top-level e recebe so bytes: pode rodar em `Isolate.run`.
/// O formato `enc1:` NAO muda (nonce(12) || ciphertext || hmac(32), base64).
Map<String, dynamic> _cifrarEmIsolate(Map<String, dynamic> args) {
  final key = args['key'] as Uint8List;
  final nonce = args['nonce'] as Uint8List;
  final pt = args['pt'] as Uint8List;

  final ct = Uint8List(pt.length);
  ChaCha7539Engine()
    ..init(true, ParametersWithIV(KeyParameter(key), nonce))
    ..processBytes(pt, 0, pt.length, ct, 0);

  final h = Hmac(sha256, key);
  final input = Uint8List(nonce.length + ct.length);
  input.setRange(0, nonce.length, nonce);
  input.setRange(nonce.length, input.length, ct);
  final mac = Uint8List.fromList(h.convert(input).bytes);

  final blob = Uint8List(nonce.length + ct.length + mac.length);
  blob.setRange(0, nonce.length, nonce);
  blob.setRange(nonce.length, nonce.length + ct.length, ct);
  blob.setRange(nonce.length + ct.length, blob.length, mac);

  return {'encoded': 'enc1:${base64.encode(blob)}'};
}

/// v983 [F6]: decifra em isolate separado.
///
/// A leitura do disco acontecia na UI isolate: base64 + HMAC + ChaCha20 +
/// utf8 de ate 2.342 KB, na mesma thread que desenha a tela. Era parte do
/// "app truncado logo que abre".
///
/// Recebe so bytes e devolve o texto (ou `null` se o HMAC nao bater).
/// O formato `enc1:` NAO muda.
Future<String?> _decifrarEmIsolate(Map<String, dynamic> args) async {
  final key = args['key'] as Uint8List;
  final blob = args['blob'] as Uint8List;
  if (blob.length < 12 + 32) return null;

  final nonce = blob.sublist(0, 12);
  final ct = blob.sublist(12, blob.length - 32);
  final mac = blob.sublist(blob.length - 32);

  final h = Hmac(sha256, key);
  final input = Uint8List(nonce.length + ct.length);
  input.setRange(0, nonce.length, nonce);
  input.setRange(nonce.length, input.length, ct);
  final expected = Uint8List.fromList(h.convert(input).bytes);

  var diff = 0;
  for (var i = 0; i < mac.length; i++) {
    diff |= mac[i] ^ expected[i];
  }
  if (diff != 0) return null;

  // v983 [B5]: ChaCha20 do `cryptography` (nativo) em vez do pointycastle.
  //
  // Medido no aparelho: a decifra de 2.344 KB levava 2.104 ms, dos quais
  // **1.280 ms eram o ChaCha20 em Dart puro** (HMAC 340 ms, utf8 14 ms).
  // O `cryptography` usa a implementacao nativa da plataforma.
  //
  // O formato `enc1:` NAO muda: nonce(12) || ciphertext || hmac(32), e o
  // `Chacha20.with256bits(nonceLength: 12)` e o mesmo IETF/RFC 7539.
  final chacha = cg.Chacha20(macAlgorithm: cg.MacAlgorithm.empty);
  final clear = await chacha.decrypt(
    cg.SecretBox(ct, nonce: nonce, mac: cg.Mac.empty),
    secretKey: cg.SecretKey(key),
  );
  return utf8.decode(clear);
}

class OrdersStorage {
  static const String _marker = 'enc1:';
  static const String _keyAlias = 'orders_at_rest_key_v1';

  // Same FlutterSecureStorage configuration as StorageService so the key
  // lives in EncryptedSharedPreferences (Android) / Keychain (iOS).
  static final FlutterSecureStorage _secure = SecureStorageFactory.create();

  // Cached key bytes per isolate (avoid platform channel hit on every read).
  static Uint8List? _cachedKey;

  /// Returns the prefs key for a given user pubkey.
  static String prefsKey(String pubkey) => 'orders_$pubkey';

  /// Read and decrypt the orders blob. Returns plaintext JSON, or null
  /// if absent / undecryptable.
  static Future<String?> read(SharedPreferences prefs, String pubkey) async {
    final raw = prefs.getString(prefsKey(pubkey));
    if (raw == null || raw.isEmpty) return null;

    // Legacy plaintext (pre-v578). Pass through; next write re-encrypts.
    if (!raw.startsWith(_marker)) return raw;

    try {
      // A chave vem do secure storage (canal de plataforma) - so na UI
      // isolate. O resto (base64 + HMAC + ChaCha20 + utf8) vai para o
      // isolate de trabalho.
      final key = await _getKey();
      final body = raw.substring(_marker.length);
      final blob = base64.decode(body);
      if (blob.length < 12 + 32) {
        broLog('[OrdersStorage] blob too short, returning null');
        return null;
      }

      final sw = Stopwatch()..start();
      final String? texto;
      if (debugDecifrarNaUiForV983) {
        texto = await _decifrarEmIsolate({'key': key, 'blob': blob});
      } else {
        texto = await Isolate.run(
          () => _decifrarEmIsolate({'key': key, 'blob': blob}),
        );
        debugReadsEmIsolate++;
      }
      sw.stop();
      debugReadCount++;
      debugReadMsTotal += sw.elapsedMilliseconds;
      if (sw.elapsedMilliseconds > debugReadMsMax) {
        debugReadMsMax = sw.elapsedMilliseconds;
      }
      if (texto == null) {
        broLog('[OrdersStorage] HMAC mismatch, refusing to decrypt');
        return null;
      }
      return texto;
    } catch (e) {
      broLog('[OrdersStorage] decrypt failed: $e');
      return null;
    }
  }

  /// v983 [F6]: quando true, decifra na UI isolate (so para teste).
  @visibleForTesting
  static bool debugDecifrarNaUiForV983 = false;

  /// v983 [F6]: diagnostico da leitura.
  @visibleForTesting
  static int debugReadMsTotal = 0;
  @visibleForTesting
  static int debugReadMsMax = 0;
  @visibleForTesting
  static int debugReadCount = 0;

  /// v983 [F6]: quantas leituras rodaram FORA da UI isolate.
  @visibleForTesting
  static int debugReadsEmIsolate = 0;

  @visibleForTesting
  static void debugResetReadStats() {
    debugReadMsTotal = 0;
    debugReadMsMax = 0;
    debugReadCount = 0;
    debugReadsEmIsolate = 0;
  }

  /// Encrypt and persist the orders blob.
  /// v983 [PERF]: contadores de diagnostico do save.
  ///
  /// O auditor mediu 28% de um nucleo em repouso e 32-45 MB de objetos
  /// grandes liberados pelo ART a cada ~1,5 min. A suspeita e este write:
  /// json.encode de todas as ordens (com os comprovantes) + ChaCha20 + HMAC
  /// + base64 em Dart puro na UI isolate.
  ///
  /// Estes contadores provam (ou derrubam) a suspeita antes de mexer.
  /// v983: quando true, cifra na UI isolate (so para teste).
  @visibleForTesting
  static bool debugCifrarNaUiForV983 = false;

  /// v983 [B2]: diagnostico do save. Desligado no build.
  static bool debugPerfLogForV983 = false;

  /// v983 [F1]: quantas gravacoes estao em voo AGORA. O teste do
  /// single-flight usa isto para provar que nunca ha duas ao mesmo tempo.
  static int debugWritesInFlight = 0;
  static int debugWritesInFlightMax = 0;

  /// v983 [F1]: atraso artificial no write (teste de concorrencia).
  @visibleForTesting
  static Duration debugWriteDelayForV983 = Duration.zero;

  /// v983 [F1]: quando true, o write devolve `false` (simula falha).
  @visibleForTesting
  static bool debugFalharWriteForV983 = false;

  static int debugWriteCount = 0;
  static int debugWriteBytesTotal = 0;
  static int debugWriteMsTotal = 0;
  static int debugWriteMsMax = 0;

  static void debugResetWriteStats() {
    debugWriteCount = 0;
    debugWritesInFlight = 0;
    debugWritesInFlightMax = 0;
    debugFalharWriteForV983 = false;
    debugWriteBytesTotal = 0;
    debugWriteMsTotal = 0;
    debugWriteMsMax = 0;
  }

  static Future<bool> write(
    SharedPreferences prefs,
    String pubkey,
    String plaintextJson,
  ) async {
    final sw = Stopwatch()..start();
    // v983: contar a TENTATIVA de gravacao (o teste do coalesce mede
    // quantas vezes o write foi chamado, nao se a cifra teve sucesso).
    debugWriteCount++;
    debugWritesInFlight++;
    if (debugWritesInFlight > debugWritesInFlightMax) {
      debugWritesInFlightMax = debugWritesInFlight;
    }
    try {
      if (debugWriteDelayForV983 > Duration.zero) {
        await Future<void>.delayed(debugWriteDelayForV983);
      }
      if (debugFalharWriteForV983) return false;
      final key = await _getKey();
      final nonce = _randomBytes(12);
      final pt = Uint8List.fromList(utf8.encode(plaintextJson));

      // v983 [PERF]: cifra FORA da UI isolate.
      //
      // Medido: 4.975 KB por save, ~3 s cada, 4 saves por ciclo. O ChaCha20
      // + HMAC + base64 em Dart puro bloqueava a thread que desenha a tela.
      // `Isolate.run` copia os bytes (custo baixo) e devolve so a string.
      //
      // O formato `enc1:` NAO muda: nonce(12) || ciphertext || hmac(32).
      // v983: hook de teste — `Isolate.run` nao funciona no ambiente de
      // teste (sem plugin de secure storage). Producao nunca seta.
      final swCifra = Stopwatch()..start();
      // v983 [PERF]: `Isolate.run` (isolate efemero). Medido: 1.200 ms de
      // cifra por save. O isolate persistente nao compensou (o canal de
      // porta travava) e o blob ja caiu de 4.975 KB para 2.342 KB.
      //
      // O ganho real veio de: (a) dedupe do comprovante (-53% de bytes),
      // (b) debounce de 8 s (70 -> 23 saves em 10 min).
      final encoded = debugCifrarNaUiForV983
          ? _cifrarEmIsolate({'key': key, 'nonce': nonce, 'pt': pt})['encoded']
              as String
          : await Isolate.run(
              () => _cifrarEmIsolate({
                'key': key,
                'nonce': nonce,
                'pt': pt,
              })['encoded'] as String,
            );
      swCifra.stop();

      final ok = await prefs.setString(prefsKey(pubkey), encoded);
      sw.stop();
      debugWriteBytesTotal += pt.length;
      debugWriteMsTotal += sw.elapsedMilliseconds;
      if (sw.elapsedMilliseconds > debugWriteMsMax) {
        debugWriteMsMax = sw.elapsedMilliseconds;
      }
      if (debugPerfLogForV983) {
        broLog('[PERF-SAVE] write #$debugWriteCount '
            '${(pt.length / 1024).toStringAsFixed(0)}KB '
            'total=${sw.elapsedMilliseconds}ms '
            'cifra=${swCifra.elapsedMilliseconds}ms '
            'io=${sw.elapsedMilliseconds - swCifra.elapsedMilliseconds}ms');
      }
      return ok;
    } catch (e) {
      broLog('[OrdersStorage] encrypt failed, falling back to plaintext: $e');
      // Defensive fallback: plaintext write so we never lose data because
      // of a transient secure-storage error. Worst case = same security
      // posture as pre-v578.
      return await prefs.setString(prefsKey(pubkey), plaintextJson);
    } finally {
      debugWritesInFlight--;
    }
  }

  /// Test-only / migration helper: drop cached key (next call re-reads
  /// from secure storage).
  static void resetCacheForTesting() {
    _cachedKey = null;
  }

  // ---- internals ----

  /// v983 [F6]: chave fixa para teste (o secure storage nao existe no
  /// ambiente de teste, e sem chave o write cai para texto claro).
  @visibleForTesting
  static Uint8List? debugKeyForV983;

  static Future<Uint8List> _getKey() async {
    final injetada = debugKeyForV983;
    if (injetada != null) return injetada;
    final cached = _cachedKey;
    if (cached != null) return cached;
    String? hex = await _secure.read(key: _keyAlias);
    if (hex == null || hex.length != 64) {
      final fresh = _randomBytes(32);
      hex = _toHex(fresh);
      await _secure.write(key: _keyAlias, value: hex);
      _cachedKey = fresh;
      return fresh;
    }
    final bytes = _fromHex(hex);
    _cachedKey = bytes;
    return bytes;
  }

  static final math.Random _rng = math.Random.secure();

  static Uint8List _randomBytes(int n) {
    final out = Uint8List(n);
    for (var i = 0; i < n; i++) {
      out[i] = _rng.nextInt(256);
    }
    return out;
  }

  static String _toHex(Uint8List bytes) {
    final sb = StringBuffer();
    for (final b in bytes) {
      sb.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  static Uint8List _fromHex(String hex) {
    final out = Uint8List(hex.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }
}
