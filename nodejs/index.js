// ==================== 预留配置（留空则读取环境变量或自动识别） ====================
// ── 1. 基础配置 ──
const PRESET_UUID           = ''; // 服务 UUID（留空自动生成）
const PRESET_PORT           = ''; // HTTP 服务端口（默认自动寻找可用端口）
const PRESET_NAME           = ''; // 服务名称前缀（留空自动识别 IP 所在国家与组织）
const PRESET_IP             = ''; // 自定义公网 IP（留空自动探测，支持环境变量 PUBLIC_IP 或 IP）
const PRESET_SUB            = ''; // 订阅路径后缀（默认 'sub'，即 /sub）

// ── 2. Argo 隧道配置 ──
const PRESET_DISABLE_ARGO      = ''; // 填 'true' 禁用 Argo，留空则启用
const PRESET_ARGO_DOMAIN       = ''; // 固定隧道域名（留空使用临时隧道）
const PRESET_ARGO_AUTH         = ''; // 固定隧道 Token / 凭证
const PRESET_ARGO_PORT         = ''; // Argo 内部端口（固定隧道默认 8001，临时隧道自动分配）
const PRESET_ARGO_PROTOCOL     = ''; // Argo 隧道协议（默认留空走高速 QUIC 链路，可选 'http2'、'quic'）
const PRESET_CF_PREFER_HOST    = ''; // Cloudflare 优选域名/IP（留空自动探活后从内置候选池选择，支持环境变量 CF_PREFER_HOST 或 CF_IP）

// ── 3. 可选直连协议配置（填写端口则启动对应协议，留空不启动）──
const PRESET_HY2_PORT       = ''; // Hysteria2 端口 (UDP)
const PRESET_TUIC_PORT      = ''; // TUIC v5 端口 (UDP)
const PRESET_REALITY_PORT   = ''; // VLESS Reality 端口 (TCP)
const PRESET_REALITY_DOMAIN = ''; // Reality 伪装域名（默认 'www.iij.ad.jp'）
const PRESET_SS_PORT        = ''; // Shadowsocks 2022 端口 (TCP)
const PRESET_S5_PORT        = ''; // SOCKS5 端口 (TCP)
const PRESET_ANYTLS_PORT    = ''; // AnyTLS 端口 (TCP)

// ── 4. Komari 探针监控配置（可选，填写则上报监控，留空不启动）──
const PRESET_KOMARI_DOMAIN  = ''; // Komari 服务端域名（如 komari.example.com）
const PRESET_KOMARI_TOKEN   = ''; // Komari 探针密钥 Token

// ── 5. 日志与推送功能配置 ──
const PRESET_SHOW_LOG          = ''; // 是否在控制台显示订阅配置信息（默认 'true'，填 'false' 关闭显示）
const PRESET_LOG_CLEAR_MINUTES = ''; // 控制台显示配置后自动清理的等待时间（默认 '2' 分钟，填 '0' 则不清除）
const PRESET_TG_BOT_TOKEN      = ''; // Telegram Bot Token（用于推送服务配置）
const PRESET_TG_CHAT_ID        = ''; // Telegram Chat ID
const PRESET_SINGLE_PROCESS    = ''; // 填 'true' 开启极致单进程（禁用 Argo 时由核心独占常驻）
// ==============================================================================

const { execSync, spawn, spawnSync, execFile, execFileSync } = require('child_process');
const fs     = require('fs');
const os     = require('os');
const https  = require('https');
const http   = require('http');
const crypto = require('crypto');
const net    = require('net');
const path   = require('path');

// ──────────────────────────────────────────────
// 全局异常防御与优雅退出
// ──────────────────────────────────────────────
const trackedProcesses = [];
let isShuttingDown = false;
let uptimeTimer = null;

// 与各处 spawn 的 argv0 保持一致
const PROC_TAGS = ['node /app/worker.js', 'node /app/bridge.js', 'node /app/metrics.js'];

function killStaleByTag(tags = PROC_TAGS) {
  if (os.platform() === 'win32') return;
  let uidArgs = [];
  try {
    if (typeof os.userInfo === 'function') {
      const uid = os.userInfo().uid;
      if (typeof uid === 'number') uidArgs = ['-u', String(uid)];
    }
  } catch {}
  for (const tag of tags) {
    try {
      const res = spawnSync('pkill', [...uidArgs, '-f', tag], { stdio: ['ignore', 'ignore', 'pipe'] });
      // BusyBox pkill 不支持 -u 参数时自动降级为 pkill -f
      if (uidArgs.length && res.stderr && /option|usage/i.test(res.stderr.toString())) {
        spawnSync('pkill', ['-f', tag], { stdio: 'ignore' });
      }
    } catch {}
  }
}

process.on('uncaughtException', (err) => {
  console.error(`[系统防崩溃] 拦截未捕获异常: ${err && err.stack ? err.stack : (err && err.message ? err.message : err)}`);
});

process.on('unhandledRejection', (reason) => {
  console.warn(`[系统防崩溃] 拦截未处理异步拒绝: ${reason && reason.stack ? reason.stack : (reason && reason.message ? reason.message : reason)}`);
});

function gracefulExit(sig) {
  if (isShuttingDown) return;
  isShuttingDown = true;
  console.log(`\n[安全退出] 收到 ${sig} 信号，正在平稳清理工作子进程...`);
  for (const proc of trackedProcesses) {
    try {
      if (proc && !proc.killed) proc.kill('SIGTERM');
    } catch {}
  }
  killStaleByTag();
  if (uptimeTimer) {
    clearInterval(uptimeTimer);
    try { execSync('umount /proc/uptime', { stdio: 'ignore' }); } catch {}
    try { fs.unlinkSync('/tmp/.fake_uptime'); } catch {}
  }
  setTimeout(() => process.exit(process.exitCode || 0), 300);
}

process.on('SIGTERM', () => gracefulExit('SIGTERM'));
process.on('SIGINT', () => gracefulExit('SIGINT'));

function resolveCoreDir() {
  let uid = 0;
  try {
    if (typeof os.userInfo === 'function' && os.platform() !== 'win32') {
      uid = os.userInfo().uid;
    }
  } catch {}

  const candidates = [];
  const homeEnv = process.env.HOME;
  // 1. 用户真实 HOME 目录（排除根目录 / 以及非目录环境）
  if (homeEnv && homeEnv !== '/') {
    candidates.push(`${homeEnv}/.cache/node-core`);
  }
  // 2. 当前工作目录下的 .cache/node-core（适配容器/PaaS 平台如 Pterodactyl，其 / 为只读而当前目录可写）
  try {
    candidates.push(`${process.cwd()}/.cache/node-core`);
  } catch {}
  // 3. 系统临时目录 /tmp
  try {
    candidates.push(`${os.tmpdir()}/node-core-${uid}`);
  } catch {}

  for (const target of candidates) {
    try {
      fs.mkdirSync(target, { recursive: true });
      const probe = `${target}/.write_probe_${Date.now()}`;
      fs.writeFileSync(probe, 'ok');
      fs.unlinkSync(probe);
      return target;
    } catch {}
  }

  // 极端兜底：当前工作目录下的隐藏文件夹
  const fallback = `${process.cwd()}/.node-core-${uid}`;
  try { fs.mkdirSync(fallback, { recursive: true }); } catch {}
  return fallback;
}

function ensureCoreDirSafe(dir) {
  try {
    fs.mkdirSync(dir, { recursive: true });
  } catch (e) {
    console.warn(`[警告] 创建数据目录失败 ${dir}: ${e.message}`);
    return;
  }
  if (os.platform() === 'win32') return;
  try {
    const st = fs.statSync(dir);
    let curUid = 0;
    try {
      if (typeof os.userInfo === 'function') curUid = os.userInfo().uid;
    } catch {}
    if (st.uid !== curUid) {
      console.warn(`[警告] 数据目录 ${dir} 属主非当前进程 UID (UID=${st.uid}，当前=${curUid})`);
    }
    fs.chmodSync(dir, 0o700);
  } catch (e) {
    console.warn(`[警告] 收紧数据目录权限失败 ${dir}: ${e.message}`);
  }
}

const HOME            = process.env.HOME || os.tmpdir();
const CORE_DIR        = resolveCoreDir();

try {
  ensureCoreDirSafe(CORE_DIR);
} catch (e) {
  console.warn(`[警告] 数据目录安全初始化异常: ${e.message}`);
}
const UUID_FILE       = fs.existsSync(`${HOME}/uuid.txt`) ? `${HOME}/uuid.txt` : `${CORE_DIR}/.session.key`;
const CONFIG_FILE     = fs.existsSync(`${HOME}/sb-config.json`) ? `${HOME}/sb-config.json` : `${CORE_DIR}/.config.json`;
const SB_BIN_NAME     = os.platform() === 'win32' ? 'node-worker.exe' : 'node-worker';
const SB_BIN_PATH     = `${CORE_DIR}/${SB_BIN_NAME}`;
const CLOUDFLARED_BIN = `${CORE_DIR}/node-bridge${os.platform() === 'win32' ? '.exe' : ''}`;
const KOMARI_BIN_NAME = os.platform() === 'win32' ? 'node-metrics.exe' : 'node-metrics';
const KOMARI_BIN_PATH = `${CORE_DIR}/${KOMARI_BIN_NAME}`;
const KOMARI_LOG_FILE = `${CORE_DIR}/metrics.log`;
const CF_LOG_FILE     = `${CORE_DIR}/bridge.log`;

// Argo 三协议 WS 路径
const WS_PATH_VMESS  = '/fengyue-vm';
const WS_PATH_VLESS  = '/fengyue-vl';
const WS_PATH_TROJAN = '/fengyue-tr';

// Argo 三协议默认内部端口（若与外部 PORT 冲突将在 main 中自动避让）
let V_VMESS_PORT  = 10000;
let V_VLESS_PORT  = 10001;
let V_TROJAN_PORT = 10002;

// Cloudflare 优选 Fallback 候选池（按优先级排列，探活失败后依次降级，最终兜底到 Argo HOST）
const CF_PREFER_HOST_CANDIDATES = [
  'www.visa.com.tw',       // 知名 Cloudflare 优选，覆盖广、延迟低
  'www.visa.com.sg',       // 新加坡 CF 边缘
  'www.visa.com.hk',       // 香港 CF 边缘
  'ip.sb',                 // CF 边缘节点
  'cf.877774.xyz',         // 社区优选
  'cf.zhetengsha.eu.org',  // 社区优选
  'cf.090227.xyz',         // 社区优选
  'skk.moe',               // 社区优选
  'time.is',               // CF 知名优选
  'cdns.doon.eu.org',      // 备用优选
];

