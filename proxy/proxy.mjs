#!/usr/bin/env node
// workbuddy-credit-proxy: transparent HTTP proxy in front of the WorkBuddy gateway (wb2api)
// that records per-request credit usage and exposes it to the DSH client plugin.
//
//   DSH provider baseURL -> http://127.0.0.1:7864/v1   (this proxy)
//   proxy                -> http://127.0.0.1:7863/v1   (gateway, Authorization injected)
//
// Endpoints (CORS enabled, no auth; loopback only):
//   GET /credits/status                         -> { remaining, accounts, totals, updatedAt }
//   GET /credits/requests?since=MS&until=MS      -> requests whose end time falls in [since, until]
//   GET /health
import http from 'node:http'
import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const CONFIG_CANDIDATES = [
  process.env.WB_GATEWAY_CONFIG,
  path.join(__dirname, 'config.json'),
  path.resolve(__dirname, '..', '..', 'workbuddy-gateway', 'config.json'),
  path.resolve(__dirname, '..', 'workbuddy-gateway', 'config.json'),
].filter(Boolean)
const CONFIG_PATH = CONFIG_CANDIDATES.find(p => fs.existsSync(p))
const STATE_PATH = path.join(__dirname, 'data', 'credits.json')
const PORT = Number(process.env.WB_CREDIT_PROXY_PORT || 7864)
const HOST = '127.0.0.1'

function readConfig() {
  if (!CONFIG_PATH) {
    throw new Error(
      'gateway config.json not found. Set WB_GATEWAY_CONFIG, or place the workbuddy-gateway directory next to this repository. Tried: '
      + CONFIG_CANDIDATES.join(', '),
    )
  }
  const raw = JSON.parse(fs.readFileSync(CONFIG_PATH, 'utf8'))
  const listen = raw.listen || ''
  const m = /^(?:https?:\/\/)?([^:]*):(\d+)$/.exec(String(listen))
  const port = m ? Number(m[2]) : 7863
  return {
    apiKey: String(raw.api_key || ''),
    upstreamHost: (m && m[1]) || '127.0.0.1',
    upstreamPort: port,
    upstreamPath: raw.server?.base_path || '',
  }
}
const cfg = readConfig()
const log = (...a) => console.log(new Date().toISOString(), ...a)

// ---------- state ----------
let state = { requests: [] }
try {
  if (fs.existsSync(STATE_PATH)) state = JSON.parse(fs.readFileSync(STATE_PATH, 'utf8'))
} catch (e) { log('state load failed, starting fresh:', e.message) }
if (!Array.isArray(state.requests)) state.requests = []
let dirty = false
let flushing = false
function persist() {
  dirty = true
  if (flushing) return
  flushing = true
  setTimeout(() => {
    flushing = false
    if (!dirty) return
    dirty = false
    fs.mkdirSync(path.dirname(STATE_PATH), { recursive: true })
    const tmp = STATE_PATH + '.tmp'
    fs.writeFileSync(tmp, JSON.stringify(state))
    fs.renameSync(tmp, STATE_PATH)
    persist()
  }, 500)
}
// keep at most 5000 request records
function record(entry) {
  state.requests.push(entry)
  if (state.requests.length > 5000) state.requests.splice(0, state.requests.length - 5000)
  persist()
}

