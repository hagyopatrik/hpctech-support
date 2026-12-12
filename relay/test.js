// Integration test: run inside the relay image next to a relay (relaytest) and an LLDAP (ldaptest).
const WebSocket = require('ws');
const WSURL = 'ws://relaytest:8080';
const BASE = 'http://relaytest:8080';
async function login(user, password, origin = BASE) {
  const r = await fetch(BASE + '/api/login', { method: 'POST', headers: { 'Content-Type': 'application/json', Origin: origin }, body: JSON.stringify({ username: user, password }) });
  const c = r.headers.get('set-cookie');
  return { status: r.status, cookie: c ? c.split(';')[0] : null, raw: c };
}
let COOKIE = null;
let pass = 0, fail = 0;
const ok = (c, msg) => { if (c) { pass++; console.log('  ok  ', msg); } else { fail++; console.log('  FAIL', msg); } };
function client(path, headers) {
  const ws = new WebSocket(WSURL + path, headers ? { headers } : undefined); const q = []; const waiters = [];
  ws.on('error', () => {}); ws.closedP = new Promise((r) => ws.on('close', (c) => r(c)));
  ws.on('message', (d) => { const m = JSON.parse(d); const w = waiters.shift(); w ? w(m) : q.push(m); });
  ws.next = (ms = 2000) => new Promise((res) => { if (q.length) return res(q.shift()); const t = setTimeout(() => { const i = waiters.indexOf(f); if (i >= 0) waiters.splice(i, 1); res(null); }, ms); const f = (m) => { clearTimeout(t); res(m); }; waiters.push(f); });
  ws.j = (o) => ws.send(JSON.stringify(o));
  ws.ready = new Promise((r) => ws.on('open', r));
  return ws;
}
// Simulated PowerShell agent
function agent(password, resumeId, resume) {
  const a = client('/agent'); a.password = password; a.cmds = [];
  a.ready.then(() => a.j({ t: 'hello', v: 1, resumeId, resume, pc: 'TEST-PC' }));
  a.on('message', (d) => {
    const m = JSON.parse(d);
    if (m.t === 'registered') { a.id = m.id; a.resume = m.resume; }
    if (m.t === 'tech-join') {
      const good = m.password === a.password;
      a.j({ t: 'join-result', ok: good });
      if (good) a.j({ T: 'info', Pc: 'TEST-PC', Catalog: [{ Num: 1, Name: 'Chrome', Id: 'Google.Chrome' }] });
    }
    if (['install', 'uninstall', 'tweaks', 'update', 'refresh', 'cancel', 'health', 'drivers', 'driverinstall', 'startup', 'startupoff', 'startupon', 'cleanup', 'tech-left', 'evil', 'tech-join2'].includes(m.t)) a.cmds.push(m);
  });
  return a;
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
(async () => {
  console.log('ldap login');
  ok((await login('admin', 'wrongpass')).status === 401, 'wrong LDAP password rejected');
  ok((await login('admin', '')).status === 401, 'empty password rejected (no anonymous bind)');
  ok((await login('admin,ou=people', 'localtestpass1')).status === 401, 'DN injection in username rejected');
  ok((await login('admin', 'localtestpass1', 'https://evil.example')).status === 403, 'cross-origin login rejected');
  const good = await login('admin', 'localtestpass1');
  ok(good.status === 200 && good.cookie, 'right LDAP login -> session cookie');
  ok(/HttpOnly/.test(good.raw) && /SameSite=Strict/.test(good.raw), 'cookie is HttpOnly + SameSite=Strict');
  COOKIE = good.cookie;
  const me = await fetch(BASE + '/api/me', { headers: { Cookie: COOKIE } });
  ok(me.status === 200, '/api/me with cookie');
  const noCookie = client('/tech', { Origin: BASE }); ok((await noCookie.closedP) !== undefined, 'tech socket without cookie refused');
  const forged = client('/tech', { Origin: BASE, Cookie: COOKIE.replace(/.$/, (c) => c === 'A' ? 'B' : 'A') }); await forged.closedP; ok(forged.readyState === 3, 'forged cookie refused');
  const xorigin = client('/tech', { Origin: 'https://evil.example', Cookie: COOKIE }); await xorigin.closedP; ok(xorigin.readyState === 3, 'cross-origin websocket refused (CSWSH)');
  const dl = await fetch(BASE + '/letoltes', { redirect: 'manual' }); ok(dl.status === 302 && /releases\/latest/.test(dl.headers.get('location')), '/letoltes redirects to the latest release');

  console.log('agent register');
  const a = agent('abc234'); await sleep(300);
  ok(/^\d{9}$/.test(a.id || ''), 'agent got 9-digit id ' + a.id);

  const t = client('/tech', { Origin: BASE, Cookie: COOKIE }); await t.ready;
  ok((await t.next()).t === 'auth-ok', 'tech socket with session accepted');

  console.log('connect');
  t.j({ t: 'connect', id: '999999999', password: 'x' });
  let m = await t.next(); ok(m.t === 'connect-fail' && m.reason === 'offline', 'unknown id -> offline');
  t.j({ t: 'connect', id: a.id, password: 'wrong1' });
  m = await t.next(); ok(m.t === 'connect-fail' && m.reason === 'password', 'wrong password rejected by agent');
  t.j({ t: 'connect', id: a.id.replace(/(\d{3})/g, '$1 '), password: 'abc234' });
  m = await t.next(); ok(m.t === 'connected' && m.id === a.id, 'right password -> connected (spaces in id ok)');
  m = await t.next(); ok(m && m.T === 'info' && m.Catalog[0].Id === 'Google.Chrome', 'agent info forwarded to tech');

  console.log('whitelist');
  t.j({ t: 'install', ids: ['Google.Chrome', 5, 'x'.repeat(500)], extra: 'rm -rf' });
  t.j({ t: 'evil', cmd: 'format c:' });
  t.j({ t: 'tech-join', password: 'zzz' });
  await sleep(300);
  ok(a.cmds.length === 1 && a.cmds[0].t === 'install', 'only whitelisted command forwarded');
  ok(a.cmds[0] && !('extra' in a.cmds[0]) && a.cmds[0].ids.length === 2 && a.cmds[0].ids[1].length === 120, 'command sanitised (no extra fields, strings only, length cap)');
  t.j({ t: 'health', script: 'Get-Process' });
  await sleep(300);
  ok(a.cmds.length === 2 && a.cmds[1].t === 'health' && Object.keys(a.cmds[1]).length === 1, 'health report request forwarded without extra fields');
  a.j({ T: 'health', Report: { Items: [{ Section: 'Rendszer', Name: 'Windows', Value: 'Windows 11', Level: 'ok' }] } });
  m = await t.next(); ok(m && m.T === 'health' && m.Report.Items[0].Level === 'ok', 'health report forwarded to tech');
  t.j({ t: 'drivers' });
  t.j({ t: 'driverinstall', ids: ['wu:0', 'dell:1', 7], cmd: 'x' });
  await sleep(300);
  ok(a.cmds.length === 4 && a.cmds[2].t === 'drivers' && a.cmds[3].t === 'driverinstall', 'driver scan + install forwarded');
  ok(a.cmds[3] && a.cmds[3].ids.length === 2 && !('cmd' in a.cmds[3]), 'driverinstall sanitised');

  console.log('second tech');
  const t2 = client('/tech', { Origin: BASE, Cookie: COOKIE }); await t2.ready; await t2.next();
  t2.j({ t: 'connect', id: a.id, password: 'abc234' });
  m = await t2.next(); ok(m.t === 'connect-fail' && m.reason === 'busy', 'second technician refused (busy)');

  console.log('disconnect / resume');
  t.j({ t: 'disconnect' }); ok((await t.next()).t === 'disconnected', 'tech disconnect acknowledged'); await sleep(300);
  ok(a.cmds.some((c) => c.t === 'tech-left'), 'agent told tech left');
  t.j({ t: 'connect', id: a.id, password: 'abc234' }); ok((await t.next()).t === 'connected', 'reconnect after disconnect'); await t.next();
  const id = a.id, resume = a.resume;
  a.close(); m = await t.next(); ok(m && m.t === 'agent-left', 'tech told agent left');
  const a2 = agent('abc234', id, resume); await sleep(300);
  ok(a2.id === id, 'agent resumed same id within grace');
  const a3 = agent('q', id, 'bad-resume'); await sleep(300);
  ok(a3.id && a3.id !== id, 'bad resume token gets a new id');

  if (process.env.SUPPORT_BOT_TOKEN) {
    console.log('ai assistant (bot token)');
    const bad = client('/tech', { Authorization: 'Bearer ' + 'x'.repeat(40) }); await bad.closedP; ok(bad.readyState === 3, 'wrong bot token refused');
    const bot = client('/tech', { Authorization: 'Bearer ' + process.env.SUPPORT_BOT_TOKEN }); await bot.ready;
    m = await bot.next(); ok(m && m.t === 'auth-ok' && m.user === 'ai-asszisztens', 'bot token accepted without cookie/origin');
    const ab = agent('bot234'); await sleep(300);
    let joinBy = null; ab.on('message', (d) => { const x = JSON.parse(d); if (x.t === 'tech-join') joinBy = x.by; });
    bot.j({ t: 'connect', id: ab.id, password: 'bot234' });
    m = await bot.next(); ok(m && m.t === 'connected', 'bot connected to agent');
    ok(joinBy === 'ai', 'agent told the technician is the AI assistant');
    bot.close(); ab.close();
  }

  console.log('rate limit');
  let locked = false;
  for (let i = 0; i < 12; i++) { const r = await login('nobody' + (i % 2), 'x' + i); if (r.status === 429) locked = true; }
  ok(locked, 'login brute force locked out');
  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})();
