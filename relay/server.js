'use strict';
// HPC Tech QuickSupport relay.
// Pairs a customer agent (/agent) with a technician (/tech) by ID + password
// and forwards whitelisted messages between them. Both sides connect outward,
// so the customer needs no open ports.

const http = require('http');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { WebSocketServer } = require('ws');
const { Client: LdapClient } = require('ldapts');

const PORT = Number(process.env.PORT || 8080);
const TRUST_PROXY = process.env.TRUST_PROXY === '1';
const LDAP_URL = process.env.LDAP_URL || '';
const LDAP_BASE_DN = process.env.LDAP_BASE_DN || '';
const LDAP_GROUP = process.env.LDAP_GROUP || '';
const SESSION_SECRET = process.env.SESSION_SECRET || '';
const SESSION_HOURS = Number(process.env.SESSION_HOURS || 12);
// Optional: lets the HPC Tech AI assistant (homelab MCP) join as a technician
// with a bearer token instead of an LDAP login. Leave empty to disable.
const BOT_TOKEN = process.env.SUPPORT_BOT_TOKEN || '';
const BOT_USER = 'ai-asszisztens';
const COOKIE_SECURE = process.env.COOKIE_SECURE !== '0';
const DOWNLOAD_URL = process.env.DOWNLOAD_URL ||
  'https://github.com/hagyopatrik/hpctech-support/releases/latest/download/HPCTech-Tavsegitseg.exe';
const RESUME_GRACE_MS = 2 * 60 * 1000;
const MAX_AGENTS = 500;
const COOKIE = 'hpc_tech_session';

if (SESSION_SECRET.length < 32 || !LDAP_URL || !LDAP_BASE_DN || !LDAP_GROUP) {
  console.error('Set SESSION_SECRET (32+ chars), LDAP_URL, LDAP_BASE_DN and LDAP_GROUP.');
  process.exit(1);
}

// Technician -> agent: only these message types are ever forwarded.
const TECH_COMMANDS = new Set(['install', 'uninstall', 'tweaks', 'update', 'refresh', 'cancel', 'health', 'drivers', 'driverinstall', 'startup', 'startupoff', 'startupon', 'cleanup']);

const log = (...a) => console.log(new Date().toISOString(), ...a);
const sha = (s) => crypto.createHash('sha256').update(String(s)).digest();

// ---------------- technician login (LDAP) + session cookie ----------------
const USER_RE = /^[a-zA-Z0-9._-]{1,64}$/;

async function ldapLogin(user, pass) {
  if (!USER_RE.test(user) || typeof pass !== 'string' || pass.length === 0 || pass.length > 256) return false;
  const dn = `uid=${user},ou=people,${LDAP_BASE_DN}`;
  const client = new LdapClient({ url: LDAP_URL, timeout: 5000, connectTimeout: 5000 });
  try {
    await client.bind(dn, pass);               // non-empty password: never an anonymous bind
    const want = `cn=${LDAP_GROUP},ou=groups,${LDAP_BASE_DN}`.toLowerCase();
    const { searchEntries } = await client.search(dn, { scope: 'base', attributes: ['memberOf'] });
    const groups = [].concat((searchEntries[0] && searchEntries[0].memberOf) || []).map((g) => String(g).toLowerCase());
    if (groups.includes(want)) return true;
    const res = await client.search(`ou=groups,${LDAP_BASE_DN}`, {
      scope: 'sub', filter: `(&(cn=${LDAP_GROUP})(|(member=${dn})(uniqueMember=${dn})))`, attributes: ['cn']
    });
    return res.searchEntries.length > 0;
  } catch {
    return false;
  } finally {
    try { await client.unbind(); } catch {}
  }
}

const b64u = (buf) => Buffer.from(buf).toString('base64url');
const mac = (data) => crypto.createHmac('sha256', SESSION_SECRET).update(data).digest('base64url');

function makeSession(user) {
  const data = b64u(JSON.stringify({ u: user, exp: Date.now() + SESSION_HOURS * 3600 * 1000 }));
  return `${data}.${mac(data)}`;
}

