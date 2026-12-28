// v981: o PAGAMENTO ao provedor, com as travas, em PRODUCAO.
//
// ## Por que existe
//
// O auditor provou que as tres travas de dinheiro viviam no `main.dart` sem
// teste: tirando a trava de erro da carteira, a do historico cortado e o
// registro da tentativa, o gate continuava 512/512 verde.
//
// Aqui as travas ficam numa classe tipada (sem `dynamic`) e tem teste:
//
// 1. **Invoice:** buscar a de QUEM PROVOU (v723) -> decodificar -> conferir
//    validade e teto. Invoice expirada ou acima do teto NAO paga.
// 2. **Tentativa:** registrar o hash ANTES de pagar. Sem hash ou com erro no
//    registro -> NAO paga (no v980 pagava mesmo assim).
// 3. **Pagamento:** so devolve a preimage quando liquidou. Em transito ou
//    falha, devolve `null`.

import 'package:bro_app/services/log_utils.dart';

/// Dados da invoice decodificada que importam para a trava.
class InvoiceParaPagar {
  final String? paymentHash;
  final int amountSats;
  final int timestampSecs;
  final int expirySecs;

  const InvoiceParaPagar({
    required this.paymentHash,
    required this.amountSats,
    required this.timestampSecs,
    required this.expirySecs,
  });
}

/// Resultado do pagamento ao provedor.
class ResultadoPagamentoProvedor {
  /// Preimage quando liquidou; `null` quando nao.
  final String? preimage;

  /// `true` quando o pagamento foi enviado mas ainda esta em transito.
  final bool emTransito;

  /// Motivo quando nao pagou.
  final String? motivo;

  const ResultadoPagamentoProvedor({
    this.preimage,
    this.emTransito = false,
    this.motivo,
  });

  bool get pagou => preimage != null && preimage!.isNotEmpty;
}

/// Executa o pagamento ao provedor de UMA ordem, com todas as travas.
class PagamentoProvedorDaOrdem {
  final String orderId;

  /// Sats da base da ordem (para o teto de sanidade).
  final int baseSats;

  /// Percentual da taxa do provedor (ex.: 0.03).
  final double providerFeePercent;

  /// Busca a invoice de QUEM PROVOU a conclusao (v723).
  final Future<String?> Function() buscarInvoice;

  /// Decodifica o bolt11. `null` = falha.
  final Future<InvoiceParaPagar?> Function(String invoice) decodificar;

  /// Registra a tentativa ANTES de pagar. Deve LANÇAR em erro.
  final Future<void> Function(String paymentHash) registrarTentativa;

  /// Paga. Devolve `(preimage, emTransito)`.
  final Future<({String? preimage, bool emTransito})> Function(String invoice)
      pagar;

  /// Relogio injetavel (teste).
  final DateTime Function() agora;

  const PagamentoProvedorDaOrdem({
    required this.orderId,
    required this.baseSats,
    required this.providerFeePercent,
    required this.buscarInvoice,
    required this.decodificar,
    required this.registrarTentativa,
    required this.pagar,
    required this.agora,
  });

  Future<ResultadoPagamentoProvedor> executar() async {
    // 1) Invoice de QUEM PROVOU.
    String? invoice;
    try {
      invoice = await buscarInvoice();
    } catch (_) {
      invoice = null;
    }
    if (invoice == null || invoice.isEmpty) {
      return const ResultadoPagamentoProvedor(
          motivo: 'sem invoice do provedor');
    }

    // 2) Decodificar.
    InvoiceParaPagar? dec;
    try {
      dec = await decodificar(invoice);
    } catch (_) {
      dec = null;
    }
    if (dec == null) {
      return const ResultadoPagamentoProvedor(motivo: 'invoice invalida');
    }

    // 3) Validade.
    if (dec.timestampSecs > 0 && dec.expirySecs > 0) {
      final expira = DateTime.fromMillisecondsSinceEpoch(
          (dec.timestampSecs + dec.expirySecs) * 1000);
      if (agora().isAfter(expira)) {
        return const ResultadoPagamentoProvedor(motivo: 'invoice expirada');
      }
    }

    // 4) Teto de sanidade.
    if (dec.amountSats <= 0) {
      return const ResultadoPagamentoProvedor(motivo: 'invoice 0 sats');
    }
    final teto = ((baseSats + (baseSats * providerFeePercent).round()) * 2)
        .ceil();
    if (teto > 0 && dec.amountSats > teto) {
      return ResultadoPagamentoProvedor(
          motivo: 'invoice acima do teto (${dec.amountSats} > $teto)');
    }

    // 5) Registrar a tentativa ANTES de pagar.
    //
    // v981 [DINHEIRO]: sem hash ou com erro no registro, NAO paga. No v980
    // o erro era engolido e o app pagava mesmo assim — sem registro, a
    // proxima reconciliacao nao teria o que conferir.
    final hash = dec.paymentHash;
    if (hash == null || hash.isEmpty) {
      return const ResultadoPagamentoProvedor(
          motivo: 'invoice sem payment hash');
    }
    try {
      await registrarTentativa(hash);
    } catch (e) {
      broLog('[PagarProvedor] falha ao registrar tentativa '
          '(${_short(orderId)}): $e — NAO paga');
      return const ResultadoPagamentoProvedor(
          motivo: 'falha ao registrar tentativa');
    }

    // 6) Pagar.
    try {
      final r = await pagar(invoice);
      if (r.preimage != null && r.preimage!.isNotEmpty) {
        return ResultadoPagamentoProvedor(preimage: r.preimage);
      }
      return ResultadoPagamentoProvedor(
        emTransito: r.emTransito,
        motivo: r.emTransito ? 'em transito' : 'pagamento falhou',
      );
    } catch (e) {
      broLog('[PagarProvedor] excecao ao pagar (${_short(orderId)}): $e');
      return const ResultadoPagamentoProvedor(motivo: 'excecao ao pagar');
    }
  }

  static String _short(String id) => id.length > 8 ? id.substring(0, 8) : id;
}
