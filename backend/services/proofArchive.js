/**
 * v1000: arquivo dos comprovantes (kind 30081 bro_complete) + resgate.
 *

 * nenhum relay alcançável tinha mais o 30081. O app do provedor agora reenvia
 * o próprio comprovante (v1000), mas só quando o provedor abre o app.
 *
 * Aqui o watchtower guarda o evento ORIGINAL assinado (o mesmo que os relays
 * receberam) e, de tempos em tempos, pergunta a cada relay se ele ainda tem.
 * O que sumiu é reenviado tal como foi assinado: o relay aceita porque a
 * assinatura é do provedor. O app não muda nada.
 *
 * PRIVACIDADE: só entra comprovante CIFRADO (NIP-44 provedor→comprador),
 * sem nenhum campo aberto (foto, E2E ou código — v1004). Desde a v1003 o app
 * não publica mais em texto claro; o que builds antigos publicaram assim
 * nunca é guardado nem reenviado. O servidor guarda o mesmo ciphertext que
 * já estava público nos relays.
 *
 * QUEM ENTRA: só autor que o watchtower conhece como aceitante da ordem
 * (`autorConhecido`), nada com horário no futuro. O resgate só reenvia aos
 * relays do PRÓPRIO Bro (apexcord, bro-relay2), nunca a relay de terceiros.
 *
 * DISCO E MEMÓRIA: /data também guarda a carteira Spark do servidor
 * (/data/spark-vault) e a VM tem 512 MB. Por isso o limite é rígido (400
 * arquivos / 40 MB / 14 dias) e os metadados ficam no NOME do arquivo: listar
 * e podar não abrem arquivo nenhum; só o evento a reenviar é lido, um por vez.
 *
 * TRÁFEGO: o relay devolve o evento inteiro (~90 KB) para cada id que tem.
 * Por isso o resgate roda a cada 6 h e só para os últimos 7 dias (prazo de
 * confirmação de 36 h + liquidação + pagamento automático).
 *
 * APAGAR DE VEZ: para tirar um comprovante dos relays do Bro, apague também
 * o arquivo dele em /data/proofs; senão o resgate o devolve em até 6 h.
 */
const fs = require('fs');
const path = require('path');
const WebSocket = require('ws');
const { verifyEvent } = require('nostr-tools/pure');
const { temComprovanteAberto } = require('./comprovanteAberto');

const DIR = process.env.PROOF_ARCHIVE_DIR || (process.env.NODE_ENV === 'production'
  ? '/data/proofs'
  : path.join(__dirname, '..', 'data', 'proofs'));

const TTL_MS = Number(process.env.PROOF_ARCHIVE_TTL_DAYS || 14) * 24 * 60 * 60 * 1000;
const MAX_ARQUIVOS = Number(process.env.PROOF_ARCHIVE_MAX || 400);
const MAX_TOTAL_BYTES = Number(process.env.PROOF_ARCHIVE_MAX_MB || 40) * 1024 * 1024;
// Limite real dos relays do Bro (nostr-rs-relay).
const MAX_EVENTO_BYTES = 256 * 1024;
const FUTURO_MAX_S = 15 * 60;
const ORDER_ID = /^[a-zA-Z0-9-]{8,64}$/;
const HEX64 = /^[0-9a-f]{64}$/;
// <created_at>_<orderId>_<pubkey>_<eventId>.json (orderId não tem '_')
const NOME = /^(\d+)_([a-zA-Z0-9-]{8,64})_([0-9a-f]{64})_([0-9a-f]{64})\.json$/;

let escritasDesdePoda = 0;
const rejeitados = new Map(); // `${relay}|${id}` -> ts da recusa

function _tag(event, nome) {
  const t = (event.tags || []).find((x) => Array.isArray(x) && x[0] === nome);
  return t ? t[1] : undefined;
}

function _expirado(event) {
  const exp = Number(_tag(event, 'expiration'));
  return Number.isFinite(exp) && exp > 0 && exp <= Math.floor(Date.now() / 1000);
}

/**
 * Comprovante cifrado de verdade: cifra com tamanho de imagem (não a cifra

 * claro nunca entra.
 */
function _temImagemCifrada(content) {
  const cifrado = content.proofImage_nip44;
  const claro = content.proofImage;
  if (typeof cifrado !== 'string' || cifrado.length < 1000) return false;
  return claro === undefined || claro === null ||
    (typeof claro === 'string' && claro.startsWith('[encrypted:'));
}

/** Arquivos guardados (só metadados do nome), do mais novo para o mais antigo. */
function listar() {
  if (!fs.existsSync(DIR)) return [];
  const itens = [];
  for (const nome of fs.readdirSync(DIR)) {
    const m = NOME.exec(nome);
    if (!m) continue;
    itens.push({ nome, createdAt: Number(m[1]), orderId: m[2], pubkey: m[3], id: m[4] });
  }
  return itens.sort((a, b) => b.createdAt - a.createdAt);
}

