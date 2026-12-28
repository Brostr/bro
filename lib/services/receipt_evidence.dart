import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config.dart';
import '../models/order.dart';
import 'fee_attempt.dart';

/// Índice local só de apresentação. Não faz parte da ordem, sincronização,
/// decisão de cobrança ou reconciliação. Não guarda montantes, horários,
/// faturas, chaves de usuário nem identificadores em claro.
enum ReceiptPart { full, coordinator, foundation }

typedef ReceiptMark = ({String order, String transfer, ReceiptPart part});

class ReceiptEvidence {
  ReceiptEvidence._(this._scope, this._prefs);
  final String _scope;
  final SharedPreferences _prefs;
  static final revision = ValueNotifier<int>(0);
  static Future<void> _queue = Future.value();

  static String _digest(String value) =>
      sha256.convert(utf8.encode(value)).toString();
  static String _scopeFor(String owner) =>
      '${AppConfig.prefsPrefix}wallet_receipts_v1_${_digest(owner)}';
  String orderToken(String id) => _digest('$_scope:order:$id');
  String transferToken(String id) => _digest('$_scope:payment:$id');
  bool belongsTo(String user) => _scope == _scopeFor(user);

  static Future<ReceiptEvidence?> open(String? owner) async {
    if (owner == null || owner.trim().isEmpty) return null;
    try {
      return ReceiptEvidence._(
          _scopeFor(owner), await SharedPreferences.getInstance());
    } catch (_) {
      return null;
    }
  }

  /// Leitura passiva da reserva: cobre a interrupção entre a gravação da
  /// tentativa e a do recibo. Não dar baixa, não editar a fila nem reenviar.
  ReceiptMark? reservedMark(Order order) {
    final owner = order.userPubkey;
    if (owner == null ||
        !_prefs.containsKey(FeeAttempt.key(order.id)) ||
        !belongsTo(owner)) return null;
    final attempt = FeeAttempt.read(_prefs, owner, order.id);
    if (attempt == null || attempt.part == null) return null;
    final stated = order.metadata?['feePaymentHash'];
    if (stated != null && Order.validReceiptLink(stated) != attempt.reference) {
      return null;
    }
    final ref = order.feeReferenceForReceipt;
    if (ref != null && ref != attempt.reference) return null;
    return (
      order: orderToken(order.id),
      transfer: transferToken(attempt.reference),
      part: attempt.part == 'full' ? ReceiptPart.full : ReceiptPart.coordinator,
    );
  }

  List<ReceiptMark> get marks {
    try {
      final entries = _prefs.getStringList(_scope) ?? const <String>[];
      final parts = {for (final p in ReceiptPart.values) p.name: p};
      final result = <ReceiptMark>[];
      for (final row in entries) {
        final fields = row.split(':');
        if (fields.length != 3 ||
            fields[1].length != 64 ||
            fields[2].length != 64) continue;
        final part = parts[fields.first];
        if (part != null)
          result.add((part: part, order: fields[1], transfer: fields[2]));
      }
      return result;
    } catch (_) {
      return const [];
    }
  }

  /// Uma tentativa identificada NÃO prova débito. O índice ainda exige a
  /// saída liquidada no SDK, principal próprio e ausência de conflitos.
  Future<bool> record(String orderId, ReceiptPart part, Iterable<Object?> ids) {
    final valid = ids.map(Order.validReceiptLink).whereType<String>().toSet();
    if (valid.isEmpty || orderId.trim().isEmpty) return Future.value(false);
    return _edit((rows) {
      final order = orderToken(orderId);
      final transfers = valid.map(transferToken).toSet();
      for (final transfer in transfers) {
        rows.add((order: order, transfer: transfer, part: part));
      }
      return true;
    });
  }

  Future<bool> _edit(bool Function(Set<ReceiptMark>) change) {
    final work = _queue.then((_) async {
      try {
        final rows = marks.toSet();
        final before = rows.length;
        if (!change(rows)) return false;
        if (before == rows.length) return true;
        final ok = await _prefs.setStringList(_scope, [
          for (final r in rows) '${r.part.name}:${r.order}:${r.transfer}',
        ]);
        if (!ok) {
          await _prefs.reload();
          return false;
        }
        revision.value++;
        return true;
      } catch (_) {
        // Nem uma falha de disco pode provocar nova tentativa de pagamento.
        try {
          await _prefs.reload();
        } catch (_) {}
        return false;
      }
    });
    _queue = work.then<void>((_) {});
    return work;
  }
}
