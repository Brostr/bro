// v981: a ACAO da reconciliacao de pagamento ao provedor, em PRODUCAO.
//
// ## Por que existe
//
// O v978/v979 testava uma copia (`executarReconciliacao` so existia no
// teste). O auditor provou: colocando `markPaid + verified + return true`
// antes do pagamento no `main.dart`, os 509 testes continuavam verdes.
//
// Aqui a decisao E a acao ficam juntas, com as dependencias injetadas. O
// `main.dart` so liga as dependencias. O teste chama ESTA classe.
//
// ## v981: as travas sairam do `main.dart`
//
// O auditor provou que tirar do `main.dart` a trava de erro da carteira, a
// do historico cortado e o registro da tentativa deixava o gate verde. Agora
// as tres vivem AQUI, com tipos (sem `dynamic`), e tem teste.
//
// ## O contrato
//
// - `esperar`     -> nao faz nada;
// - `jaPago`      -> marca pago + `verified`. NAO paga, NAO cobra taxa;
// - `pagarDeNovo` -> chama `pagar` UMA vez. So marca pago se o pagamento
//   devolver sucesso. A taxa e a prova saem junto com esse pagamento.

import 'package:bro_app/providers/order_provider.dart';
import 'package:bro_app/services/log_utils.dart';
import 'package:bro_app/services/provider_payment_guard.dart';

/// Resultado observavel de uma reconciliacao.
class ResultadoReconciliacao {
  final DecisaoPagamentoProvedor decisao;
  final bool pagou;
  final bool marcouPago;
  final bool gravouVerified;
  final bool cobrouTaxa;
  final bool registrouProva;

  const ResultadoReconciliacao({
    required this.decisao,
    this.pagou = false,
    this.marcouPago = false,
    this.gravouVerified = false,
    this.cobrouTaxa = false,
    this.registrouProva = false,
  });
}

/// Executa a reconciliacao de pagamento ao provedor de UMA ordem.
///
/// Todas as dependencias entram por parametro para poder testar a acao sem
/// SDK, sem relay e sem carteira.
class ReconciliacaoPagamentoProvedor {
  final String orderId;

  /// Lista o historico COMPLETO da carteira. Deve devolver `null` quando o
  /// historico nao for confiavel (SDK fora, erro de rede) — lista vazia por
  /// erro nao pode virar "nada foi pago".
  final Future<List<Map<String, dynamic>>?> Function() listarHistorico;

  /// `true` quando existe preimage valida no relay para esta ordem.
  final Future<bool> Function() preimageNoRelay;

  /// Paga o provedor. Devolve a PREIMAGE quando liquidou, `null` quando nao.
  ///
  /// A implementacao de producao faz, nesta ordem: buscar a invoice de quem
  /// provou -> decodificar -> conferir validade e teto -> registrar a
  /// tentativa (sem hash ou com erro NAO paga) -> pagar.
  final Future<String?> Function() pagar;

  final Future<void> Function() marcarPago;
  final Future<void> Function() gravarVerified;
  final Future<void> Function() cobrarTaxa;

  /// v981: grava a preimage e publica a prova de entrega no relay.
  ///
  /// O v980 tinha perdido isso: a ordem ficava sem evidencia numa disputa.
  final Future<void> Function(String preimage) registrarProva;

  const ReconciliacaoPagamentoProvedor({
    required this.orderId,
    required this.listarHistorico,
    required this.preimageNoRelay,
    required this.pagar,
    required this.marcarPago,
    required this.gravarVerified,
    required this.cobrarTaxa,
    required this.registrarProva,
  });

  Future<ResultadoReconciliacao> executar({
    required String? tentativaLocalHash,
  }) {
    // Mesma exclusão que a confirmação na tela e os pagamentos no sync.
    return ProviderPaymentGuard.exclusive(
      orderId,
      busy: const ResultadoReconciliacao(
        decisao: DecisaoPagamentoProvedor.esperar,
      ),
      run: () => _executar(tentativaLocalHash),
    );
  }

  Future<ResultadoReconciliacao> _executar(String? tentativaLocalHash) async {
    // 1. Preimage no relay.
    var preimageValida = false;
    try {
      preimageValida = await preimageNoRelay();
    } catch (_) {
      preimageValida = false;
    }

    // 2. Historico. `null` = indisponivel -> `historicoOk = false` -> esperar.
    List<Map<String, dynamic>> historico = const [];
    var historicoOk = false;
    try {
      final lista = await listarHistorico();
      if (lista != null) {
        historico = lista;
        historicoOk = true;
      }
    } catch (e) {
      broLog('[Reconciliar] historico indisponivel para '
          '${_short(orderId)}: $e');
      historicoOk = false;
    }

    // 3. Decisao.
    final decisao = OrderProvider.decidirPagamentoDoProvedor(
      historico: historico,
      orderId: orderId,
      preimageValida: preimageValida,
      historicoOk: historicoOk,
      tentativaLocalHash: tentativaLocalHash,
      tentativasLocais: ProviderPaymentGuard.attemptHashesFor(orderId),
      bloquearReenvio: ProviderPaymentGuard.hasIncompleteHistory(orderId) ||
          ProviderPaymentGuard.isPaid(orderId),
    );
    broLog('[Reconciliar] ${_short(orderId)}: ${decisao.name}');

    switch (decisao) {
      case DecisaoPagamentoProvedor.esperar:
        return ResultadoReconciliacao(decisao: decisao);

      case DecisaoPagamentoProvedor.jaPago:
        await marcarPago();
        await gravarVerified();
        return ResultadoReconciliacao(
          decisao: decisao,
          marcouPago: true,
          gravouVerified: true,
        );

      case DecisaoPagamentoProvedor.pagarDeNovo:
        // v980 [DINHEIRO]: PAGA antes de marcar. Marcar antes era o bug do
        // v977 (`final ev = true` fazia o ramo antigo rodar sem pagar).
        final preimage = await pagar();
        if (preimage == null || preimage.isEmpty) {
          return ResultadoReconciliacao(decisao: decisao);
        }
        await marcarPago();
        await gravarVerified();
        // v981: prova de entrega no relay (regressao do v823a).
        await registrarProva(preimage);
        await cobrarTaxa();
        return ResultadoReconciliacao(
          decisao: decisao,
          pagou: true,
          marcouPago: true,
          gravouVerified: true,
          cobrouTaxa: true,
          registrouProva: true,
        );
    }
  }

  static String _short(String id) => id.length > 8 ? id.substring(0, 8) : id;
}