/**
 * Guarda o 30081 se for comprovante válido. Fica só o mais novo por
 * (ordem, autor). Nunca lança.
 *
 * `autorConhecido(orderId, pubkey)`: o watchtower diz se o autor aceitou a
 * ordem. Sem ele qualquer chave encheria o arquivo e tiraria os reais.
 */
function arquivar(event, autorConhecido) {
  try {
    if (!event || event.kind !== 30081) return false;
    if (!HEX64.test(event.pubkey || '') || !HEX64.test(event.id || '')) return false;
    if (!Number.isInteger(event.created_at) || event.created_at <= 0) return false;
    if (event.created_at > Math.floor(Date.now() / 1000) + FUTURO_MAX_S) return false;
    const raw = JSON.stringify(event);
    if (raw.length > MAX_EVENTO_BYTES) return false;
    let content;
    try { content = JSON.parse(event.content); } catch (_) { return false; }
    if (!content || content.type !== 'bro_complete') return false;
    const orderId = content.orderId;
    if (typeof orderId !== 'string' || !ORDER_ID.test(orderId)) return false;
    if (_tag(event, 'd') !== `${orderId}_complete`) return false;
    if (!_temImagemCifrada(content) || _expirado(event)) return false;
    // v1004: imagem cifrada mas E2E/código aberto (builds antigos) também
    // não entra — o resgate republicaria esse texto nos relays do Bro.
    if (temComprovanteAberto(event)) return false;
    if (typeof autorConhecido !== 'function' || !autorConhecido(orderId, event.pubkey)) return false;
    if (!verifyEvent(event)) return false;

    const mesmos = listar().filter((it) => it.orderId === orderId && it.pubkey === event.pubkey);
    if (mesmos.some((it) => it.createdAt >= event.created_at)) return false;

    fs.mkdirSync(DIR, { recursive: true });
    const nome = `${event.created_at}_${orderId}_${event.pubkey}_${event.id}.json`;
    const tmp = path.join(DIR, `${nome}.tmp`);
    fs.writeFileSync(tmp, raw, { encoding: 'utf8', mode: 0o600 });
    fs.renameSync(tmp, path.join(DIR, nome));
    for (const it of mesmos) {
      try { fs.unlinkSync(path.join(DIR, it.nome)); } catch (_) { /* ignore */ }
    }
    if (++escritasDesdePoda >= 20) podar();
    return true;
  } catch (e) {
    console.error(`[ProofArchive] arquivar falhou: ${e.message}`);
    return false;
  }
}

/** Remove o vencido, o que passa dos limites e `.tmp` esquecido por queda. */
function podar() {
  escritasDesdePoda = 0;
  try {
    if (!fs.existsSync(DIR)) return;
    const agora = Date.now();
    for (const nome of fs.readdirSync(DIR)) {
      if (!nome.endsWith('.tmp')) continue;
      const p = path.join(DIR, nome);
      try {
        if (agora - fs.statSync(p).mtimeMs > 60 * 60 * 1000) fs.unlinkSync(p);
      } catch (_) { /* ignore */ }
    }
    const limite = agora - TTL_MS;
    let total = 0;
    listar().forEach((it, i) => {
      const p = path.join(DIR, it.nome);
      let tamanho = 0;
      try { tamanho = fs.statSync(p).size; } catch (_) { return; }
      total += tamanho;
      if (it.createdAt * 1000 < limite || i >= MAX_ARQUIVOS || total > MAX_TOTAL_BYTES) {
        try { fs.unlinkSync(p); } catch (_) { /* ignore */ }
      }
    });
  } catch (e) {
    console.error(`[ProofArchive] poda falhou: ${e.message}`);
  }
}

/** Lê o evento guardado; descarta (e apaga) o que não serve mais. */
function _carregar(it) {
  const p = path.join(DIR, it.nome);
  try {
    const ev = JSON.parse(fs.readFileSync(p, 'utf8'));
    if (ev && ev.id === it.id && !_expirado(ev) && !temComprovanteAberto(ev) &&
        verifyEvent(ev)) return ev;
  } catch (_) { /* arquivo ruim */ }
  try { fs.unlinkSync(p); } catch (_) { /* ignore */ }
  return null;
}

function _conectar(url, timeoutMs) {
  return new Promise((resolve) => {
    let feito = false;
    const ws = new WebSocket(url);
    const t = setTimeout(() => {
      if (!feito) { feito = true; try { ws.terminate(); } catch (_) {} resolve(null); }
    }, timeoutMs);
    ws.on('open', () => { if (!feito) { feito = true; clearTimeout(t); resolve(ws); } });
    ws.on('error', () => { if (!feito) { feito = true; clearTimeout(t); resolve(null); } });
  });
}