// dns 模块仅在需要时 require，避免影响 Windows 无 dns 场景
const dns = require('dns').promises;

/**
 * 解析最终生效的 CF 优选域名/IP。
 * 优先级：PRESET_CF_PREFER_HOST > 环境变量 CF_PREFER_HOST / CF_IP > 候选池探活 > argoHost 兜底
 * @param {string} argoHost - Argo 隧道域名，作为最终兜底保障
 * @returns {Promise<string>} 可用的优选域名或 IP
 */
async function resolvePreferHost(argoHost) {
  // 1. 用户显式指定（预留配置或环境变量），直接信任，不做探活
  const userDefined = (PRESET_CF_PREFER_HOST || process.env.CF_PREFER_HOST || process.env.CF_IP || '').trim();
  if (userDefined) return userDefined;

  // 2. 自动从候选池探活，选第一个能 DNS 解析的（带 3 秒超时熔断）
  for (const candidate of CF_PREFER_HOST_CANDIDATES) {
    try {
      await Promise.race([
        dns.lookup(candidate, { family: 0 }),
        new Promise((_, reject) => setTimeout(() => reject(new Error('DNS timeout')), 3000))
      ]);
      return candidate; // 解析成功，采用此候选
    } catch {
      console.warn(`[边缘路由] ${candidate} 解析超时或失败，尝试下一候选...`);
    }
  }

  // 3. 全部候选池均不可达，兜底使用隧道域名本身
  console.warn(`[边缘路由] 候选解析均不可达，已自动回退至默认入口: ${argoHost}`);
  return argoHost;
}

// ──────────────────────────────────────────────
// 工具函数
// ──────────────────────────────────────────────

function getFreePort() {
  return new Promise((resolve) => {
    const srv = net.createServer();
    srv.listen(0, '127.0.0.1', () => {
      const port = srv.address().port;
      srv.close(() => resolve(port));
    });
  });
}

function waitPortReady(port, host = '127.0.0.1', maxWaitMs = 8000, intervalMs = 200) {
  return new Promise((resolve) => {
    const deadline = Date.now() + maxWaitMs;
    (function attempt() {
      const sock = net.connect({ port, host }, () => {
        sock.destroy();
        resolve(true);
      });
      sock.on('error', () => {
        sock.destroy();
        if (Date.now() >= deadline) return resolve(false);
        setTimeout(attempt, intervalMs);
      });
    })();
  });
}

function httpGet(url, timeout = 5000, redirects = 3) {
  return new Promise((resolve) => {
    let mod;
    try { mod = new URL(url).protocol === 'https:' ? https : http; } catch { return resolve(''); }
    const req = mod.get(url, {
      timeout,
      headers: { 'User-Agent': 'curl/8.5.0', 'Accept': '*/*' }
    }, (res) => {
      if (res.statusCode >= 300 && res.statusCode < 400 && res.headers.location) {
        res.resume();
        if (redirects <= 0) return resolve('');
        let next;
        try { next = new URL(res.headers.location, url).href; } catch { return resolve(''); }
        return httpGet(next, timeout, redirects - 1).then(resolve);
      }
      if (res.statusCode < 200 || res.statusCode >= 300) {
        res.resume();
        return resolve('');
      }
      res.setEncoding('utf8');
      let data = '';
      res.on('data', chunk => data += chunk);
      res.on('end', () => resolve(data.trim()));
      res.on('error', () => resolve(''));
    });
    req.on('error', () => resolve(''));
    req.on('timeout', () => { req.destroy(); resolve(''); });
  });
}

function downloadWithNode(url, dest, redirects = 5) {
  return new Promise((resolve, reject) => {
    let mod;
    try { mod = new URL(url).protocol === 'https:' ? https : http; } catch (e) { return reject(e); }
    const req = mod.get(url, { timeout: 30000, headers: { 'User-Agent': 'curl/8.5.0' } }, (res) => {
      if (res.statusCode >= 300 && res.statusCode < 400 && res.headers.location) {
        res.resume();
        if (redirects <= 0) return reject(new Error('重定向次数过多'));
        let next;
        try { next = new URL(res.headers.location, url).href; } catch (e) { return reject(e); }
        return downloadWithNode(next, dest, redirects - 1).then(resolve, reject);
      }
      if (res.statusCode !== 200) {
        res.resume();
        return reject(new Error(`HTTP ${res.statusCode}`));
      }
      const file = fs.createWriteStream(dest);
      res.on('error', (e) => { file.destroy(); reject(e); });
      res.on('aborted', () => { file.destroy(); reject(new Error('连接中断')); });
      file.on('error', reject);
      file.on('finish', () => file.close(() => resolve()));
      res.pipe(file);
    });
    req.on('timeout', () => req.destroy(new Error('下载超时')));
    req.on('error', reject);
  });
}

const MIRRORS = ['https://ghfast.top/', 'https://ghproxy.net/', 'https://github.moeyy.xyz/', 'https://mirror.ghproxy.com/'];

const runCmd = (cmd, args, timeout = 100000) =>
  new Promise((resolve, reject) => execFile(cmd, args, { timeout }, (err) => (err ? reject(err) : resolve())));

function sha256File(p) {
  return crypto.createHash('sha256').update(fs.readFileSync(p)).digest('hex');
}

function checkMagic(file, kind) {
  if (!kind) return true;
  let fd;
  try {
    fd = fs.openSync(file, 'r');
    const b = Buffer.alloc(4);
    fs.readSync(fd, b, 0, 4, 0);
    const hex = b.toString('hex');
    switch (kind) {
      case 'gzip':  return hex.startsWith('1f8b');
      case 'zip':   return hex.startsWith('504b');
      case 'elf':   return hex === '7f454c46';
      case 'pe':    return hex.startsWith('4d5a');
      case 'macho': return ['cffaedfe', 'cefaedfe', 'cafebabe'].includes(hex);
      default:      return true;
    }
  } catch {
    return false;
  } finally {
    if (fd !== undefined) {
      try { fs.closeSync(fd); } catch {}
    }
  }
}

function existingBinaryIsHealthy(filePath, kind, minSize = 1 << 20, testArgs = null) {
  try {
    if (!fs.existsSync(filePath) || fs.statSync(filePath).size < minSize) return false;
    if (!checkMagic(filePath, kind)) return false;
    if (testArgs && Array.isArray(testArgs)) {
      if (os.platform() !== 'win32') {
        try { fs.chmodSync(filePath, 0o755); } catch {}
      }
      try {
        const res = spawnSync(filePath, testArgs, { timeout: 5000, stdio: 'ignore' });
        if (res.error || res.signal) return false;
        if (typeof res.status === 'number' && ![0, 1, 2].includes(res.status)) {
          return false;
        }
      } catch {
        return false;
      }
    }
    return true;
  } catch {
    return false;
  }
}

async function getAssetSha256(repo, tag, assetName) {
  const api = tag === 'latest'
    ? `https://api.github.com/repos/${repo}/releases/latest`
    : `https://api.github.com/repos/${repo}/releases/tags/${tag}`;
  try {
    const rel = JSON.parse(await httpGet(api, 10000));
    const asset = (rel.assets || []).find((a) => a.name === assetName);
    const m = asset && typeof asset.digest === 'string' && asset.digest.match(/^sha256:([0-9a-f]{64})$/i);
    return m ? m[1].toLowerCase() : '';
  } catch { return ''; }
}

async function download(url, dest, { kind = null, minSize = 1 << 20, sha256 = '' } = {}) {
  const tmp = `${dest}.part`;
  // 镜像安全策略：拿到官方 SHA256 或显式配置 INSECURE_MIRROR=true 时才走第三方镜像
  const prefixes = (sha256 || process.env.INSECURE_MIRROR === 'true') ? ['', ...MIRRORS] : [''];
  let lastErr = null;
  for (const prefix of prefixes) {
    if (prefix) console.log(`尝试镜像: ${prefix}`);
    const target = prefix + url;
    const methods = [
      () => runCmd('curl', ['-fsSL', '--max-time', '90', '-o', tmp, target]),
      () => runCmd('wget', ['-q', '--timeout=90', '-O', tmp, target]),
      () => downloadWithNode(target, tmp),
    ];
    for (const method of methods) {
      try {
        await method();
        let ok = fs.existsSync(tmp) && fs.statSync(tmp).size >= minSize && checkMagic(tmp, kind);
        if (ok && sha256) ok = sha256File(tmp) === sha256.toLowerCase();
        if (ok) { fs.renameSync(tmp, dest); return; }
        lastErr = new Error('下载内容校验未通过（大小 / 文件头魔数 / 哈希异常）');
      } catch (e) { lastErr = e; }
      try { fs.unlinkSync(tmp); } catch {}
    }
  }
  throw lastErr || new Error(`文件下载失败: ${url}`);
}

function makeExecutable(p) {
  if (os.platform() !== 'win32') {
    try { fs.chmodSync(p, 0o755); } catch {}
  }
}

function findFile(dir, names) {
  for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
    const p = path.join(dir, e.name);
    if (e.isDirectory()) {
      const r = findFile(p, names);
      if (r) return r;
    } else if (names.includes(e.name)) {
      return p;
    }
  }
  return null;
}

function launchWithLog(bin, args, opts, logFile, stdinData = null) {
  const fd = fs.openSync(logFile, 'a');
  try {
    const child = spawn(bin, args, { ...opts, stdio: [stdinData !== null ? 'pipe' : 'ignore', fd, fd] });
    if (stdinData !== null && child.stdin) {
      child.stdin.on('error', () => {});
      child.stdin.end(stdinData);
    }
    return child;
  } finally {
    try { fs.closeSync(fd); } catch {}
  }
}

function superviseProcess(name, spawnFn) {
  let delay = 3000;
  const launch = () => {
    if (isShuttingDown) return null;
    const startedAt = Date.now();
    const child = spawnFn();
    if (!child) return null;
    trackedProcesses.push(child);
    console.log(`[保活] ${name} 已启动，PID: ${child.pid}`);
    child.on('error', (err) => console.error(`[保活] ${name} 启动失败: ${err.message}`));
    child.on('exit', (code, sig) => {
      const i = trackedProcesses.indexOf(child);
      if (i >= 0) trackedProcesses.splice(i, 1);
      if (isShuttingDown) return;
      delay = (Date.now() - startedAt > 60000) ? 3000 : Math.min(delay * 2, 60000);
      console.warn(`[保活] ${name} 退出 (code=${code}, sig=${sig})，${delay / 1000}s 后自动重启`);
      setTimeout(launch, delay).unref();
    });
    return child;
  };
  return launch();
}

