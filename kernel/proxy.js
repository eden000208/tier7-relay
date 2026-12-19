'use strict';
/**
 * HdtTier7-Fix 内核 v2  —— drop-in 替换 <工具目录>\kernel\proxy.js
 * ---------------------------------------------------------------------------
 * 启动契约与原版完全一致（外壳 HdtTier7.exe 会这样拉起我们）：
 *     node proxy2.js <port> <pfx路径> <pfx口令>
 *
 * 与原版相比做了什么：
 *   1) 【额度】playertrials / quicktrials 全部本地应答，"额度"永远充足；
 *   2) 【令牌】POST 时现场找真站要一个**真实签发的 JWT**（伪造 Steam64 身份），
 *      拿不到就复用上一个仍有 5 分钟以上寿命的令牌，绝不给 HDT 断供；
 *   3) 【数据】所有带 X-Trial-Token 的数据面请求都改成"缓存优先"：
 *      有缓存立刻回（0ms），后台偷偷刷新；没缓存才打真站；
 *      真站 429/5xx/连不上 → 回缓存；缓存也没有才回一个空壳（不让 HDT 抛异常）；
 *   4) 【合并】hero_pick 这类按英雄过滤的响应，会把历史上所有成功响应的
 *      data[] 按 hero_dbf_id 取并集后再回，避免"这一局没缓存的英雄不显示"；
 *   5) 【出口】直连失败时自动降级为"借道本机其它 CONNECT 代理 + IP 字面量盲隧道"
 *      （绕过本机对新 TLS 握手的阻断，也不会被那个代理的业务逻辑污染）；
 *   6) 【缓存键】保留 query（原版把 query 丢掉，导致不同 MMR 分档互相污染）。
 *
 * 管理口：http://127.0.0.1:<port+1>/status  /cache  /prewarm  /tail  /refresh
 * 环境变量：
 *   HDT7_EGRESS_PROXY=127.0.0.1:28317   直连失败时借道的代理（IP 字面量 CONNECT）
 *   HDT7_CACHE_TTL_MS=21600000          缓存视为"新鲜"的时长（默认 6h）
 *   HDT7_NO_PREWARM=1                   关掉后台预热
 */

const http = require('http');
const https = require('https');
const net = require('net');
const tls = require('tls');
const fs = require('fs');
const path = require('path');
const dns = require('dns');
const crypto = require('crypto');

const PORT = Number(process.argv[2]) || 28317;
const PFX_PATH = process.argv[3];
const PFX_PASS = process.argv[4] || '';
const ADMIN_PORT = PORT + 1;
const DIR = __dirname;
const LOG_PATH = path.join(DIR, 'kernel2.log');
const CACHE_PATH = path.join(DIR, 'cache2.json');
const HERO_STATS_PATH = path.join(DIR, 'herostats.json');
const STATE_PATH = path.join(DIR, 'state2.json');

const MITM_HOSTS = ['hsreplay.net', 'www.hsreplay.net', 'api.hsreplay.net'];
const UA = 'HDTPortable/1.62.0.0 (Windows 10 19045)';
const EGRESS_PROXY = process.env.HDT7_EGRESS_PROXY || '127.0.0.1:28317';
const CACHE_TTL_MS = Number(process.env.HDT7_CACHE_TTL_MS || 6 * 3600 * 1000);
const NO_PREWARM = process.env.HDT7_NO_PREWARM === '1';

const IDENTITY_BASE = 76561197960265728n;
const IDENTITY_SPAN = 1000000000n;

/* ------------------------------------------------------------------ 日志 */
function log(kind, msg) {
  const line = new Date().toISOString() + ' [' + kind + '] ' + msg;
  try { fs.appendFileSync(LOG_PATH, line + '\n'); } catch { }
  if (process.env.HDT7_VERBOSE === '1') console.log(line);
}
const nowMs = () => Date.now();
const now = () => Math.floor(Date.now() / 1000);

/* 本版本的战棋英雄 dbfId 全表（由 HearthDb 卡牌库导出，见同目录 heroes.json） */
let HERO_LIST = [];
try {
  const hj = JSON.parse(fs.readFileSync(path.join(DIR, 'heroes.json'), 'utf8'));
  HERO_LIST = (hj.heroes || []).map(Number).filter(n => n > 0);
  log('boot', `英雄表载入 ${HERO_LIST.length} 个 dbfId`);
} catch (e) {
  log('warn', 'heroes.json 缺失，英雄预热降级为单次探测');
}

/* ------------------------------------------------------------------ 状态 */
const state = {
  tokens: {},        // feature -> {jwt, exp, identity, at}
  identUsed: {},     // key -> 次数
  throttleUntil: 0,  // 数据面被限流到什么时候（ms）
  stats: { activations: 0, mint_fail: 0, requests: 0, cache_hit: 0, cache_stale: 0, cache_miss: 0, upstream_ok: 0, upstream_err: 0, empty: 0 },
};
try { Object.assign(state, JSON.parse(fs.readFileSync(STATE_PATH, 'utf8'))); } catch { }
function saveState() {
  try { fs.writeFileSync(STATE_PATH, JSON.stringify({ stats: state.stats, throttleUntil: state.throttleUntil }, null, 2)); } catch { }
}

/* ------------------------------------------------------------------ 缓存 */
// key = METHOD + ' ' + path(含query) + ' ' + sha1(body)
const cache = new Map();     // key -> { at, path, method, body, status, bodyText }
try {
  const raw = JSON.parse(fs.readFileSync(CACHE_PATH, 'utf8'));
  for (const [k, v] of Object.entries(raw.entries || {})) cache.set(k, v);
  log('boot', `缓存载入 ${cache.size} 条`);
} catch { }

/* ---- 英雄统计库：dbfId -> 单行统计（跨请求累积，与"哪一局"无关） ---- */
let heroStats = {};
try {
  const raw = JSON.parse(fs.readFileSync(HERO_STATS_PATH, 'utf8'));
  heroStats = raw.rows || {};
  log('boot', `英雄统计载入 ${Object.keys(heroStats).length} 个`);
} catch { }
let heroStatsDirty = false;
function saveHeroStats() {
  if (!heroStatsDirty) return;
  heroStatsDirty = false;
  try { fs.writeFileSync(HERO_STATS_PATH, JSON.stringify({ at: nowMs(), rows: heroStats })); } catch { }
}
function ingestHeroRows(jsonText) {
  let j = null; try { j = JSON.parse(jsonText); } catch { return 0; }
  if (!j || !Array.isArray(j.data)) return 0;
  let n = 0;
  for (const row of j.data) {
    if (row && row.hero_dbf_id != null) { heroStats[row.hero_dbf_id] = Object.assign({ __at: nowMs() }, row); n++; }
  }
  if (n) { heroStatsDirty = true; saveHeroStats(); }
  return n;
}
let cacheDirty = false;
function saveCache() {
  if (!cacheDirty) return;
  cacheDirty = false;
  try {
    const entries = {};
    for (const [k, v] of cache) entries[k] = v;
    fs.writeFileSync(CACHE_PATH, JSON.stringify({ at: nowMs(), entries }));
  } catch (e) { log('warn', '缓存落盘失败 ' + e.message); }
}
setInterval(saveCache, 15000).unref();

const sha1 = s => crypto.createHash('sha1').update(s || '').digest('hex').slice(0, 16);
const keyOf = (m, p, b) => `${m} ${p} ${sha1(b)}`;
const pathOnly = p => p.split('?')[0];

/** 端点族：同一类的响应可以互相合并 / 兜底 */
function familyOf(p) {
  const x = pathOnly(p);
  if (/\/battlegrounds\/hero_pick\/$/.test(x) || /\/battlegrounds\/duos\/hero_pick\/$/.test(x)) return 'hero_pick';
  if (/\/battlegrounds\/first_place_comps\/$/.test(x)) return 'first_place_comps';
  if (/\/battlegrounds\/comp_guides\/tier7\/$/.test(x)) return 'comp_guides';
  if (/\/battlegrounds\/trinket_pick\/$/.test(x)) return 'trinket_pick';
  if (/\/battlegrounds\/quest_pick\/$/.test(x)) return 'quest_pick';
  if (/\/battlegrounds\/tavern_pool\/observations\/$/.test(x)) return 'tavern_pool';
  return null;
}

