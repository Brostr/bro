import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'receipt_evidence.dart';

import '../config.dart';
import 'legacy_fee_ledger.dart';
import '../models/order.dart';
import '../utils/bolt11.dart';

typedef WalletPaymentRow = Map<String, dynamic>;
typedef _Claim = (String, _Part);

enum _Part { principal, fee, foundation }

/// One display-only snapshot. Neither the SDK rows nor the order are updated.
class WalletOrderReceipt {
  final Order order;
  final int bill;
  final int total;
  int get fee => total - bill;

  const WalletOrderReceipt(this.order, this.bill, this.total);
}

class WalletOrderReceipts {
  final _principals = Map<WalletPaymentRow, Order>.identity();
  final _rows = Map<WalletPaymentRow, WalletOrderReceipt>.identity();
  final _fees = Set<WalletPaymentRow>.identity();
  final _orders = <String>{};

  Order? orderFor(WalletPaymentRow p) => _principals[p];
  WalletOrderReceipt? receiptFor(WalletPaymentRow p) => _rows[p];
  bool includesFee(WalletPaymentRow p) => _fees.contains(p);
  bool includesOrder(String id) => _orders.contains(id);

  static final _nonZero = RegExp('[1-9a-f]');
  static final _hash = RegExp(r'^[a-f0-9]{64}$');
  static final _uuid =
      RegExp(r'^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$');

  static String? _key(Object? raw) {
    if (raw is! String) return null;
    final key = raw.trim().toLowerCase();
    if ((!_hash.hasMatch(key) && !_uuid.hasMatch(key)) ||
        !key.contains(_nonZero)) {
      return null;
    }
    return key;
  }

  static String _digest(String s) => sha256.convert(utf8.encode(s)).toString();
  static String _scope(String owner) =>
      '${AppConfig.prefsPrefix}wallet_receipts_v1_${_digest(owner)}';

  /// Read existing, account-scoped local links. No wallet or network access.
  static Future<List<String>> savedLinks(String? owner,
      {Iterable<Order> orders = const []}) async {
    final evidence = await ReceiptEvidence.open(owner);
    if (evidence == null) return const [];
    final links = {...evidence.marks};
    for (final order in orders) {
      if (order.userPubkey != owner) continue;
      final reference = evidence.reservedMark(order);
      if (reference != null) links.add(reference);
    }
    return [
      for (final link in links)
        '${link.part.name}:${link.order}:${link.transfer}'
    ];
  }

  static bool hasLink(List<String> links, String owner, String id) {
    if (links.isEmpty) return false;
    final token = _digest('${_scope(owner)}:order:$id');
    return links.any((link) => link.contains(':$token:'));
  }

  static int? _amount(WalletPaymentRow row) {
    final amount = row['amountSats'] ?? row['amount'];
    return amount is int && amount > 0 ? amount : null;
  }

  static bool _settled(WalletPaymentRow row) {
    final method = row['method'].toString().toLowerCase();
    final fees = row['fees'];
    return row['direction'] == 'outgoing' &&
        row['type'] == 'sent' &&
        const {'paymentstatus.completed', 'complete', 'completed'}
            .contains(row['status'].toString().toLowerCase()) &&
        row['internalConversion'] != true &&
        row['isWalletPayment'] != true &&
        row['isBrix'] != true &&
        row['isBroEarning'] != true &&
        !method.contains('withdraw') &&
        !method.contains('deposit') &&
        _amount(row) != null &&
        fees is int &&
        fees >= 0;
  }