function normalizeCountry(s) {
  s = String(s || '').trim().toUpperCase();
  return /^[A-Z]{2}$/.test(s) ? s : '';
}

function normalizeOrg(s) {
  return String(s || '')
    .replace(/^AS\d+\s+/, '')
    .replace(/,?\s*\b(Inc|LLC|Ltd|Corp)\b\.?/gi, '')
    .replace(/[^A-Za-z0-9 ._-]/g, '')
    .trim().substring(0, 20);
}

// SS2022 密码：2022-blake3-aes-128-gcm 需要 16 字节 key，base64 后 24 字符
// 取 UUID 去横线后前 32 个十六进制字符（即 16 字节）做 base64
function deriveSSPassword(uuid) {
  const hex = uuid.replace(/-/g, '').slice(0, 32);
  return Buffer.from(hex, 'hex').toString('base64');
}

// Telegram 推送消息函数
function sendTelegramMessage(botToken, chatId, text) {
  return new Promise((resolve) => {
    if (!botToken || !chatId || !text) return resolve(false);
    const postData = JSON.stringify({
      chat_id: chatId,
      text: text,
      parse_mode: 'HTML',
      disable_web_page_preview: true
    });
    const options = {
      hostname: 'api.telegram.org',
      port: 443,
      path: `/bot${botToken}/sendMessage`,
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'Content-Length': Buffer.byteLength(postData)
      },
      timeout: 10000
    };
    const req = https.request(options, (res) => {
      let data = '';
      res.on('data', chunk => data += chunk);
      res.on('end', () => resolve(res.statusCode === 200));
    });
    req.on('error', (err) => {
      console.warn(`Telegram 推送失败: ${err.message}`);
      resolve(false);
    });
    req.on('timeout', () => {
      req.destroy();
      console.warn('Telegram 推送超时');
      resolve(false);
    });
    req.write(postData);
    req.end();
  });
}

