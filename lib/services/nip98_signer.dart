import 'dart:convert';
import 'dart:math';
import 'package:crypto/crypto.dart' as crypto;
import 'package:nostr/nostr.dart';
import 'log_utils.dart';
import 'storage_service.dart';

/// v1002: tag que torna cada evento NIP-98 único.
///
/// Dois pedidos iguais montados no mesmo segundo (o registro do push no boot
/// sai do main.dart e do BrixRelayService ao mesmo tempo) geravam o MESMO
/// evento, com o mesmo id. Os servidores recusam id repetido (anti-replay) e
/// o segundo levava 401 — o "[BRIX] Error registering push token: 401".
/// Medido em 09/12, dois pedidos juntos: brix.brostr.app [404, 401] sem nonce
/// e [404, 404] com; api.brostr.app [200, 401] e [200, 200]. Os servidores
/// só leem as tags u/method/payload; a nonce entra apenas no id.
List<String> nip98Nonce() {
  final r = Random.secure();
  return [
    'nonce',
    List.generate(16, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0'))
        .join(),
  ];
}

/// v1002: valor do header `Authorization` de um evento NIP-98 NOVO.
///
/// Gere um por tentativa: repetir o mesmo header numa nova tentativa é
/// replay para o servidor (401). [corpoJson] tem que ser exatamente o corpo
/// enviado (vira a tag payload).
String autorizacaoNip98({
  required String url,
  required String method,
  required String privateKey,
  String? corpoJson,
}) {
  final tags = <List<String>>[
    ['u', url],
    ['method', method],
    if (corpoJson != null)
      ['payload', crypto.sha256.convert(utf8.encode(corpoJson)).toString()],
    nip98Nonce(),
  ];
  final event = Event.from(
    kind: 27235,
    tags: tags,
    content: '',
    privkey: privateKey,
  );
  final eventMap = {
    'id': event.id,
    'pubkey': event.pubkey,
    'created_at': event.createdAt,
    'kind': event.kind,
    'tags': event.tags,
    'content': event.content,
    'sig': event.sig,
  };
  return 'Nostr ${base64Encode(utf8.encode(jsonEncode(eventMap)))}';
}

/// v747 (auditoria B3): assinatura NIP-98 reutilizável pra chamadas HTTP
/// fora do ApiService/BrixService (ex.: o canal billcode-fallback, que criava
/// um Dio "nu" sem auth — qualquer um podia ler/escrever blobs de billCode).
///
/// Mesmo formato do BrixService: header `Authorization: Nostr <base64(event)>`
/// kind 27235 com tags u/method (+ payload = sha256 do corpo quando houver).
/// O backend exige a assinatura e valida o hash do corpo no POST do fallback.
Future<Map<String, String>> nip98Headers({
  required String url,
  required String method,
  Object? body,
}) async {
  final headers = <String, String>{};
  try {
    final storage = StorageService();
    final privKey = await storage.getNostrPrivateKey();
    if (privKey == null || privKey.isEmpty) return headers;
    // DEVE bater com o que o Dio envia (jsonEncode do Map)
    headers['Authorization'] = autorizacaoNip98(
      url: url,
      method: method,
      privateKey: privKey,
      corpoJson: body == null ? null : jsonEncode(body),
    );
  } catch (e) {
    broLog('⚠️ nip98Headers: $e');
  }
  return headers;
}