// ---------- helpers ----------
function cors(res) {
  res.setHeader('Access-Control-Allow-Origin', '*')
  res.setHeader('Access-Control-Allow-Headers', '*')
  res.setHeader('Access-Control-Allow-Methods', 'GET, POST, OPTIONS')
}
function json(res, code, body) {
  cors(res)
  res.writeHead(code, { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' })
  res.end(JSON.stringify(body))
}
function readBody(req) {
  return new Promise(resolve => {
    const chunks = []
    req.on('data', c => chunks.push(c))
    req.on('end', () => resolve(Buffer.concat(chunks)))
    req.on('error', () => resolve(Buffer.alloc(0)))
  })
}

// Extract the usage object from an OpenAI-compatible response (stream or not).
function extractUsage(contentType, bodyText) {
  if (!bodyText) return undefined
  if (/event-stream/i.test(contentType || '')) {
    let usage
    for (const line of bodyText.split('\n')) {
      const i = line.indexOf('data:')
      if (i < 0) continue
      const payload = line.slice(i + 5).trim()
      if (!payload || payload === '[DONE]') continue
      try {
        const obj = JSON.parse(payload)
        if (obj.usage && (obj.usage.prompt_tokens !== undefined || obj.usage.credit !== undefined)) usage = obj.usage
      } catch {}
    }
    return usage
  }
  try {
    const obj = JSON.parse(bodyText)
    return obj.usage
  } catch {}
  return undefined
}

let upstreamStatusCache = { at: 0, body: null }
async function fetchUpstreamStatus() {
  if (Date.now() - upstreamStatusCache.at < 5000 && upstreamStatusCache.body) return upstreamStatusCache.body
  const body = await new Promise(resolve => {
    const req = http.request({
      host: cfg.upstreamHost, port: cfg.upstreamPort, path: (cfg.upstreamPath || '') + '/status', method: 'GET',
      headers: { Authorization: 'Bearer ' + cfg.apiKey },
    }, r => {
      const chunks = []
      r.on('data', c => chunks.push(c))
      r.on('end', () => resolve({ code: r.statusCode, text: Buffer.concat(chunks).toString('utf8') }))
    })
    req.on('error', e => resolve({ code: 502, text: e.message }))
    req.setTimeout(5000, () => { req.destroy(new Error('timeout')) })
    req.end()
  })
  upstreamStatusCache = { at: Date.now(), body }
  return body
}

// ---------- server ----------
const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, 'http://' + HOST)
  const p = url.pathname

  if (req.method === 'OPTIONS') { cors(res); res.writeHead(204); return res.end() }

  if (p === '/health') return json(res, 200, { ok: true, upstream: `${cfg.upstreamHost}:${cfg.upstreamPort}` })

  if (p === '/credits/status') {
    const up = await fetchUpstreamStatus()
    let accounts = []
    try { accounts = JSON.parse(up.text).accounts || [] } catch {}
    const remaining = accounts.reduce((s, a) => s + (a.disabled || a.cooling ? 0 : Number(a.credits) || 0), 0)
    const total = accounts.reduce((s, a) => s + Number(a.credits_total || a.credits) || 0, 0)
    const expiring = accounts.reduce((s, a) => s + Number(a.credits_expiring) || 0, 0)
    const reqs = state.requests
    return json(res, 200, {
      ok: up.code === 200,
      upstreamCode: up.code,
      remaining, total, expiring,
      accounts: accounts.map(a => ({
        uid: a.uid, nickname: a.nickname, realm: a.realm, credits: a.credits, creditsTotal: a.credits_total,
        creditsExpiring: a.credits_expiring, creditsEarliestExpiry: a.credits_earliest_expiry, cooling: !!a.cooling, disabled: !!a.disabled,
        lastModel: a.token_usage?.last_model,
      })),
      sessionCredits: reqs.reduce((s, r) => s + (r.credit || 0), 0),
      sessionOriginal: reqs.reduce((s, r) => s + (r.originalCredit || 0), 0),
      sessionRequests: reqs.length,
      todayCredits: reqs.filter(r => sameDay(r.t1)).reduce((s, r) => s + (r.credit || 0), 0),
      updatedAt: Date.now(),
    })
  }

  if (p === '/credits/requests') {
    const since = Number(url.searchParams.get('since')) || 0
    const until = Number(url.searchParams.get('until')) || Number.MAX_SAFE_INTEGER
    const list = state.requests.filter(r => r.t1 >= since && r.t1 <= until)
    return json(res, 200, {
      count: list.length,
      credits: list.reduce((s, r) => s + (r.credit || 0), 0),
      original: list.reduce((s, r) => s + (r.originalCredit || 0), 0),
      promptTokens: list.reduce((s, r) => s + (r.promptTokens || 0), 0),
      completionTokens: list.reduce((s, r) => s + (r.completionTokens || 0), 0),
      requests: list,
    })
  }

  if (p === '/credits/reset' && req.method === 'POST') {
    state.requests = []
    persist()
    return json(res, 200, { ok: true })
  }

  // ---- proxy /v1/* (and anything else) to the gateway ----
  const started = Date.now()
  const body = await readBody(req)
  let model
  try { model = JSON.parse(body.toString('utf8')).model } catch {}
  const headers = { ...req.headers }
  delete headers.host; delete headers['content-length']; delete headers['accept-encoding']
  headers['authorization'] = 'Bearer ' + cfg.apiKey
  headers['content-length'] = body.length
  const upReq = http.request({
    host: cfg.upstreamHost, port: cfg.upstreamPort, path: (cfg.upstreamPath || '') + req.url, method: req.method, headers,
  }, up => {
    const chunks = []
    const ct = up.headers['content-type']
    // buffer whole response so the final usage chunk can be parsed; stream back in one piece.
    up.on('data', c => chunks.push(c))
    up.on('end', () => {
      const buf = Buffer.concat(chunks)
      const usage = extractUsage(ct, buf.toString('utf8'))
      const entry = {
        t0: started, t1: Date.now(), status: up.statusCode, model: model || usage?.model,
        credit: num(usage?.credit), originalCredit: num(usage?.original_credit),
        quotaPercent: num(usage?.quota?.percent),
        promptTokens: num(usage?.prompt_tokens), completionTokens: num(usage?.completion_tokens),
        session: req.headers['x-dsh-session'] || undefined,
      }
      if (req.method === 'POST' && /\/chat\/completions$/.test(p)) record(entry)
      const outHeaders = { ...up.headers, 'content-length': buf.length }
      delete outHeaders['transfer-encoding']
      delete outHeaders['connection']
      delete outHeaders['keep-alive']
      res.writeHead(up.statusCode, outHeaders)
      res.end(buf)
    })
    up.on('error', e => { log('upstream error', e.message); json(res, 502, { error: e.message }) })
  })
  upReq.on('error', e => { log('upstream req error', e.message); json(res, 502, { error: e.message }) })
  upReq.end(body)
})

function num(v) { const n = Number(v); return Number.isFinite(n) ? n : undefined }
function sameDay(t) { const d = new Date(t), n = new Date(); return d.getFullYear() === n.getFullYear() && d.getMonth() === n.getMonth() && d.getDate() === n.getDate() }

server.listen(PORT, HOST, () => {
  log(`workbuddy-credit-proxy listening on http://${HOST}:${PORT} -> ${cfg.upstreamHost}:${cfg.upstreamPort} (config: ${CONFIG_PATH})`)
})
