import 'dart:convert';
import 'dart:typed_data';

/// Classifica o conteúdo de um comprovante (campo `proofImage` /
/// `proofImage_nip44` já descriptografado).
///
/// O campo `proofImage` do protocolo deveria carregar SEMPRE uma imagem em
/// base64. Na prática não é o que acontece: builds antigos do app enviavam o
/// código de confirmação / E2E ID do PIX no lugar da foto quando o provedor
/// não anexava arquivo (provider_order_detail_screen.dart:1179). O resultado
/// chegava ao comprador como um base64 curto que decodifica sem erro mas não
/// é imagem — a tela mostrava "Erro ao carregar imagem" e o comprovante
/// parecia perdido, quando na verdade era texto.
///
/// Este helper separa os dois casos para que a UI possa renderizar texto como
/// texto (recuperando o histórico) em vez de tentar decodificar como imagem.
class ProofPayload {
  /// Bytes da imagem, quando o payload é de fato uma imagem.
  final Uint8List? imageBytes;

  /// Texto legível, quando o payload não é imagem (código, E2E ID, etc).
  final String? text;

  const ProofPayload._({this.imageBytes, this.text});

  bool get isImage => imageBytes != null;
  bool get isText => text != null;
  bool get isEmpty => imageBytes == null && text == null;

  /// Assinaturas de arquivo aceitas. Mesma lista de
  /// `content_moderation_service.analyzeImageBase64`.
  static bool _hasImageSignature(Uint8List bytes) {
    if (bytes.length < 4) return false;
    final isJpeg = bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF;
    final isPng = bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47;
    final isGif = bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46;
    final isWebp = bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46;
    return isJpeg || isPng || isGif || isWebp;
  }

  /// `true` se [base64Data] decodifica para uma imagem reconhecível.
  ///
  /// Aceita data URI (`data:image/jpeg;base64,...`) e base64 puro.
  static bool isImageBase64(String base64Data) {
    final bytes = _decode(base64Data);
    return bytes != null && _hasImageSignature(bytes);
  }

  static Uint8List? _decode(String base64Data) {
    var data = base64Data.trim();
    if (data.isEmpty) return null;
    if (data.contains(',')) {
      data = data.split(',').last;
    }
    try {
      return base64Decode(data);
    } catch (_) {
      return null;
    }
  }

  /// Classifica [payload] como imagem ou texto.
  ///
  /// Um payload que não decodifica como base64 é tratado como texto puro
  /// (é o que builds antigos publicavam em alguns caminhos).
  static ProofPayload classify(String? payload) {
    if (payload == null) return const ProofPayload._();
    final trimmed = payload.trim();
    if (trimmed.isEmpty) return const ProofPayload._();

    final bytes = _decode(trimmed);
    if (bytes != null && _hasImageSignature(bytes)) {
      return ProofPayload._(imageBytes: bytes);
    }

    // Não é imagem. Se decodificou como base64 mas o resultado não é texto
    // legível, ainda assim mostramos o original — melhor que "ilegível".
    if (bytes != null) {
      final asText = _tryUtf8(bytes);
      if (asText != null && asText.isNotEmpty) {
        return ProofPayload._(text: asText);
      }
    }
    return ProofPayload._(text: trimmed);
  }

  /// v948: decide o que a tela deve mostrar, considerando TODAS as fontes.
  ///

  ///   v946 -> texto vindo do metadata
  ///   v947 -> texto vindo do NIP-44
  ///   v948 -> texto vindo do CACHE (o que faltava)
  ///
  /// Em vez de checar em cada caminho, decidimos UMA vez no fim.
  ///
  /// Regras:
  ///   - imagem vence texto (se qualquer fonte tem imagem, mostra imagem)
  ///   - texto so aparece se nao houver imagem
  ///   - nada encontrado -> precisa buscar no relay
  /// v955: `true` se o payload e uma IMAGEM para a UI.
  ///
  /// Inclui o que `_isPlausibleImage` ja aceitava e o `decide` perdia:
  ///   - link http(s) de imagem
  ///   - arquivo local que existe
  ///   - base64 com assinatura de imagem
  static bool isImagePayload(String? payload) {
    if (payload == null) return false;
    final v = payload.trim();
    if (v.isEmpty) return false;
    if (v.startsWith('[encrypted:')) return false;
    if (v.startsWith('http://') || v.startsWith('https://')) return true;
    if (v.startsWith('data:image')) return true;
    // v958: caminho de arquivo local. A tela confirma se existe; aqui so
    // reconhecemos o formato para NAO tratar como texto.
    if (v.startsWith('/') || v.startsWith('file://')) return true;
    return isImageBase64(v);
  }

