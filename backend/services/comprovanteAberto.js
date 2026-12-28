/**
 * v1004: o evento do Bro carrega comprovante LEGÍVEL (não cifrado)?
 *
 * Builds antigos publicaram o comprovante aberto: a foto do Pix e o E2E no
 * `metadata` da ordem (kind 30078, até 05/12) e no próprio comprovante
 * (kind 30081, 14–18/11, quando o provedor não sabia quem era o comprador).
 * O app de hoje só publica cifrado; nesses campos fica o marcador
 * `[encrypted:nip44v2]`.
 *
 * Exceção: `paymentProof` do update de status (30080) é o preimage do
 * Lightning (atestado v823a de que os sats chegaram ao provedor), público
 * por desenho — não é o recibo do Pix.
 *
 * O servidor nunca pode espalhar esse conteúdo: o espelho do watchtower e o
 * arquivo de comprovantes pulam todo evento em que isto dá `true`.
 */
const CAMPOS = ['proofImage', 'paymentProof', 'e2eId', 'confirmationCode'];
const PREIMAGE = /^(received:)?[0-9a-f]{64}$/i;

function _aberto(campo, valor) {
  if (typeof valor !== 'string' || valor.trim().length === 0) return false;
  if (valor.startsWith('[encrypted')) return false;
  if (campo === 'paymentProof' && PREIMAGE.test(valor.trim())) return false;
  return true;
}

function _algumAberto(obj) {
  return !!obj && typeof obj === 'object' && CAMPOS.some((k) => _aberto(k, obj[k]));
}

function temComprovanteAberto(event) {
  if (!event || typeof event.content !== 'string') return false;
  let content;
  try { content = JSON.parse(event.content); } catch (_) { return false; }
  if (!content || typeof content !== 'object') return false;
  return _algumAberto(content) || _algumAberto(content.metadata);
}

module.exports = { temComprovanteAberto };