/** ids (do lote) que o relay tem. null = o relay não respondeu (EOSE). */
function _quaisTem(ws, ids, timeoutMs) {
  return new Promise((resolve) => {
    const sub = `resgate-${Math.random().toString(36).slice(2, 10)}`;
    const tem = new Set();
    let feito = false;
    const fim = (valor) => {
      if (feito) return;
      feito = true;
      clearTimeout(t);
      ws.off('message', onMsg);
      try { ws.send(JSON.stringify(['CLOSE', sub])); } catch (_) {}
      resolve(valor);
    };
    const onMsg = (data) => {
      let m;
      try { m = JSON.parse(data.toString()); } catch (_) { return; }
      if (!Array.isArray(m) || m[1] !== sub) return;
      if (m[0] === 'EVENT' && m[2] && ids.includes(m[2].id)) tem.add(m[2].id);
      if (m[0] === 'EOSE') fim(tem);
      if (m[0] === 'CLOSED') fim(null);
    };
    const t = setTimeout(() => fim(null), timeoutMs);
    ws.on('message', onMsg);
    try { ws.send(JSON.stringify(['REQ', sub, { ids, limit: ids.length }])); } catch (_) { fim(null); }
  });
}

/**
 * Publica e espera o OK: 'aceito', 'duplicado' (o relay já tem esse ou uma
 * versão mais nova do mesmo d-tag e ignorou), 'recusado' ou null (sem
 * resposta).
 */
function _publicar(ws, event, timeoutMs) {
  return new Promise((resolve) => {
    let feito = false;
    const fim = (v) => {
      if (!feito) { feito = true; clearTimeout(t); ws.off('message', onMsg); resolve(v); }
    };
    const onMsg = (data) => {
      let m;
      try { m = JSON.parse(data.toString()); } catch (_) { return; }
      if (!Array.isArray(m) || m[0] !== 'OK' || m[1] !== event.id) return;
      if (m[2] !== true) fim('recusado');
      else fim(/^duplicate/i.test(String(m[3] || '')) ? 'duplicado' : 'aceito');
    };
    const t = setTimeout(() => fim(null), timeoutMs);
    ws.on('message', onMsg);
    try { ws.send(JSON.stringify(['EVENT', event])); } catch (_) { fim(null); }
  });
}

/**
 * Para cada relay (só os do Bro): pergunta pelos ids guardados e reenvia os
 * que faltam, lendo um evento por vez. Relay que não responde é pulado (sem
 * reenvio às cegas). Recusa ou "duplicate" do relay (ex.: tem versão mais
 * nova do mesmo d-tag) não é repetida por 24h.
 */
async function resgatar(relays, { timeoutMs = 10000, lote = 50, maxReenvios = 40, janelaDias = 7 } = {}) {
  podar();
  const desde = Math.floor(Date.now() / 1000) - janelaDias * 24 * 60 * 60;
  const indice = listar().filter((it) => it.createdAt >= desde);
  const resumo = {};
  if (indice.length === 0) return resumo;
  const agora = Date.now();
  for (const [k, ts] of rejeitados) if (agora - ts > 24 * 60 * 60 * 1000) rejeitados.delete(k);

  for (const relay of relays) {
    const r = { arquivados: indice.length, presentes: 0, reenviados: 0, recusados: 0, semResposta: false };
    resumo[relay] = r;
    const ws = await _conectar(relay, timeoutMs);
    if (!ws) { r.semResposta = true; continue; }
    try {
      const faltando = [];
      for (let i = 0; i < indice.length; i += lote) {
        const pedaco = indice.slice(i, i + lote);
        const tem = await _quaisTem(ws, pedaco.map((it) => it.id), timeoutMs);
        if (tem === null) { r.semResposta = true; break; }
        r.presentes += tem.size;
        for (const it of pedaco) {
          if (!tem.has(it.id) && !rejeitados.has(`${relay}|${it.id}`)) faltando.push(it);
        }
      }
      if (r.semResposta) continue;
      for (const it of faltando.slice(0, maxReenvios)) {
        const ev = _carregar(it);
        if (!ev) continue;
        const resultado = await _publicar(ws, ev, timeoutMs);
        if (resultado === 'aceito') r.reenviados++;
        else if (resultado === 'recusado' || resultado === 'duplicado') {
          r.recusados++;
          rejeitados.set(`${relay}|${it.id}`, Date.now());
        }
      }
    } finally {
      try { ws.close(); } catch (_) {}
    }
  }
  return resumo;
}

module.exports = { arquivar, listar, podar, resgatar };