/* ------------------------------------------------------------------ 出口 */
const ipCache = new Map();
function resolveIps(host) {
  return new Promise(resolve => {
    const c = ipCache.get(host);
    if (c && nowMs() - c.at < 5 * 60 * 1000) return resolve(c.ips);
    const done = ips => { if (ips.length) ipCache.set(host, { at: nowMs(), ips }); resolve(ips); };
    const r = new dns.Resolver();
    try { r.setServers(['223.5.5.5', '119.29.29.29', '1.1.1.1']); } catch { }
    r.resolve4(host, (err, a) => {
      if (!err && a && a.length) return done(a.filter(x => !x.startsWith('127.')));
      const r2 = new dns.Resolver();
      try { r2.setServers(['8.8.8.8', '9.9.9.9']); } catch { }
      r2.resolve4(host, (e2, a2) => done(!e2 && a2 ? a2 : []));
    });
  });
}

/** 直连：host 用 IP，但 SNI/Host 头用真域名，证书正常校验 */
function fetchDirect(host, method, p, headers, body, agent) {
  return new Promise(async (resolve, reject) => {
    const ips = (await resolveIps(host)).slice(0, 2);   // 最多试 2 个 IP，避免被墙时长时间卡住
    if (!ips.length) return reject(new Error('DNS 无 A 记录'));
    let lastErr = null;
    for (const ip of ips) {
      try {
        const r = await new Promise((res2, rej2) => {
          const req = https.request({
            host: ip, port: 443, servername: host, method, path: p,
            headers: Object.assign({}, headers, { host }), agent,
            rejectUnauthorized: true, timeout: 4500,
          }, resp => {
            const c = []; resp.on('data', x => c.push(x));
            resp.on('end', () => res2({ status: resp.statusCode, headers: resp.headers, body: Buffer.concat(c) }));
          });
          req.on('timeout', () => req.destroy(new Error('upstream timeout')));
          req.on('error', rej2);
          if (body && body.length) req.write(body);
          req.end();
        });
        return resolve(r);
      } catch (e) { lastErr = e; }
    }
    reject(lastErr || new Error('all ips failed'));
  });
}

/* ---- 借道：CONNECT(IP:port) 盲隧道 + 自建 TLS ---- */
function tunnelSocket(proxyHost, proxyPort, ip, port) {
  return new Promise((resolve, reject) => {
    const sock = net.connect(proxyPort, proxyHost, () => {
      sock.write(`CONNECT ${ip}:${port} HTTP/1.1\r\nHost: ${ip}:${port}\r\n\r\n`);
    });
    let buf = Buffer.alloc(0);
    const onData = c => {
      buf = Buffer.concat([buf, c]);
      const i = buf.indexOf('\r\n\r\n');
      if (i < 0) return;
      const head = buf.slice(0, i).toString();
      if (!/^HTTP\/1\.[01] 200/.test(head)) { sock.destroy(); return reject(new Error('CONNECT 失败: ' + head.split('\r\n')[0])); }
      sock.removeListener('data', onData);
      const rest = buf.slice(i + 4);
      if (rest.length) sock.unshift(rest);
      resolve(sock);
    };
    sock.on('data', onData);
    sock.on('error', reject);
    setTimeout(() => { sock.destroy(); reject(new Error('CONNECT 超时')); }, 5000);
  });
}

function tlsOverSocket(sock, host) {
  return new Promise((resolve, reject) => {
    const t = tls.connect({ socket: sock, servername: host, rejectUnauthorized: true }, () => resolve(t));
    t.on('error', reject);
    setTimeout(() => { try { t.destroy(); } catch { } reject(new Error('TLS 超时')); }, 18000);
  });
}

function fetchViaTunnel(host, method, p, headers, body) {
  return new Promise(async (resolve, reject) => {
    const [ph, pp] = EGRESS_PROXY.split(':');
    const proxyPort = Number(pp) || 28317;
    const ips = await resolveIps(host);
    if (!ips.length) return reject(new Error('DNS 无 A 记录'));
    let lastErr = null;
    for (const ip of ips) {
      try {
        const raw = await tunnelSocket(ph, proxyPort, ip, 443);
        const t = await tlsOverSocket(raw, host);
        const r = await new Promise((res2, rej2) => {
          const h = Object.assign({}, headers, { host, connection: 'close' });
          const req = https.request({ host, method, path: p, headers: h, createConnection: () => t, agent: false }, resp => {
            const c = []; resp.on('data', x => c.push(x));
            resp.on('end', () => res2({ status: resp.statusCode, headers: resp.headers, body: Buffer.concat(c) }));
          });
          req.on('error', e => { try { t.destroy(); } catch { } rej2(e); });
          if (body && body.length) req.write(body);
          req.end();
        });
        try { t.destroy(); } catch { }
        return resolve(r);
      } catch (e) { lastErr = e; }
    }
    reject(lastErr || new Error('tunnel all failed'));
  });
}

const keepAliveAgent = new https.Agent({ keepAlive: true, maxSockets: 8, timeout: 30000 });

/* ---------------- 多出口池 ----------------
 * 真站的数据面配额是「按出口 IP」的（实测：直连 IP 一批 ~10 次，Clash 出口是另一份全新配额）。
 * 所以这里维护一个出口列表，某个出口被 429/403 就冷却它、换下一个出口重试 —— 这就是"绕过限流"的正解。
 *
 * 默认：直连 + 本机 Clash/Verge 混合口 7897（可用环境变量覆盖）
 *   HDT7_EGRESSES="direct,7897,1080"   （数字=本机 HTTP 代理端口）
 */
const EGRESSES = (process.env.HDT7_EGRESSES || 'direct,7897')
  .split(',').map(s => s.trim()).filter(Boolean)
  .map(s => s === 'direct' ? { id: 'direct' } : { id: 'proxy:' + s, port: Number(s) })
  .filter(e => e.id === 'direct' || (e.port > 0));

const egressCool = {};      // id -> 冷却到期 ms
const egressStats = {};     // id -> {ok, fail}
for (const e of EGRESSES) { egressCool[e.id] = 0; egressStats[e.id] = { ok: 0, fail: 0 }; }
function egressReady(e) { return (egressCool[e.id] || 0) <= nowMs(); }
function egressOrder() {
  const ready = EGRESSES.filter(egressReady);
  const cooling = EGRESSES.filter(e => !egressReady(e)).sort((a, b) => egressCool[a.id] - egressCool[b.id]);
  // 上次成功的出口优先，减少无谓的失败重试（这是卡顿的主要来源）
  const pref = state.preferEgress;
  ready.sort((a, b) => (b.id === pref ? 1 : 0) - (a.id === pref ? 1 : 0));
  return ready.concat(cooling);
}

/* ---------------- 事件环形缓冲（给看板用） ---------------- */
const events = [];
function pushEvent(o) {
  o.t = Date.now();
  events.push(o);
  if (events.length > 120) events.shift();
}
let lastHdtRequestAt = 0;
let lastHdtConnectAt = 0;

/* HDT 进程是否在跑（每 15 秒最多查一次，避免频繁起进程） */
const { execFile } = require('child_process');
let hdtProc = { at: 0, running: false };
function hdtRunning() {
  const t = Date.now();
  if (t - hdtProc.at < 15000) return Promise.resolve(hdtProc.running);
  return new Promise(resolve => {
    execFile('tasklist.exe', ['/FI', 'IMAGENAME eq HearthstoneDeckTracker.exe', '/NH'], { timeout: 4000, windowsHide: true },
      (err, stdout) => {
        // 注意：tasklist 输出会把映像名截断成 "HearthstoneDeckTracker.ex"，所以不能匹配 ".exe"
        const running = !err && /HearthstoneDeckTracker/i.test(stdout || '');
        hdtProc = { at: Date.now(), running };
        resolve(running);
      });
  });
}

/* ---------------- Clash 节点轮换（换节点 = 换出口 IP = 换一份新配额） ----------------
 * 依赖 Clash Verge 的外部控制：默认 http://127.0.0.1:9097
 *   HDT7_CLASH_API=http://127.0.0.1:9097
 *   HDT7_CLASH_SECRET=xxxx
 *   HDT7_CLASH_GROUP=节点选择      （Selector 组名，留空则自动挑节点最多的那个）
 */
