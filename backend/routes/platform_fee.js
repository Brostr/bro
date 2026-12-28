// v996 [DINHEIRO]: fatura da taxa da plataforma pelo bro-api.
//
// O coinos (endereço da taxa) bloqueia o Tor com 403 do Cloudflare — com o

// O app tenta direto primeiro e só cai aqui quando falha; depois confere o
// valor da fatura antes de pagar.
//
// Segurança: só endereços da lista (sem SSRF) e callback no mesmo domínio.

const express = require('express');
const axios = require('axios');
const { decode } = require('light-bolt11-decoder');

const ENDERECOS_PERMITIDOS = (process.env.FEE_ADDRESS_ALLOWLIST || 'tutoriais@coinos.io')
  .split(',')
  .map((s) => s.trim().toLowerCase())
  .filter(Boolean);

const MAX_SATS = 10000000;

function valorDaFaturaMsat(pr) {
  const secao = decode(pr).sections.find((s) => s.name === 'amount');
  return secao ? Number(secao.value) : null;
}

function criarRota({ http = axios } = {}) {
  const router = express.Router();

  router.get('/invoice', async (req, res) => {
    const address = String(req.query.address || '').trim().toLowerCase();
    const sats = Number(req.query.sats);
    const comment = String(req.query.comment || '').slice(0, 100);

    if (!ENDERECOS_PERMITIDOS.includes(address)) {
      return res.status(400).json({ success: false, error: 'endereco_nao_permitido' });
    }
    if (!Number.isInteger(sats) || sats < 1 || sats > MAX_SATS) {
      return res.status(400).json({ success: false, error: 'valor_invalido' });
    }

    const [usuario, dominio] = address.split('@');
    try {
      const { data: meta } = await http.get(
        `https://${dominio}/.well-known/lnurlp/${encodeURIComponent(usuario)}`,
        { timeout: 10000 },
      );
      if (!meta || meta.tag !== 'payRequest' || typeof meta.callback !== 'string') {
        return res.status(502).json({ success: false, error: 'lnurl_invalido' });
      }
      const callback = new URL(meta.callback);
      if (callback.protocol !== 'https:' || callback.hostname !== dominio) {
        return res.status(502).json({ success: false, error: 'callback_fora_do_dominio' });
      }
      const msat = sats * 1000;
      if (msat < Number(meta.minSendable) || msat > Number(meta.maxSendable)) {
        return res.status(400).json({ success: false, error: 'fora_dos_limites' });
      }
      callback.searchParams.set('amount', String(msat));
      const permitido = Number(meta.commentAllowed) || 0;
      if (comment && permitido > 0) {
        callback.searchParams.set('comment', comment.slice(0, permitido));
      }

      const { data } = await http.get(callback.toString(), { timeout: 15000 });
      const pr = data && data.pr;
      if (typeof pr !== 'string' || !pr) {
        return res.status(502).json({ success: false, error: 'sem_fatura' });
      }
      if (valorDaFaturaMsat(pr) !== msat) {
        console.warn(`[platform-fee] fatura com valor errado para ${sats} sats — descartada`);
        return res.status(502).json({ success: false, error: 'valor_divergente' });
      }
      return res.json({ success: true, invoice: pr });
    } catch (e) {
      console.warn(`[platform-fee] falha ao buscar fatura: ${e.response ? e.response.status : e.message}`);
      return res.status(502).json({ success: false, error: 'lnurl_falhou' });
    }
  });

  return router;
}

module.exports = criarRota;
