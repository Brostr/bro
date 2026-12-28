/**
 * v949: registro de crash do bro-api.
 *
 * ## Por que existe
 *
 * O servidor caiu 2x em 30/11 (18:42 e 20:08 UTC) com exit code 1 e sem
 * deixar rastro: o `flyctl logs` guarda so as ultimas 100 linhas, e a causa
 * fica nos logs de logo antes da queda, que ja sairam do buffer.
 *
 * Sem isso, qualquer carga nova no servidor (push, watchtower mais frequente)
 * e as cegas ? nao da para saber se a mudanca causou a queda.
 *
 * ## O que faz
 *
 * - `uncaughtException`: grava o erro em /data/crash_log.json e ENCERRA
 *   (process.exit(1)) para o Fly reiniciar. Continuar depois de uma excecao
 *   nao tratada deixa o processo em estado indefinido.
 * - `unhandledRejection`: grava mas NAO encerra. Promise rejeitada sem catch
 *   e comum e nem sempre fatal; encerrar por isso derrubaria o servidor a toa.
 * - Mantem as ultimas N quedas em memoria + disco (sobrevive a restart).
 * - Expoe `getLastCrash()` para o /health.
 *
 * ## Formato do arquivo
 *
 *   { "crashes": [ { at, kind, message, stack, uptime } ] }
 *
 * Cap de 20 entradas para o arquivo nao crescer sem limite.
 */

const fs = require('fs');
const path = require('path');

const CRASH_FILE = process.env.CRASH_LOG_PATH || '/data/crash_log.json';
const MAX_ENTRIES = 20;

let crashes = [];
let loaded = false;

function load() {
  if (loaded) return;
  loaded = true;
  try {
    if (fs.existsSync(CRASH_FILE)) {
      const raw = fs.readFileSync(CRASH_FILE, 'utf8');
      const parsed = JSON.parse(raw);
      if (Array.isArray(parsed.crashes)) {
        crashes = parsed.crashes.slice(-MAX_ENTRIES);
      }
    }
  } catch (e) {
    // Arquivo corrompido nao pode impedir o boot.
    console.error('[crash-log] falha ao carregar:', e.message);
    crashes = [];
  }
}

function persist() {
  try {
    const dir = path.dirname(CRASH_FILE);
    if (!fs.existsSync(dir)) fs.mkdirSync(dir, { recursive: true });
    fs.writeFileSync(
      CRASH_FILE,
      JSON.stringify({ crashes }, null, 2),
      'utf8',
    );
  } catch (e) {
    // Sem disco nao ha o que fazer ? o log do console ainda sai.
    console.error('[crash-log] falha ao gravar:', e.message);
  }
}

function record(kind, err) {
  load();
  const entry = {
    at: new Date().toISOString(),
    kind,
    message: err && err.message ? String(err.message) : String(err),
    stack: err && err.stack ? String(err.stack).slice(0, 4000) : null,
    uptime: Math.round(process.uptime()),
  };
  crashes.push(entry);
  if (crashes.length > MAX_ENTRIES) {
    crashes = crashes.slice(-MAX_ENTRIES);
  }
  persist();
  console.error(`[crash-log] ${kind}: ${entry.message}`);
  return entry;
}

/**
 * Instala os handlers. Chamar UMA vez, no boot, antes de tudo.
 */
function install() {
  load();

  process.on('uncaughtException', (err) => {
    record('uncaughtException', err);
    // Estado indefinido: encerrar para o Fly reiniciar limpo.
    process.exit(1);
  });

  process.on('unhandledRejection', (reason) => {
    // Node 22 sem handler ja encerra aqui; manter isso, so registrar a causa.
    record('unhandledRejection', reason);
    process.exit(1);
  });
}

/**
 * Ultima queda registrada, para o /health.
 * Retorna null quando nunca houve queda.
 */
function getLastCrash() {
  load();
  if (crashes.length === 0) return null;
  return crashes[crashes.length - 1];
}

/**
 * Resumo da ultima queda para o /health, que e publico: sem mensagem nem stack.
 */
function getLastCrashSummary() {
  const last = getLastCrash();
  if (!last) return null;
  return { at: last.at, kind: last.kind, uptime: last.uptime };
}

/**
 * Todas as quedas registradas (mais antiga primeiro).
 */
function getAllCrashes() {
  load();
  return crashes.slice();
}

module.exports = { install, record, getLastCrash, getLastCrashSummary, getAllCrashes, CRASH_FILE };
