import 'package:flutter/material.dart';
import 'package:bro_app/services/log_utils.dart';
import 'package:provider/provider.dart';
import 'dart:convert';
import '../providers/order_provider.dart';
import '../models/order.dart';
import '../l10n/app_localizations.dart';
import '../providers/breez_provider_export.dart';
import '../services/brix_relay_service.dart';
import '../services/provider_payment_guard.dart';
import '../services/wallet_history_filter.dart';
import '../services/wallet_order_receipts.dart';
import '../services/legacy_fee_ledger.dart';
import '../services/receipt_changes.dart';
import '../utils/proof_payload.dart';

/// Tela de detalhes de uma ordem completada (histórico do usuário)
class UserOrderDetailScreen extends StatefulWidget {
  final String orderId;
  final WalletOrderReceipt? receipt;

  const UserOrderDetailScreen({
    super.key,
    required this.orderId,
    this.receipt,
  });

  @override
  State<UserOrderDetailScreen> createState() => _UserOrderDetailScreenState();
}

class _UserOrderDetailScreenState extends State<UserOrderDetailScreen> {
  Order? _order;
  WalletOrderReceipt? _receipt;
  ReceiptChanges? _changes;
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final wallet = context.read<BreezProvider?>();
      if (wallet != null) {
        _changes = ReceiptChanges(context.read<OrderProvider>(), wallet, _fillLateReceipt);
      }
      _loadOrder();
    });
  }

  @override
  void dispose() {
    _changes?.dispose();
    super.dispose();
  }

  Future<void> _fillLateReceipt() async {
    final source = _changes;
    if (source == null || !mounted || !source.current || _receipt != null ||
        _order == null || !identical(source.orders, context.read<OrderProvider>()) ||
        !identical(source.wallet, context.read<BreezProvider?>())) return;
    final order = source.orders.getOrderById(widget.orderId);
    if (order == null || order.userPubkey != source.owner) return;
    final receipt = await _readReceipt(source.orders, order);
    if (mounted && source.current && receipt != null &&
        _order?.id == order.id && _order?.userPubkey == source.owner) {
      setState(() => _receipt = receipt);
    }
  }

  Future<WalletOrderReceipt?> _readReceipt(
      OrderProvider orders, Order order) async {
    final owner = orders.currentUserPubkey;
    if (owner == null || order.userPubkey != owner ||
        (order.status != 'completed' && order.status != 'liquidated')) {
      return null;
    }
    final existing = widget.receipt;
    if (existing != null) {
      return existing.order.id == order.id && existing.order.userPubkey == owner &&
              existing.order.btcAmount == order.btcAmount
          ? existing
          : null;
    }
    // Acesso direto pelo histórico de ordens: uma leitura local, só quando
    // há referência do principal. Não iniciar carteira, sincronizar ou cobrar.
    if (ProviderPaymentGuard.attemptHashesFor(order.id).isEmpty) return null;
    try {
      final wallet = context.read<BreezProvider>();
      if (!wallet.isInitialized) return null;
      final links = await WalletOrderReceipts.savedLinks(owner, orders: [order]);
      final legacy = await LegacyFeeLedger.read(owner, [order]);
      if (order.feeReferenceForReceipt == null &&
          !LegacyFeeLedger.eligible(order, owner) &&
          !WalletOrderReceipts.hasLink(links, owner, order.id)) {
        return null;
      }
      final hashes = await carregarHashesDeTaxa(ordens: orders.orders);
      final localBrix = await BrixRelayService.getLocalBrixPayments();
      final brixFees = await BrixRelayService.getSettledOutgoingFees();
      if (!mounted || owner != orders.currentUserPubkey) return null;
      final rows = await wallet.listPayments();
      if (!mounted || owner != orders.currentUserPubkey ||
          !identical(wallet, context.read<BreezProvider>())) {
        return null;
      }
      final index = WalletOrderReceipts.build(
        payments: rows,
        orders: orders.orders,
        owner: owner,
        attemptsFor: ProviderPaymentGuard.attemptHashesFor,
        platformHashes: hashes.plataforma,
        brixHashes: {
          ...hashes.brix,
          ...brixFees.keys,
          for (final row in localBrix) row['paymentHash']?.toString() ?? '',
        },
        links: links,
        legacy: legacy,
      );
      for (final row in rows) {
        final receipt = index.receiptFor(row);
        if (receipt?.order.id == order.id) return receipt;
      }
    } catch (_) {
      // Sem comprovação, não chamar o valor nominal da conta de total pago.
    }
    return null;
  }

  Future<void> _loadOrder() async {
    if (!mounted) return;

    setState(() {
      _isLoading = true;
    });

    try {
      final orderProvider = context.read<OrderProvider>();
      
      // Forçar sincronização com Nostr para pegar dados mais recentes
      try {
        await orderProvider.syncOrdersFromNostr();
      } catch (e) {
        broLog('⚠️ Erro ao sincronizar Nostr: $e');
      }
      
      // Buscar ordem do provider
      final order = orderProvider.getOrderById(widget.orderId);
      if (!mounted) return;
      final owner = orderProvider.currentUserPubkey;
      final receipt = order == null
          ? null
          : await _readReceipt(orderProvider, order);
      
      if (mounted) {
        setState(() {
          _order = owner == orderProvider.currentUserPubkey ? order : null;
          _receipt = _order == null ? null : receipt;
          _isLoading = false;
        });
      }
    } catch (e) {
      broLog('❌ Erro ao carregar ordem: $e');
      if (mounted) {
        setState(() {
          _isLoading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF121212),
      appBar: AppBar(
        backgroundColor: const Color(0xFF1A1A1A),
        title: const Text('Detalhes da Ordem'),
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator(color: Colors.blue))
          : _order == null
              ? _buildNotFound()
              : RefreshIndicator(
                  onRefresh: _loadOrder,
                  color: Colors.blue,
                  child: _buildContent(),
                ),
    );
  }

  Widget _buildNotFound() {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(Icons.error_outline, size: 64, color: Colors.red),
          const SizedBox(height: 16),
          const Text(
            'Ordem não encontrada',
            style: TextStyle(color: Colors.white, fontSize: 18),
          ),
          const SizedBox(height: 24),
          ElevatedButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Voltar'),
          ),
        ],
      ),
    );
  }

  Widget _buildContent() {
    // Debug: verificar se metadata está presente
    broLog('📋 UserOrderDetailScreen: ordem ${_order!.id.substring(0, 8)}');
    broLog('   status: ${_order!.status}');
    broLog('   metadata: ${_order!.metadata}');
    if (_order!.metadata != null) {
      broLog('   metadata keys: ${_order!.metadata!.keys}');
      broLog('   proofImage: ${_order!.metadata!['proofImage'] != null ? "existe (${(_order!.metadata!['proofImage'] as String).length} chars)" : "null"}');
      broLog('   receipt_url: ${_order!.metadata!['receipt_url'] ?? "null"}');
    }
    
    return SingleChildScrollView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildStatusBadge(),
          const SizedBox(height: 16),
          _buildAmountCard(),
          const SizedBox(height: 16),
          _buildDetailsCard(),
          const SizedBox(height: 16),
          if (_order!.metadata != null) _buildReceiptCard(),
          // Padding extra para navegação
          const SizedBox(height: 32),
        ],
      ),
    );
  }

  Widget _buildStatusBadge() {
    final statusInfo = _getStatusInfo(_order!.status);
    
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: statusInfo['color'].withOpacity(0.2),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: statusInfo['color']),
      ),
      child: Row(
        children: [
          Icon(statusInfo['icon'], color: statusInfo['color'], size: 32),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  statusInfo['title'],
                  style: TextStyle(
                    color: statusInfo['color'],
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                Text(
                  statusInfo['subtitle'],
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 13,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Map<String, dynamic> _getStatusInfo(String status) {
    switch (status) {
      case 'completed':
        return {
          'title': 'Pagamento Concluído',
          'subtitle': 'Conta paga com sucesso',
          'icon': Icons.check_circle,
          'color': Colors.green,
        };
      case 'awaiting_confirmation':
        return {
          'title': 'Aguardando Confirmação',
          'subtitle': 'Verifique o comprovante',
          'icon': Icons.hourglass_empty,
          'color': Colors.orange,
        };
      case 'accepted':
        return {
          'title': 'Em Andamento',
          'subtitle': 'Provedor processando',
          'icon': Icons.sync,
          'color': Colors.blue,
        };
      default:
        return {
          'title': status,
          'subtitle': '',
          'icon': Icons.info_outline,
          'color': Colors.grey,
        };
    }
  }

  Widget _buildAmountCard() {
    final receipt = _receipt;
    final l = AppLocalizations.of(context);
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [Colors.blue.withOpacity(0.2), Colors.blue.withOpacity(0.05)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.blue.withOpacity(0.3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Valor da Conta',
            style: TextStyle(color: Colors.white54, fontSize: 14),
          ),
          const SizedBox(height: 8),
          Text(
            (() { final c = _order!.currency.toUpperCase(); final s = c == 'BRL' ? r'R$' : c; return '$s ${_order!.amount.toStringAsFixed(2)}'; })(),
            style: const TextStyle(
              color: Colors.white,
              fontSize: 36,
              fontWeight: FontWeight.bold,
            ),
          ),
          if (receipt != null) ...[
            Text('${receipt.bill} sats', style: const TextStyle(color: Colors.white70)),
            const SizedBox(height: 16),
            const Divider(color: Colors.white12),
            const SizedBox(height: 12),
            _buildDetailRow(l.t('wallet_order_fee'), '${receipt.fee} sats'),
            const SizedBox(height: 12),
            _buildDetailRow(l.t('order_detail_total_paid'), '${receipt.total} sats'),
          ],
        ],
      ),
    );
  }

  Widget _buildDetailsCard() {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFF1A1A1A),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.white12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Informações',
            style: TextStyle(
              color: Colors.white,
              fontSize: 18,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 16),
          _buildDetailRow('Tipo de Pagamento', _order!.billTypeText),
          const SizedBox(height: 12),
          _buildDetailRow('ID da Ordem', _order!.id.substring(0, 16) + '...'),
          const SizedBox(height: 12),
          _buildDetailRow('Data de Criação', _formatDate(_order!.createdAt)),
          const SizedBox(height: 12),
          if (_order!.completedAt != null)
            _buildDetailRow('Data de Conclusão', _formatDate(_order!.completedAt!)),
        ],
      ),
    );
  }

  Widget _buildDetailRow(String label, String value) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 140,
          child: Text(
            label,
            style: const TextStyle(color: Colors.white54, fontSize: 13),
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: const TextStyle(color: Colors.white, fontSize: 13),
          ),
        ),
      ],
    );
  }

  Widget _buildReceiptCard() {
    final metadata = _order!.metadata!;
    // Compatibilidade com ambos formatos de comprovante
    final receiptUrl = metadata['receipt_url'] as String? ?? metadata['proofImage'] as String?;
    final confirmationCode = metadata['confirmation_code'] as String?;
    final submittedAt = metadata['receipt_submitted_at'] as String? ?? metadata['proofReceivedAt'] as String?;

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFF1A1A1A),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.white12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.receipt_long, color: Colors.orange),
              const SizedBox(width: 12),
              const Text(
                'Comprovante',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          
          if (confirmationCode != null && confirmationCode.isNotEmpty) ...[
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.orange.withOpacity(0.1),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.orange.withOpacity(0.3)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Código de Confirmação:',
                    style: TextStyle(
                      color: Colors.white70,
                      fontSize: 12,
                    ),
                  ),
                  const SizedBox(height: 6),
                  SelectableText(
                    confirmationCode,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontFamily: 'monospace',
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
          ],

          if (receiptUrl != null && receiptUrl.isNotEmpty) ...[
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.blue.withOpacity(0.1),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.blue.withOpacity(0.3)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.image, color: Colors.blue),
                      const SizedBox(width: 12),
                      const Expanded(
                        child: Text(
                          'Comprovante em imagem',
                          style: TextStyle(color: Colors.white70, fontSize: 14),
                        ),
                      ),
                      TextButton(
                        onPressed: () => _showReceiptImage(receiptUrl),
                        child: const Text('Ver'),
                      ),
                    ],
                  ),
                  // Mostrar preview da imagem se for base64
                  if (receiptUrl.startsWith('data:image') || receiptUrl.length > 100) ...[
                    const SizedBox(height: 12),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: _buildReceiptImageWidget(receiptUrl),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 12),
          ],

          if (submittedAt != null) ...[
            Row(
              children: [
                Icon(Icons.access_time, size: 16, color: Colors.grey[600]),
                const SizedBox(width: 6),
                Text(
                  'Enviado em: ${_formatDate(DateTime.parse(submittedAt))}',
                  style: TextStyle(
                    fontSize: 12,
                    color: Colors.grey[600],
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildReceiptImageWidget(String receiptUrl) {
    // v890: o campo `proofImage` nem sempre carrega imagem. Builds antigos
    // publicavam o código de confirmação / E2E ID no lugar da foto (ordem

    // imagem" e o comprovante parecia perdido — mas o dado estava lá, só era
    // texto. Renderizamos texto como texto para recuperar esse histórico.
    final payload = ProofPayload.classify(receiptUrl);

    if (payload.isText) {
      return Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: Colors.blue.withOpacity(0.12),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: Colors.blue.withOpacity(0.35)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.tag, color: Colors.blue, size: 18),
                SizedBox(width: 8),
                Text(
                  'Código informado pelo Bro',
                  style: TextStyle(color: Colors.blue, fontWeight: FontWeight.bold),
                ),
              ],
            ),
            const SizedBox(height: 8),
            SelectableText(
              payload.text!,
              style: const TextStyle(
                color: Colors.white,
                fontFamily: 'monospace',
                fontSize: 14,
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              'Este Bro não anexou a foto do comprovante. '
              'Confira o pagamento na sua conta antes de confirmar.',
              style: TextStyle(color: Colors.white54, fontSize: 12),
            ),
          ],
        ),
      );
    }

    if (payload.isEmpty) {
      return Container(
        padding: const EdgeInsets.all(16),
        color: Colors.orange.withOpacity(0.2),
        child: const Row(
          children: [
            Icon(Icons.warning_amber, color: Colors.orange),
            SizedBox(width: 8),
            Text(
              'Comprovante vazio',
              style: TextStyle(color: Colors.orange),
            ),
          ],
        ),
      );
    }

    return ConstrainedBox(
      constraints: const BoxConstraints(
        maxHeight: 200,
      ),
      child: Image.memory(
        payload.imageBytes!,
        fit: BoxFit.contain,
        errorBuilder: (context, error, stackTrace) {
          broLog('❌ Erro ao exibir imagem: $error');
          return Container(
            padding: const EdgeInsets.all(16),
            color: Colors.red.withOpacity(0.2),
            child: const Row(
              children: [
                Icon(Icons.error_outline, color: Colors.red),
                SizedBox(width: 8),
                Text(
                  'Erro ao carregar imagem',
                  style: TextStyle(color: Colors.red),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  void _showReceiptImage(String receiptUrl) {
    // v890: mesmo tratamento do card — texto não é imagem.
    final payload = ProofPayload.classify(receiptUrl);

    if (payload.isText) {
      showDialog(
        context: context,
        builder: (context) => AlertDialog(
          backgroundColor: const Color(0xFF1A1A1A),
          title: const Text('Código informado pelo Bro',
              style: TextStyle(color: Colors.white)),
          content: SelectableText(
            payload.text!,
            style: const TextStyle(
              color: Colors.white,
              fontFamily: 'monospace',
              fontSize: 16,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Fechar'),
            ),
          ],
        ),
      );
      return;
    }

    if (payload.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Comprovante vazio')),
      );
      return;
    }

    showDialog(
      context: context,
      builder: (context) => Dialog(
        backgroundColor: Colors.black,
        insetPadding: const EdgeInsets.all(16),
        child: Stack(
          children: [
            InteractiveViewer(
              minScale: 0.5,
              maxScale: 4.0,
              child: Center(
                child: Image.memory(
                  payload.imageBytes!,
                  fit: BoxFit.contain,
                  // v786 (R1): sem errorBuilder, bytes inválidos (NIP-44
                  // truncado, HEIC) renderizavam TELA PRETA. Estado de erro
                  // defensivo — nunca tela preta.
                  errorBuilder: (context, error, stackTrace) {
                    broLog('❌ [R1] Comprovante ilegível (fullscreen): $error');
                    return Container(
                      padding: const EdgeInsets.all(24),
                      color: Colors.red.withOpacity(0.15),
                      child: const Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.error_outline, color: Colors.red, size: 48),
                          SizedBox(height: 12),
                          Text(
                            'Comprovante ilegível',
                            style: TextStyle(color: Colors.red, fontSize: 16, fontWeight: FontWeight.bold),
                          ),
                          SizedBox(height: 6),
                          Text(
                            'Não foi possível exibir esta imagem.\nPeça o reenvio do comprovante.',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: Colors.white70, fontSize: 13),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ),
              Positioned(
                top: 8,
                right: 8,
                child: IconButton(
                  icon: const Icon(Icons.close, color: Colors.white),
                  onPressed: () => Navigator.pop(context),
                ),
              ),
            ],
          ),
        ),
      );
  }

  String _formatDate(DateTime dateTime) {
    final day = dateTime.day.toString().padLeft(2, '0');
    final month = dateTime.month.toString().padLeft(2, '0');
    final year = dateTime.year;
    final hour = dateTime.hour.toString().padLeft(2, '0');
    final minute = dateTime.minute.toString().padLeft(2, '0');
    
    return '$day/$month/$year às $hour:$minute';
  }
}