  /// v955: `true` se o texto NAO deve ser mostrado como comprovante.
  ///
  /// O `paymentProof` do comprador e o preimage/hash do pagamento dele
  /// (64 hex). Mostrar isso como "codigo enviado pelo provedor" e errado
  /// e ainda impede a busca no relay.
  static bool isNotProofText(String? text) {
    if (text == null) return true;
    final t = text.trim();
    if (t.isEmpty) return true;
    // 64 hex = hash/preimage de pagamento, nao codigo do provedor.
    if (t.length == 64 && RegExp(r'^[0-9a-fA-F]+$').hasMatch(t)) return true;
    return false;
  }

  static ProofDisplay decide({
    String? fromMetadata,
    String? fromNip44,
    String? fromCache,
    String? fromPaymentProof,
  }) {
    // 1. Imagem tem prioridade, em qualquer fonte.
    //    v958: `fromPaymentProof` entra aqui (pode ser imagem em builds
    //    antigas), mas NAO entra na etapa de texto ? e o recibo do
    //    comprador, nao o codigo do provedor.
    for (final candidate in [
      fromMetadata,
      fromNip44,
      fromCache,
      fromPaymentProof,
    ]) {
      if (isImagePayload(candidate)) return ProofDisplay.image(candidate!);
    }
    // 2. Sem imagem: o primeiro texto legivel vence.
    //    `fromPaymentProof` NAO entra: e o recibo do comprador, nao o
    //    codigo do provedor.
    for (final candidate in [fromMetadata, fromNip44, fromCache]) {
      if (candidate == null || candidate.isEmpty) continue;
      if (candidate.startsWith('[encrypted:')) continue;
      final t = describeText(candidate);
      if (t == null) continue;
      if (isNotProofText(t)) continue;
      return ProofDisplay.text(t);
    }
    // 3. Nada utilizavel.
    return const ProofDisplay.none();
  }

  /// v946: descreve o conteudo de texto para a UI.
  ///
  /// Quando o provedor manda o E2E do PIX no lugar da foto (builds antigas),
  /// o comprador precisa VER o codigo em vez de "erro ao carregar imagem".
  ///
  /// Retorna null quando o payload e imagem (a UI mostra a imagem).
  static String? describeText(String? payload) {
    final p = classify(payload);
    if (!p.isText) return null;
    final t = p.text!.trim();
    if (t.isEmpty) return null;
    return t;
  }

  static String? _tryUtf8(Uint8List bytes) {
    try {
      final decoded = utf8.decode(bytes);
      // Só aceita se for imprimível — evita lixo binário na tela.
      final printable = decoded.runes.every(
        (r) => r == 0x0A || r == 0x0D || r == 0x09 || (r >= 0x20 && r != 0x7F),
      );
      return printable ? decoded : null;
    } catch (_) {
      return null;
    }
  }
}

/// v948: resultado da decisao de exibicao do comprovante.
class ProofDisplay {
  /// Payload de imagem pronto para Image.memory (base64 ou data URI).
  final String? imagePayload;

  /// Texto legivel (codigo, E2E do PIX).
  final String? text;

  /// Nenhuma fonte tinha conteudo utilizavel.
  final bool isEmpty;

  const ProofDisplay._({this.imagePayload, this.text, this.isEmpty = false});

  const ProofDisplay.image(String payload)
      : imagePayload = payload,
        text = null,
        isEmpty = false;

  const ProofDisplay.text(String value)
      : imagePayload = null,
        text = value,
        isEmpty = false;

  const ProofDisplay.none()
      : imagePayload = null,
        text = null,
        isEmpty = true;

  bool get isImage => imagePayload != null;
  bool get isText => text != null;
}