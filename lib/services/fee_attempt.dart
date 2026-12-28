import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/order.dart';

/// Reserva anterior ao transporte. Não é um comprovante e não autoriza envio.
class FeeAttempt {
  static String key(String orderId) => 'platform_fee_in_flight_v1_$orderId';
  final String reference;
  final String? part;

  const FeeAttempt._(this.reference, this.part);

  static FeeAttempt? read(
      SharedPreferences prefs, String owner, String orderId) {
    if (owner.isEmpty || orderId.isEmpty) return null;
    final raw = prefs.get(key(orderId));
    if (raw is! String) return null;
    try {
      final entry = jsonDecode(raw);
      if (entry is! Map || entry['owner'] != owner) return null;
      final reference = Order.validReceiptLink(entry['ref']);
      if (reference == null) return null;
      // Formato antigo: utilizável só como pista da trava antirrepetição.
      if (!entry.containsKey('orderId') && !entry.containsKey('part')) {
        return FeeAttempt._(reference, null);
      }
      if (entry['orderId'] != orderId || reference.length != 64) return null;
      final part = entry['part'];
      if (part != 'full' && part != 'coordinator') return null;
      return FeeAttempt._(reference, part);
    } catch (_) {
      return null;
    }
  }
}
