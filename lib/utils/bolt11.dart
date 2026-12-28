/// v1003: `payment_hash` (hex) de uma invoice BOLT11, sem depender da
/// carteira (o decodificador do SDK só existe com a carteira iniciada).
///
/// Usado para provar para quem foi um pagamento: o hash da tentativa de
/// pagamento guardado no aparelho é o `payment_hash` da invoice paga.
/// Devolve null para texto que não é BOLT11 válido (checksum bech32 errado,
/// sem o campo `p`).
String? hashDePagamentoDaInvoice(String invoice) {
  final s = invoice.trim().toLowerCase();
  final separador = s.lastIndexOf('1');
  if (separador < 1 || !s.startsWith('ln')) return null;
  const alfabeto = 'qpzry9x8gf2tvdw0s3jn54khce6mua7l';
  final dados = <int>[];
  for (final c in s.substring(separador + 1).split('')) {
    final v = alfabeto.indexOf(c);
    if (v < 0) return null;
    dados.add(v);
  }
  if (!_checksumBech32Ok(s.substring(0, separador), dados)) return null;

  // timestamp (7) | campos | assinatura (104) | checksum (6)
  if (dados.length < 7 + 104 + 6) return null;
  final campos = dados.sublist(7, dados.length - 104 - 6);
  var i = 0;
  while (i + 3 <= campos.length) {
    final tipo = campos[i];
    final tamanho = campos[i + 1] * 32 + campos[i + 2];
    i += 3;
    if (i + tamanho > campos.length) return null;
    if (tipo == 1 && tamanho == 52) {
      // 52 palavras de 5 bits = 260 bits; o hash são os 256 primeiros.
      var acumulado = 0;
      var bits = 0;
      final bytes = <int>[];
      for (final palavra in campos.sublist(i, i + tamanho)) {
        acumulado = (acumulado << 5) | palavra;
        bits += 5;
        while (bits >= 8) {
          bits -= 8;
          bytes.add((acumulado >> bits) & 0xff);
        }
        acumulado &= (1 << bits) - 1;
      }
      return bytes
          .take(32)
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
    }
    i += tamanho;
  }
  return null;
}

bool _checksumBech32Ok(String hrp, List<int> dados) {
  const gerador = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3];
  var chk = 1;
  final valores = [
    for (final c in hrp.codeUnits) c >> 5,
    0,
    for (final c in hrp.codeUnits) c & 31,
    ...dados,
  ];
  for (final v in valores) {
    final topo = chk >> 25;
    chk = ((chk & 0x1ffffff) << 5) ^ v;
    for (var k = 0; k < 5; k++) {
      if ((topo >> k) & 1 == 1) chk ^= gerador[k];
    }
  }
  return chk == 1;
}
