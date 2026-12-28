/// Parser do E2E ID do PIX (identificador fim-a-fim do Banco Central).
///
/// ## O bug que isto corrige
///
/// O app usava `^E(\d{8})(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})(.+)$`,
/// que exige **segundos** no datetime. O formato oficial do BCB **não tem
/// segundos**:
///
/// ```
/// E + ISPB(8) + YYYYMMDDHHMM(12) + 11 alfanuméricos = 32 caracteres
/// ```
///
/// Resultado: a regex antiga rejeitava **todo** E2E verdadeiro. Na mediação
/// isso custava −0,30 ("formato INVÁLIDO — provavelmente fabricado") e mais
/// −0,20 por "comprovante sem E2E válido" — 0,50 contra um provedor honesto.
///
/// O backend já usava a regex certa (`paymentVerifier.js`: `E2E_REGEX`).
/// Este helper alinha o app ao backend.
///
/// Exemplos válidos (todos de 32 chars):

/// - `E09089356202602251806abc123def45` (exemplo do comentário do código)
/// - `E00038166201907261559y6j6mt9l0pi`
class PixE2e {
  /// ISPB (8) + datetime YYYYMMDDHHMM (12) + sufixo alfanumérico (11).
  static final RegExp regex = RegExp(r'^E(\d{8})(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})([A-Za-z0-9]{11})$');

  /// ISPB do banco emissor (8 dígitos).
  final String ispb;

  /// Data/hora da transação, **em UTC**.
  ///
  /// O BCB grava o datetime do E2E em UTC, sem segundos. Ler como hora local
  /// empurrava o PIX 3h para frente num celular em Brasília (UTC-3) — uma
  /// disputa aberta até ~2h depois do PIX caía em "FRAUDE PROVÁVEL: E2E
  /// posterior à abertura da disputa" (−0,40) contra provedor honesto.
  ///
  /// Confirmado nos relays: 4 E2Es reais ficam 1,3 a 5,9 min ANTES do
  /// `created_at` do evento que publicou o comprovante quando lidos como UTC.
  /// Lidos como local, ficariam 3h depois.
  final DateTime dateTime;

  /// Sufixo alfanumérico (11 chars).
  final String suffix;

  const PixE2e._({
    required this.ispb,
    required this.dateTime,
    required this.suffix,
  });

  /// Data/hora em hora local, só para exibição.
  DateTime get dateTimeLocal => dateTime.toLocal();

  /// `true` se [value] tem o formato oficial do BCB.
  static bool isValid(String? value) => parse(value) != null;

  /// Devolve o E2E interpretado, ou `null` se o formato não for do BCB.
  static PixE2e? parse(String? value) {
    if (value == null) return null;
    final v = value.trim();
    final m = regex.firstMatch(v);
    if (m == null) return null;

    final year = int.parse(m.group(2)!);
    final month = int.parse(m.group(3)!);
    final day = int.parse(m.group(4)!);
    final hour = int.parse(m.group(5)!);
    final minute = int.parse(m.group(6)!);

    // Datas impossíveis (mês 13, dia 32) não são E2E válido.
    if (month < 1 || month > 12) return null;
    if (day < 1 || day > 31) return null;
    if (hour > 23 || minute > 59) return null;

    // v890f [DINHEIRO]: UTC, não local. Ver doc de [dateTime].
    final dt = DateTime.utc(year, month, day, hour, minute);
    // DateTime normaliza dia 31 em mês de 30 — rejeita se mudou.
    if (dt.year != year || dt.month != month || dt.day != day) return null;

    return PixE2e._(
      ispb: m.group(1)!,
      dateTime: dt,
      suffix: m.group(7)!,
    );
  }
}