function readSession(req) {
  const raw = String(req.headers.cookie || '').split(/;\s*/).find((c) => c.startsWith(COOKIE + '='));
  if (!raw) return null;
  const [data, sig] = raw.slice(COOKIE.length + 1).split('.');
  if (!data || !sig) return null;
  const good = mac(data);
  if (sig.length !== good.length || !crypto.timingSafeEqual(Buffer.from(sig), Buffer.from(good))) return null;
  try {
    const s = JSON.parse(Buffer.from(data, 'base64url').toString('utf8'));
    return s && s.exp > Date.now() && typeof s.u === 'string' ? s : null;
  } catch { return null; }
}

function readBotSession(req) {
  if (BOT_TOKEN.length < 32) return null;
  const m = /^Bearer\s+(.+)$/.exec(String(req.headers.authorization || ''));
  if (!m || !crypto.timingSafeEqual(sha(m[1]), sha(BOT_TOKEN))) return null;
  return { u: BOT_USER, exp: Date.now() + SESSION_HOURS * 3600 * 1000, bot: true };
}

function cookieHeader(value, maxAgeSec) {
  return `${COOKIE}=${value}; Path=/; HttpOnly; SameSite=Strict; Max-Age=${maxAgeSec}` + (COOKIE_SECURE ? '; Secure' : '');
}

function sameOrigin(req) {
  const origin = req.headers.origin;
  if (!origin) return false;
  try { return new URL(origin).host === req.headers.host; } catch { return false; }
}

function readBody(req, limit = 4096) {
  return new Promise((resolve) => {
    let size = 0; const chunks = [];
    req.on('data', (c) => { size += c.length; if (size > limit) { req.destroy(); resolve(null); } else chunks.push(c); });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', () => resolve(null));
  });
}

// ---------------- rate limiting (per IP) ----------------
const strikes = new Map(); // key -> {n, until}
function limited(key, max, windowMs) {
  const now = Date.now();
  const s = strikes.get(key);
  if (!s || s.until < now) return false;
  return s.n >= max;
}
function strike(key, windowMs) {
  const now = Date.now();
  let s = strikes.get(key);
  if (!s || s.until < now) s = { n: 0, until: now + windowMs };
  s.n++;
  strikes.set(key, s);
}
setInterval(() => {
  const now = Date.now();
  for (const [k, s] of strikes) if (s.until < now) strikes.delete(k);
}, 60 * 1000).unref();

function clientIp(req) {
  if (TRUST_PROXY && req.headers['x-forwarded-for']) {
    return String(req.headers['x-forwarded-for']).split(',')[0].trim();
  }
  return req.socket.remoteAddress || '?';
}

// ---------------- state ----------------
// id -> { id, resume, ws|null, tech|null, pending|null, pc, graceTimer }
const agents = new Map();

// ---------------- session history (munkanapló) ----------------
// One JSON line per finished technician session: who, which PC, how long,
// which commands and their results. Shown on the console's Előzmények page.
const HISTORY_FILE = process.env.HISTORY_FILE || '/data/sessions.jsonl';
const HISTORY_MAX = 2000;
let historyOk = true;
try { fs.mkdirSync(path.dirname(HISTORY_FILE), { recursive: true }); fs.accessSync(path.dirname(HISTORY_FILE), fs.constants.W_OK); }
catch { historyOk = false; console.error('session history disabled: ' + path.dirname(HISTORY_FILE) + ' not writable'); }

