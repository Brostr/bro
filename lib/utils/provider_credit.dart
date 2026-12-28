/// Somente apresentação e estatísticas. O status da ordem e o AutoPay do
/// comprador não comprovam que esta provedora recebeu. A ausência de sinal
/// também não prova falta de pagamento: nunca usar para decidir um reenvio.
bool hasProviderCredit(Object? metadata) =>
    metadata is Map &&
    metadata['lostRace'] != true &&
    metadata['providerPaymentReceived'] == true;

/// Marcadores de mediação não informam se houve recebimento.
bool providerClosureWasMediated(Object? metadata) =>
    metadata is Map &&
    (metadata['wasDisputed'] == true ||
        metadata['disputeResolvedAt'] != null ||
        metadata['resolutionOutcome'] != null ||
        metadata['disputePaymentPending'] == true);

/// Uma ordem concluída (inclusive por mediação) não implica ganho.
/// O sinal da provedora pode chegar antes da atualização do status.
bool countsAsProviderCompletion(Object? status, Object? metadata) =>
    (metadata is! Map || metadata['lostRace'] != true) &&
    (status == 'completed' || hasProviderCredit(metadata));
