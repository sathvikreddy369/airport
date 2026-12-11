import { execFile, spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { pipeline } from 'node:stream/promises';
import QRCode from 'qrcode';

async function copyUniqueToDir(srcPath, destDir, filename) {
  await fsp.mkdir(destDir, { recursive: true });
  const ext = path.extname(filename);
  const stem = ext ? filename.slice(0, -ext.length) : filename;
  for (let i = 0; i < 10_000; i++) {
    const name = i === 0 ? filename : `${stem} (${i})${ext}`;
    const candidate = path.join(destDir, name);
    try {
      await fsp.copyFile(srcPath, candidate, fs.constants.COPYFILE_EXCL);
      return candidate;
    } catch (err) {
      if (err && err.code === 'EEXIST') continue;
      throw err;
    }
  }
  throw new Error('Could not allocate unique destination filename');
}

function isLoopbackHostHeader(hostHeader) {
  if (typeof hostHeader !== 'string') return false;
  const host = hostHeader.split(':')[0].toLowerCase();
  return host === '127.0.0.1' || host === 'localhost';
}

function isLoopbackOrigin(originHeader) {
  if (!originHeader) return true;
  try {
    const u = new URL(originHeader);
    return u.hostname === '127.0.0.1' || u.hostname === 'localhost';
  } catch {
    return false;
  }
}

function timingSafeTokenEqual(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string') return false;
  const ab = Buffer.from(a, 'utf8');
  const bb = Buffer.from(b, 'utf8');
  if (ab.length !== bb.length) return false;
  return crypto.timingSafeEqual(ab, bb);
}

function sendJson(res, statusCode, payload) {
  const body = JSON.stringify(payload);
  res.writeHead(statusCode, {
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': Buffer.byteLength(body),
    'Cache-Control': 'no-store',
  });
  res.end(body);
}

async function readJson(req) {
  const chunks = [];
  let size = 0;
  for await (const chunk of req) {
    size += chunk.length;
    if (size > 64 * 1024) throw new Error('Body too large');
    chunks.push(chunk);
  }
  const text = Buffer.concat(chunks).toString('utf8');
  return text.trim() ? JSON.parse(text) : {};
}

export function buildPairingUri({ host, port, fingerprint256, secret }) {
  const params = new URLSearchParams({
    host,
    port: String(port),
    fp: fingerprint256,
    secret,
  });
  return `transfer://pair?${params.toString()}`;
}

export function createInboxUiServer({
  receiveDir,
  authStore,
  inboxStore,
  outboxStore = null,
  settingsStore = null,
  fingerprint256,
  getReceiverInfo,
  getStatus = null,
  uiToken = null,
}) {
  const resolvedReceiveDir = path.resolve(receiveDir);
  const sseClients = new Set();
  let activePair = null;
  let revision = 1;

  const broadcastUpdate = () => {
    revision++;
    for (const res of sseClients) {
      res.write(`data: ${revision}\n\n`);
    }
  };

  authStore.on('change', broadcastUpdate);
  inboxStore.on('change', broadcastUpdate);
  if (outboxStore) {
    outboxStore.on('change', broadcastUpdate);
  }

  async function startPairing(preferredHost) {
    const { secret, expiresAt } = authStore.createPairingSession();
    const { port, lanUrls } = getReceiverInfo();
    const host = preferredHost || (lanUrls[0] ? lanUrls[0].address : '127.0.0.1');
    const uri = buildPairingUri({ host, port, fingerprint256, secret });
    const svg = await QRCode.toString(uri, { type: 'svg', margin: 1, width: 220 });
    activePair = { uri, svg, expiresAt, host, port };
    broadcastUpdate();
    return activePair;
  }

  const server = http.createServer(async (req, res) => {
    if (!isLoopbackHostHeader(req.headers.host)) {
      req.resume();
      sendJson(res, 403, { ok: false, error: 'Forbidden Host header' });
      return;
    }

    const urlPath = (req.url || '/').split('?')[0];

    if (req.method === 'POST' && urlPath.startsWith('/api/')) {
      if (!isLoopbackOrigin(req.headers.origin)) {
        req.resume();
        sendJson(res, 403, { ok: false, error: 'Cross-origin request blocked' });
        return;
      }
      if (uiToken && !timingSafeTokenEqual(req.headers['x-control-token'], uiToken)) {
        req.resume();
        sendJson(res, 401, { ok: false, error: 'Missing or invalid X-Control-Token' });
        return;
      }
    }

    if (req.method === 'GET' && urlPath === '/') {
      const html = INDEX_HTML.replace('__UI_TOKEN__', JSON.stringify(uiToken || ''));
      res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store' });
      res.end(html);
      return;
    }

    if (req.method === 'GET' && urlPath === '/events') {
      res.writeHead(200, {
        'Content-Type': 'text/event-stream',
        'Cache-Control': 'no-cache',
        Connection: 'keep-alive',
      });
      res.write('data: connected\n\n');
      sseClients.add(res);
      req.on('close', () => sseClients.delete(res));
      return;
    }

    if (req.method === 'GET' && urlPath === '/api/state') {
      const { port, lanUrls } = getReceiverInfo();
      if (activePair && activePair.expiresAt <= Date.now()) {
        activePair = null;
      }
      const status = getStatus ? getStatus() : {};
      sendJson(res, 200, {
        revision,
        items: inboxStore.listItems(),
        outbox: outboxStore ? outboxStore.listPublic() : [],
        devices: authStore.listDevices(),
        settings: settingsStore ? settingsStore.get() : null,
        activePair,
        port,
        lanUrls,
        fingerprint256,
        receiveDir: resolvedReceiveDir,
        activeTransfers: status.activeTransfers || 0,
        aoaStatus: status.aoaStatus || 'disabled',
        bleStatus: status.bleStatus || 'disabled',
        startupNotice: status.startupNotice || null,
      });
      return;
    }

    if (settingsStore && req.method === 'POST' && urlPath === '/api/settings') {
      try {
        const patch = await readJson(req);
        const updated = settingsStore.update(patch);
        inboxStore.reconcileExpiredUnsaved(updated.unsavedRetentionDays);
        broadcastUpdate();
        sendJson(res, 200, { ok: true, settings: updated });
      } catch (err) {
        sendJson(res, 400, { ok: false, error: err.message });
      }
      return;
    }

    if (req.method === 'POST' && urlPath === '/api/inbox/clear-history') {
      inboxStore.clearItems();
      sendJson(res, 200, { ok: true });
      return;
    }

    if (outboxStore && req.method === 'POST' && urlPath === '/api/outbox/clear-delivered') {
      const removed = outboxStore.clearDelivered();
      sendJson(res, 200, { ok: true, removed });
      return;
    }

    if (outboxStore && req.method === 'POST' && urlPath === '/api/outbox/local-file') {
      try {
        const { filePath } = await readJson(req);
        if (typeof filePath !== 'string' || !filePath.trim()) {
          sendJson(res, 400, { ok: false, error: 'filePath is required' });
          return;
        }
        const resolved = path.resolve(filePath);
        const stat = await fsp.stat(resolved);
        if (!stat.isFile()) {
          sendJson(res, 400, { ok: false, error: 'Not a regular file' });
          return;
        }
        await fsp.mkdir(outboxStore.outboxFilesDir, { recursive: true, mode: 0o700 });
        const tempPath = path.join(outboxStore.outboxFilesDir, `.tmp-${crypto.randomUUID()}`);
        await fsp.copyFile(resolved, tempPath);
        const item = outboxStore.addFile({
          filename: path.basename(resolved),
          tempFilePath: tempPath,
          bytes: stat.size,
        });
        sendJson(res, 201, { ok: true, id: item.id, filename: item.filename, bytes: stat.size });
      } catch (err) {
        sendJson(res, 400, { ok: false, error: err.message });
      }
      return;
    }

    if (outboxStore && req.method === 'POST' && urlPath === '/api/outbox/text') {
      try {
        const { text } = await readJson(req);
        if (typeof text !== 'string' || !text.trim()) {
          sendJson(res, 400, { ok: false, error: 'Text must be non-empty' });
          return;
        }
        const item = outboxStore.addText({ text: text.trim() });
        sendJson(res, 201, { ok: true, id: item.id });
      } catch (err) {
        sendJson(res, 400, { ok: false, error: err.message });
      }
      return;
    }

    if (outboxStore && req.method === 'POST' && urlPath === '/api/outbox/file') {
      try {
        const rawName = decodeURIComponent(String(req.headers['x-filename'] || 'file'));
        fs.mkdirSync(outboxStore.outboxFilesDir, { recursive: true, mode: 0o700 });
        const tempPath = path.join(outboxStore.outboxFilesDir, `.tmp-${crypto.randomUUID()}`);
        let bytes = 0;
        req.on('data', (c) => {
          bytes += c.length;
        });
        await pipeline(req, fs.createWriteStream(tempPath));
        const item = outboxStore.addFile({ filename: rawName, tempFilePath: tempPath, bytes });
        sendJson(res, 201, { ok: true, id: item.id, filename: item.filename, bytes });
      } catch (err) {
        sendJson(res, 500, { ok: false, error: err.message });
      }
      return;
    }

    if (outboxStore && req.method === 'POST' && urlPath === '/api/outbox/remove') {
      try {
        const { id } = await readJson(req);
        const ok = outboxStore.removeItem(id);
        sendJson(res, ok ? 200 : 404, { ok });
      } catch (err) {
        sendJson(res, 400, { ok: false, error: err.message });
      }
      return;
    }

    if (req.method === 'POST' && urlPath === '/api/pair/start') {
      try {
        const body = await readJson(req);
        const pair = await startPairing(body.host);
        sendJson(res, 200, { ok: true, activePair: pair });
      } catch (err) {
        sendJson(res, 400, { ok: false, error: err.message });
      }
      return;
    }

    if (req.method === 'POST' && urlPath === '/api/inbox/save-to-downloads') {
      try {
        const { id } = await readJson(req);
        const item = inboxStore.getItem(id);
        if (!item || item.type !== 'file' || !item.path || !fs.existsSync(item.path)) {
          sendJson(res, 404, { ok: false, error: 'File item not found' });
          return;
        }
        const downloadsDir = path.join(os.homedir(), 'Downloads');
        const dest = await copyUniqueToDir(item.path, downloadsDir, item.filename || path.basename(item.path));
        inboxStore.markSaved(id, dest);
        if (settingsStore && settingsStore.get().deleteStagingAfterSave && item.path !== dest) {
          await fsp.unlink(item.path).catch(() => {});
        }
        sendJson(res, 200, { ok: true, savedPath: dest });
      } catch (err) {
        sendJson(res, 400, { ok: false, error: err.message });
      }
      return;
    }

    if (req.method === 'POST' && urlPath === '/api/inbox/save-as') {
      try {
        const { id, destPath } = await readJson(req);
        const item = inboxStore.getItem(id);
        if (!item || item.type !== 'file' || !item.path || !fs.existsSync(item.path)) {
          sendJson(res, 404, { ok: false, error: 'File item not found' });
          return;
        }
        if (typeof destPath !== 'string' || !destPath.trim()) {
          sendJson(res, 400, { ok: false, error: 'destPath is required' });
          return;
        }
        const resolvedDest = path.resolve(destPath);
        await fsp.mkdir(path.dirname(resolvedDest), { recursive: true });
        await fsp.copyFile(item.path, resolvedDest);
        inboxStore.markSaved(id, resolvedDest);
        if (settingsStore && settingsStore.get().deleteStagingAfterSave && item.path !== resolvedDest) {
          await fsp.unlink(item.path).catch(() => {});
        }
        sendJson(res, 200, { ok: true, savedPath: resolvedDest });
      } catch (err) {
        sendJson(res, 400, { ok: false, error: err.message });
      }
      return;
    }

    if (req.method === 'POST' && urlPath === '/api/reveal') {
      try {
        const { id } = await readJson(req);
        const item = inboxStore.getItem(id);
        if (!item || item.type !== 'file') {
          sendJson(res, 404, { ok: false, error: 'File item not found' });
          return;
        }
        const targetPath = item.savedPath && fs.existsSync(item.savedPath) ? item.savedPath : item.path;
        const resolvedTarget = path.resolve(targetPath);
        if (!item.savedPath && !resolvedTarget.startsWith(resolvedReceiveDir + path.sep)) {
          sendJson(res, 403, { ok: false, error: 'Path outside receive directory' });
          return;
        }
        execFile('open', ['-R', resolvedTarget], (err) => {
          if (err) {
            sendJson(res, 500, { ok: false, error: err.message });
            return;
          }
          sendJson(res, 200, { ok: true });
        });
      } catch (err) {
        sendJson(res, 400, { ok: false, error: err.message });
      }
      return;
    }

    if (req.method === 'POST' && urlPath === '/api/copy') {
      try {
        const { id } = await readJson(req);
        const item = inboxStore.getItem(id);
        if (!item || item.type !== 'text') {
          sendJson(res, 404, { ok: false, error: 'Text item not found' });
          return;
        }
        const child = spawn('pbcopy');
        child.on('error', (err) => sendJson(res, 500, { ok: false, error: err.message }));
        child.on('close', (code) => {
          if (code === 0) sendJson(res, 200, { ok: true });
          else sendJson(res, 500, { ok: false, error: `pbcopy exited ${code}` });
        });
        child.stdin.end(item.text, 'utf8');
      } catch (err) {
        sendJson(res, 400, { ok: false, error: err.message });
      }
      return;
    }

    if (req.method === 'POST' && urlPath === '/api/devices/revoke') {
      try {
        const { deviceId } = await readJson(req);
        const ok = authStore.revokeDevice(deviceId);
        sendJson(res, ok ? 200 : 404, { ok });
      } catch (err) {
        sendJson(res, 400, { ok: false, error: err.message });
      }
      return;
    }

    sendJson(res, 404, { ok: false, error: 'Not found' });
  });

  server.startPairing = startPairing;
  server.bumpRevision = broadcastUpdate;
  return server;
}

const INDEX_HTML = `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>Transfer · Mac Inbox</title>
<style>
  :root { color-scheme: light dark; font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif; }
  body { max-width: 820px; margin: 24px auto; padding: 0 16px; line-height: 1.45; }
  h1 { font-size: 22px; margin-bottom: 4px; }
  .sub { opacity: 0.7; font-size: 13px; margin-bottom: 20px; }
  .card { border: 1px solid rgba(128,128,128,0.28); border-radius: 12px; padding: 14px 16px; margin-bottom: 16px; }
  .row { display: flex; justify-content: space-between; align-items: center; gap: 12px; flex-wrap: wrap; }
  button { padding: 7px 12px; border-radius: 8px; border: 1px solid rgba(128,128,128,0.4); background: transparent; cursor: pointer; font-weight: 500; }
  button.primary { background: #0a84ff; color: white; border-color: #0a84ff; }
  button.danger { color: #ff453a; border-color: rgba(255,69,58,0.5); }
  code { font-size: 12px; word-break: break-all; }
  .qr { background: white; padding: 10px; border-radius: 10px; display: inline-block; margin-top: 10px; }
  .item { padding: 10px 0; border-top: 1px solid rgba(128,128,128,0.2); }
  .item:first-child { border-top: none; }
  .meta { font-size: 12px; opacity: 0.7; }
  .text-preview { white-space: pre-wrap; word-break: break-word; margin: 6px 0 0; font-size: 14px; }
</style>
</head>
<body>
  <h1>Transfer · Mac Inbox</h1>
  <div class="sub" id="subtitle">Loading...</div>

  <div class="card">
    <div class="row">
      <div>
        <strong>Pair Android Device</strong>
        <div class="meta">Generates a 5-minute single-use QR code with your Mac's TLS fingerprint.</div>
      </div>
      <div style="display:flex; gap:8px; align-items:center;">
        <select id="hostSelect"></select>
        <button class="primary" onclick="startPair()">New Pairing QR</button>
      </div>
    </div>
    <div id="pairBox" style="display:none; margin-top:12px;">
      <div class="qr" id="qrSvg"></div>
      <div class="meta" style="margin-top:8px;">Pairing URI: <code id="pairUri"></code></div>
    </div>
  </div>

  <div class="card">
    <strong>Send to Android (Outbox)</strong>
    <div class="meta" style="margin-bottom:8px;">Drop or pick files, or send a link/text for your paired phone to pull.</div>
    <div id="dropZone" style="border:1.5px dashed rgba(128,128,128,0.45); border-radius:10px; padding:12px; text-align:center; margin-bottom:10px;">
      <input type="file" id="outboxFileInput" multiple style="display:none" onchange="uploadOutboxFiles(this.files)" />
      <button class="primary" onclick="document.getElementById('outboxFileInput').click()">Pick Files to Send</button>
      <span class="meta" style="margin-left:8px;">or drag &amp; drop files here</span>
    </div>
    <div class="row" style="margin-bottom:8px;">
      <input id="outboxTextInput" type="text" placeholder="Type text or paste URL to send to phone..." style="flex:1; padding:7px 10px; border-radius:8px; border:1px solid rgba(128,128,128,0.4); background:transparent; color:inherit;" />
      <button onclick="sendOutboxText()">Send Text</button>
    </div>
    <div id="outboxList"></div>
  </div>

  <div class="card">
    <strong>Inbox (From Android)</strong>
    <div id="inboxList" style="margin-top:8px;"></div>
  </div>

  <div class="card">
    <strong>Paired Devices</strong>
    <div id="deviceList" style="margin-top:8px;"></div>
  </div>

<script>
const UI_TOKEN = __UI_TOKEN__;
function apiPost(path, body) {
  const headers = { 'Content-Type': 'application/json' };
  if (UI_TOKEN) headers['X-Control-Token'] = UI_TOKEN;
  return fetch(path, { method: 'POST', headers, body: JSON.stringify(body) });
}
async function refresh() {
  const res = await fetch('/api/state');
  const data = await res.json();
  document.getElementById('subtitle').textContent =
    'HTTPS port ' + data.port + ' · Saving to ' + data.receiveDir;

  const sel = document.getElementById('hostSelect');
  const prev = sel.value;
  sel.innerHTML = '';
  (data.lanUrls || []).forEach(u => {
    const opt = document.createElement('option');
    opt.value = u.address;
    opt.textContent = u.address + ' (' + u.name + ')';
    sel.appendChild(opt);
  });
  if (prev) sel.value = prev;

  const pairBox = document.getElementById('pairBox');
  if (data.activePair) {
    pairBox.style.display = 'block';
    document.getElementById('qrSvg').innerHTML = data.activePair.svg;
    document.getElementById('pairUri').textContent = data.activePair.uri;
  } else {
    pairBox.style.display = 'none';
  }

  const outboxEl = document.getElementById('outboxList');
  if (!data.outbox || !data.outbox.length) {
    outboxEl.innerHTML = '<div class="meta">No pending items for Android.</div>';
  } else {
    outboxEl.innerHTML = data.outbox.map(item => {
      const label = item.type === 'file'
        ? esc(item.filename) + ' (' + formatBytes(item.bytes) + ')'
        : esc(item.text);
      const badge = item.delivered ? ' · Delivered' : ' · Ready for phone';
      return '<div class="item row">' +
        '<div style="flex:1; min-width:200px;"><strong>' + label + '</strong><div class="meta">' + item.type + badge + '</div></div>' +
        '<button class="danger" onclick="removeOutbox(\\'' + item.id + '\\')">Remove</button>' +
        '</div>';
    }).join('');
  }

  const inboxEl = document.getElementById('inboxList');
  if (!data.items.length) {
    inboxEl.innerHTML = '<div class="meta">No items received yet.</div>';
  } else {
    inboxEl.innerHTML = data.items.map(item => {
      const when = new Date(item.receivedAt).toLocaleString();
      if (item.type === 'file') {
        return '<div class="item row">' +
          '<div><strong>' + esc(item.filename) + '</strong>' +
          '<div class="meta">' + formatBytes(item.bytes) + ' · ' + esc(item.deviceName) + ' · ' + esc(when) + '</div></div>' +
          '<button onclick="reveal(\\'' + item.id + '\\')">Reveal in Finder</button>' +
          '</div>';
      }
      const isUrl = /^https?:\\/\\//i.test(item.text.trim());
      const body = isUrl
        ? '<a href="' + esc(item.text.trim()) + '" target="_blank" rel="noreferrer">' + esc(item.text.trim()) + '</a>'
        : esc(item.text);
      return '<div class="item row">' +
        '<div style="flex:1; min-width:220px;">' +
        '<div class="meta">Text · ' + esc(item.deviceName) + ' · ' + esc(when) + '</div>' +
        '<div class="text-preview">' + body + '</div></div>' +
        '<button onclick="copyItem(\\'' + item.id + '\\', ' + JSON.stringify(item.text) + ')">Copy</button>' +
        '</div>';
    }).join('');
  }

  const devEl = document.getElementById('deviceList');
  if (!data.devices.length) {
    devEl.innerHTML = '<div class="meta">No paired devices yet.</div>';
  } else {
    devEl.innerHTML = data.devices.map(d =>
      '<div class="item row">' +
      '<div><strong>' + esc(d.deviceName) + '</strong><div class="meta">Paired ' + esc(new Date(d.createdAt).toLocaleString()) + '</div></div>' +
      '<button class="danger" onclick="revoke(\\'' + d.deviceId + '\\')">Revoke</button>' +
      '</div>'
    ).join('');
  }
}

async function startPair() {
  const host = document.getElementById('hostSelect').value || undefined;
  await apiPost('/api/pair/start', { host });
  await refresh();
}
async function reveal(id) {
  await apiPost('/api/reveal', { id });
}
async function copyItem(id, text) {
  if (navigator.clipboard) {
    try { await navigator.clipboard.writeText(text); } catch {}
  }
  await apiPost('/api/copy', { id });
}
async function revoke(deviceId) {
  await apiPost('/api/devices/revoke', { deviceId });
  await refresh();
}
async function sendOutboxText() {
  const input = document.getElementById('outboxTextInput');
  const text = input.value.trim();
  if (!text) return;
  await apiPost('/api/outbox/text', { text });
  input.value = '';
  await refresh();
}
async function uploadOutboxFiles(fileList) {
  for (const file of fileList) {
    const headers = { 'X-Filename': encodeURIComponent(file.name) };
    if (UI_TOKEN) headers['X-Control-Token'] = UI_TOKEN;
    await fetch('/api/outbox/file', { method: 'POST', headers, body: file });
  }
  await refresh();
}
async function removeOutbox(id) {
  await apiPost('/api/outbox/remove', { id });
  await refresh();
}
const dz = document.getElementById('dropZone');
dz.addEventListener('dragover', e => { e.preventDefault(); dz.style.borderColor = '#0a84ff'; });
dz.addEventListener('dragleave', () => { dz.style.borderColor = 'rgba(128,128,128,0.45)'; });
dz.addEventListener('drop', e => {
  e.preventDefault();
  dz.style.borderColor = 'rgba(128,128,128,0.45)';
  if (e.dataTransfer && e.dataTransfer.files.length) uploadOutboxFiles(e.dataTransfer.files);
});
function formatBytes(n) {
  if (n < 1024) return n + ' B';
  if (n < 1024*1024) return (n/1024).toFixed(1) + ' KB';
  return (n/(1024*1024)).toFixed(1) + ' MB';
}
function esc(s) {
  return String(s).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
}

refresh();
const es = new EventSource('/events');
es.onmessage = () => refresh();
</script>
</body>
</html>`;
