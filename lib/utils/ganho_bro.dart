import '../config.dart';

/// v1000: valores do "Ganho como Bro" a partir do que CHEGOU na carteira.
///
/// A invoice do provedor já é conta + 3% (provider_order_detail_screen e a
/// renovação v447). A tela da carteira somava os 3% de novo em cima do valor


class GanhoBro {
  /// O que chegou na carteira (total da invoice paga).
  final int recebidoSats;

  /// Valor da conta (Pix/boleto) em sats.
  final int contaSats;

  /// A parte do recebido que é a taxa do Bro.
  final int lucroSats;

  const GanhoBro._(this.recebidoSats, this.contaSats, this.lucroSats);

  /// [btcAmount] é o valor da conta em BTC gravado na ordem. Sem ele (ou se
  /// for maior que o recebido), a conta é estimada pela fórmula da invoice.
  factory GanhoBro.de({required int recebidoSats, double? btcAmount}) {
    final conta = ((btcAmount ?? 0) * 100000000).round();
    if (conta > 0 && conta <= recebidoSats) {
      return GanhoBro._(recebidoSats, conta, recebidoSats - conta);
    }
    final estimada =
        (recebidoSats / (1 + AppConfig.providerFeePercent)).round();
    return GanhoBro._(recebidoSats, estimada, recebidoSats - estimada);
  }
}
