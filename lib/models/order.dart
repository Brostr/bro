class Order {
  final String id;
  final String? eventId; // ID do evento Nostr
  final String? userPubkey; // Pubkey do usuário que criou a ordem
  final String billType;
  final String billCode;
  /// ISO-4217 da `amount`. Padrão BRL (legado). Em ordens multi-moeda esse
  /// valor é populado a partir do QR EMVCo (MXN, THB, ARS, COP, INR, ...).
  final String currency;
  final double amount;
  final double btcAmount;
  final double btcPrice;
  final double providerFee;
  final double platformFee;
  final double total;
  final String status;
  final DateTime createdAt;
  final String? providerId;
  final DateTime? acceptedAt;
  final DateTime? completedAt;
  final Map<String, dynamic>? metadata;
  final String? paymentHash; // Hash da invoice Lightning para verificação de pagamento
  final String? invoice; // Invoice BOLT11 gerada para esta ordem

  // Somente recibo local: não entra em metadata, toJson, sync nem cobrança.
  final String? _receiptLink;

  // Somente criação local ou restauração do armazenamento da própria conta.
  // '' = Automático resolvido na criação. null = origem desconhecida.
  final String? localCoordinatorPubkey;

  Order retainingLocalCoordinator(Iterable<Order> copies, String? activeUser) {
    if (id.isEmpty || activeUser == null || activeUser.isEmpty ||
        userPubkey != activeUser) {
      return this;
    }
    final keys = <String>{
      if (localCoordinatorPubkey != null) localCoordinatorPubkey!,
      for (final other in copies)
        if (other.id == id && other.userPubkey == activeUser &&
            other.localCoordinatorPubkey != null)
          other.localCoordinatorPubkey!,
    };
    if (keys.isEmpty) return this;
    // A marca de conflito não é chave homologada. Uma mesclagem posterior
    // também não pode escolher arbitrariamente uma das versões.
    final key = keys.length == 1 ? keys.single : 'conflict';
    return key == localCoordinatorPubkey ? this : copyWith(localCoordinator: key);
  }
  static final _feeHashFormat = RegExp(r'^[0-9a-fA-F]{64}$');
  // v1012 (C61i): Spark nativo usa payment.id (UUID canônico) como paymentHash.
  // Preserva o id exato (sem normalizar caixa); nulo/zero e lixo ficam fora.
  static final _nativeIdFormat = RegExp(
      r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$');
  static final _nilNativeId = RegExp(r'^[0-]+$');
  static String? validReceiptLink(Object? value) {
    if (value is! String) return null;
    if (_feeHashFormat.hasMatch(value)) return value.toLowerCase();
    if (_nativeIdFormat.hasMatch(value) &&
        !_nilNativeId.hasMatch(value.replaceAll('-', ''))) {
      return value;
    }
    return null;
  }

  // Uma atualização parcial não invalida a prova anterior. Em caso de
  // conflito, não escolher uma das duas saídas para esconder na lista.
  Object? get feeReferenceForReceipt {
    final current = metadata?['feePaymentHash'];
    if (_receiptLink == null) return current;
    if (current == null || current == '') return _receiptLink;
    return validReceiptLink(current) == _receiptLink ? _receiptLink : null;
  }

  String? _linkForSameOrder(String nextId, String? nextOwner) {
    if (id.isEmpty || id != nextId || nextOwner == null ||
        nextOwner.isEmpty || nextOwner != userPubkey) return null;
    return _receiptLink ?? validReceiptLink(metadata?['feePaymentHash']);
  }

  Order retainingLocalReceiptOf(Order previous, String? activeUser) {
    if (activeUser == null || activeUser != userPubkey) return this;
    final link = previous._linkForSameOrder(id, userPubkey);
    return link == null ? this : copyWith(localReceiptLink: link);
  }

  Order({
    required this.id,
    this.eventId,
    this.userPubkey,
    required this.billType,
    required this.billCode,
    this.currency = 'BRL',
    required this.amount,
    required this.btcAmount,
    required this.btcPrice,
    required this.providerFee,
    required this.platformFee,
    required this.total,
    required this.status,
    required this.createdAt,
    this.providerId,
    this.acceptedAt,
    this.completedAt,
    this.metadata,
    this.paymentHash,
    this.invoice,
    String? localReceiptLink,
    this.localCoordinatorPubkey,
  }) : _receiptLink = validReceiptLink(localReceiptLink);

  factory Order.fromJson(Map<String, dynamic> json, {bool fromDisk = false}) {
    return Order(
      id: json['id'] ?? json['orderId'] ?? '',
      eventId: json['eventId'],
      userPubkey: json['userPubkey'] ?? json['pubkey'],
      billType: json['billType'] ?? 'pix',
      billCode: json['billCode'] ?? '',
      currency: (json['currency'] as String?)?.toUpperCase() ?? 'BRL',
      amount: (json['amount'] ?? 0).toDouble(),
      btcAmount: (json['btcAmount'] ?? 0).toDouble(),
      btcPrice: (json['btcPrice'] ?? 0).toDouble(),
      providerFee: (json['providerFee'] ?? 0).toDouble(),
      platformFee: (json['platformFee'] ?? 0).toDouble(),
      total: (json['total'] ?? 0).toDouble(),
      status: json['status'] ?? 'pending',
      createdAt: json['createdAt'] != null 
          ? DateTime.parse(json['createdAt']) 
          : DateTime.now(),
      providerId: json['providerId'],
      acceptedAt: json['acceptedAt'] != null 
          ? DateTime.parse(json['acceptedAt']) 
          : null,
      completedAt: json['completedAt'] != null 
          ? DateTime.parse(json['completedAt']) 
          : null,
      metadata: json['metadata'],
      paymentHash: json['paymentHash'],
      invoice: json['invoice'],
      localReceiptLink: fromDisk ? validReceiptLink(json['_localReceiptFee']) : null,
      localCoordinatorPubkey: fromDisk && json['_localCoordinator'] is String
          ? json['_localCoordinator'] as String : null,
    );
  }

  /// v983 [PERF]: variante de `toJson` SO para o disco.
  ///
  /// ## Por que separado
  ///
  /// O auditor provou que cortar as copias dentro de `toJson()` quebrou as
  /// TELAS: `getOrder()` devolve `toJson()`, e a tela de detalhe do provedor
  /// usa `metadata['paymentProof']`. Sem ele, o comprovante passava a
  /// depender da rede mesmo estando salvo no celular.
  ///
  /// Aqui o corte e so do que vai para o arquivo. `toJson()` continua
  /// completo para a UI.
  Map<String, dynamic> toJsonParaDisco() {
    final base = toJson();
    if (localCoordinatorPubkey != null) {
      base['_localCoordinator'] = localCoordinatorPubkey;
    }
    if (_receiptLink != null &&
        _receiptLink != validReceiptLink(metadata?['feePaymentHash'])) {
      base['_localReceiptFee'] = _receiptLink;
    }
    final m = base['metadata'];
    if (m is Map) {
      base['metadata'] = _metadataParaDisco(Map<String, dynamic>.from(m));
    }
    return base;
  }

  /// v983 [PERF]: metadata sem as copias redundantes do comprovante.
  ///
  /// Mantem `proofImage` (texto claro, o que a UI usa) e remove
  /// `proofImage_nip44` / `paymentProof` QUANDO o texto claro existe.
  /// Se so houver o ciphertext, ele fica (senao o comprovante sumiria).
  static Map<String, dynamic> _metadataParaDisco(Map<String, dynamic> m) {
    final temClaro = m['proofImage'] is String &&
        (m['proofImage'] as String).isNotEmpty &&
        !(m['proofImage'] as String).startsWith('[encrypted:');
    if (!temClaro) return m;
    final out = Map<String, dynamic>.from(m);
    out.remove('proofImage_nip44');
    out.remove('paymentProof');
    return out;
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      if (eventId != null) 'eventId': eventId,
      if (userPubkey != null) 'userPubkey': userPubkey,
      'billType': billType,
      'billCode': billCode,
      'currency': currency,
      'amount': amount,
      'btcAmount': btcAmount,
      'btcPrice': btcPrice,
      'providerFee': providerFee,
      'platformFee': platformFee,
      'total': total,
      'status': status,
      'createdAt': createdAt.toIso8601String(),
      if (providerId != null) 'providerId': providerId,
      if (acceptedAt != null) 'acceptedAt': acceptedAt!.toIso8601String(),
      if (completedAt != null) 'completedAt': completedAt!.toIso8601String(),
      if (metadata != null) 'metadata': metadata,
      if (paymentHash != null) 'paymentHash': paymentHash,
      if (invoice != null) 'invoice': invoice,
    };
  }

  Order copyWith({
    String? id,
    String? eventId,
    String? userPubkey,
    String? billType,
    String? billCode,
    String? currency,
    double? amount,
    double? btcAmount,
    double? btcPrice,
    double? providerFee,
    double? platformFee,
    double? total,
    String? status,
    DateTime? createdAt,
    String? providerId,
    DateTime? acceptedAt,
    DateTime? completedAt,
    Map<String, dynamic>? metadata,
    String? paymentHash,
    String? invoice,
    String? localReceiptLink,
    String? localCoordinator,
  }) {
    return Order(
      id: id ?? this.id,
      eventId: eventId ?? this.eventId,
      userPubkey: userPubkey ?? this.userPubkey,
      billType: billType ?? this.billType,
      billCode: billCode ?? this.billCode,
      currency: currency ?? this.currency,
      amount: amount ?? this.amount,
      btcAmount: btcAmount ?? this.btcAmount,
      btcPrice: btcPrice ?? this.btcPrice,
      providerFee: providerFee ?? this.providerFee,
      platformFee: platformFee ?? this.platformFee,
      total: total ?? this.total,
      status: status ?? this.status,
      createdAt: createdAt ?? this.createdAt,
      providerId: providerId ?? this.providerId,
      acceptedAt: acceptedAt ?? this.acceptedAt,
      completedAt: completedAt ?? this.completedAt,
      metadata: metadata ?? this.metadata,
      paymentHash: paymentHash ?? this.paymentHash,
      invoice: invoice ?? this.invoice,
      localReceiptLink: localReceiptLink ??
          _linkForSameOrder(id ?? this.id, userPubkey ?? this.userPubkey),
      localCoordinatorPubkey: (id ?? this.id) == this.id &&
              (userPubkey ?? this.userPubkey) == this.userPubkey
          ? localCoordinator ?? localCoordinatorPubkey : null,
    );
  }

  // Status checks
  bool get isPending => status == 'pending';
  bool get isPaymentReceived => status == 'payment_received';
  bool get isConfirmed => status == 'confirmed';
  bool get isAccepted => status == 'accepted';
  bool get isProcessing => status == 'processing';
  bool get isAwaitingConfirmation => status == 'awaiting_confirmation';
  bool get isCompleted => status == 'completed';
  bool get isLiquidated => status == 'liquidated';
  bool get isCancelled => status == 'cancelled';
  bool get isDisputed => status == 'disputed';

  /// Retorna true se o pagamento Lightning foi realmente recebido e confirmado
  /// Uma ordem só é considerada "paga" se tiver um paymentHash válido
  bool get isPaymentVerified => paymentHash != null && paymentHash!.isNotEmpty;

  /// v560: sats totais que o consumidor deve pagar ao Bro nesta ordem.
  /// Fórmula CANÔNICA do app (usada também em main.dart AutoPay e na validação
  /// de invoice em order_status_screen): baseSats + round(baseSats × 3%).
  /// Mantém tudo em sats — sem misturar BRL/btcPrice — pra evitar off-by-one
  /// entre a tela do consumidor, o invoice do Bro e o sat travado.
  int get totalInvoiceSats {
    final baseSats = (btcAmount * 100000000).round();
    if (baseSats <= 0) return 0;
    var providerFeeSats = (baseSats * 0.03).round();
    if (providerFeeSats < 1) providerFeeSats = 1;
    return baseSats + providerFeeSats;
  }

  /// Retorna true se o status indica que o pagamento Lightning foi recebido
  /// Isso inclui payment_received, confirmed, accepted, awaiting_confirmation, completed
  bool get hasPaymentBeenReceived {
    return status == 'payment_received' || 
           status == 'confirmed' || 
           status == 'accepted' || 
           status == 'awaiting_confirmation' || 
           status == 'completed';
  }

  /// Retorna true se a ordem está em um estado ativo (não finalizado)
  bool get isActive {
    return status == 'pending' || 
           status == 'payment_received' || 
           status == 'confirmed' || 
           status == 'accepted' ||
           status == 'processing' ||
           status == 'awaiting_confirmation';
  }

  String get statusText {
    // v233: Verificar se a ordem foi resolvida por mediação de disputa
    final wasDisputed = metadata?['wasDisputed'] == true;
    if (wasDisputed) {
      if (status == 'completed') return 'Resolvida por Mediação ⚖️';
      if (status == 'cancelled') return 'Cancelada (Disputa) ⚖️';
    }
    switch (status) {
      case 'pending':
        return 'Aguardando Pagamento';
      case 'payment_received':
        return 'Pagamento Recebido ✓';
      case 'confirmed':
        return 'Aguardando Bro';
      case 'accepted':
        return 'Bro Aceitou';
      case 'processing':
        return 'Processando';
      case 'awaiting_confirmation':
        return 'Verificar Comprovante';
      case 'completed':
        return 'Concluído ✓';
      case 'liquidated':
        return 'Liquidada ⚡';
      case 'cancelled':
        return 'Cancelado';
      case 'disputed':
        return 'Em Disputa';
      default:
        return status;
    }
  }

  /// Retorna uma descrição mais detalhada do status para exibição ao usuário
  String get statusDescription {
    // v233: Verificar se foi resolvida por mediação
    final wasDisputed = metadata?['wasDisputed'] == true;
    if (wasDisputed) {
      if (status == 'completed') return 'Disputa resolvida por mediação a favor do provedor';
      if (status == 'cancelled') return 'Disputa resolvida por mediação a favor do usuário';
    }
    switch (status) {
      case 'pending':
        return 'Pague com Bitcoin Lightning para prosseguir';
      case 'payment_received':
        return 'Seus sats foram recebidos! Aguardando um Bro aceitar';
      case 'confirmed':
        return 'Sua ordem está disponível para Bros';
      case 'accepted':
        return 'Um Bro aceitou e está processando seu pagamento';
      case 'processing':
        return 'O Bro está realizando o pagamento';
      case 'awaiting_confirmation':
        return 'Verifique o comprovante enviado pelo Bro';
      case 'completed':
        return 'Sua conta foi paga com sucesso!';
      case 'liquidated':
        return 'Ordem liquidada automaticamente após 36h sem confirmação';
      case 'cancelled':
        return 'Ordem cancelada. Seus sats continuam na carteira';
      case 'disputed':
        return 'Disputa aberta. Aguardando mediação';
      default:
        return '';
    }
  }

  String get billTypeText {
    switch (billType) {
      case 'pix':
        return 'PIX';
      case 'boleto':
        return 'Boleto';
      case 'bancario':
        return 'Boleto Bancário';
      case 'concessionaria':
        return 'Concessionária';
      default:
        return billType;
    }
  }
}