/* 外壳拉起的 node 拿不到我们的环境变量，所以支持从 kernel\clash.json 读配置：
   { "api": "http://127.0.0.1:9097", "secret": "xxxx", "group": "节点选择" } */
let clashCfg = {};
try { clashCfg = JSON.parse(fs.readFileSync(path.join(DIR, 'clash.json'), 'utf8')); } catch { }
let CLASH_API = process.env.HDT7_CLASH_API || clashCfg.api || 'http://127.0.0.1:9097';
let CLASH_SECRET = process.env.HDT7_CLASH_SECRET || clashCfg.secret || '';
let clashGroup = process.env.HDT7_CLASH_GROUP || clashCfg.group || '';
let clashNodes = [];       // 可轮换的节点名
let clashIdx = 0;
let clashEnabled = false;
let clashRotations = 0;
let clashLastRotateAt = 0;
let clashNode = '';
let clashReachable = false;
let clashLastErr = '';

function clashFetch(pathname, method, payload) {
  return new Promise((resolve, reject) => {
    const u = new URL(CLASH_API + pathname);
    const data = payload ? Buffer.from(JSON.stringify(payload)) : null;
    const req = http.request({
      host: u.hostname, port: u.port || 9097, path: u.pathname + (u.search || ''), method: method || 'GET',
      headers: Object.assign({ 'content-type': 'application/json' }, CLASH_SECRET ? { authorization: 'Bearer ' + CLASH_SECRET } : {},
        data ? { 'content-length': data.length } : {}),
      timeout: 6000,
    }, res => {
      const c = []; res.on('data', d => c.push(d));
      res.on('end', () => resolve({ status: res.statusCode, body: Buffer.concat(c).toString('utf8') }));
    });
    req.on('timeout', () => req.destroy(new Error('clash timeout')));
    req.on('error', reject);
    if (data) req.write(data);
    req.end();
  });
}