  /// Só considerar saídas que o próprio serviço já identificou como taxas.
  /// Um prefixo ou horário sozinho nunca identifica a ordem. Exigir os
  /// registros locais da conta e uma correspondência um-para-um.
  static void _attachLegacy({
    required Map<String, Order> orders,
    required String owner,
    required Map<_Claim, WalletPaymentRow> found,
    required Set<String> invalid,
    required Set<String> marked,
    required Set<WalletPaymentRow> repeated,
    required List<WalletPaymentRow> candidates,
    required LegacyFeeLedger ledger,
  }) {
    if (candidates.isEmpty) return;
    final prefixes = <String, String?>{};
    for (final id in orders.keys) {
      final prefix = id.substring(0, 8).toLowerCase();
      prefixes[prefix] = prefixes.containsKey(prefix) ? null : id;
    }
    final pairs = <String, WalletPaymentRow?>{};
    for (final p in candidates) {
      final text = p['description']?.toString().trim() ?? '';
      final ref = _legacyTag.firstMatch(text)?[1]?.toLowerCase();
      if (ref == null && _otherService.hasMatch(text)) continue;
      final at = LegacyFeeLedger.second(p['timestamp'] ?? p['createdAt']);
      final fee = _amount(p)!;
      // O ID completo no pagamento é explícito. Um prefixo curto nunca
      // basta sem os dois registros de origem e a baixa da ordem certa.
      final id = ref != null && ref.length == 36
          ? ref
          : ledger.orderFor(fee, at, orders);
      if (id == null || (ref?.length == 8 && prefixes[ref] != id)) continue;
      final order = orders[id];
      final principal = found[(id, _Part.principal)];
      if (order == null ||
          principal == null ||
          repeated.contains(principal) ||
          invalid.contains(id) ||
          marked.contains(id) ||
          found.containsKey((id, _Part.fee)) ||
          !LegacyFeeLedger.eligible(order, owner) ||
          !_matchesFee(order, fee)) {
        continue;
      }
      // Nem o ID na descrição permite antecipar o débito da taxa.
      // O SDK pode registrar os dois pagamentos no mesmo segundo.
      final paidAt = LegacyFeeLedger.second(
          principal['timestamp'] ?? principal['createdAt']);
      if (paidAt == null ||
          at == null ||
          at < paidAt ||
          paidAt < LegacyFeeLedger.second(order.createdAt)!) {
        continue;
      }
      if (ledger.needsPrincipalProof(id) && ref?.length != 36) {
        // Sem diário: além da tentativa por hash e da baixa local, exigir
        // principal rotulado, sem colisão, e as duas quantias exatas do SDK.
        final label = principal['description']?.toString().trim().toLowerCase();
        final prefix = id.substring(0, 8).toLowerCase();
        final base = (order.btcAmount * 1e8).round();
        final premium = (base * AppConfig.providerFeePercent).round();
        if (text.isNotEmpty ||
            label != 'bro - ordem $prefix' ||
            prefixes[prefix] != id ||
            _amount(principal) != base + (premium < 1 ? 1 : premium) ||
            at - paidAt > 300) {
          continue;
        }
      }
      // Não escolher por posição, hora mais próxima ou valor parecido.
      pairs[id] = pairs.containsKey(id) || repeated.contains(p) ? null : p;
    }
    for (final entry in pairs.entries) {
      final fee = entry.value;
      if (fee != null) found[(entry.key, _Part.fee)] = fee;
    }
  }

  static final _legacyTag = RegExp(
      r'^Bro Platform Fee - ([0-9a-f]{8}(?:-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})?)$',
      caseSensitive: false);
  static final _otherService = RegExp(
      r'BRIX|Marketplace|Foundation|Garantia|^Bro (?:Platform Fee|- Ordem|- Pagamento de conta)',
      caseSensitive: false);

  static bool _matchesFee(Order order, int fee) {
    final raw = order.btcAmount * 1e8;
    if (!raw.isFinite || raw < 0.5) return false;
    final bill = raw.round();
    if (fee == LegacyFeeLedger.baseFee(bill)) return true;
    if (order.localCoordinatorPubkey != null) return false;
    final gross = LegacyFeeLedger.gross(order, bill);
    return gross != null && fee == LegacyFeeLedger.baseFee(gross);
  }

  /// Uma ordem paga com saldo continua na data em que foi criada. Não
  /// sobrescrever datas do SDK nem deslocar saques ou recebimentos.
  DateTime? orderDate(WalletPaymentRow p) {
    final order = orderFor(p);
    return order?.paymentHash?.startsWith('wallet_') == true
        ? order!.createdAt.toLocal()
        : null;
  }

