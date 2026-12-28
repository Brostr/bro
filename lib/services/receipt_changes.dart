import 'dart:async';

import '../providers/breez_provider_export.dart';
import '../providers/order_provider.dart';
import 'receipt_evidence.dart';

/// Atualiza somente o recibo quando a liquidação ou o vínculo chega por último.
/// Não faz polling nem chama a sincronização de saldo, preço ou ordens.
class ReceiptChanges {
  ReceiptChanges(this.orders, this.wallet, this._refresh)
      : _owner = orders.currentUserPubkey,
        _lastPayment = wallet.lastPaymentId {
    orders.feeLinkRevision.addListener(_schedule);
    ReceiptEvidence.revision.addListener(_schedule);
    wallet.addListener(_paymentChanged);
    // A primeira leitura do SDK pode vencer a restauração das ordens.
    // Observar apenas a primeira carga, não cada notificação do provedor.
    if (_owner == null || _owner!.isEmpty || orders.orders.isEmpty) {
      orders.addListener(_ordersLoaded);
    }
  }

  final OrderProvider orders;
  final BreezProvider wallet;
  String? _owner;
  String? get owner => _owner;
  final Future<void> Function() _refresh;
  String? _lastPayment;
  Timer? _timer;
  bool _closed = false;
  bool _reading = false;
  bool _dirty = false;

  bool get current =>
      !_closed &&
      owner != null &&
      owner!.isNotEmpty &&
      orders.currentUserPubkey == owner &&
      wallet.isInitialized;

  void _ordersLoaded() {
    if (_closed) return;
    final active = orders.currentUserPubkey;
    if (active == null || active.isEmpty) return;
    if (_owner != null && _owner!.isNotEmpty && active != _owner) {
      orders.removeListener(_ordersLoaded);
      return;
    }
    if (orders.orders.isEmpty) return;
    _owner = active;
    orders.removeListener(_ordersLoaded);
    _schedule();
  }

  void _paymentChanged() {
    final id = wallet.lastPaymentId;
    if (id == _lastPayment) return;
    _lastPayment = id;
    if (id != null && id.isNotEmpty) _schedule();
  }

  void _schedule() {
    if (!current) return;
    _dirty = true;
    if (_reading || _timer != null) return;
    _timer = Timer(const Duration(milliseconds: 300), () async {
      _timer = null;
      if (!current) return;
      _reading = true;
      _dirty = false;
      try {
        await _refresh();
      } finally {
        _reading = false;
        if (_dirty) _schedule();
      }
    });
  }

  void dispose() {
    _closed = true;
    _timer?.cancel();
    orders.removeListener(_ordersLoaded);
    orders.feeLinkRevision.removeListener(_schedule);
    ReceiptEvidence.revision.removeListener(_schedule);
    wallet.removeListener(_paymentChanged);
  }
}