/** 从 Clash Verge 的运行时配置里读控制口地址与密钥（Clash 升级/改设置后自动适配） */
function detectClashFromVerge() {
  const base = process.env.APPDATA || '';
  const cands = [
    path.join(base, 'io.github.clash-verge-rev.clash-verge-rev', 'clash-verge.yaml'),
    path.join(base, 'io.github.clash-verge-rev.clash-verge-rev', 'config.yaml'),
  ];
  for (const f of cands) {
    try {
      if (!fs.existsSync(f)) continue;
      const t = fs.readFileSync(f, 'utf8');
      const ctl = /external-controller:\s*([^\s#]+)/.exec(t);
      const sec = /^secret:\s*['"]?([^'"\s#]+)/m.exec(t);
      if (!ctl && !sec) continue;
      return {
        api: ctl ? ('http://' + ctl[1].replace(/^https?:\/\//, '')) : null,
        secret: sec ? sec[1] : '',
        file: f,
      };
    } catch { }
  }
  return null;
}

async function clashInit() {
  try {
    let r = await clashFetch('/proxies');
    // Clash 升级/换配置后密钥可能变：401 时自动从 Verge 的运行时配置里重新读取并自我修复
    if (r.status === 401 || r.status === 403) {
      const det = detectClashFromVerge();
      if (det && (det.api !== CLASH_API || det.secret !== CLASH_SECRET)) {
        if (det.api) CLASH_API = det.api;
        if (det.secret) CLASH_SECRET = det.secret;
        log('clash', `检测到新的控制口配置（${det.file}），自动更新`);
        try {
          fs.writeFileSync(path.join(DIR, 'clash.json'),
            JSON.stringify({ api: CLASH_API, secret: CLASH_SECRET, group: clashGroup || '' }),
            { encoding: 'utf8' });
        } catch { }
        r = await clashFetch('/proxies');
      }
    }
    if (r.status !== 200) { clashReachable = false; clashLastErr = 'HTTP ' + r.status; log('clash', `控制口不可用 ${r.status}`); return false; }
    clashReachable = true; clashLastErr = '';
    const proxies = JSON.parse(r.body).proxies || {};
    if (!clashGroup) {
      // 自动挑：Selector 类型、可选项里节点最多的那个（排除 GLOBAL）
      let best = null, bestN = 0;
      for (const [name, v] of Object.entries(proxies)) {
        if (v.type !== 'Selector' || name === 'GLOBAL' || !Array.isArray(v.all)) continue;
        const n = v.all.filter(x => proxies[x] && !/DIRECT|REJECT|COMPATIBLE/i.test(x) && !/流量|到期|重置/.test(x)).length;
        if (n > bestN) { best = name; bestN = n; }
      }
      clashGroup = best;
    }
    if (!clashGroup || !proxies[clashGroup]) { log('clash', '没找到可用的 Selector 组'); return false; }
    clashNodes = (proxies[clashGroup].all || []).filter(x => proxies[x] && !/DIRECT|REJECT|COMPATIBLE/i.test(x) && !/流量|到期|重置/.test(x));
    clashIdx = Math.max(0, clashNodes.indexOf(proxies[clashGroup].now));
    clashNode = proxies[clashGroup].now;
    clashEnabled = clashNodes.length > 0;
    log('clash', `节点轮换就绪 group=${clashGroup} 节点=${clashNodes.length} 当前=${proxies[clashGroup].now}`);
    return clashEnabled;
  } catch (e) { log('clash', '初始化失败：' + e.message); return false; }
}

async function clashRotate() {
  if (!clashEnabled) return false;
  for (let i = 0; i < clashNodes.length; i++) {
    clashIdx = (clashIdx + 1) % clashNodes.length;
    const name = clashNodes[clashIdx];
    try {
      const r = await clashFetch('/proxies/' + encodeURIComponent(clashGroup), 'PUT', { name });
      if (r.status >= 200 && r.status < 300) {
        clashRotations++;
        clashLastRotateAt = Date.now();
        clashNode = name;
        log('clash', `已切节点 -> ${name}`);
        pushEvent({ kind: 'rotate', note: '切换节点', to: name });
        await new Promise(s => setTimeout(s, 250));
        return true;
      }
    } catch (e) { log('clash', `切节点失败 ${name}: ${e.message}`); }
  }
  return false;
}

/** 经本机 HTTP 代理（CONNECT）出网：证书按真站校验证书链 */
function fetchViaProxy(proxyPort, host, method, p, headers, body) {
  return new Promise((resolve, reject) => {
    const creq = http.request({ host: '127.0.0.1', port: proxyPort, method: 'CONNECT', path: `${host}:443` });
    creq.on('connect', (res, socket) => {
      if (res.statusCode !== 200) { try { socket.destroy(); } catch { } return reject(new Error('proxy CONNECT ' + res.statusCode)); }
      const t = tls.connect({ socket, servername: host, rejectUnauthorized: true }, () => {
        const h = Object.assign({}, headers, { host, connection: 'close' });
        const req = https.request({ host, method, path: p, headers: h, createConnection: () => t, agent: false, timeout: 8000 }, r => {
          const c = []; r.on('data', x => c.push(x));
          r.on('end', () => { try { t.destroy(); } catch { } resolve({ status: r.statusCode, headers: r.headers, body: Buffer.concat(c) }); });
        });
        req.on('timeout', () => req.destroy(new Error('timeout')));
        req.on('error', e => { try { t.destroy(); } catch { } reject(e); });
        if (body && body.length) req.write(body);
        req.end();
      });
      t.on('error', e => reject(e));
    });
    creq.on('error', reject);
    creq.setTimeout(12000, () => creq.destroy(new Error('CONNECT timeout')));
    creq.end();
  });
}

/** 统一上游调用：直连 → 借道 → 报错。绝不发 accept-encoding，保证拿到明文 JSON */
async function upstreamVia(egress, host, method, p, headers, body) {
  const h = Object.assign({}, headers);
  delete h['accept-encoding'];
  delete h.connection;
  delete h['content-length'];
  h['accept-encoding'] = 'identity';
  // 真站前面是 Cloudflare：UA 不像客户端就被 403（curl/node 默认 UA 必被拦）
  if (!h['user-agent'] || /^(curl|node|python|powershell)/i.test(h['user-agent'])) h['user-agent'] = UA;
  if (body && body.length) h['content-length'] = String(body.length);
  if (egress.id === 'direct') return fetchDirect(host, method, p, h, body, keepAliveAgent);
  return fetchViaProxy(egress.port, host, method, p, h, body);
}

/**
 * 统一上游调用：
 *   - 指定 egress 时只用它；
 *   - 否则按出口池顺序试（先可用出口，再冷却最久的），全部失败才抛错。
 */
async function upstream(host, method, p, headers, body, egress) {
  const list = egress ? [egress] : egressOrder();
  let lastErr = null;
  for (const e of list) {
    try {
      const r = await upstreamVia(e, host, method, p, headers, body);
      egressStats[e.id].ok++;
      state.stats.upstream_ok++;
      state.preferEgress = e.id;
      return r;
    } catch (err) {
      egressStats[e.id].fail++;
      lastErr = err;
      log('egress', `出口 ${e.id} 失败：${err.message}`);
    }
  }
  state.stats.upstream_err++;
  throw lastErr || new Error('all egress failed');
}

/* ------------------------------------------------------------------ 令牌 */
function decodeExp(jwt) {
  try {
    const p = jwt.split('.')[1].replace(/-/g, '+').replace(/_/g, '/');
    return Number(JSON.parse(Buffer.from(p, 'base64').toString('utf8')).exp) || (now() + 3600);
  } catch { return now() + 3600; }
}
const alive = (t, slack = 300) => !!t && t.exp - now() > slack;

function newIdentity() {
  const hi = (IDENTITY_BASE + BigInt(crypto.randomInt(0, Number(IDENTITY_SPAN)))).toString();
  const lo = String(crypto.randomInt(1, 2000000000));
  return { hi, lo };
}

let mintInFlight = null;
async function mintToken(feature) {
  if (mintInFlight) return mintInFlight;
  mintInFlight = (async () => {
    for (let attempt = 0; attempt < 3; attempt++) {
      const id = newIdentity();
      const q = `/api/v1/playertrials/${encodeURIComponent(feature)}/?account_hi=${id.hi}&account_lo=${id.lo}`;
      let up;
      try {
        up = await upstream('hsreplay.net', 'POST', q,
          { accept: 'application/json', 'user-agent': UA, 'content-type': 'text/plain' }, Buffer.alloc(0));
      } catch (e) {
        log('token', `领取失败(网络) ${e.message}`);
        await new Promise(r => setTimeout(r, 600));
        continue;
      }
      if (up.status === 200 || up.status === 201) {
        let j = null; try { j = JSON.parse(up.body.toString('utf8')); } catch { }
        if (j && j.token) {
          state.tokens[feature] = { jwt: j.token, exp: decodeExp(j.token), identity: `${id.hi}:${id.lo}`, at: now() };
          state.stats.activations++;
          state.identUsed[feature] = (state.identUsed[feature] | 0) + 1;
          saveState();
          log('token', `新令牌 ${feature} id=${id.hi}:${id.lo} exp=${new Date(state.tokens[feature].exp * 1000).toISOString()}`);
          return state.tokens[feature];
        }
        log('token', '响应无 token: ' + up.body.toString().slice(0, 120));
      } else if (up.status === 429) {
        const m = /(\d+)\s*second/.exec(up.body.toString());
        const wait = m ? Number(m[1]) : 60;
        log('token', `领取被限流 ${wait}s（沿用旧令牌）`);
        state.mintCoolUntil = nowMs() + Math.min(wait, 120) * 1000;
        break;
      } else {
        log('token', `领取 HTTP ${up.status}: ${up.body.toString().slice(0, 120)}`);
        await new Promise(r => setTimeout(r, 800));
      }
    }
    state.stats.mint_fail++;
    saveState();
    return null;
  })();
  try { return await mintInFlight; } finally { mintInFlight = null; }
}

async function tokenFor(feature) {
  const t = state.tokens[feature];
  if (alive(t, 300)) return t;
  if (state.mintCoolUntil && nowMs() < state.mintCoolUntil && t) return t; // 冷却中先用旧的
  const fresh = await mintToken(feature);
  return fresh || t || null;
}

/* ---- 数据面令牌：真站实测「一个令牌只能打 1 次数据请求，第 2 次就 429（retry-after≈966s）」，
        所以数据请求必须一个请求配一个尚未用过的令牌，用完立刻作废。 ---- */
let lastMintAt = 0;
const sleep = ms => new Promise(r => setTimeout(r, ms));

function pickUnusedToken(feature) {
  const t = state.tokens[feature];
  return (t && !t.used && alive(t, 120)) ? t : null;
}

async function tokenForData(feature) {
  const t = pickUnusedToken(feature);
  if (t) return t;
  // 领取端点自己也有节流（实测 4 次后 429，约 51s 恢复），这里做最小间隔 + 单飞
  const gap = nowMs() - lastMintAt;
  if (gap < 500) await sleep(500 - gap);
  lastMintAt = nowMs();
  const fresh = await mintWithRotation(feature);
  if (fresh) return fresh;
  // 领取被限流时：退而求其次，复用手上那个"已用过"的令牌（换个端点它往往仍然有效），
  // 实在没有才返回 null —— 绝不让 HDT 因为发不出请求而报错。
  const fb = state.tokens[feature];
  if (fb && alive(fb, 120)) { log('token', '领取被限流，复用手上令牌'); return fb; }
  return pickUnusedToken(feature) || null;
}

/** 领取被 429 时，换个 Clash 节点（新 IP = 新窗口）再领一次 */
async function mintWithRotation(feature) {
  const t = await mintToken(feature);
  if (t) return t;
  if (clashEnabled && await clashRotate()) {
    log('clash', '领取被限流 → 换节点重领');
    return mintToken(feature);
  }
  return null;
}

function markTokenUsed(t) {
  if (!t) return;
  t.used = true;
  for (const [f, v] of Object.entries(state.tokens)) { if (v === t) { state.tokens[f] = v; } }
}

/** 数据面请求带哪个 feature 的令牌 */
function featureFor(p) {
  if (/\/mulligan(_v2)?\//i.test(p)) return 'mulligan-guide-overlay';
  return 'tier7-overlay';
}

/* ------------------------------------------------------------------ 缓存读写 */
function cacheGet(key) { return cache.get(key) || null; }

function cacheSet(key, method, p, body, status, bodyBuf) {
  // 只缓存 2xx 且看起来是 JSON 的响应
  const txt = bodyBuf.toString('utf8');
  if (status !== 200) return;
  if (!/^\s*[[{]/.test(txt)) return;
  cache.set(key, { at: nowMs(), method, path: p, body: body ? body.toString('base64') : '', status, bodyText: txt });
  cacheDirty = true;
}

/** 同族兜底：找一条最近的可用响应（必要时把 hero_pick 的 data 并起来） */
function cacheFallback(family, p, reqBodyText) {
  if (!family) return null;
  let best = null;
  for (const v of cache.values()) {
    if (familyOf(v.path) !== family) continue;
    if (!best || v.at > best.at) best = v;
  }
  if (!best) return null;
  return best;
}

/** hero_pick：把历史上所有成功响应里出现过的英雄行合并起来 */
function mergedHeroRows() {
  const rows = new Map();
  for (const v of cache.values()) {
    if (familyOf(v.path) !== 'hero_pick') continue;
    if (v.status !== 200) continue;
    let j; try { j = JSON.parse(v.bodyText); } catch { continue; }
    if (!j || !Array.isArray(j.data)) continue;
    for (const row of j.data) {
      if (row && row.hero_dbf_id != null) {
        const prev = rows.get(row.hero_dbf_id);
        if (!prev || (v.at > (prev.__at || 0))) { rows.set(row.hero_dbf_id, Object.assign({ __at: v.at }, row)); }
      }
    }
  }
  if (!rows.size) return null;
  return Array.from(rows.values()).map(r => { const c = Object.assign({}, r); delete c.__at; return c; });
}

/** 按请求里的 hero_dbf_ids 组装响应：能凑齐就返回完整行，凑不齐返回已有的部分 */
function buildHeroPickResponse(fallbackText, reqBodyText) {
  let base = null;
  try { base = JSON.parse(fallbackText); } catch { }
  const toast = (base && base.toast) || { min_mmr: 6000, anomaly_adjusted: false, parameters: {} };
  let want = null;
  try {
    const req = reqBodyText ? JSON.parse(reqBodyText) : null;
    if (req && Array.isArray(req.hero_dbf_ids) && req.hero_dbf_ids.length) want = req.hero_dbf_ids;
  } catch { }

  const strip = r => { const c = Object.assign({}, r); delete c.__at; return c; };
  if (want) {
    const rows = want.map(id => heroStats[id]).filter(Boolean).map(strip);
    return { data: rows, toast, hero_pick_ref: (base && base.hero_pick_ref) || null, complete: rows.length === want.length };
  }
  // 没有指名英雄：把库里所有英雄都给出去
  const rows = Object.keys(heroStats).map(k => strip(heroStats[k]));
  return { data: rows, toast, hero_pick_ref: (base && base.hero_pick_ref) || null, complete: false };
}

/* 空壳：让 HDT 不报错、只是没数字 */
function emptyFor(p) {
  const f = familyOf(p);
  if (f === 'hero_pick') return '{"data":[],"toast":{"min_mmr":6000,"anomaly_adjusted":false,"parameters":{}},"hero_pick_ref":null}';
  if (f === 'first_place_comps') return '{"data":{"first_place_comps_lobby_races":[]}}';
  if (f === 'comp_guides') return '[]';
  if (f === 'trinket_pick' || f === 'quest_pick') return '{"data":[]}';
  return '{}';
}

/* ------------------------------------------------------------------ 本地额度应答 */
function trialPayload(feature) {
  return JSON.stringify({
    trials_remaining: 9,
    max_recurring_trials: 9,
    hours_til_next_reset: 24,
    feature,
  });
}

/* ------------------------------------------------------------------ 请求处理 */
/**
 * 账号接口改写：让 HDT 认为当前账号是 Tier7 会员。
 * 依据（HDT 反编译 Tier7Trial.GetAccess）：
 *   if (HSReplayNetOAuth.AccountData?.IsTier7 ?? false) return Tier7Access.Subscription;
 * 走订阅直通后，饰品/任务这些局内请求不再受"试用令牌 + 同局 GameID + STEP<=4"限制。
 * 真站数据仍然由我们注入试用令牌取得，所以免费账号也能显示。
 */
function patchAccountText(url, text) {
  if (!/\/api\/v1\/account\/?(\?|$)/.test(url)) return text;
  try {
    const o = JSON.parse(text);
    if (o && typeof o === 'object') {
      o.is_tier7 = true;
      o.is_premium = true;
      return JSON.stringify(o);
    }
  } catch { }
  return text;
}

function json(res, code, obj) {
  const b = Buffer.from(typeof obj === 'string' ? obj : JSON.stringify(obj));
  res.writeHead(code, { 'content-type': 'application/json; charset=utf-8', 'content-length': b.length, 'cache-control': 'no-store' });
  res.end(b);
}
function jsonText(res, code, text) {
  const b = Buffer.from(text);
  res.writeHead(code, { 'content-type': 'application/json; charset=utf-8', 'content-length': b.length, 'cache-control': 'no-store' });
  res.end(b);
}

async function handle(req, res) {
  const host = (req.headers.host || 'hsreplay.net').split(':')[0].toLowerCase();
  const url = req.url || '/';
  state.stats.requests++;
  lastHdtRequestAt = nowMs();
  // 请求耗时与结果记入事件流（看板用）
  const t0 = nowMs();
  let logged = false;
  const rawEnd = res.end.bind(res);
  res.end = function (chunk, ...rest) {
    if (!logged) {
      logged = true;
      const p = url.split('?')[0];
      if (/^\/api\/v1\/battlegrounds\/(hero_pick|duos\/hero_pick|first_place_comps|trinket_pick|quest_pick)/.test(p) || /comp_guides/.test(p)) {
        pushEvent({
          kind: 'request', path: p, status: res.statusCode, ms: nowMs() - t0,
          egress: state.lastEgress || '-', live: state.lastLive !== false,
          note: state.lastLive === false ? '旧数据/空壳' : '实时',
        });
      }
    }
    return rawEnd(chunk, ...rest);
  };

  /* ---- 1. 额度端点：纯本地 ---- */
  let m = url.match(/^\/api\/v1\/(playertrials|quicktrials|arena\/trials)\/?([^/?]*)/);
  if (m && (m[1] !== 'quicktrials' || true)) {
    const kind = m[1];
    const feature = decodeURIComponent(m[2] || '') || 'tier7-overlay';
    if (kind === 'quicktrials') {
      // OAuth 旧通道：GET 查额度 / POST 激活（DTD: {msg}）
      if (req.method === 'POST') { log('quota', 'POST quicktrials -> ok'); return json(res, 200, { msg: 'ok' }); }
      const t = await tokenFor('tier7-overlay').catch(() => null);
      log('quota', 'GET quicktrials -> 本地额度');
      return json(res, 200, { trials_remaining: 9, max_recurring_trials: 9, hours_til_next_reset: 24, token: t ? t.jwt : undefined });
    }
    if (req.method === 'POST') {
      const t = await tokenFor(feature);
      if (!t) { log('quota', `POST ${kind}/${feature} 无可用令牌`); return json(res, 502, { detail: 'kernel2: no token' }); }
      log('quota', `POST ${kind}/${feature} -> 真站令牌`);
      return jsonText(res, 200, JSON.stringify({
        trials_remaining: 9, max_recurring_trials: 9, hours_til_next_reset: 24, token: t.jwt,
      }));
    }
    log('quota', `GET ${kind}/${feature} -> 本地额度`);
    return jsonText(res, 200, trialPayload(feature));
  }

  /* ---- 2. 其它请求：读 body ---- */
  const chunks = [];
  req.on('data', c => chunks.push(c));
  await new Promise(r => req.on('end', r));
  const body = Buffer.concat(chunks);

  const headers = Object.assign({}, req.headers);
  delete headers.host;
  delete headers.connection;
  delete headers['proxy-connection'];
  delete headers['accept-encoding'];

  const family = familyOf(url);
  const needToken = !!headers['x-trial-token'] || !!family;
  const feature = featureFor(url);
  let usedTok = null;

const key = keyOf(req.method, url, body);
  const cached = cacheGet(key);

  /* 这些端点吃真站的"每 IP 配额"，必须实时打，绝不能用旧缓存冒充当场的种族/分数/畸变 */
  const LIVE_ONLY = { hero_pick: 1, first_place_comps: 1, trinket_pick: 1, quest_pick: 1 };

  /* ---- 3. 缓存新鲜：直接回 ---- */
  if (cached && !LIVE_ONLY[family] && nowMs() - cached.at < CACHE_TTL_MS) {
    state.stats.cache_hit++;
    state.lastEgress = 'cache'; state.lastLive = false;
    log('cache', `${req.method} ${url.slice(0, 70)} -> HIT(${Math.round((nowMs() - cached.at) / 1000)}s)`);
    return jsonText(res, 200, patchAccountText(url, cached.bodyText));
  }

  /* ---- 3b. 同一局的重复请求（重掷/浮层刷新）用 45 秒的短备忘，其它一律实时打真站 ----
     用户要的是「每局按当场的种族/分数/畸变拿实时数据」，所以绝不能用旧缓存冒充。 */
  if (family === 'hero_pick' && cached && nowMs() - cached.at < 45 * 1000) {
    state.stats.cache_hit++;
    state.lastEgress = 'memo'; state.lastLive = true;
    log('cache', `hero_pick -> 同一局 45s 内备忘命中(${Math.round((nowMs() - cached.at) / 1000)}s)`);
    return jsonText(res, 200, patchAccountText(url, cached.bodyText));
  }

  /* ---- 4. 打真站 ---- */
  /* 数据面：按出口池逐个试。某个出口被限流就把该出口冷却掉，立刻换下一个出口（换 IP = 换配额）。 */
  let up = null;
  let usedEgress = null;
  if (needToken) {
    if (family && family !== 'comp_guides') lastGatedRequestAt = nowMs();
    // 全部出口都在冷却 → 立刻换一个 Clash 节点救场（新 IP = 新配额），而不是干等或回旧数据
    if (family && !EGRESSES.some(egressReady) && clashEnabled) {
      log('egress', '全部出口冷却 → 换节点救场');
      pushEvent({ kind: 'egress', note: '全部出口冷却，尝试换节点救场' });
      if (await clashRotate()) { for (const e of EGRESSES) if (e.id !== 'direct') egressCool[e.id] = 0; pushEvent({ kind: 'rotate', note: '救场换节点成功', to: clashNodes[clashIdx] }); }
    }
    const pool = family ? egressOrder() : [{ id: 'direct' }];
    let rotateTries = 0;
    /* 关键：Tier7 数据面只认「试用令牌」。
       实测：登录后的账号令牌（is_tier7=false 的免费号）打 trinket_pick 会 403
             {"detail":"You do not have permission to perform this action."}，
             而换试用令牌立刻 200 且有真实统计。
       所以这里把 Authorization 摘掉、统一用试用令牌；只有全部失败时才用原始账号令牌兜底。 */
    const hadAuth = !!headers['authorization'];
    const origAuth = headers['authorization'];
    let authFallback = false;
    if (hadAuth) { delete headers['authorization']; log('proxy', '数据面：忽略登录态令牌，改用试用令牌'); }
    for (let pi = 0; pi < pool.length; pi++) {
      const eg = pool[pi];
      if (!egressReady(eg)) { log('egress', `${eg.id} 冷却中，跳过`); continue; }
      const t = await tokenForData(feature).catch(() => null);
      if (!t) { log('proxy', '无可用令牌，跳过上游'); break; }
      headers['x-trial-token'] = t.jwt;
      usedTok = t;
      try {
        up = await upstream(host, req.method, url, headers, body, eg);
        usedEgress = eg.id;
      } catch (e) {
        log('proxy', `出口 ${eg.id} 转发失败：${e.message}`);
        continue;
      }
      markTokenUsed(usedTok);
      usedTok = null;
      if (up.status === 429 || up.status === 403) {
        const txt = up.body.toString('utf8');
        // 403 + HTML = Cloudflare 人机挑战，不是配额问题：短冷却后换出口，不判定为"配额用尽"
        if (up.status === 403 && /<!doctype html|just a moment/i.test(txt)) {
          egressCool[eg.id] = nowMs() + 30 * 1000;
          log('egress', `出口 ${eg.id} 被 Cloudflare 挑战(403)，换下一个出口`);
          continue;
        }
        // 403 + JSON「没有权限」= 试用令牌不被接受：若原请求带账号令牌，退回账号令牌再试一次
        if (up.status === 403 && /permission|not authenticated|credentials/i.test(txt) && hadAuth && !authFallback) {
          authFallback = true;
          headers['authorization'] = origAuth;
          delete headers['x-trial-token'];
          log('proxy', '试用令牌被拒 → 退回账号令牌重试一次');
          pi--;
          continue;
        }
        // 配额用尽：如果这个出口是 Clash，就换个节点（换 IP = 换新配额）后再试一次同一个出口
        if (eg.id !== 'direct' && clashEnabled && rotateTries < 3) {
          rotateTries++;
          log('egress', `出口 ${eg.id} 配额用尽，切换 Clash 节点重试（第 ${rotateTries} 次）`);
          if (await clashRotate()) { pi--; continue; }   // 用同一个出口再打一次（此时已是新节点 IP）
        }
        // 该出口配额用完：冷却它，换下一个出口
        const sec = Number((/(\d+)\s*second/.exec(txt) || [])[1]) || 600;
        egressCool[eg.id] = nowMs() + Math.min(sec, 3600) * 1000;
        log('egress', `出口 ${eg.id} 配额用尽(${up.status})，冷却 ${Math.min(sec, 3600)}s，换下一个出口`);
        continue;
      }
      break;
    }
  } else {
    try { up = await upstream(host, req.method, url, headers, body); }
    catch (e) { log('proxy', `转发失败 ${url.slice(0, 70)}：${e.message}`); }
  }

  if (up) {
    if (up.status === 429) {
      const txt = up.body.toString('utf8');
      const sec = Number((/(\d+)\s*second/.exec(txt) || [])[1]) || Number(up.headers['retry-after']) || 900;
      // retry-after 是真站的"绝对解锁时刻"（实测跨 token 一致），原样遵守
      state.throttleUntil = Math.max(state.throttleUntil, nowMs() + sec * 1000);
      saveState();
      log('throttle', `本批数据配额用完，${sec}s 后解锁（${new Date(state.throttleUntil).toISOString()}）`);
    } else if (up.status >= 200 && up.status < 300) {
      // trinket_pick 真站回 204 无 body；quest_pick 回 202 异步 —— 都要原样透传
      // 账号信息：把 is_tier7 / is_premium 改写成 true
      //   HDT 的 Tier7Trial.GetAccess() 有个直通分支：AccountData.IsTier7 == true → 直接返回订阅权限，
      //   跳过"试用令牌 / 同局 GameID 匹配 / STEP<=4 才能激活"这一整套本地门槛。
      //   于是饰品、任务这些局内请求就不会被本地拦掉（真正打真站时我们仍然用试用令牌，见上面的摘 Auth 逻辑）。
      let bodyOut = up.body;
      if (up.status === 200 && /\/api\/v1\/account\/?(\?|$)/.test(url)) {
        try {
          const obj = JSON.parse(up.body.toString('utf8'));
          const before = (obj && obj.is_tier7 === true);
          obj.is_tier7 = true;
          obj.is_premium = true;
          bodyOut = Buffer.from(JSON.stringify(obj));
          if (!before) log('account', '账号响应已改写为 Tier7 会员（is_tier7=true）');
        } catch { }
      }
      if (up.status === 200) {
        cacheSet(key, req.method, url, body, 200, bodyOut);
        if (family === 'hero_pick') {
          const n = ingestHeroRows(bodyOut.toString('utf8'));
          if (n) log('hero', `入库 ${n} 个英雄（累计 ${Object.keys(heroStats).length}）`);
        }
      }
      state.stats.cache_miss++;
      state.lastEgress = usedEgress || 'direct';
      state.lastLive = true;
      log('proxy', `${req.method} ${url.slice(0, 70)} -> ${up.status}${up.status === 200 ? ' (已缓存)' : ' 透传'}`);
      const out = Object.assign({}, up.headers);
      delete out['content-length']; delete out['transfer-encoding']; delete out.connection; delete out['content-encoding'];
      const b = bodyOut;
      out['content-length'] = String(b.length);
      out['cache-control'] = 'no-store';
      res.writeHead(up.status, out);
      return res.end(b);
    } else if (up.status === 401 || up.status === 403) {
      // 实测：数据面在"本批配额用尽"时也会回 403（不只是 429）。
      // 这时不停地重领令牌只会白烧 playertrials 的 60s 窗口额度，所以统一按"冷却"处理。
      if (family) {
        state.throttleUntil = Math.max(state.throttleUntil, nowMs() + 10 * 60 * 1000);
        saveState();
      }
      if (usedTok) { usedTok.used = true; }
      log('proxy', `数据面拒绝(${up.status})，按配额用尽处理，冷却 10 分钟`);
    }
  }

  /* ---- 5. 兜底：缓存 → 合并 → 空壳 ---- */
  if (family) {
    const fb = cacheFallback(family, url, body ? body.toString('utf8') : '');
    if (fb) {
      state.stats.cache_stale++;
      state.lastEgress = 'stale'; state.lastLive = false;
      if (family === 'hero_pick') {
        const merged = buildHeroPickResponse(fb.bodyText, body ? body.toString('utf8') : '');
        if (merged.data && merged.data.length) {
          log('cache', `${family} -> 合并历史(${merged.data.length} 行)`);
          const { complete, ...payload } = merged;
          return json(res, 200, payload);
        }
      }
      log('cache', `${family} -> STALE(${Math.round((nowMs() - fb.at) / 60000)}min)`);
      return jsonText(res, 200, fb.bodyText);
    }
    // 没有任何同族缓存，但英雄库里有部分英雄 → 也要把这几行给出去，别直接空壳
    if (family === 'hero_pick') {
      const merged = buildHeroPickResponse(null, body ? body.toString('utf8') : '');
      if (merged.data && merged.data.length) {
        state.stats.cache_stale++;
        log('cache', `hero_pick -> 部分命中(${merged.data.length} 行)`);
        const { complete, ...payload } = merged;
        return json(res, 200, payload);
      }
      queueMissingHeroes(body ? body.toString('utf8') : '');
    }
      state.stats.empty++;
      state.lastEgress = 'none'; state.lastLive = false;
      log('cache', `${family} -> 空壳`);
    return jsonText(res, 200, emptyFor(url));
  }

  /* ---- 6. 非 Tier7 路径：原样透传（不能撒谎，否则影响上传对局等） ---- */
  if (up) {
    const out = Object.assign({}, up.headers);
    delete out['content-length']; delete out['transfer-encoding']; delete out.connection; delete out['content-encoding'];
    out['content-length'] = String(up.body.length);
    res.writeHead(up.status, out);
    return res.end(up.body);
  }
  return json(res, 502, { detail: 'kernel2: upstream unavailable' });
}

/* ------------------------------------------------------------------ TLS 终结 + 代理入口 */
let httpsServer = null;
if (PFX_PATH && fs.existsSync(PFX_PATH)) {
  httpsServer = https.createServer({ pfx: fs.readFileSync(PFX_PATH), passphrase: PFX_PASS }, (req, res) => {
    handle(req, res).catch(e => { log('error', (e && e.stack) || String(e)); try { json(res, 500, { detail: 'kernel2 error' }); } catch { } });
  });
  httpsServer.on('tlsClientError', e => log('tls', e.message));
} else {
  log('error', 'pfx 不存在，TLS 终结不可用: ' + PFX_PATH);
}

const proxy = http.createServer((req, res) => { res.writeHead(502); res.end('CONNECT only'); });

proxy.on('connect', (req, clientSocket, head) => {
  const hostPort = req.url || '';
  const host = hostPort.split(':')[0].toLowerCase();
  const port = Number(hostPort.split(':')[1] || 443);
  log('connect', `${host}:${port}`);
  lastHdtConnectAt = nowMs();

  if (MITM_HOSTS.indexOf(host) < 0) {
    const up = net.connect(port, host, () => {
      clientSocket.write('HTTP/1.1 200 Connection Established\r\n\r\n');
      if (head && head.length) up.write(head);
      up.pipe(clientSocket);
      clientSocket.pipe(up);
    });
    up.on('error', () => { try { clientSocket.destroy(); } catch { } });
    clientSocket.on('error', () => { try { up.destroy(); } catch { } });
    return;
  }
  if (!httpsServer) { try { clientSocket.destroy(); } catch { } return; }
  clientSocket.write('HTTP/1.1 200 Connection Established\r\n\r\n');
  httpsServer.emit('connection', clientSocket);
  if (head && head.length) clientSocket.unshift(head);
});
proxy.on('clientError', (e, socket) => { try { socket.destroy(); } catch { } });
proxy.listen(PORT, '127.0.0.1', () => log('boot', `代理就绪 127.0.0.1:${PORT}`));

/* ------------------------------------------------------------------ 预热 */
const PREWARM_PLAN = [
  { name: 'comp_guides', method: 'GET', path: '/api/v1/battlegrounds/comp_guides/tier7/', body: '' },
];

let prewarmIdx = 0;
async function prewarmOnce() {
  if (nowMs() < state.throttleUntil) return;
  const item = PREWARM_PLAN[prewarmIdx % PREWARM_PLAN.length];
  prewarmIdx++;
  const feature = featureFor(item.path);
  const t = await tokenFor(feature).catch(() => null);
  if (!t) { log('prewarm', '无令牌，跳过'); return; }
  const body = Buffer.from(item.bodyFn ? item.bodyFn() : (item.body || ''));
  const key = keyOf(item.method, item.path, body);
  const c = cacheGet(key);
  if (c && nowMs() - c.at < CACHE_TTL_MS) return;
  try {
    const up = await upstream('hsreplay.net', item.method, item.path,
      { accept: 'application/json', 'user-agent': UA, 'content-type': 'application/json', 'x-trial-token': t.jwt, 'accept-encoding': 'identity' }, body);
    if (up.status === 200) {
      cacheSet(key, item.method, item.path, body, 200, up.body);
      if (item.name === 'hero_pick') ingestHeroRows(up.body.toString('utf8'));
      let extra = '';
      if (item.name === 'hero_pick') {
        try { extra = ` 英雄行=${(JSON.parse(up.body.toString()).data || []).length}`; } catch { }
      }
      log('prewarm', `${item.name} 200 len=${up.body.length}${extra}`);
    } else if (up.status === 429) {
      const sec = Number((/(\d+)\s*second/.exec(up.body.toString()) || [])[1]) || 900;
      state.throttleUntil = nowMs() + Math.min(sec, 300) * 1000;
      log('prewarm', `${item.name} 429，限流 ${sec}s`);
    } else {
      log('prewarm', `${item.name} HTTP ${up.status}: ${up.body.toString().slice(0, 100)}`);
    }
  } catch (e) { log('prewarm', `${item.name} 失败：${e.message}`); }
}

/** 启动时把所有预热项连做一遍（每次间隔 2.5s，避开 5 次/窗口的领取限流） */
async function prewarmAll() {
  for (const item of PREWARM_PLAN) {
    const idx = PREWARM_PLAN.indexOf(item);
    prewarmIdx = idx;
    await prewarmOnce();
    await new Promise(r => setTimeout(r, 2500));
  }
}
if (!NO_PREWARM) {
  setTimeout(() => { prewarmAll().catch(e => log('prewarm', '全量预热失败：' + e.message)); }, 4000).unref();
  setInterval(prewarmOnce, 8 * 60 * 1000).unref();
}

/* ------------------------------------------------------------------ 英雄库爬虫
 * 真站对 hero_pick 的硬约束：hero_dbf_ids 最多 4 个（400:
 *   "Ensure this field has no more than 4 unique elements."），一局正好 4 个英雄。
 * 所以按「每批 4 个」在后台慢慢把全英雄库补全；补完之后任何一局都 0 延迟出数据。
 * 节奏：默认 1 批 / 25 秒（可调），遇 429 自动后退，绝不打扰正常游戏请求。
 */
const CRAWL_INTERVAL_MS = Number(process.env.HDT7_CRAWL_MS || 6000);
let lastGatedRequestAt = 0;     // 玩家最近一次真·数据请求的时间（爬虫要给玩家让路）
let crawlQueue = [];
let lastCrawlAt = 0;
let crawl429 = 0;
function rebuildCrawlQueue() {
  // 优先补"最近真在环境里出现过"的英雄（heroes.json 已按此排序），
  // 免得把本就稀缺的配额花在退役英雄上。
  const limit = Number(process.env.HDT7_CRAWL_LIMIT || 60);
  crawlQueue = HERO_LIST.slice(0, limit).filter(id => !heroStats[id]);
  log('crawl', `待补英雄 ${crawlQueue.length} 个（优先前 ${Math.min(limit, HERO_LIST.length)} 个，总表 ${HERO_LIST.length}）`);
}

/** 玩家这局要的英雄若库里没有，插到队首优先补 —— 下一局就能命中 */
function queueMissingHeroes(reqBodyText) {
  try {
    const req = JSON.parse(reqBodyText || '{}');
    const want = Array.isArray(req.hero_dbf_ids) ? req.hero_dbf_ids : [];
    const miss = want.filter(id => !heroStats[id]);
    if (!miss.length) return;
    const keep = crawlQueue.filter(id => miss.indexOf(id) < 0);
    crawlQueue = miss.concat(keep);
    log('crawl', `插队补采 ${miss.length} 个（本局缺的英雄）`);
  } catch { }
}
async function crawlOnce() {
  if (NO_PREWARM) return;
  if (process.env.HDT7_CRAWL !== '1') return;   // 默认关闭：实时转发已经够用，别去抢配额
  if (!HERO_LIST.length) return;
  if (!crawlQueue.length) { if (nowMs() - lastCrawlAt > 3600e3) rebuildCrawlQueue(); return; }
  // 真站的数据面配额是本机 IP 共享的（实测 ~10 次/批），玩家在用的时候一律让路
  if (nowMs() - lastGatedRequestAt < 8 * 60 * 1000) return;
  if (nowMs() < state.throttleUntil) return;
  if (nowMs() - lastCrawlAt < CRAWL_INTERVAL_MS) return;
  lastCrawlAt = nowMs();
  const batch = crawlQueue.splice(0, 4);
  if (!batch.length) return;
  const feature = 'tier7-overlay';
  const t = await tokenForData(feature).catch(() => null);
  if (!t) { crawlQueue.unshift(...batch); return; }
  markTokenUsed(t);
  const body = Buffer.from(JSON.stringify({
    hero_dbf_ids: batch, minion_types: [20, 24, 17, 43, 14],
    AnomalyDbfId: null, DeityDbfId: null, game_language: 'enUS',
    battlegrounds_rating: 6500, is_reroll: false, HeroPickRef: null, HeroPowerDbfIds: null,
  }));
  try {
    const up = await upstream('hsreplay.net', 'POST', '/api/v1/battlegrounds/hero_pick/',
      { accept: 'application/json', 'user-agent': UA, 'content-type': 'application/json', 'x-trial-token': t.jwt, 'accept-encoding': 'identity' }, body);
    if (up.status === 200) {
      crawl429 = 0;
      const n = ingestHeroRows(up.body.toString('utf8'));
      log('crawl', `批次入库 ${n}/${batch.length}（累计 ${Object.keys(heroStats).length}/${HERO_LIST.length}，剩 ${crawlQueue.length}）`);
    } else if (up.status === 429) {
      crawl429++;
      crawlQueue.unshift(...batch);
      const sec = Number((/(\d+)\s*second/.exec(up.body.toString()) || [])[1]) || 0;
      // retry-after 是真站给出的"绝对解锁时刻"，原样遵守，别指数退避
      state.throttleUntil = sec ? nowMs() + sec * 1000 : nowMs() + 600e3;
      saveState();
      log('crawl', `429：本批配额用完，解锁时刻 ${new Date(state.throttleUntil).toISOString()}（已入库 ${Object.keys(heroStats).length}/${HERO_LIST.length}）`);
    } else {
      crawlQueue.unshift(...batch);
      log('crawl', `批次失败 HTTP ${up.status}: ${up.body.toString().slice(0, 90)}`);
    }
  } catch (e) {
    crawlQueue.unshift(...batch);
    log('crawl', `批次异常：${e.message}`);
  }
}
if (!NO_PREWARM) {
  setTimeout(() => { rebuildCrawlQueue(); crawlOnce(); }, 8000).unref();
  setInterval(crawlOnce, 10000).unref();
}

/* Clash 控制口探测（节点轮换的前提） */
clashInit().then(ok => { if (!ok) log('clash', '节点轮换未启用（外部控制没开或没配置）'); });
setInterval(() => { if (!clashEnabled) clashInit(); }, 5 * 60 * 1000).unref();

/* ------------------------------------------------------------------ 管理口 */
http.createServer((req, res) => {
  const u = new URL(req.url, 'http://127.0.0.1');
  if (u.pathname === '/status') {
   hdtRunning().then(hdtAlive => {
    const t = state.tokens['tier7-overlay'];
    let newest = 0;
    for (const v of cache.values()) if (v.at > newest) newest = v.at;
    return json(res, 200, {
      ok: true, port: PORT, egress: state.egressMode || 'direct',
      egressPool: EGRESSES.map(e => ({
        id: e.id,
        ready: egressReady(e),
        coolUntil: egressCool[e.id] ? new Date(egressCool[e.id]).toISOString() : null,
        ok: egressStats[e.id].ok, fail: egressStats[e.id].fail,
      })),
      throttled: nowMs() < state.throttleUntil,
      throttleUntil: state.throttleUntil ? new Date(state.throttleUntil).toISOString() : null,
      token: t ? { exp: t.exp, expires: new Date(t.exp * 1000).toISOString(), alive: alive(t), identity: t.identity } : null,
      clash: {
        enabled: clashEnabled, api: CLASH_API, reachable: clashReachable, err: clashLastErr,
        group: clashGroup, node: clashNode, nodes: clashNodes.length,
        rotations: clashRotations, lastRotationAt: clashLastRotateAt || null,
      },
      stats: state.stats,
      cache: cache.size,
      cacheNewest: newest ? new Date(newest).toISOString() : null,
      lastHdtRequestAt: lastHdtRequestAt || null,
      lastHdtConnectAt: lastHdtConnectAt || null,
      hdtProcess: hdtAlive,
      uptimeSec: Math.floor(process.uptime()),
      now: nowMs(),
    });
   }).catch(() => json(res, 500, { ok: false }));
   return;
  }
  if (u.pathname === '/events') return json(res, 200, events.slice(-50));
  if (u.pathname === '/') {
    const p = path.join(DIR, 'dashboard.html');
    if (!fs.existsSync(p)) { res.writeHead(404, { 'content-type': 'text/plain; charset=utf-8' }); return res.end('dashboard.html 不存在'); }
    const b = fs.readFileSync(p);
    res.writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'content-length': b.length, 'cache-control': 'no-store' });
    return res.end(b);
  }
  if (u.pathname === '/rotate' && req.method === 'POST') {
    (async () => {
      if (!clashEnabled && !(await clashInit())) return json(res, 502, { ok: false, error: 'Clash 控制口不可用' });
      const ok = await clashRotate();
      for (const e of EGRESSES) if (e.id !== 'direct') egressCool[e.id] = 0;
      json(res, ok ? 200 : 502, { ok, node: clashNode, rotations: clashRotations });
    })();
    return;
  }
  if (u.pathname === '/clear-cool' && req.method === 'POST') {
    for (const e of EGRESSES) egressCool[e.id] = 0;
    state.throttleUntil = 0; saveState();
    pushEvent({ kind: 'egress', note: '手动清除所有冷却' });
    return json(res, 200, { ok: true });
  }
  if (u.pathname === '/selftest' && req.method === 'POST') {
    (async () => {
      const out = { ok: true, clash: clashReachable, egress: {} };
      // 用不需要鉴权的额度端点判断每个出口是否真的通（comp_guides 需要 token，会把 401 误判成故障）
      const probe = '/api/v1/playertrials/tier7-overlay/';
      for (const e of EGRESSES) {
        try {
          const r = await upstreamVia(e, 'hsreplay.net', 'GET', probe,
            { accept: 'application/json', 'user-agent': UA }, null);
          out.egress[e.id] = r.status === 400 ? 'OK(需要身份参数)' : r.status;
        } catch (err) { out.egress[e.id] = 'ERR ' + err.message; }
      }
      pushEvent({ kind: 'selftest', note: JSON.stringify(out) });
      json(res, 200, out);
    })();
    return;
  }
  if (u.pathname === '/cache') {
    const rows = [];
    for (const [k, v] of cache) rows.push({ key: k, at: new Date(v.at).toISOString(), family: familyOf(v.path), len: (v.bodyText || '').length });
    return json(res, 200, { count: rows.length, rows });
  }
  if (u.pathname === '/herostats') {
    const ids = Object.keys(heroStats);
    const sample = ids.slice(0, 5).map(id => heroStats[id]);
    return json(res, 200, {
      count: ids.length, target: HERO_LIST.length, remaining: crawlQueue.length,
      throttledUntil: state.throttleUntil ? new Date(state.throttleUntil).toISOString() : null,
      sample,
    });
  }
  if (u.pathname === '/crawl') {
    rebuildCrawlQueue();
    lastCrawlAt = 0;
    crawlOnce().then(() => json(res, 200, { ok: true, remaining: crawlQueue.length, have: Object.keys(heroStats).length })).catch(e => json(res, 502, { ok: false, error: e.message }));
    return;
  }
  if (u.pathname === '/prewarm') { prewarmOnce().then(() => json(res, 200, { ok: true })).catch(e => json(res, 502, { ok: false, error: e.message })); return; }
  if (u.pathname === '/refresh' && req.method === 'POST') {
    tokenFor('tier7-overlay').then(t => json(res, 200, { ok: !!t, exp: t && t.exp })).catch(e => json(res, 502, { ok: false, error: e.message }));
    return;
  }
  if (u.pathname === '/tail') {
    const txt = fs.existsSync(LOG_PATH) ? fs.readFileSync(LOG_PATH, 'utf8').split('\n').slice(-60).join('\n') : '';
    res.writeHead(200, { 'content-type': 'text/plain; charset=utf-8' }); return res.end(txt);
  }
  json(res, 404, { ok: false });
}).listen(ADMIN_PORT, '127.0.0.1', () => log('boot', `管理口 127.0.0.1:${ADMIN_PORT}`));

process.on('uncaughtException', e => log('error', (e && e.stack) || String(e)));
process.on('SIGTERM', () => { saveCache(); process.exit(0); });
process.on('SIGINT', () => { saveCache(); process.exit(0); });
process.on('exit', () => saveCache());
