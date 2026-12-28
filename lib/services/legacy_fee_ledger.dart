import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../config.dart';
import '../models/order.dart';

typedef _Charge = ({String id, int fee, int gross, int start, int end});

/// Compatibilidade de leitura. A versão anterior iniciava o envio e logo
/// registrava a taxa da ordem em platform_transactions. Após o sucesso,
/// markAsCollected gravava o fim em platform_fee_records. São registros
/// distintos, não são hashes e nunca podem autorizar envio ou baixa.
class LegacyFeeLedger {
  const LegacyFeeLedger._(this._byMinute, [this._viaCompletion = const {}]);
  // A baixa pode chegar antes ou depois do evento de conclusão. Manter
  // o mesmo limite total do diário, sem ampliar a busca a horas ou dias.
  static const _maxSpanSeconds = 120;
  static const _clockMargin = _maxSpanSeconds ~/ 2;
  final Set<String> _viaCompletion;

  bool needsPrincipalProof(String id) => _viaCompletion.contains(id);
  static const empty = LegacyFeeLedger._(<int, List<_Charge>>{});
  final Map<int, List<_Charge>> _byMinute;

  static bool eligible(Order order, String? owner) =>
      owner != null &&
      owner.isNotEmpty &&
      order.userPubkey == owner &&
      order.providerId != owner &&
      order.id.length >= 8 &&
      order.paymentHash?.startsWith('wallet_') == true &&
      order.localCoordinatorPubkey == null &&
      order.feeReferenceForReceipt == null &&
      (order.metadata?['feePaymentHash'] == null ||
          order.metadata?['feePaymentHash'] == '') &&
      (order.status == 'completed' || order.status == 'liquidated');

  static Future<LegacyFeeLedger> read(
      String? owner, Iterable<Order> orders) async {
    if (!orders.any((o) => eligible(o, owner))) return empty;
    try {
      final prefs = await SharedPreferences.getInstance();
      final records = prefs.getString('platform_fee_records');
      final events = prefs.getString('platform_transactions');
      if (records == null) return empty;
      final paid = prefs.getStringList('platform_fee_paid_order_ids')?.toSet();
      if (paid == null || paid.isEmpty) return empty;

      final starts = <String, Map?>{};
      for (final e in jsonDecode(events ?? '[]') as List) {
        if (e is! Map || e['type'] != 'platform_fee') continue;
        final id = e['orderId'];
        if (id is String) starts[id] = starts.containsKey(id) ? null : e;
      }
      final list = jsonDecode(records) as List;
      final unique = <String, Map?>{};
      for (final row in list) {
        if (row is! Map) continue;
        final id = row['orderId'];
        if (id is String) unique[id] = unique.containsKey(id) ? null : row;
      }
      // Incluir no teste de ambiguidade também registros de ordens que
      // já não aparecem na página corrente da carteira.
      final byMinute = <int, List<_Charge>>{};
      final viaCompletion = <String>{};
      final byId = {for (final order in orders) order.id: order};
      for (final entry in unique.entries) {
        final id = entry.key, row = entry.value, first = starts[id];
        if (row == null || !paid.contains(id) || row['clientPubkey'] != owner) {
          continue;
        }
        final tx = row['transactionSats'], quote = row['feeSats'];
        if (tx is! int ||
            tx <= 0 ||
            quote is! int ||
            quote != (tx * AppConfig.platformFeePercent).round()) {
          continue;
        }
        // recordFee não aplicava o piso de um sat na estimativa.
        final fee = baseFee(tx);
        final int start, end;
        if (first != null && row['collected'] == true) {
          if (first['amount'] != fee) continue;
          final from = second(first['timestamp']),
              to = second(row['collectedAt']);
          if (from == null ||
              to == null ||
              to < from ||
              to - from > _maxSpanSeconds) {
            continue;
          }
          start = from;
          end = to;
        } else {
          // A baixa por ID e o hash da taxa podiam ser salvos sem atualizar
          // o registro inicial. Não confundir uma entrada duplicada com
          // ausência do diário. Só reconstruir na vizinhança da conclusão.
          final order = byId[id];
          if (starts.containsKey(id) ||
              row['collected'] != false ||
              row['collectedAt'] != null ||
              order == null ||
              !eligible(order, owner)) {
            continue;
          }
          final completed = second(order.completedAt);
          final created = second(order.createdAt)!;
          if (completed == null || completed < created) continue;
          start = completed - created < _clockMargin
              ? created
              : completed - _clockMargin;
          end = completed + _clockMargin;
          // Incluir no mesmo índice: sobreposições não podem produzir um par.
          viaCompletion.add(id);
        }
        final charge = (id: id, fee: fee, gross: tx, start: start, end: end);
        for (int minute = start ~/ 60; minute <= end ~/ 60; minute++) {
          (byMinute[minute] ??= []).add(charge);
        }
      }
      return LegacyFeeLedger._(byMinute, viaCompletion);
    } catch (_) {
      return empty;
    }
  }

  static int? second(Object? value) {
    final date = value is DateTime
        ? value
        : value is String
            ? DateTime.tryParse(value)
            : null;
    // O SDK informa a data com precisão de segundos.
    return date == null ? null : date.millisecondsSinceEpoch ~/ 1000;
  }

  static int baseFee(int bill) {
    final fee = (bill * AppConfig.platformFeePercent).round();
    return fee < 1 ? 1 : fee;
  }

  // A 1011 podia calcular sobre o orçamento inicial. Nunca recalcular com
  // o preço atual ou somar uma estimativa ao valor pago.
  static int? gross(Order o, int bill) {
    final price = o.btcPrice;
    if (!price.isFinite ||
        price <= 0 ||
        !o.amount.isFinite ||
        o.amount <= 0 ||
        !o.total.isFinite ||
        o.total <= o.amount) {
      return null;
    }
    final amount = o.amount * 1e8 / price;
    final total = o.total * 1e8 / price;
    final expected = o.amount *
        (1 + AppConfig.providerFeePercent + AppConfig.platformFeePercent);
    if (!amount.isFinite ||
        !total.isFinite ||
        amount.round() != bill ||
        (o.total - expected).abs() > 1e-8) {
      return null;
    }
    return total.round();
  }

  String? orderFor(int fee, int? transfer, Map<String, Order> orders) {
    if (transfer == null) return null;
    _Charge? match;
    for (final r in _byMinute[transfer ~/ 60] ?? const <_Charge>[]) {
      if (r.fee != fee || transfer < r.start || transfer > r.end) continue;
      if (match != null) return null;
      match = r;
    }
    if (match == null) return null;
    final o = orders[match.id];
    if (o == null || second(o.createdAt)! > match.start) return null;
    final scaled = o.btcAmount * 1e8;
    if (!scaled.isFinite || scaled < 0.5) return null;
    final bill = scaled.round();
    return match.gross == bill || match.gross == gross(o, bill)
        ? match.id
        : null;
  }
}
