/// v983 [R4] — regra de visibilidade do histórico da carteira.
///
/// ## Por que isto é uma função pura
///
/// O auditor apontou que o filtro novo escondia **todo envio sem descrição**.
/// O próprio comentário reconhecia que envio para endereço Lightning / LNURL /
/// BRIX também vem sem descrição — então o envio do usuário sumia do
/// histórico. É o mesmo bug que o v496 já tinha corrigido, voltando.
///
/// A regra agora é **positiva**: só esconde o que for identificado como taxa
/// da plataforma. "Sem descrição" não é prova de nada.
///
/// Extraída para `lib/` para poder ser testada sem montar a tela.
///
/// ## v989 — taxas que ainda apareciam como "Enviado" avulso
///
/// 1. A tela passava em `brix` a lista `brix_settled_fee_payment_hashes`, que
///    nada no app grava. As taxas BRIX de envio (`brix_settled_outgoing_fees`
///    e `brix_pending_outgoing_fees`) tinham saído do filtro — regressão em
///    relação ao main, onde elas eram escondidas.
/// 2. O hash da taxa da plataforma só era gravado quando o pagamento voltava
///    com sucesso e com hash. Tentativa que falhou, que ficou pendente ou a
///    fatia da fundação nunca entravam. Agora o serviço de taxa grava o hash
///    ANTES de pagar.
/// 3. Taxas antigas, de antes deste registro, não têm hash nenhum. Para elas
///    existe [taxasEsperadasDasOrdens]: envio SEM descrição com o valor exato
///    da taxa de uma ordem minha (comprador) concluída, dentro da janela em
///    que o app cobra ou re-tenta essa taxa.
library;

import '../config.dart';
import '../models/order.dart';
import 'brix_relay_service.dart';
import 'coordinator_service.dart' show CoordinatorCard;
import 'platform_fee_service.dart';

/// v989: monta a identificação das taxas a partir das fontes REAIS.
///
/// Fica aqui (e não na tela) para o teste pegar a fiação: foi exatamente a
/// fiação que quebrou na R4 (a tela passava a lista BRIX errada).
Future<HashesDeTaxa> carregarHashesDeTaxa({
  required Iterable<Order> ordens,
}) async {
  return HashesDeTaxa(
    plataforma: PlatformFeeService.feePaymentHashes,
    brix: {
      ...await BrixRelayService.getSettledFeePaymentHashes(),
      ...await BrixRelayService.getOutgoingFeePaymentHashes(),
    },
    ordens: {
      for (final o in ordens)
        if (o.metadata?['feePaymentHash'] != null)
          o.metadata!['feePaymentHash'].toString(),
    },
  );
}

/// O que identifica uma taxa da plataforma.
class HashesDeTaxa {
  const HashesDeTaxa({
    this.plataforma = const {},
    this.brix = const {},
    this.ordens = const {},
  });

  /// `PlatformFeeService.feePaymentHashes` — hashes gravados a cada
  /// tentativa de pagar a taxa da plataforma (e a fatia da fundação).
  final Set<String> plataforma;

  /// Hashes das taxas BRIX de envio: `feePaymentHash` de
  /// `BrixRelayService.getOutgoingFeePaymentHashes()` (liquidadas e
  /// pendentes).
  final Set<String> brix;

  /// `metadata['feePaymentHash']` das ordens.
  final Set<String> ordens;

  bool contem(String hash) =>
      hash.isNotEmpty &&
      (plataforma.contains(hash) || brix.contains(hash) || ordens.contains(hash));
}

/// `true` quando a transação NÃO deve aparecer no histórico da carteira.
///
/// Regras, em ordem:
///
/// 1. **Taxa identificada** (hash conhecido) → oculta, esteja liquidada,
///    pendente ou falhada. É transação interna da plataforma.
/// 2. **Descrição "platform fee"** → oculta (fallback para taxas antigas que
///    não têm hash gravado).
/// 3. **Taxa de ordem sem hash** ([taxasEsperadas]) → oculta.
/// 4. **Qualquer outra coisa** → visível. Inclui envio do usuário sem
///    descrição (LNURL/BRIX) e envio do usuário que falhou.
bool deveOcultarNoHistorico({
  required Map<String, dynamic> pagamento,
  required HashesDeTaxa hashes,
  List<TaxaEsperada> taxasEsperadas = const [],
}) {
  final hash = pagamento['paymentHash']?.toString() ?? '';
  final id = pagamento['id']?.toString() ?? '';

  // 1. Taxa identificada por hash — ou, logo após o envio, pelo id da
  //    transferência (v994: o Spark ainda não tem o hash Lightning).
  if (hashes.contem(hash) || hashes.contem(id)) return true;

  final descricao = (pagamento['description']?.toString() ?? '').toLowerCase();

  // 2. Fallback por descrição (taxas antigas sem hash).
  if (descricao.contains('platform fee') ||
      descricao.contains('bro platform fee')) {
    return true;
  }

  // 3. Taxa de ordem antiga, sem hash gravado.
  if (pareceTaxaDeOrdem(pagamento: pagamento, taxasEsperadas: taxasEsperadas)) {
    return true;
  }

  // 4. Todo o resto é visível.
  return false;
}

