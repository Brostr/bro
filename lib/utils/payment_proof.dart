import 'dart:convert';

import 'package:crypto/crypto.dart';

/// v944: prova de pagamento verific?vel sem expor o preimage.
///
/// ## O problema
///
/// Para provar que o comprador pagou a invoice do Bro, o dado forte ? o
/// `preimage` (sha256(preimage) == paymentHash). Mas public?-lo em claro num
/// relay p?blico entrega o recibo a qualquer um.
///
/// ## A solu??o
///
/// O comprador publica, no momento do pagamento:
///   - `paymentHash` EM CLARO  -> j? vem dentro da invoice do Bro, que ?
///     p?blica no `bro_complete`. N?o exp?e nada novo.
///   - `preimage` CIFRADO NIP-44 s? para o admin.
///
/// O admin, na media??o, decifra o preimage e confere:
///   sha256(preimage) == paymentHash == hash da invoice do Bro daquela ordem
///
/// Isso liga a prova ?quela ordem espec?fica, sem DM e sem a??o do usu?rio.
///
/// ## Limite conhecido
///
/// Se o pagamento sair como transfer?ncia Spark direta (carteira -> carteira,
/// sem passar por Lightning), N?O existe preimage: o SDK devolve
/// `PaymentDetails_Spark` e s? o id da transfer?ncia. Nesse caso a prova ? o
/// pr?prio id, que o admin confere contra o hist?rico do provedor.
class PaymentProof {
  /// Verifica se `sha256(preimage) == paymentHash`.
  ///
  /// ? a checagem criptogr?fica que o admin faz na media??o. Fun??o pura
  /// para poder ser testada sem SDK nem relay.
  static bool verifyPreimage({
    required String preimageHex,
    required String paymentHashHex,
  }) {
    final pre = preimageHex.trim().toLowerCase();
    final hash = paymentHashHex.trim().toLowerCase();
    if (pre.isEmpty || hash.isEmpty) return false;
    // Preimage e hash s?o 32 bytes = 64 chars hex.
    if (pre.length != 64 || hash.length != 64) return false;
    try {
      final bytes = _hexToBytes(pre);
      if (bytes == null) return false;
      final computed = sha256.convert(bytes).toString();
      return computed == hash;
    } catch (_) {
      return false;
    }
  }

  /// Classifica o tipo de prova dispon?vel para um pagamento.
  ///
  /// `lightning` -> tem preimage, prova criptogr?fica completa.
  /// `spark`     -> transfer?ncia direta, sem preimage; prova ? o id.
  /// `none`      -> n?o foi poss?vel determinar.
  static String proofKindFor({String? preimage, String? paymentHash}) {
    if (preimage != null &&
        preimage.isNotEmpty &&
        paymentHash != null &&
        paymentHash.isNotEmpty) {
      return 'lightning';
    }
    if (paymentHash != null && paymentHash.isNotEmpty) return 'spark';
    return 'none';
  }

  /// Monta o payload que vai no evento Nostr.
  ///
  /// `preimageCipher` ? o preimage j? cifrado NIP-44 para o admin.
  /// O preimage em claro NUNCA entra aqui.
  static Map<String, dynamic> buildPayload({
    required String orderId,
    required String paymentHash,
    String? preimageCipher,
    String? sparkTransferId,
  }) {
    final payload = <String, dynamic>{
      'type': 'bro_payment_attestation',
      'orderId': orderId,
      // Em claro de prop?sito: j? est? dentro da invoice do Bro, que ?
      // p?blica no bro_complete. Serve para o admin ligar a prova ? ordem.
      'paymentHash': paymentHash,
    };
    if (preimageCipher != null && preimageCipher.isNotEmpty) {
      payload['preimage_admin_nip44'] = preimageCipher;
      payload['proofKind'] = 'lightning';
    } else if (sparkTransferId != null && sparkTransferId.isNotEmpty) {
      payload['sparkTransferId'] = sparkTransferId;
      payload['proofKind'] = 'spark';
    } else {
      payload['proofKind'] = 'none';
    }
    return payload;
  }

  static List<int>? _hexToBytes(String hex) {
    if (hex.length.isOdd) return null;
    final out = <int>[];
    for (var i = 0; i < hex.length; i += 2) {
      final b = int.tryParse(hex.substring(i, i + 2), radix: 16);
      if (b == null) return null;
      out.add(b);
    }
    return out;
  }

  /// Serializa para o content do evento.
  static String encode(Map<String, dynamic> payload) => jsonEncode(payload);
}