  /// Build the display from settled transfers, not an estimate.
  static WalletOrderReceipts build({
    required Iterable<WalletPaymentRow> payments,
    required List<Order> orders,
    required String? owner,
    required Iterable<String> Function(String) attemptsFor,
    required Set<String> platformHashes,
    required Set<String> brixHashes,
    List<String> links = const [],
    LegacyFeeLedger legacy = LegacyFeeLedger.empty,
  }) {
    final result = WalletOrderReceipts();
    if (owner == null || owner.trim().isEmpty) return result;
    final knownFees = platformHashes.map((k) => k.toLowerCase()).toSet();
    final knownBrix = brixHashes.map((k) => k.toLowerCase()).toSet();
    final claims = <String, Set<_Claim>>{};
    final marks = <String, Set<_Claim>>{};
    final byId = <String, Order>{};
    final invalid = <String>{};
    final split = <String>{};
    final full = <String>{};
    final tokens = <String, String>{};
    final scope = links.isEmpty ? '' : _scope(owner);
    for (final order in orders) {
      final id = order.id;
      if (id.length < 8 || order.userPubkey != owner) continue;
      if (byId.containsKey(id) ||
          order.providerId == owner ||
          !const {'completed', 'liquidated'}.contains(order.status)) {
        invalid.add(id);
      }
      byId[id] = order;
      if (links.isNotEmpty) tokens[_digest('$scope:order:$id')] = id;
      for (final ref in attemptsFor(id)) {
        final key = _key(ref);
        if (key != null) (claims[key] ??= {}).add((id, _Part.principal));
      }
      final ref = _key(order.feeReferenceForReceipt);
      if (ref != null) (claims[ref] ??= {}).add((id, _Part.fee));
    }
    for (final link in links) {
      final fields = link.split(':');
      if (fields.length != 3 ||
          !_hash.hasMatch(fields[1]) ||
          !_hash.hasMatch(fields[2])) {
        continue;
      }
      final id = tokens[fields[1]] ?? '';
      final part = fields.first;
      if (!const {'full', 'coordinator', 'foundation'}.contains(part)) continue;
      (part == 'full' ? full : split).add(id);
      (marks[fields[2]] ??= {})
          .add((id, part == 'foundation' ? _Part.foundation : _Part.fee));
    }

    if (!claims.values.any((set) => set.any((c) => c.$2 == _Part.principal))) {
      return result;
    }
    final found = <_Claim, WalletPaymentRow>{};
    final seen = <String, WalletPaymentRow>{};
    final repeated = Set<WalletPaymentRow>.identity();
    final unclaimed = <WalletPaymentRow>[];
    for (final p in payments) {
      if (p['direction'] != 'outgoing' || p['type'] != 'sent') continue;
      final invoice = p['invoice'];
      final hash = _key(p['paymentHash']);
      // Full Lightning hashes identify ordinary transfers without parsing the
      // entire invoice history. Check the invoice for matches and fallbacks.
      String? invoiceHash;
      if (invoice is String &&
          invoice.length <= 4096 &&
          (hash == null || hash.length != 64)) {
        invoiceHash = hashDePagamentoDaInvoice(invoice);
      }
      final keys = {
        if (invoiceHash != null) invoiceHash,
        if (hash != null) hash,
        for (final f in ['id', 'sparkId'])
          if (_key(p[f]) case final k?) k,
      };
      final owners = <_Claim>{};
      final local = <_Claim>{};
      for (final key in keys) {
        final previous = seen[key];
        if (previous != null) repeated.addAll([previous, p]);
        seen[key] = p;
        owners.addAll(claims[key] ?? const {});
        if (marks.isNotEmpty) {
          local.addAll(marks[_digest('$scope:payment:$key')] ?? const {});
        }
      }
      owners.addAll(local);
      final registered = keys.any(knownFees.contains);
      if (owners.isEmpty && !registered) continue;
      if (hash != null &&
          hash.length == 64 &&
          invoice is String &&
          invoice.length <= 4096) {
        invoiceHash = hashDePagamentoDaInvoice(invoice);
      }
      if (owners.length > 1 ||
          keys.any(knownBrix.contains) ||
          (invoiceHash != null &&
              hash != null &&
              _hash.hasMatch(hash) &&
              hash != invoiceHash)) {
        invalid.addAll(owners.map((e) => e.$1));
        continue;
      }
      if (!_settled(p)) continue;
      if (owners.isEmpty) {
        unclaimed.add(p);
        continue;
      }
      final role = owners.single;
      if (role.$2 == _Part.fee && local.isNotEmpty) {
        final prior = byId[role.$1]?.feeReferenceForReceipt;
        if (prior != null && prior != '' && !keys.contains(_key(prior))) {
          invalid.add(role.$1);
          continue;
        }
      }
      if (role.$2 != _Part.principal && local.isEmpty) {
        if (full.contains(role.$1) || split.contains(role.$1)) {
          invalid.add(role.$1);
          continue;
        }
        if (!keys.any(knownFees.contains)) continue;
      }
      if (found.containsKey(role)) invalid.add(role.$1);
      found[role] = p;
    }

    _attachLegacy(
        orders: byId,
        owner: owner,
        found: found,
        invalid: invalid,
        marked: {...full, ...split},
        repeated: repeated,
        candidates: unclaimed,
        ledger: legacy);

    for (final order in byId.values) {
      final id = order.id;
      if (invalid.contains(id) || (split.contains(id) && full.contains(id))) {
        continue;
      }
      final principal = found[(id, _Part.principal)];
      final fee = found[(id, _Part.fee)];
      final extra = found[(id, _Part.foundation)];
      if (principal == null || repeated.contains(principal)) continue;
      final scaled = order.btcAmount * 100000000;
      if (!scaled.isFinite || scaled < 0.5) continue;
      final bill = scaled.round();
      if (_amount(principal)! < bill) continue;
      // Preserve the real principal instead of inserting a synthetic wallet_
      // placeholder while the second leg is pending or lacks a reference.
      result._principals[principal] = order;
      result._orders.add(id);
      if (fee == null || (split.contains(id) && extra == null)) continue;
      final legs = [principal, fee, if (extra != null) extra];
      if (legs.any(repeated.contains)) continue;
      // A legacy reference can be only the coordinator's leg. Do not
      // present it as the full payment. Never add a calculated fee.
      if (!full.contains(id) && extra == null) {
        if (!_matchesFee(order, _amount(fee)!)) continue;
      }
      final total =
          legs.fold<int>(0, (sum, p) => sum + _amount(p)! + (p['fees'] as int));
      result._rows[principal] = WalletOrderReceipt(order, bill, total);
      result._fees.add(fee);
      if (extra != null) result._fees.add(extra);
    }
    return result;
  }
}
