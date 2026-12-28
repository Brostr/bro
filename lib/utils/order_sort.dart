/// Ordenação das listas de ordens: as que ainda faltam concluir (abertas)
/// vêm primeiro; concluídas, canceladas, liquidadas e disputas já resolvidas
/// ficam abaixo. Dentro de cada grupo, a mais recente primeiro.
library;

const Set<String> _statusEncerrados = {
  'completed',
  'cancelled',
  'liquidated',
  'refunded',
  'expired',
  'rejected',
  'failed',
};

/// `true` quando a ordem ainda exige alguma ação ou acompanhamento.
///
/// `disputed` só deixa de ser aberta depois da resolução (mediação), que o app
/// registra em `metadata['disputeResolvedAt']`.
bool ordemEmAberto(String? status, {Map<String, dynamic>? metadata}) {
  final s = status ?? '';
  if (_statusEncerrados.contains(s)) return false;
  if (s == 'disputed' && metadata?['disputeResolvedAt'] != null) return false;
  return true;
}

/// Ordena [itens] com as ordens em aberto primeiro (e mais recentes antes
/// dentro de cada grupo). Não altera a lista original.
List<T> ordenarAbertasPrimeiro<T>(
  Iterable<T> itens, {
  required String? Function(T) status,
  required DateTime Function(T) criadaEm,
  Map<String, dynamic>? Function(T)? metadata,
}) {
  final lista = List<T>.of(itens);
  lista.sort((a, b) {
    final abertaA = ordemEmAberto(status(a), metadata: metadata?.call(a));
    final abertaB = ordemEmAberto(status(b), metadata: metadata?.call(b));
    if (abertaA != abertaB) return abertaA ? -1 : 1;
    return criadaEm(b).compareTo(criadaEm(a));
  });
  return lista;
}

/// v1002: posição da linha entre as ordens em aberto e as encerradas numa
/// lista já ordenada por [ordenarAbertasPrimeiro] (passe o mesmo [status]).
/// -1 quando falta um dos grupos: a linha só existe entre os dois.
int inicioDasEncerradas<T>(
  List<T> ordenadas, {
  required String? Function(T) status,
  Map<String, dynamic>? Function(T)? metadata,
}) {
  final i = ordenadas.indexWhere(
      (o) => !ordemEmAberto(status(o), metadata: metadata?.call(o)));
  return i <= 0 ? -1 : i;
}