function startHistory(tech, agent) {
  tech.hist = { id: agent.id, pc: agent.pc, tech: tech.user, ai: !!tech.bot, start: Date.now(), cmds: [], results: [], info: {} };
}
function noteAgentMsg(tech, raw) {
  const h = tech && tech.hist;
  if (!h || raw.length > 600 * 1024) return;
  let m; try { m = JSON.parse(raw); } catch { return; }
  if (m.T === 'info') h.info = { manufacturer: m.Manufacturer || '', model: m.Model || '', os: m.Os || '' };
  else if (m.T === 'done' && Array.isArray(m.Results)) {
    const rs = m.Results.slice(0, 50).map((r) => ({ name: String(r.Name || '').slice(0, 80), status: String(r.Status || '') }));
    h.results.push({ mode: h.lastCmd || '', ok: rs.filter((r) => /^(OK|Already|Reboot)$/.test(r.status)).length, failed: rs.filter((r) => r.status === 'Failed').length, items: rs });
  } else if (m.T === 'health' && m.Report && Array.isArray(m.Report.Items)) {
    const it = m.Report.Items;
    h.health = { bad: it.filter((x) => x.Level === 'bad').length, warn: it.filter((x) => x.Level === 'warn').length };
  } else if (m.T === 'cleanup') h.cleanupMB = Number(m.FreedMB) || 0;
}
function noteCmd(tech, t, ids) {
  if (!tech.hist) return;
  tech.hist.lastCmd = t;
  if (t === 'refresh') return;
  tech.hist.cmds.push({ t, n: ids ? ids.length : 0, ids: ids ? ids.slice(0, 10) : undefined, at: Date.now() });
}
function finishHistory(tech) {
  const h = tech && tech.hist;
  if (!h) return;
  tech.hist = null;
  if (!historyOk) return;
  const end = Date.now();
  const rec = { id: h.id, pc: h.pc, ...h.info, tech: h.tech, ai: h.ai, start: new Date(h.start).toISOString(), end: new Date(end).toISOString(),
    minutes: Math.max(1, Math.round((end - h.start) / 60000)), cmds: h.cmds, results: h.results, health: h.health, cleanupMB: h.cleanupMB };
  fs.appendFile(HISTORY_FILE, JSON.stringify(rec) + '\n', (err) => {
    if (err) return log('history write failed', err.message);
    fs.stat(HISTORY_FILE, (e, st) => {
      if (e || st.size < 4 * 1024 * 1024) return;
      const lines = fs.readFileSync(HISTORY_FILE, 'utf8').trim().split('\n');
      fs.writeFileSync(HISTORY_FILE, lines.slice(-HISTORY_MAX).join('\n') + '\n');
    });
  });
}
function readHistory(limit) {
  if (!historyOk) return [];
  try {
    const lines = fs.readFileSync(HISTORY_FILE, 'utf8').trim().split('\n').filter(Boolean);
    return lines.slice(-limit).reverse().map((l) => { try { return JSON.parse(l); } catch { return null; } }).filter(Boolean);
  } catch { return []; }
}

function newId() {
  for (;;) {
    const id = String(crypto.randomInt(100000000, 1000000000));
    if (!agents.has(id)) return id;
  }
}

function send(ws, obj) {
  if (ws && ws.readyState === 1) ws.send(JSON.stringify(obj));
}

function parse(data) {
  try {
    const m = JSON.parse(data.toString('utf8'));
    return m && typeof m === 'object' && !Array.isArray(m) ? m : null;
  } catch { return null; }
}

function unpair(agent, notifyTech) {
  const tech = agent.tech;
  agent.tech = null;
  if (tech) {
    finishHistory(tech);
    tech.agent = null;
    if (notifyTech) send(tech, { t: 'agent-left' });
  }
}

// ---------------- HTTP ----------------
const consoleHtml = fs.readFileSync(path.join(__dirname, 'console.html'));

const SEC = {
  'X-Content-Type-Options': 'nosniff',
  'Referrer-Policy': 'no-referrer',
  'Cache-Control': 'no-store'
};

function sendJson(res, code, obj, extra = {}) {
  res.writeHead(code, { ...SEC, 'Content-Type': 'application/json; charset=utf-8', ...extra });
  res.end(JSON.stringify(obj));
}

async function handleApi(req, res, url) {
  const ip = clientIp(req);
  if (url.pathname === '/api/sessions' && req.method === 'GET') {
    if (!readSession(req)) return sendJson(res, 401, { error: 'login' });
    const limit = Math.min(1000, Math.max(1, Number(url.searchParams.get('limit')) || 300));
    return sendJson(res, 200, { sessions: readHistory(limit) });
  }
  if (url.pathname === '/api/me' && req.method === 'GET') {
    const s = readSession(req);
    return s ? sendJson(res, 200, { user: s.u }) : sendJson(res, 401, { error: 'login' });
  }
  if (req.method !== 'POST' || !sameOrigin(req)) return sendJson(res, 403, { error: 'forbidden' });

  if (url.pathname === '/api/logout') {
    return sendJson(res, 200, { ok: true }, { 'Set-Cookie': cookieHeader('', 0) });
  }
  if (url.pathname === '/api/login') {
    const body = await readBody(req);
    let m = null;
    try { m = JSON.parse(body || ''); } catch {}
    const user = m && typeof m.username === 'string' ? m.username.trim() : '';
    const pass = m && typeof m.password === 'string' ? m.password : '';
    if (limited('login:' + ip, 10) || limited('loginuser:' + user.toLowerCase(), 10)) {
      return sendJson(res, 429, { error: 'locked' });
    }
    if (await ldapLogin(user, pass)) {
      log('tech signed in', user, ip);
      return sendJson(res, 200, { user }, { 'Set-Cookie': cookieHeader(makeSession(user), SESSION_HOURS * 3600) });
    }
    strike('login:' + ip, 15 * 60 * 1000);
    strike('loginuser:' + user.toLowerCase(), 15 * 60 * 1000);
    log('tech login failed', user, ip);
    return sendJson(res, 401, { error: 'credentials' });
  }
  return sendJson(res, 404, { error: 'not found' });
}