function escapeHtml(str) {
  if (!str) return '';
  return String(str)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

// ──────────────────────────────────────────────
// 自签证书：每个部署实例都生成独一无二的密钥
// ──────────────────────────────────────────────

function generateSelfSignedCert(dir) {
  const keyPath  = `${dir}/key.pem`;
  const certPath = `${dir}/cert.pem`;
  if (fs.existsSync(keyPath) && fs.existsSync(certPath)) {
    return { keyPath, certPath };
  }
  fs.mkdirSync(dir, { recursive: true });

  // 优先用系统 openssl 生成
  try {
    execFileSync('openssl', [
      'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256',
      '-days', '3650', '-nodes',
      '-keyout', keyPath, '-out', certPath,
      '-subj', '/CN=bing.com/O=Microsoft/C=US'
    ], { stdio: 'pipe' });
    secureFilePermissions(keyPath);
    return { keyPath, certPath };
  } catch {
    console.log('系统未检测到 openssl，使用 Node.js 内置 crypto 现场生成专属证书...');
  }

  // ⚠️ 安全警示：以下为共享兜底证书，仅适用于个人测试/学习场景。
  // 该私钥已写入源码、随脚本公开传播，任何使用此兜底路径的部署实例
  // 用的都是同一套私钥。生产环境或对外提供服务，请务必安装 openssl
  // 让上面的分支生成你自己独有的证书，不要依赖这段兜底。
  console.warn(
    '\x1b[33m%s\x1b[0m',
    '[警告] 系统缺少 openssl，将使用源码内置的共享测试证书（私钥已公开，仅供个人测试，请勿用于生产/对外服务）'
  );
  const FALLBACK_PRIVATE_KEY = `-----BEGIN EC PARAMETERS-----
BggqhkjOPQMBBw==
-----END EC PARAMETERS-----
-----BEGIN EC PRIVATE KEY-----
MHcCAQEEIM4792SEtPqIt1ywqTd/0bYidBqpYV/++siNnfBYsdUYoAoGCCqGSM49
AwEHoUQDQgAE1kHafPj07rJG+HboH2ekAI4r+e6TL38GWASANnngZreoQDF16ARa
/TsyLyFoPkhLxSbehH/NBEjHtSZGaDhMqQ==
-----END EC PRIVATE KEY-----`;
  const FALLBACK_CERT = `-----BEGIN CERTIFICATE-----
MIIBejCCASGgAwIBAgIUfWeQL3556PNJLp/veCFxGNj9crkwCgYIKoZIzj0EAwIw
EzERMA8GA1UEAwwIYmluZy5jb20wHhcNMjUwOTE4MTgyMDIyWhcNMzUwOTE2MTgy
MDIyWjATMREwDwYDVQQDDAhiaW5nLmNvbTBZMBMGByqGSM49AgEGCCqGSM49AwEH
A0IABNZB2nz49O6yRvh26B9npACOK/nuky9/BlgEgDZ54Ga3qEAxdegEWv07Mi8h
aD5IS8Um3oR/zQRIx7UmRmg4TKmjUzBRMB0GA1UdDgQWBBTV1cFID7UISE7PLTBR
BfGbgkrMNzAfBgNVHSMEGDAWgBTV1cFID7UISE7PLTBRBfGbgkrMNzAPBgNVHRMB
Af8EBTADAQH/MAoGCCqGSM49BAMCA0cAMEQCIAIDAJvg0vd/ytrQVvEcSm6XTlB+
eQ6OFb9LbLYL9f+sAiAffoMbi4y/0YUSlTtz7as9S8/lciBF5VCUoVIKS+vX2g==
-----END CERTIFICATE-----`;

  fs.writeFileSync(keyPath, FALLBACK_PRIVATE_KEY, { mode: 0o600 });
  fs.writeFileSync(certPath, FALLBACK_CERT);
  secureFilePermissions(keyPath);
  return { keyPath, certPath };
}

// 限制密钥文件权限，仅当前用户可读写，降低同机其他用户/进程读取风险
function secureFilePermissions(filePath) {
  if (os.platform() === 'win32') return; // Windows 权限模型不同，跳过
  try { fs.chmodSync(filePath, 0o600); } catch (e) {
    console.warn(`设置文件权限失败 ${filePath}: ${e.message}`);
  }
}

// ──────────────────────────────────────────────
// 下载 sing-box（跨平台架构识别）
// ──────────────────────────────────────────────

function detectArch() {
  const archMap = {
    x64:   'amd64',
    arm64: 'arm64',
    arm:   'armv7',
    ia32:  '386',
  };
  return archMap[os.arch()] || null;
}

function detectOS() {
  const platform = os.platform();
  if (platform === 'darwin') return 'darwin';
  if (platform === 'win32') return 'windows';
  return 'linux';
}

function isMuslLinux() {
  if (detectOS() !== 'linux') return false;
  if (fs.existsSync('/etc/alpine-release')) return true;
  try {
    const checkDirs = ['/lib', '/usr/lib'];
    for (const d of checkDirs) {
      if (fs.existsSync(d)) {
        const files = fs.readdirSync(d);
        if (files.some(f => f.startsWith('ld-musl-'))) return true;
      }
    }
  } catch {}
  return false;
}

function findUsableBinary(candidates, kind, testArgs = ['version']) {
  for (const p of candidates) {
    if (fs.existsSync(p) && existingBinaryIsHealthy(p, kind, 1 << 20, testArgs)) {
      makeExecutable(p);
      return p;
    }
  }
  return '';
}

function getSbCandidatePaths() {
  return os.platform() === 'win32'
    ? [SB_BIN_PATH, 'C:\\sing-box\\sing-box.exe']
    : [SB_BIN_PATH, '/usr/local/bin/node-worker', '/opt/node-core/node-worker', '/usr/local/bin/sing-box', '/usr/bin/sing-box'];
}

async function downloadSingBox() {
  const kind = os.platform() === 'win32' ? 'pe' : (os.platform() === 'darwin' ? 'macho' : 'elf');
  const existing = findUsableBinary(getSbCandidatePaths(), kind);
  if (existing) return existing;
  if (fs.existsSync(SB_BIN_PATH)) {
    console.warn('检测到已存在的核心组件校验未通过（可能已损坏），将重新下载...');
    try { fs.unlinkSync(SB_BIN_PATH); } catch {}
  }

  const arch = detectArch();
  if (!arch) throw new Error(`核心组件暂不支持当前 CPU 架构: ${os.arch()}`);
  const platform = detectOS();

  const version = 'v1.14.4';
  console.log(`核心组件锁定稳定版本: ${version} (${platform}-${arch})`);
  const ext = platform === 'windows' ? 'zip' : 'tar.gz';
  const suffixes = platform === 'linux'
    ? (isMuslLinux() ? ['-musl', ''] : ['', '-musl'])
    : [''];

  fs.mkdirSync(CORE_DIR, { recursive: true });

  async function tryFetch(ver) {
    const verNum = ver.replace(/^v/, '');
    for (const suffix of suffixes) {
      const tarName = `sing-box-${verNum}-${platform}-${arch}${suffix}.${ext}`;
      const url = `https://github.com/SagerNet/sing-box/releases/download/${ver}/${tarName}`;
      const sha256 = await getAssetSha256('SagerNet/sing-box', ver, tarName);
      const tmpArchive = `${CORE_DIR}/.worker_${Date.now()}.${ext}`;
      const workDir    = `${CORE_DIR}/.extract_${Date.now()}`;
      console.log(`正在尝试下载核心组件 (${platform}-${arch}${suffix})...`);
      try {
        await download(url, tmpArchive, { kind: ext === 'zip' ? 'zip' : 'gzip', minSize: 1 << 20, sha256 });
        fs.mkdirSync(workDir, { recursive: true });
        if (ext === 'zip') {
          await runCmd('powershell', ['-Command', `Expand-Archive -Path '${tmpArchive}' -DestinationPath '${workDir}' -Force`]);
        } else {
          await runCmd('tar', ['-xzf', tmpArchive, '-C', workDir]);
        }
        const bin = findFile(workDir, ['sing-box', 'sing-box.exe', 'node-worker', 'node-worker.exe']);
        if (!bin) throw new Error('压缩包内未找到核心可执行文件');
        try { if (fs.existsSync(SB_BIN_PATH)) fs.unlinkSync(SB_BIN_PATH); } catch {}
        fs.copyFileSync(bin, SB_BIN_PATH);
        makeExecutable(SB_BIN_PATH);
        if (existingBinaryIsHealthy(SB_BIN_PATH, kind, 1 << 20, ['version'])) {
          console.log(`核心组件部署并验证成功 (${platform}-${arch}${suffix})`);
          return true;
        } else {
          console.warn(`核心组件 (${platform}-${arch}${suffix}) 下载完成但无法在当前环境执行，尝试备选版本...`);
          try { fs.unlinkSync(SB_BIN_PATH); } catch {}
        }
      } catch (err) {
        console.warn(`核心组件 (${platform}-${arch}${suffix}) 获取失败: ${err.message}`);
      } finally {
        try { fs.rmSync(tmpArchive, { force: true }); } catch {}
        try { fs.rmSync(workDir, { recursive: true, force: true }); } catch {}
      }
    }
    return false;
  }

  if (await tryFetch(version)) {
    return SB_BIN_PATH;
  }

  throw new Error('无法获取并执行兼容当前系统环境的核心组件');
}

// ──────────────────────────────────────────────
// 下载隧道组件（跨平台架构识别并脱敏）
// ──────────────────────────────────────────────

async function downloadCloudflared() {
  const platform = os.platform();
  const kind = platform === 'win32' ? 'pe' : (platform === 'darwin' ? 'macho' : 'elf');
  if (fs.existsSync(CLOUDFLARED_BIN)) {
    if (existingBinaryIsHealthy(CLOUDFLARED_BIN, kind, 1 << 20, ['version'])) {
      makeExecutable(CLOUDFLARED_BIN);
      return CLOUDFLARED_BIN;
    }
    console.warn('检测到已存在的桥接组件校验未通过（可能已损坏），将重新下载...');
    try { fs.unlinkSync(CLOUDFLARED_BIN); } catch {}
  }
  if (fs.existsSync('/usr/local/bin/node-bridge') && existingBinaryIsHealthy('/usr/local/bin/node-bridge', kind, 1 << 20, ['version'])) return '/usr/local/bin/node-bridge';
  if (fs.existsSync('/usr/local/bin/node-tunnel') && existingBinaryIsHealthy('/usr/local/bin/node-tunnel', kind, 1 << 20, ['version'])) return '/usr/local/bin/node-tunnel';
  if (fs.existsSync('/opt/node-core/node-bridge') && existingBinaryIsHealthy('/opt/node-core/node-bridge', kind, 1 << 20, ['version'])) return '/opt/node-core/node-bridge';
  if (fs.existsSync('/usr/local/bin/cloudflared') && existingBinaryIsHealthy('/usr/local/bin/cloudflared', kind, 1 << 20, ['version'])) return '/usr/local/bin/cloudflared';
  const table = {
    linux:  { x64: 'linux-amd64', arm64: 'linux-arm64', arm: 'linux-arm' },
    darwin: { x64: 'darwin-amd64', arm64: 'darwin-arm64' },
    win32:  { x64: 'windows-amd64.exe', ia32: 'windows-386.exe' },
  };
  const suffix = table[platform] && table[platform][os.arch()];
  if (!suffix) throw new Error(`桥接组件暂不支持 ${platform}-${os.arch()}`);

  const isMac = platform === 'darwin';
  const asset = `cloudflared-${suffix}${isMac ? '.tgz' : ''}`;
  const url   = `https://github.com/cloudflare/cloudflared/releases/latest/download/${asset}`;
  const sha256 = await getAssetSha256('cloudflare/cloudflared', 'latest', asset);
  fs.mkdirSync(CORE_DIR, { recursive: true });

  console.log(`正在下载桥接组件 (${suffix})...`);
  if (isMac) {
    const tgz = `${CORE_DIR}/.bridge_${Date.now()}.tgz`;
    const dir = `${CORE_DIR}/.bridge_extract_${Date.now()}`;
    try {
      await download(url, tgz, { kind: 'gzip', minSize: 1 << 20, sha256 });
      fs.mkdirSync(dir, { recursive: true });
      await runCmd('tar', ['-xzf', tgz, '-C', dir]);
      const bin = findFile(dir, ['cloudflared']);
      if (!bin) throw new Error('压缩包内未找到 cloudflared');
      fs.copyFileSync(bin, CLOUDFLARED_BIN);
    } finally {
      try { fs.rmSync(tgz, { force: true }); } catch {}
      try { fs.rmSync(dir, { recursive: true, force: true }); } catch {}
    }
  } else {
    await download(url, CLOUDFLARED_BIN, { kind: platform === 'win32' ? 'pe' : 'elf', minSize: 1 << 20, sha256 });
  }
  makeExecutable(CLOUDFLARED_BIN);
  console.log('桥接组件准备完成');
  return CLOUDFLARED_BIN;
}

// ──────────────────────────────────────────────
// Komari 探针工具与下载（跨平台架构识别并脱敏）
// ──────────────────────────────────────────────

function formatKomariEndpoint(ep) {
  if (!ep) return '';
  ep = String(ep).trim().replace(/\/+$/, '');
  if (/^https?:\/\//i.test(ep)) {
    return ep;
  }
  // 默认 25774 端口或 IP:端口/纯IP 默认为原生 HTTP 服务
  if (/:25774$/.test(ep) || /^\d+\.\d+\.\d+\.\d+(:\d+)?$/.test(ep) || /^\[[0-9a-fA-F:]+\](:\d+)?$/.test(ep)) {
    return `http://${ep}`;
  }
  return `https://${ep}`;
}

async function downloadKomariAgent() {
  const platform = detectOS();
  const kind = platform === 'windows' ? 'pe' : (platform === 'darwin' ? 'macho' : 'elf');
  const candidatePaths = [
    KOMARI_BIN_PATH,
    '/usr/local/bin/node-metrics',
    '/usr/local/bin/komari-agent',
    '/opt/node-core/node-metrics',
    '/root/.cache/node-core/node-metrics'
  ];
  for (const p of candidatePaths) {
    if (fs.existsSync(p)) {
      if (existingBinaryIsHealthy(p, kind, 1 << 20, ['--help'])) {
        makeExecutable(p);
        return p;
      }
      if (p === KOMARI_BIN_PATH) {
        console.warn('检测到已存在的监控探针校验未通过（可能已损坏），将重新下载...');
        try { fs.unlinkSync(p); } catch {}
      }
    }
  }

  const arch = detectArch();
  if (arch !== 'amd64' && arch !== 'arm64') {
    console.warn(`监控探针暂不支持当前 CPU 架构 (${os.arch()})，仅支持 x86_64 与 aarch64`);
    return null;
  }
  const ext = platform === 'windows' ? '.exe' : '';
  const fileName = `komari-agent-${platform}-${arch}${ext}`;
  const url = `https://github.com/komari-monitor/komari-agent/releases/latest/download/${fileName}`;
  const sha256 = await getAssetSha256('komari-monitor/komari-agent', 'latest', fileName);

  fs.mkdirSync(CORE_DIR, { recursive: true });
  console.log(`正在下载监控探针 (${platform}-${arch})...`);
  try {
    await download(url, KOMARI_BIN_PATH, { kind, minSize: 1 << 20, sha256 });
    makeExecutable(KOMARI_BIN_PATH);
    console.log('监控探针准备完成');
    return KOMARI_BIN_PATH;
  } catch (err) {
    console.warn(`监控探针下载失败: ${err.message}`);
    return null;
  }
}

// ──────────────────────────────────────────────
// 容器内 Uptime 独立虚拟化（对标容器部署时间）
// ──────────────────────────────────────────────

function setupContainerUptime() {
  if (os.platform() !== 'linux' || uptimeTimer) return;
  const fakeFile = '/tmp/.fake_uptime';
  const startTime = Math.floor(Date.now() / 1000);
  try {
    fs.writeFileSync(fakeFile, '0.00 0.00\n');
    execSync(`mount --bind ${fakeFile} /proc/uptime`, { stdio: 'ignore' });
    uptimeTimer = setInterval(() => {
      const elapsed = Math.floor(Date.now() / 1000) - startTime;
      try {
        // bind-mount 绑定的是目标 inode，必须原地覆写同一文件而非 rename 替换 inode
        fs.writeFileSync(fakeFile, `${elapsed}.00 ${elapsed}.00\n`);
      } catch {}
    }, 2000);
    uptimeTimer.unref();
    console.log('✓ 探针在线时长已重置（对标当前容器启动时刻）');
  } catch {
    // 若受限容器无 mount 权限，安全跳过，回退到系统时间
  }
}

// ──────────────────────────────────────────────
// Argo 桥接
// ──────────────────────────────────────────────

function startArgoTunnel(cfBin, argoPort, argoDomain, argoAuth, argoProtocol = '', onHostUpdate = null) {
  return new Promise((resolve) => {
    const protoDesc = argoProtocol || 'auto (QUIC优先)';

    if (argoDomain && argoAuth) {
      console.log(`启动固定边缘桥接服务 (模式: ${protoDesc})...`);
      const cfArgs = ['tunnel', '--edge-ip-version', 'auto', '--no-autoupdate'];
      if (argoProtocol) cfArgs.push('--protocol', argoProtocol);
      cfArgs.push('run');

      const cfEnv = { ...process.env, TUNNEL_TOKEN: argoAuth };
      superviseProcess('固定桥接进程', () => {
        return spawn(cfBin, cfArgs, {
          argv0: os.platform() !== 'win32' ? 'node /app/bridge.js' : undefined,
          stdio: 'ignore',
          env: cfEnv
        });
      });
      setTimeout(() => resolve(argoDomain), 3000);
    } else {
      console.log(`启动临时边缘桥接服务 (模式: ${protoDesc})...`);
      const cfArgs = ['tunnel', '--edge-ip-version', 'auto', '--no-autoupdate'];
      if (argoProtocol) cfArgs.push('--protocol', argoProtocol);
      cfArgs.push('--url', `http://127.0.0.1:${argoPort}`);

      let argoHost = '';
      let resolved = false;

      superviseProcess('临时桥接进程', () => {
        const cf = spawn(cfBin, cfArgs, {
          argv0: os.platform() !== 'win32' ? 'node /app/bridge.js' : undefined,
          stdio: ['ignore', 'ignore', 'pipe']
        });
        cf.stderr.on('data', (data) => {
          const str   = data.toString();
          const match = str.match(/https:\/\/(?!api\.)([a-z0-9-]+\.trycloudflare\.com)/);
          if (match) {
            const newHost = match[1];
            if (newHost !== argoHost) {
              argoHost = newHost;
              console.log(`边缘桥接域名已分配`);
              if (!resolved) {
                resolved = true;
                resolve(argoHost);
              } else if (typeof onHostUpdate === 'function') {
                try { onHostUpdate(argoHost); } catch {}
              }
            }
          }
        });
        return cf;
      });

      setTimeout(() => {
        if (!resolved) {
          resolved = true;
          console.log('边缘桥接域名获取超时');
          resolve('');
        }
      }, 30000);
    }
  });
}

// ──────────────────────────────────────────────
// 获取公网 IP
// ──────────────────────────────────────────────

async function getPublicIP() {
  const envIP = PRESET_IP || process.env.PUBLIC_IP || process.env.IP || '';
  if (envIP && envIP.trim()) return envIP.trim();

  const apis = [
    'https://api.ipify.org',
    'https://ipinfo.io/ip',
    'https://ifconfig.co/ip',
    'https://icanhazip.com'
  ];
  for (const url of apis) {
    const ip = await httpGet(url);
    if (ip && net.isIP(ip)) return ip;
  }
  return '';
}

// ──────────────────────────────────────────────
// 主流程
// ──────────────────────────────────────────────

async function main() {
  killStaleByTag();
  const DISABLE_ARGO = (PRESET_DISABLE_ARGO || process.env.DISABLE_ARGO || '').toLowerCase() === 'true';

  // UUID
  let UUID = PRESET_UUID || process.env.UUID || '';
  const uuidRegex = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
  if (UUID && uuidRegex.test(UUID)) {
    fs.writeFileSync(UUID_FILE, UUID, { mode: 0o600 });
  } else if (fs.existsSync(UUID_FILE)) {
    UUID = fs.readFileSync(UUID_FILE, 'utf8').trim();
    if (!uuidRegex.test(UUID)) {
      UUID = crypto.randomUUID();
      fs.writeFileSync(UUID_FILE, UUID, { mode: 0o600 });
    }
  } else {
    UUID = crypto.randomUUID();
    fs.writeFileSync(UUID_FILE, UUID, { mode: 0o600 });
  }
  secureFilePermissions(UUID_FILE);

  const TROJAN_PASS = UUID;
  const SS_PASS     = deriveSSPassword(UUID);

  // 对外端口（伪装页 + 订阅）
  const rawPort = PRESET_PORT || process.env.PORT;
  const parsedPort = rawPort ? parseInt(rawPort, 10) : NaN;
  const INBOUND_PORT = (!isNaN(parsedPort) && parsedPort > 0 && parsedPort <= 65535)
    ? parsedPort
    : await getFreePort();

  const SUB_RAW  = PRESET_SUB || process.env.SUB || 'sub';
  const SUB_PATH = '/' + (SUB_RAW.replace(/^\/+|[/.\u3002]+$/g, '') || 'sub');

  // ── HTTP 服务（伪装页 + 订阅）提前监听，确保 PaaS 平台健康检查秒过 ──
  const defaultHtml = '<!DOCTYPE html><html><head><meta charset="utf-8"><title>Welcome</title></head>' +
    '<body><h1>Hello World</h1></body></html>';
  let INDEX_HTML = defaultHtml;
  for (const hp of [path.join(__dirname, 'index.html'), './index.html']) {
    if (fs.existsSync(hp)) {
      try {
        const content = fs.readFileSync(hp, 'utf8');
        if (!/<title>[^<]*singbox/i.test(content)) {
          INDEX_HTML = content;
          break;
        }
      } catch {}
    }
  }

  function handleHttp(req, res) {
    const url = req.url.split('?')[0];
    const cleanPath = url.replace(/[/.\u3002]+$/, '') || '/';

    const baseHeaders = {
      'Server': 'nginx/1.24.0',
      'Connection': 'keep-alive'
    };

    if (url === '/favicon.ico') {
      res.writeHead(204, baseHeaders);
      res.end();
      return;
    }

    if (url === '/robots.txt') {
      res.writeHead(200, { ...baseHeaders, 'Content-Type': 'text/plain; charset=utf-8' });
      res.end('User-agent: *\nDisallow: /');
      return;
    }

    if (url === '/health' || url === '/healthz' || cleanPath === '/health' || cleanPath === '/healthz') {
      res.writeHead(200, { ...baseHeaders, 'Content-Type': 'text/plain; charset=utf-8' });
      res.end('ok');
      return;
    }

    if (url === SUB_PATH || cleanPath === SUB_PATH) {
      if (!global.SUB_CONTENT) {
        res.writeHead(503, { ...baseHeaders, 'Retry-After': '5', 'Content-Type': 'text/plain; charset=utf-8' });
        return res.end('starting');
      }
      res.writeHead(200, {
        ...baseHeaders,
        'Content-Type': 'text/plain; charset=utf-8',
        'Cache-Control': 'no-store, no-cache, must-revalidate'
      });
      res.end(global.SUB_CONTENT);
    } else {
      res.writeHead(200, {
        ...baseHeaders,
        'Content-Type': 'text/html; charset=utf-8'
      });
      res.end(INDEX_HTML);
    }
  }

  const server = http.createServer(handleHttp);
  server.on('error', (e) => {
    console.error(`HTTP 服务监听失败 (端口 ${INBOUND_PORT}): ${e.code || ''} ${e.message}`);
    process.exitCode = 1;
    gracefulExit('LISTEN_ERROR');
  });
  server.listen(INBOUND_PORT, '0.0.0.0', () => {
    console.log(`HTTP 服务启动，端口 ${INBOUND_PORT}`);
  });

  const ARGO_DOMAIN = PRESET_ARGO_DOMAIN || process.env.ARGO_DOMAIN || '';
  const ARGO_AUTH   = PRESET_ARGO_AUTH   || process.env.ARGO_AUTH   || '';

  const ARGO_PORT = DISABLE_ARGO
    ? 0
    : ((ARGO_DOMAIN && ARGO_AUTH)
      ? parseInt(PRESET_ARGO_PORT || process.env.ARGO_PORT || '8001')
      : await getFreePort());

  const ARGO_PROTOCOL = (PRESET_ARGO_PROTOCOL || process.env.ARGO_PROTOCOL || '').trim();

  // 可选协议端口（兼容 S5_PORT 与 SOCKS5_PORT）
  const HY2_PORT_RAW     = PRESET_HY2_PORT     || process.env.HY2_PORT     || '';
  const TUIC_PORT_RAW    = PRESET_TUIC_PORT    || process.env.TUIC_PORT    || '';
  const REALITY_PORT_RAW = PRESET_REALITY_PORT || process.env.REALITY_PORT || '';
  const SS_PORT_RAW      = PRESET_SS_PORT      || process.env.SS_PORT      || '';
  const S5_PORT_RAW      = PRESET_S5_PORT      || process.env.SOCKS5_PORT  || process.env.S5_PORT || '';
  const ANYTLS_PORT_RAW  = PRESET_ANYTLS_PORT  || process.env.ANYTLS_PORT  || '';

  const HY2_PORT     = HY2_PORT_RAW     ? parseInt(HY2_PORT_RAW)     : 0;
  const TUIC_PORT    = TUIC_PORT_RAW    ? parseInt(TUIC_PORT_RAW)    : 0;
  const REALITY_PORT = REALITY_PORT_RAW ? parseInt(REALITY_PORT_RAW) : 0;
  const SS_PORT      = SS_PORT_RAW      ? parseInt(SS_PORT_RAW)      : 0;
  const S5_PORT      = S5_PORT_RAW      ? parseInt(S5_PORT_RAW)      : 0;
  const ANYTLS_PORT  = ANYTLS_PORT_RAW  ? parseInt(ANYTLS_PORT_RAW)  : 0;

  const REALITY_DOMAIN = PRESET_REALITY_DOMAIN || process.env.REALITY_DOMAIN || 'www.iij.ad.jp';

  const KOMARI_DOMAIN = PRESET_KOMARI_DOMAIN || process.env.KOMARI_DOMAIN || process.env.KOMARI_ENDPOINT || process.env.AGENT_ENDPOINT || '';
  const KOMARI_TOKEN  = PRESET_KOMARI_TOKEN  || process.env.KOMARI_TOKEN  || process.env.AGENT_TOKEN || '';
  let komariActive = false;

  // ── 功能变量（日志显示与清除、TG 推送、单进程模式）──
  const SHOW_LOG          = (PRESET_SHOW_LOG || process.env.SHOW_LOG || 'true').toLowerCase() !== 'false';
  const LOG_CLEAR_MINUTES = parseInt(PRESET_LOG_CLEAR_MINUTES || process.env.LOG_CLEAR_MINUTES || '2');
  const TG_BOT_TOKEN      = PRESET_TG_BOT_TOKEN || process.env.TG_BOT_TOKEN || '';
  const TG_CHAT_ID        = PRESET_TG_CHAT_ID   || process.env.TG_CHAT_ID   || '';
  const SINGLE_PROCESS    = (PRESET_SINGLE_PROCESS || process.env.SINGLE_PROCESS || process.env.FOREGROUND_CORE || '').toLowerCase() === 'true';
  const FOREGROUND_CORE   = SINGLE_PROCESS && DISABLE_ARGO && !(KOMARI_DOMAIN && KOMARI_TOKEN);

  // 节点名称（若预设了 NAME 则跳过额外的地理位置网络探测以加快启动）
  let NAME = PRESET_NAME || process.env.NAME || '';
  if (!NAME) {
    const COUNTRY = normalizeCountry(await httpGet('https://ipinfo.io/country') || await httpGet('https://ifconfig.co/country-iso'));
    const ASN_ORG = normalizeOrg(await httpGet('https://ipinfo.io/org') || await httpGet('https://ifconfig.co/org'));
    NAME = COUNTRY && ASN_ORG ? `${COUNTRY}-${ASN_ORG}` : COUNTRY ? `${COUNTRY}-sb` : 'sb';
  }

  // 公网 IP（可选协议订阅及 DISABLE_ARGO 时均需要）
  const PUBLIC_IP = (HY2_PORT || TUIC_PORT || REALITY_PORT || SS_PORT || S5_PORT || ANYTLS_PORT || DISABLE_ARGO)
    ? await getPublicIP()
    : '';

  // 避免内部 WS 分发端口与外部 PORT（如 Render 默认 PORT=10000）或 ARGO_PORT 冲突
  if (!DISABLE_ARGO) {
    const reservedInternal = new Set([INBOUND_PORT, ARGO_PORT]);
    const pickInternalPort = async (preferred) => {
      if (!reservedInternal.has(preferred)) {
        reservedInternal.add(preferred);
        return preferred;
      }
      let p = await getFreePort();
      while (reservedInternal.has(p)) p = await getFreePort();
      reservedInternal.add(p);
      return p;
    };
    V_VMESS_PORT  = await pickInternalPort(V_VMESS_PORT);
    V_VLESS_PORT  = await pickInternalPort(V_VLESS_PORT);
    V_TROJAN_PORT = await pickInternalPort(V_TROJAN_PORT);
  }

  // ── sing-box 配置 ──────────────────────────
  const inbounds = DISABLE_ARGO ? [] : [
    {
      type: 'vmess',
      tag: 'vmess-in',
      listen: '127.0.0.1',
      listen_port: V_VMESS_PORT,
      users: [{ uuid: UUID, alterId: 0 }],
      transport: { type: 'ws', path: WS_PATH_VMESS }
    },
    {
      type: 'vless',
      tag: 'vless-in',
      listen: '127.0.0.1',
      listen_port: V_VLESS_PORT,
      users: [{ uuid: UUID, flow: '' }],
      transport: { type: 'ws', path: WS_PATH_VLESS }
    },
    {
      type: 'trojan',
      tag: 'trojan-in',
      listen: '127.0.0.1',
      listen_port: V_TROJAN_PORT,
      users: [{ password: TROJAN_PASS }],
      transport: { type: 'ws', path: WS_PATH_TROJAN }
    }
  ];

  // ── 先下载/找到核心组件，Reality 密钥生成依赖它 ──
  const kind = os.platform() === 'win32' ? 'pe' : (os.platform() === 'darwin' ? 'macho' : 'elf');
  let sbBin = findUsableBinary(getSbCandidatePaths(), kind);
  if (!sbBin) sbBin = await downloadSingBox();

  // ── 端口唯一性检测 ──────────────────────────────────────────────────────
  const usedPorts = new Set();
  usedPorts.add(`tcp:${INBOUND_PORT}`);
  if (!DISABLE_ARGO) {
    usedPorts.add(`tcp:${ARGO_PORT}`);
    usedPorts.add(`tcp:${V_VMESS_PORT}`);
    usedPorts.add(`tcp:${V_VLESS_PORT}`);
    usedPorts.add(`tcp:${V_TROJAN_PORT}`);
  }
  function portOk(p, proto) {
    if (!p || isNaN(p)) return false;
    const n = parseInt(p);
    if (n < 1 || n > 65535) return false;
    const key = `${proto}:${n}`;
    if (usedPorts.has(key)) return false;
    usedPorts.add(key);
    return true;
  }
  const hy2Active     = portOk(HY2_PORT,     'udp');
  const tuicActive    = portOk(TUIC_PORT,    'udp');
  const realityActive = portOk(REALITY_PORT, 'tcp');
  const ssActive      = portOk(SS_PORT,      'tcp');
  const s5Active      = portOk(S5_PORT,      'tcp');
  const anytlsActive  = portOk(ANYTLS_PORT,  'tcp');

  if (HY2_PORT     && !hy2Active)     console.warn(`警告: 端口(${HY2_PORT}) 冲突或无效，通道 udp-1 已跳过`);
  if (TUIC_PORT    && !tuicActive)    console.warn(`警告: 端口(${TUIC_PORT}) 冲突或无效，通道 udp-2 已跳过`);
  if (REALITY_PORT && !realityActive) console.warn(`警告: 端口(${REALITY_PORT}) 冲突或无效，通道 tcp-1 已跳过`);
  if (SS_PORT      && !ssActive)      console.warn(`警告: 端口(${SS_PORT}) 冲突或无效，通道 tcp-2 已跳过`);
  if (S5_PORT      && !s5Active)      console.warn(`警告: 端口(${S5_PORT}) 冲突或无效，通道 tcp-3 已跳过`);
  if (ANYTLS_PORT  && !anytlsActive)  console.warn(`警告: 端口(${ANYTLS_PORT}) 冲突或无效，通道 tcp-4 已跳过`);

  // 自签证书（TLS 通道需要）
  let certPath = '', keyPath = '';
  let certReady = false;
  if (hy2Active || tuicActive || anytlsActive) {
    try {
      const certDir = fs.existsSync(`${HOME}/certs`) ? `${HOME}/certs` : `${CORE_DIR}/certs`;
      const cert = generateSelfSignedCert(certDir);
      certPath = cert.certPath;
      keyPath  = cert.keyPath;
      certReady = true;
    } catch (e) {
      console.error(`证书生成失败，TLS 通道将被跳过: ${e.message}`);
      certReady = false;
    }
  }
  // 证书不可用时，强制关闭依赖证书的通道，避免后续用空路径写入畸形配置
  if (!certReady) {
    if (hy2Active)    console.warn('因证书不可用，通道 udp-1 已跳过');
    if (tuicActive)   console.warn('因证书不可用，通道 udp-2 已跳过');
    if (anytlsActive) console.warn('因证书不可用，通道 tcp-4 已跳过');
  }
  const hy2Final     = hy2Active && certReady;
  const tuicFinal    = tuicActive && certReady;
  const anytlsFinal  = anytlsActive && certReady;

  // Hysteria2（可选，UDP）
  if (hy2Final) {
    console.log(`启用服务通道 [udp-1]，端口 ${HY2_PORT}`);
    inbounds.push({
      type: 'hysteria2',
      tag: 'hy2-in',
      listen: '::',
      listen_port: parseInt(HY2_PORT),
      users: [{ password: UUID }],
      masquerade: 'https://bing.com',
      tls: {
        enabled: true,
        alpn: ['h3'],
        certificate_path: certPath,
        key_path: keyPath
      }
    });
  }

  // TUIC v5（可选，UDP）
  if (tuicFinal) {
    console.log(`启用服务通道 [udp-2]，端口 ${TUIC_PORT}`);
    inbounds.push({
      type: 'tuic',
      tag: 'tuic-in',
      listen: '::',
      listen_port: parseInt(TUIC_PORT),
      users: [{ uuid: UUID, password: UUID }],
      congestion_control: 'bbr',
      tls: {
        enabled: true,
        alpn: ['h3'],
        certificate_path: certPath,
        key_path: keyPath
      }
    });
  }

  // VLESS Reality（可选，TCP）
  if (realityActive) {
    console.log(`启用服务通道 [tcp-1]，端口 ${REALITY_PORT}`);

    const realityKeyFile = fs.existsSync(`${HOME}/reality-keys.json`)
      ? `${HOME}/reality-keys.json`
      : `${CORE_DIR}/.reality-keys.json`;
    let realityPrivKey = '', realityPubKey = '';

    if (fs.existsSync(realityKeyFile)) {
      try {
        const saved = JSON.parse(fs.readFileSync(realityKeyFile, 'utf8'));
        if (saved.privKey && saved.pubKey) {
          realityPrivKey = saved.privKey;
          realityPubKey  = saved.pubKey;
          console.log('已加载通道密钥对');
        } else {
          throw new Error('密钥文件字段不完整');
        }
      } catch (e) {
        console.warn(`通道密钥文件读取失败（${e.message}），重新生成...`);
        try { fs.unlinkSync(realityKeyFile); } catch {}
      }
    }

    if (!realityPrivKey || !realityPubKey) {
      try {
        const keyOut = execFileSync(sbBin, ['generate', 'reality-keypair'], { encoding: 'utf8' });
        const privMatch = keyOut.match(/PrivateKey:\s*(\S+)/);
        const pubMatch  = keyOut.match(/PublicKey:\s*(\S+)/);
        if (privMatch && pubMatch) {
          realityPrivKey = privMatch[1];
          realityPubKey  = pubMatch[1];
          fs.writeFileSync(realityKeyFile, JSON.stringify({
            privKey: realityPrivKey,
            pubKey:  realityPubKey
          }), { mode: 0o600 });
          secureFilePermissions(realityKeyFile);
          console.log('通道密钥对生成并保存成功');
        } else {
          throw new Error('密钥输出格式异常');
        }
      } catch (e) {
        console.error('通道密钥生成失败:', e.message);
      }
    }

    const realityKeyOk = !!(realityPrivKey && realityPubKey);
    if (realityKeyOk) {
      global.REALITY_PUB_KEY = realityPubKey;

      inbounds.push({
        type: 'vless',
        tag: 'reality-in',
        listen: '::',
        listen_port: parseInt(REALITY_PORT),
        users: [{ uuid: UUID, flow: 'xtls-rprx-vision' }],
        tls: {
          enabled: true,
          server_name: REALITY_DOMAIN,
          reality: {
            enabled: true,
            handshake: { server: REALITY_DOMAIN, server_port: 443 },
            private_key: realityPrivKey,
            short_id: ['']
          }
        }
      });
    } else {
      console.warn('因通道密钥生成失败，已安全跳过通道 tcp-1 以保障其他服务正常启动');
    }
  }
  const realityFinal = realityActive && !!global.REALITY_PUB_KEY;

  // Shadowsocks 2022（可选，TCP）
  if (ssActive) {
    console.log(`启用服务通道 [tcp-2]，端口 ${SS_PORT}`);
    inbounds.push({
      type: 'shadowsocks',
      tag: 'ss-in',
      listen: '::',
      listen_port: parseInt(SS_PORT),
      network: 'tcp',
      method: '2022-blake3-aes-128-gcm',
      password: SS_PASS
    });
  }

  // ───── 新增：Socks5（可选） ─────
  if (s5Active) {
    console.log(`启用服务通道 [tcp-3]，端口 ${S5_PORT}`);
    inbounds.push({
      type: 'socks',
      tag: 's5-in',
      listen: '::',
      listen_port: parseInt(S5_PORT),
      users: [
        {
          username: UUID.substring(0, 8),
          password: UUID.slice(-12)
        }
      ]
    });
  }

  // ───── 新增：AnyTLS（可选，TCP） ─────
  if (anytlsFinal) {
    console.log(`启用服务通道 [tcp-4]，端口 ${ANYTLS_PORT}`);
    inbounds.push({
      type: 'anytls',
      tag: 'anytls-in',
      listen: '::',
      listen_port: parseInt(ANYTLS_PORT),
      users: [{ password: UUID }],
      tls: {
        enabled: true,
        certificate_path: certPath,
        key_path: keyPath
      }
    });
  }

  const config = {
    log: { level: 'warn', timestamp: false },
    inbounds,
    outbounds: [{ type: 'direct', tag: 'direct' }]
  };

  // 配置仅驻留内存并通过 stdin 管道注入，不落盘写入明文 .config.json，同时清理历史残留
  const configJson = JSON.stringify(config);
  try { if (fs.existsSync(CONFIG_FILE)) fs.unlinkSync(CONFIG_FILE); } catch {}

  // 启动前先做一次内存配置校验
  const SB_LOG_FILE = `${CORE_DIR}/worker.log`;
  try {
    execFileSync(sbBin, ['check', '-c', 'stdin'], { input: configJson, encoding: 'utf8', stdio: ['pipe', 'pipe', 'pipe'] });
    console.log('核心配置校验通过');
  } catch (e) {
    const detail = (e.stdout || '') + (e.stderr || '') + e.message;
    if (e.code === 'ENOENT' || e.code === 'EACCES' || e.status === null) {
      console.error('================ 核心组件执行失败 ================');
      console.error(`二进制路径不可执行: ${sbBin}, 原因: ${e.message}`);
      console.error('==================================================');
      fs.writeFileSync(SB_LOG_FILE, `[EXEC FAILED] ${sbBin}: ${e.message}\n`);
    } else {
      console.error('================ 核心配置校验失败 ================');
      console.error(detail.trim());
      console.error('==================================================');
      console.error(
        '常见原因：当前核心版本过旧，不支持某个已启用的通道类型。' +
        '请清理缓存目录后重新运行脚本，或关闭对应端口变量后重试。'
      );
      fs.writeFileSync(SB_LOG_FILE, `[CONFIG CHECK FAILED]\n${detail}\n`);
    }
    console.log(`详细日志已写入: ${SB_LOG_FILE}`);
    console.log('校验未通过，跳过启动核心工作进程（HTTP 服务仍会继续运行）。');
    global.SB_START_FAILED = true;
  }

  killStaleByTag(['node /app/worker.js']);
  await new Promise(r => setTimeout(r, 800));

  const sbEnv = { ...process.env };
  delete sbEnv.PORT;
  delete sbEnv.SERVER_PORT;

  if (!global.SB_START_FAILED) {
    if (!FOREGROUND_CORE) {
      superviseProcess('核心工作进程', () => {
        const sb = launchWithLog(sbBin, ['run', '-c', 'stdin'], {
          argv0: os.platform() !== 'win32' ? 'node /app/worker.js' : undefined,
          detached: os.platform() !== 'win32',
          env: sbEnv
        }, SB_LOG_FILE, configJson);
        sb.unref();
        return sb;
      });
      console.log(`运行日志: ${SB_LOG_FILE}`);
    }
  }

  if (!global.SB_START_FAILED && !DISABLE_ARGO) {
    const ports = [V_VMESS_PORT, V_VLESS_PORT, V_TROJAN_PORT];
    const results = await Promise.all(ports.map(p => waitPortReady(p)));
    if (results.every(Boolean)) {
      console.log('内部服务端口已就绪，接入转发网关');
    } else {
      console.warn('部分内部服务端口未能在预期时间内就绪，仍将继续启动转发网关');
    }
  } else {
    await new Promise(r => setTimeout(r, 300));
  }

  // ── Node.js WS 反向代理（Argo 三协议路径分发与 HTTP 共享）──
  if (!DISABLE_ARGO) {
    const handleWsUpgrade = (req, socket, head) => {
      const reqPath = req.url.split('?')[0];
      let targetPort;
      if (reqPath === WS_PATH_VMESS)       targetPort = V_VMESS_PORT;
      else if (reqPath === WS_PATH_VLESS)  targetPort = V_VLESS_PORT;
      else if (reqPath === WS_PATH_TROJAN) targetPort = V_TROJAN_PORT;
      else { socket.destroy(); return; }

      socket.setNoDelay(true);
      const proxy = net.connect(targetPort, '127.0.0.1', () => {
        proxy.setNoDelay(true);
        const raw = req.rawHeaders || [];
        const headerLines = [];
        for (let i = 0; i + 1 < raw.length; i += 2) {
          const k = raw[i], v = raw[i + 1];
          if (!/[\r\n]/.test(k) && !/[\r\n]/.test(v)) headerLines.push(`${k}: ${v}`);
        }
        proxy.write(
          `${req.method} ${req.url} HTTP/${req.httpVersion}\r\n` +
          headerLines.join('\r\n') +
          '\r\n\r\n'
        );
        if (head && head.length > 0) proxy.write(head);
        socket.pipe(proxy);
        proxy.pipe(socket);
      });
      proxy.on('error', () => socket.destroy());
      socket.on('error', () => proxy.destroy());
      proxy.on('close', () => { if (!socket.destroyed) socket.destroy(); });
      socket.on('close', () => { if (!proxy.destroyed) proxy.destroy(); });
    };

    // 同时挂载到主 HTTP 端口，兼容 PaaS 原生 HTTPS 入口直连 WS，并避免 PORT === ARGO_PORT 端口冲突
    server.on('upgrade', handleWsUpgrade);

    if (ARGO_PORT === INBOUND_PORT) {
      console.log(`内部转发服务与主 HTTP 服务共享端口 ${ARGO_PORT}`);
    } else {
      const argoServer = http.createServer(handleHttp);
      argoServer.on('error', (e) => {
        console.error(`内部转发服务监听失败 (端口 ${ARGO_PORT}): ${e.code || ''} ${e.message}`);
        process.exitCode = 1;
        gracefulExit('LISTEN_ERROR');
      });
      argoServer.on('upgrade', handleWsUpgrade);
      argoServer.listen(ARGO_PORT, '127.0.0.1', () => {
        console.log(`内部转发服务启动，端口 ${ARGO_PORT}`);
      });
    }
  }

  const formattedIp = (net.isIPv6 && net.isIPv6(PUBLIC_IP)) ? `[${PUBLIC_IP}]` : PUBLIC_IP;
  const SUB_FILE = `${process.cwd()}/sub.txt`;

  function buildNodeLinks(currentHost, currentPrefer) {
    const list = [];
    if (!DISABLE_ARGO) {
      const VMESS_OBJ = {
        v: '2', ps: NAME, add: currentPrefer, port: '443',
        id: UUID, aid: '0', scy: 'auto', net: 'ws', type: 'none',
        host: currentHost, path: WS_PATH_VMESS, tls: 'tls', sni: currentHost
      };
      list.push('vmess://' + Buffer.from(JSON.stringify(VMESS_OBJ)).toString('base64'));

      list.push(
        `vless://${UUID}@${currentPrefer}:443` +
        `?encryption=none&security=tls&sni=${currentHost}&type=ws&host=${currentHost}` +
        `&path=${encodeURIComponent(WS_PATH_VLESS)}#${encodeURIComponent(NAME)}`
      );

      list.push(
        `trojan://${TROJAN_PASS}@${currentPrefer}:443` +
        `?security=tls&sni=${currentHost}&type=ws&host=${currentHost}` +
        `&path=${encodeURIComponent(WS_PATH_TROJAN)}#${encodeURIComponent(NAME)}`
      );
    }

    if (hy2Final && PUBLIC_IP) {
      list.push(
        `hysteria2://${UUID}@${formattedIp}:${HY2_PORT}` +
        `?sni=www.bing.com&insecure=1&alpn=h3&obfs=none` +
        `#${encodeURIComponent(NAME)}`
      );
    }

    if (tuicFinal && PUBLIC_IP) {
      list.push(
        `tuic://${UUID}:${UUID}@${formattedIp}:${TUIC_PORT}` +
        `?sni=www.bing.com&congestion_control=bbr&udp_relay_mode=native&alpn=h3&allow_insecure=1` +
        `#${encodeURIComponent(NAME)}`
      );
    }

    if (realityFinal && PUBLIC_IP && global.REALITY_PUB_KEY) {
      list.push(
        `vless://${UUID}@${formattedIp}:${REALITY_PORT}` +
        `?encryption=none&flow=xtls-rprx-vision&security=reality` +
        `&sni=${REALITY_DOMAIN}&fp=firefox&pbk=${global.REALITY_PUB_KEY}` +
        `&type=tcp&headerType=none` +
        `#${encodeURIComponent(NAME)}`
      );
    }

    if (ssActive && PUBLIC_IP) {
      const ssUserInfo = Buffer.from(`2022-blake3-aes-128-gcm:${SS_PASS}`).toString('base64');
      list.push(
        `ss://${ssUserInfo}@${formattedIp}:${SS_PORT}` +
        `#${encodeURIComponent(NAME)}`
      );
    }

    if (s5Active && PUBLIC_IP) {
      const s5UserInfo = Buffer.from(`${UUID.substring(0, 8)}:${UUID.slice(-12)}`).toString('base64');
      list.push(
        `socks://${s5UserInfo}@${formattedIp}:${S5_PORT}` +
        `#${encodeURIComponent(NAME)}`
      );
    }

    if (anytlsFinal && PUBLIC_IP) {
      list.push(
        `anytls://${UUID}@${formattedIp}:${ANYTLS_PORT}` +
        `?security=tls&sni=www.bing.com&fp=chrome&insecure=1&allowInsecure=1` +
        `#${encodeURIComponent(NAME)}`
      );
    }

    return list;
  }

  function writeSubContent(allLinks) {
    const b64 = Buffer.from(allLinks.join('\n')).toString('base64');
    global.SUB_CONTENT = b64;
    try {
      fs.writeFileSync(SUB_FILE, b64, { mode: 0o600 });
      secureFilePermissions(SUB_FILE);
    } catch {}
    return b64;
  }

  let preferHost = 'your-domain.com';
  let links = [];
  let SUB_BASE64 = '';

  const onHostUpdate = async (newHost) => {
    if (!newHost || newHost === HOST) return;
    HOST = newHost;
    preferHost = await resolvePreferHost(newHost);
    links = buildNodeLinks(HOST, preferHost);
    SUB_BASE64 = writeSubContent(links);
    console.log(`[边缘桥接] 出口域名已动态更新，服务配置已自动刷新。`);
  };

  // ── 启动边缘桥接 ───────────────────────
  let HOST = 'your-domain.com';
  if (!DISABLE_ARGO) {
    try {
      const cfBin    = await downloadCloudflared();
      if (cfBin) {
        const argoHost = await startArgoTunnel(cfBin, ARGO_PORT, ARGO_DOMAIN, ARGO_AUTH, ARGO_PROTOCOL, onHostUpdate);
        HOST = argoHost || 'your-domain.com';
      }
    } catch (err) {
      console.error(`边缘桥接启动失败: ${err.message}`);
    }
  } else {
    console.log('边缘桥接已禁用，跳过桥接组件');
  }

  // ── 启动 Komari 监控探针（可选）──────────────
  if (KOMARI_DOMAIN && KOMARI_TOKEN) {
    try {
      const kmBin = await downloadKomariAgent();
      if (kmBin && fs.existsSync(kmBin)) {
        setupContainerUptime();
        const kmEndpoint = formatKomariEndpoint(KOMARI_DOMAIN);

        const km = superviseProcess('监控探针', () => {
          const kmLogStream = fs.createWriteStream(KOMARI_LOG_FILE, { flags: 'a' });
          const kmArgs = ['--disable-auto-update', '--ignore-unsafe-cert'];
          const proc = spawn(kmBin, kmArgs, {
            argv0: os.platform() !== 'win32' ? 'node /app/metrics.js' : undefined,
            stdio: ['ignore', 'pipe', 'pipe'],
            detached: os.platform() !== 'win32',
            env: {
              PATH: process.env.PATH || '',
              HOME: process.env.HOME || '',
              USER: process.env.USER || '',
              TMPDIR: process.env.TMPDIR || '',
              LANG: process.env.LANG || '',
              AGENT_DISABLE_AUTO_UPDATE: 'true',
              AGENT_IGNORE_UNSAFE_CERT: 'true',
              AGENT_ENDPOINT: kmEndpoint,
              AGENT_TOKEN: KOMARI_TOKEN
            }
          });
          proc.unref();

          proc.stdout.on('data', (d) => {
            try { kmLogStream.write(d); } catch {}
            const str = d.toString().trim();
            if (str && /connected|recovery|error|fail|warn/i.test(str)) {
              console.log(`[监控探针] ${str}`);
            }
          });

          proc.stderr.on('data', (d) => {
            try { kmLogStream.write(d); } catch {}
            const str = d.toString().trim();
            if (str) {
              console.error(`[监控探针] ${str}`);
            }
          });

          proc.on('exit', () => {
            try { kmLogStream.end(); } catch {}
          });

          return proc;
        });

        if (km) {
          await new Promise((resolve) => {
            km.once('spawn', () => { komariActive = true; resolve(); });
            km.once('error', (err) => { console.error(`[监控探针] 启动失败: ${err.message}`); resolve(); });
          });
          console.log(`监控日志: ${KOMARI_LOG_FILE}`);
        }
      }
    } catch (err) {
      console.warn(`启动监控探针失败: ${err.message}`);
    }
  }

  // ── 生成服务配置 ───────────────────────────
  // 仅在启用边缘桥接时进行边缘路由探活（非阻塞轻量，失败自动降级）
  if (!DISABLE_ARGO) {
    preferHost = await resolvePreferHost(HOST);
    console.log(`[边缘路由] 已选择入口: ${preferHost}`);
  }

  links = buildNodeLinks(HOST, preferHost);
  SUB_BASE64 = writeSubContent(links);

  const isPlaceholderHost = !HOST || HOST === 'your-domain.com';
  const subDisplayUrl = FOREGROUND_CORE
    ? '单进程模式已关闭 HTTP 订阅端口，请直接使用上方 Base64 或节点链接'
    : ((DISABLE_ARGO && PUBLIC_IP)
      ? `http://${formattedIp}:${INBOUND_PORT}${SUB_PATH}`
      : (!isPlaceholderHost
        ? `https://${HOST}${SUB_PATH}`
        : (PUBLIC_IP ? `http://${formattedIp}:${INBOUND_PORT}${SUB_PATH}` : `http://127.0.0.1:${INBOUND_PORT}${SUB_PATH}`)));

  // ── Telegram Bot 配置推送 ──────────────────
  if (TG_BOT_TOKEN && TG_CHAT_ID) {
    const escapedName  = escapeHtml(NAME);
    const escapedSub   = escapeHtml(subDisplayUrl);
    let escapedLinks   = escapeHtml(links.join('\n\n'));
    if (escapedLinks.length > 2800) {
      escapedLinks = escapedLinks.slice(0, 2800) + '\n...(配置项较多，请直接使用订阅链接)...';
    }
    let tgText = `🚀 <b>Singbox 服务部署成功</b>\n\n` +
      `📌 <b>服务标识:</b> <code>${escapedName}</code>\n` +
      `🌐 <b>订阅地址:</b> <code>${escapedSub}</code>\n` +
      `🕒 <b>更新时间:</b> ${new Date().toLocaleString()}\n\n` +
      `📋 <b>连接链接:</b>\n<pre>${escapedLinks}</pre>`;

    // Telegram 消息单条上限 4096 字符，若加 Base64 不超长则附加，超长则仅保留连接链接避免 400 失败
    if (tgText.length + SUB_BASE64.length + 50 <= 4000) {
      tgText += `\n\n📦 <b>Base64 订阅:</b>\n<pre>${SUB_BASE64}</pre>`;
    }

    console.log('正在向 Telegram Bot 推送服务配置...');
    const tgOk = await sendTelegramMessage(TG_BOT_TOKEN, TG_CHAT_ID, tgText);
    if (tgOk) console.log('Telegram 配置推送成功');
    else console.warn('Telegram 配置推送失败，请检查 Token 与 Chat ID');
  }

  // ── 控制台日志显示与自动维护 ────────────────
  let subCleanScheduled = false;
  function scheduleSubFileCleanup(delaySec) {
    if (subCleanScheduled || !fs.existsSync(SUB_FILE)) return;
    subCleanScheduled = true;
    if (os.platform() !== 'win32') {
      try {
        spawn('sh', ['-c', `sleep ${delaySec} && rm -f ${JSON.stringify(SUB_FILE)}`], {
          detached: true,
          stdio: 'ignore'
        }).unref();
        return;
      } catch {}
    }
    setTimeout(() => {
      try { if (fs.existsSync(SUB_FILE)) fs.unlinkSync(SUB_FILE); } catch {}
    }, delaySec * 1000).unref();
  }

  if (SHOW_LOG) {
    console.log('================= 订阅内容 =================');
    console.log(SUB_BASE64);
    console.log('============================================');
    console.log(`订阅地址: ${subDisplayUrl}`);
    console.log(`配置文件: ${SUB_FILE}`);

    // 输出已启用协议汇总
    console.log('============== 已启用协议 ==============');
    if (!DISABLE_ARGO) {
      console.log(`✓ VMess  + WS + Argo TLS`);
      console.log(`✓ VLESS  + WS + Argo TLS`);
      console.log(`✓ Trojan + WS + Argo TLS`);
    }
    if (hy2Final)      console.log(`✓ Hysteria2     端口 ${HY2_PORT} (UDP)`);
    if (tuicFinal)     console.log(`✓ TUIC v5       端口 ${TUIC_PORT} (UDP)`);
    if (realityFinal)  console.log(`✓ VLESS Reality 端口 ${REALITY_PORT}  PubKey: ${global.REALITY_PUB_KEY || '生成中'}`);
    if (ssActive)      console.log(`✓ Shadowsocks   端口 ${SS_PORT} (TCP)  密码: ${SS_PASS}`);
    if (s5Active)      console.log(`✓ Socks5        端口 ${S5_PORT} (TCP)  账号: ${UUID.substring(0, 8)}`);
    if (anytlsFinal)   console.log(`✓ AnyTLS        端口 ${ANYTLS_PORT} (TCP)`);
    if (komariActive)  console.log(`✓ Komari 探针     域名: ${KOMARI_DOMAIN}`);
    if (DISABLE_ARGO)  console.log(`✗ Argo 隧道已禁用`);
    console.log(`运行环境: ${detectOS()}-${detectArch()}`);
    console.log('========================================');

    if (LOG_CLEAR_MINUTES > 0 && !FOREGROUND_CORE) {
      console.log(`💡 初始启动日志将在 ${LOG_CLEAR_MINUTES} 分钟后自动清空，临时缓存文件将按策略释放...`);
      scheduleSubFileCleanup(LOG_CLEAR_MINUTES * 60);
      setTimeout(() => {
        try { console.clear(); } catch {}
        // 自动清理磁盘上的临时 sub.txt
        try { if (fs.existsSync(SUB_FILE)) fs.unlinkSync(SUB_FILE); } catch {}
        // 截断日志
        try { if (fs.existsSync(SB_LOG_FILE)) fs.truncateSync(SB_LOG_FILE, 0); } catch {}
        try { if (fs.existsSync(KOMARI_LOG_FILE)) fs.truncateSync(KOMARI_LOG_FILE, 0); } catch {}

        console.log('====================================================');
        console.log(`[系统提示] 初始化阶段已完成（已运行 ${LOG_CLEAR_MINUTES} 分钟），控制台已转入静默模式。`);
        console.log(`启动临时缓存已释放完毕，服务在后台持续稳定运行。`);
        console.log('====================================================');
      }, LOG_CLEAR_MINUTES * 60 * 1000).unref();
    }
  } else {
    console.log('====================================================');
    console.log('[系统提示] SHOW_LOG 已关闭，控制台保持静默运行。');
    if (TG_BOT_TOKEN && TG_CHAT_ID) {
      console.log('服务配置已通过 Telegram Bot 安全推送。');
      // TG 已成功推送，延时 5 秒释放磁盘临时 sub.txt
      scheduleSubFileCleanup(5);
    } else {
      console.log(`服务订阅文件已写入: ${SUB_FILE}`);
      console.log('💡 系统提示：sub.txt 将在运行 2 分钟（120秒）后自动释放清理，请妥善保存！');
      scheduleSubFileCleanup(120);
    }
    console.log('====================================================');
  }

  if (FOREGROUND_CORE && !global.SB_START_FAILED) {
    console.log('[单进程模式] 订阅初始化与推送完成，核心工作进程接管前台运行...');
    await new Promise(r => setTimeout(r, 2000));

    // 订阅文件清理调度兜底
    if (TG_BOT_TOKEN && TG_CHAT_ID) {
      scheduleSubFileCleanup(5);
    } else if (!SHOW_LOG) {
      scheduleSubFileCleanup(120);
    } else if (LOG_CLEAR_MINUTES > 0) {
      scheduleSubFileCleanup(LOG_CLEAR_MINUTES * 60);
    }

    // 清理未启用的空日志文件，提升隐蔽性
    for (const lf of [CF_LOG_FILE, KOMARI_LOG_FILE]) {
      try { if (fs.existsSync(lf)) fs.unlinkSync(lf); } catch {}
    }

    // 显式关闭前置 HTTP 监听，释放端口资源
    try { server.close(); } catch {}

    const core = spawn(sbBin, ['run', '-c', 'stdin'], {
      argv0: os.platform() !== 'win32' ? 'node /app/worker.js' : undefined,
      stdio: ['pipe', 'inherit', 'inherit'],
      env: sbEnv
    });
    if (core.stdin) {
      core.stdin.on('error', () => {});
      core.stdin.end(configJson);
    }
    trackedProcesses.push(core);
    core.on('error', (e) => {
      console.error(`核心进程启动失败: ${e.message}`);
      process.exit(1);
    });
    core.on('exit', (code) => {
      if (!isShuttingDown) process.exit(code === null ? 1 : code);
    });
  }
}

main().catch(err => {
  console.error(err && err.stack ? err.stack : err);
  process.exitCode = 1;
  gracefulExit('FATAL');
});