/// Taxa que uma ordem minha gerou: valores possíveis e a janela em que o app
/// cobra (na conclusão) ou re-tenta (FeeReconcile, até 5 dias) essa taxa.
class TaxaEsperada {
  const TaxaEsperada({
    required this.valoresSats,
    required this.inicio,
    required this.fim,
    this.ordemId = '',
  });

  final Set<int> valoresSats;
  final DateTime inicio;
  final DateTime fim;
  final String ordemId;

  bool explica(int valorSats, DateTime quando) =>
      valoresSats.contains(valorSats) &&
      !quando.isBefore(inicio) &&
      !quando.isAfter(fim);
}

/// Valores que a taxa da plataforma de uma ordem pode ter na carteira: a
/// taxa cheia e, com coordinator, as duas fatias (coordinator e fundação).
///
/// Mesma conta de `PlatformFeeService.sendPlatformFee` e `resolveFeeSplit`.
/// A base em sats aparece arredondada (`round`) e truncada (`toInt`) nos
/// pontos que cobram a taxa, então as duas entram.
Set<int> valoresDeTaxaDaOrdem(
  double btcAmount, {
  double percentual = AppConfig.platformFeePercent,
  double fatiaFundacao = CoordinatorCard.foundationShare,
}) {
  final bruto = btcAmount * 100000000;
  final valores = <int>{};
  for (final base in {bruto.round(), bruto.toInt()}) {
    if (base <= 0) continue;
    final calculada = (base * percentual).round();
    final taxa = calculada < 1 ? 1 : calculada;
    final fundacao = (taxa * fatiaFundacao).floor();
    valores.add(taxa);
    valores.add(taxa - fundacao);
    if (fundacao > 0) valores.add(fundacao);
  }
  return valores;
}

/// Folga antes da criação da ordem (relógio do aparelho).
const Duration folgaAntesDaTaxa = Duration(hours: 2);

/// Até quando uma taxa da ordem pode sair: o FeeReconcile re-tenta por até
/// 5 dias depois da conclusão; 1 dia de folga.
const Duration folgaDepoisDaTaxa = Duration(days: 6);

/// Taxas esperadas das ordens em que EU sou o comprador (quem paga a taxa),
/// concluídas ou liquidadas — o mesmo critério do FeeReconcile.
List<TaxaEsperada> taxasEsperadasDasOrdens({
  required Iterable<Order> ordens,
  required String? meuPubkey,
}) {
  if (meuPubkey == null || meuPubkey.isEmpty) return const [];
  final taxas = <TaxaEsperada>[];
  for (final ordem in ordens) {
    if (ordem.userPubkey != meuPubkey) continue;
    if (ordem.status != 'completed' && ordem.status != 'liquidated') continue;
    final valores = valoresDeTaxaDaOrdem(ordem.btcAmount);
    if (valores.isEmpty) continue;
    var ultimaData = ordem.createdAt;
    final concluidaEm = ordem.completedAt;
    if (concluidaEm != null && concluidaEm.isAfter(ultimaData)) {
      ultimaData = concluidaEm;
    }
    for (final chave in const ['completedAt', 'autoPaymentAt', 'updatedAt']) {
      final data = DateTime.tryParse(ordem.metadata?[chave]?.toString() ?? '');
      if (data != null && data.isAfter(ultimaData)) ultimaData = data;
    }
    taxas.add(TaxaEsperada(
      valoresSats: valores,
      inicio: ordem.createdAt.subtract(folgaAntesDaTaxa),
      fim: ultimaData.add(folgaDepoisDaTaxa),
      ordemId: ordem.id,
    ));
  }
  return taxas;
}

/// `true` para um ENVIO sem descrição cujo valor e data batem com a taxa de
/// uma ordem minha. Invoice de LNURL (como a da taxa) não traz descrição;
/// envio com descrição ("Bro - Ordem ...") nunca entra aqui.
bool pareceTaxaDeOrdem({
  required Map<String, dynamic> pagamento,
  required List<TaxaEsperada> taxasEsperadas,
}) {
  if (taxasEsperadas.isEmpty) return false;
  final tipo = '${pagamento['type'] ?? ''} ${pagamento['direction'] ?? ''}'
      .toLowerCase();
  final enviado = tipo.contains('sent') ||
      tipo.contains('send') ||
      tipo.contains('outgoing') ||
      tipo.contains('enviado');
  if (!enviado) return false;
  final descricao = (pagamento['description']?.toString() ?? '').trim();
  if (descricao.isNotEmpty && descricao != 'null') return false;
  final bruto = pagamento['amountSats'] ?? pagamento['amount'];
  final valor = bruto is num ? bruto.toInt() : int.tryParse('$bruto') ?? 0;
  if (valor <= 0) return false;
  final quando = _dataDoPagamento(pagamento['timestamp'] ?? pagamento['createdAt']);
  if (quando == null) return false;
  return taxasEsperadas.any((taxa) => taxa.explica(valor, quando));
}

DateTime? _dataDoPagamento(Object? bruto) {
  if (bruto is DateTime) return bruto;
  if (bruto is num) {
    var segundos = bruto.toInt();
    if (segundos <= 0) return null;
    if (segundos > 9999999999) segundos ~/= 1000; // ms -> s
    return DateTime.fromMillisecondsSinceEpoch(segundos * 1000);
  }
  if (bruto is String) {
    final numero = int.tryParse(bruto);
    if (numero != null) return _dataDoPagamento(numero);
    return DateTime.tryParse(bruto);
  }
  return null;
}