const server = http.createServer((req, res) => {
  const url = new URL(req.url, 'http://x');
  if (url.pathname.startsWith('/api/')) {
    handleApi(req, res, url).catch(() => sendJson(res, 500, { error: 'server' }));
    return;
  }
  if (req.method !== 'GET' && req.method !== 'HEAD') { res.writeHead(405, SEC); return res.end(); }

  if (url.pathname === '/letoltes' || url.pathname === '/download') {
    res.writeHead(302, { ...SEC, Location: DOWNLOAD_URL });
    return res.end();
  }
  if (url.pathname === '/' || url.pathname === '/index.html') {
    res.writeHead(200, {
      ...SEC,
      'Content-Type': 'text/html; charset=utf-8',
      'X-Frame-Options': 'DENY',
      'Content-Security-Policy': "default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; img-src 'self' data:; frame-ancestors 'none'; form-action 'self'"
    });
    return res.end(consoleHtml);
  }
  if (url.pathname === '/health') {
    res.writeHead(200, { ...SEC, 'Content-Type': 'text/plain' });
    return res.end('ok');
  }
  res.writeHead(404, SEC);
  res.end();
});

const wssAgent = new WebSocketServer({ noServer: true, maxPayload: 512 * 1024 });
const wssTech = new WebSocketServer({ noServer: true, maxPayload: 64 * 1024 });

server.on('upgrade', (req, socket, head) => {
  const { pathname } = new URL(req.url, 'http://x');
  const ip = clientIp(req);
  if (pathname === '/agent') {
    wssAgent.handleUpgrade(req, socket, head, (ws) => onAgent(ws, ip));
  } else if (pathname === '/tech') {
    const session = readBotSession(req) || (sameOrigin(req) ? readSession(req) : null);
    if (!session) {
      socket.write('HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\n');
      return socket.destroy();
    }
    wssTech.handleUpgrade(req, socket, head, (ws) => onTech(ws, ip, session));
  } else {
    socket.destroy();
  }
});

// Heartbeat: drop dead connections
function heartbeat(wss) {
  setInterval(() => {
    for (const ws of wss.clients) {
      if (ws.isAlive === false) { ws.terminate(); continue; }
      ws.isAlive = false;
      try { ws.ping(); } catch {}
    }
  }, 25 * 1000).unref();
}
heartbeat(wssAgent);
heartbeat(wssTech);

// ---------------- agent (customer) ----------------
function onAgent(ws, ip) {
  ws.isAlive = true;
  ws.on('pong', () => { ws.isAlive = true; });
  let agent = null;

  const helloTimer = setTimeout(() => ws.close(4000, 'hello timeout'), 10 * 1000);

  ws.on('message', (data, isBinary) => {
    if (isBinary) return;
    const m = parse(data);
    if (!m) return;

    if (!agent) {
      if (m.t !== 'hello') return ws.close(4001, 'expected hello');
      clearTimeout(helloTimer);
      const prev = m.resumeId && agents.get(String(m.resumeId));
      if (prev && !prev.ws && typeof m.resume === 'string' &&
          crypto.timingSafeEqual(sha(m.resume), sha(prev.resume))) {
        clearTimeout(prev.graceTimer);
        agent = prev;
        agent.ws = ws;
        log('agent resumed', agent.id, ip);
      } else {
        if (agents.size >= MAX_AGENTS) return ws.close(4003, 'full');
        agent = {
          id: newId(), resume: crypto.randomBytes(24).toString('hex'),
          ws, tech: null, pending: null, pc: String(m.pc || '').slice(0, 80)
        };
        agents.set(agent.id, agent);
        log('agent registered', agent.id, agent.pc, ip);
      }
      return send(ws, { t: 'registered', id: agent.id, resume: agent.resume });
    }

    if (m.t === 'join-result') {
      const tech = agent.pending;
      agent.pending = null;
      if (!tech || tech.readyState !== 1) return;
      tech.connecting = false;
      if (m.ok === true) {
        agent.tech = tech;
        tech.agent = agent;
        tech.fails = 0;
        startHistory(tech, agent);
        log('paired', agent.id, 'by', tech.user);
        send(tech, { t: 'connected', id: agent.id, pc: agent.pc });
      } else {
        strike('conn:' + tech.ip, 60 * 60 * 1000);
        send(tech, { t: 'connect-fail', reason: m.reason === 'busy' ? 'busy' : 'password' });
      }
      return;
    }

    // Everything else goes to the paired technician (status, log, info...)
    if (agent.tech) {
      const raw = data.toString('utf8');
      noteAgentMsg(agent.tech, raw);
      agent.tech.send(raw);
    }
  });

  ws.on('close', () => {
    clearTimeout(helloTimer);
    if (!agent || agent.ws !== ws) return;
    agent.ws = null;
    if (agent.pending) { send(agent.pending, { t: 'connect-fail', reason: 'offline' }); agent.pending.connecting = false; agent.pending = null; }
    unpair(agent, true);
    log('agent offline', agent.id);
    const a = agent;
    a.graceTimer = setTimeout(() => {
      if (!a.ws && agents.get(a.id) === a) { agents.delete(a.id); log('agent removed', a.id); }
    }, RESUME_GRACE_MS);
  });
  ws.on('error', () => {});
}

// ---------------- technician ----------------
function onTech(ws, ip, session) {
  ws.isAlive = true;
  ws.on('pong', () => { ws.isAlive = true; });
  ws.ip = ip;
  ws.user = session.u;
  ws.bot = session.bot === true;
  ws.agent = null;
  ws.connecting = false;
  const expiry = setTimeout(() => ws.close(4001, 'session expired'), Math.max(1000, session.exp - Date.now()));
  send(ws, { t: 'auth-ok', user: ws.user });

  ws.on('message', (data, isBinary) => {
    if (isBinary) return;
    const m = parse(data);
    if (!m) return;

    if (m.t === 'connect') {
      if (ws.agent || ws.connecting) return send(ws, { t: 'connect-fail', reason: 'already' });
      if (limited('conn:' + ip, 30)) return send(ws, { t: 'connect-fail', reason: 'locked' });
      const id = String(m.id || '').replace(/\D/g, '');
      const agent = agents.get(id);
      if (!agent || !agent.ws) {
        strike('conn:' + ip, 60 * 60 * 1000);
        return send(ws, { t: 'connect-fail', reason: 'offline' });
      }
      if (agent.tech || agent.pending) return send(ws, { t: 'connect-fail', reason: 'busy' });
      agent.pending = ws;
      ws.connecting = true;
      return send(agent.ws, { t: 'tech-join', password: String(m.password || '').slice(0, 64), by: ws.bot ? 'ai' : 'tech' });
    }

    if (m.t === 'disconnect') {
      if (ws.agent) {
        const a = ws.agent;
        unpair(a, false);
        send(a.ws, { t: 'tech-left' });
      }
      return send(ws, { t: 'disconnected' });
    }

    if (TECH_COMMANDS.has(m.t) && ws.agent && ws.agent.ws) {
      const out = { t: m.t };
      if (Array.isArray(m.ids)) out.ids = m.ids.filter((x) => typeof x === 'string').slice(0, 200).map((x) => x.slice(0, 120));
      log('cmd', ws.agent.id, ws.user, m.t, out.ids ? out.ids.join(',') : '');
      noteCmd(ws, m.t, out.ids);
      return send(ws.agent.ws, out);
    }
  });

  ws.on('close', () => {
    clearTimeout(expiry);
    for (const a of agents.values()) {
      if (a.pending === ws) a.pending = null;
    }
    if (ws.agent) {
      const a = ws.agent;
      unpair(a, false);
      send(a.ws, { t: 'tech-left' });
    }
  });
  ws.on('error', () => {});
}

server.listen(PORT, () => log(`HPC Tech QuickSupport relay on :${PORT}`));
