import http from 'node:http';
import https from 'node:https';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import crypto from 'node:crypto';
import { Transform } from 'node:stream';
import { pipeline } from 'node:stream/promises';

export const DEFAULT_PORT = 8765;
export const DEFAULT_MAX_BYTES = 100 * 1024 * 1024; // 100 MiB
const MAX_TEXT_JSON_BYTES = 1024 * 1024; // 1 MiB
const MAX_PAIR_JSON_BYTES = 16 * 1024; // 16 KiB
const MAX_CONCURRENT_UPLOADS = 4;
const CHUNK_IDLE_TIMEOUT_MS = 30_000;

/**
 * Reclaim stale .part-*.tmp files left by an unexpected crash.
 * Never deletes completed files.
 */
export async function reconcileStalePartials(receiveDir) {
  const resolved = path.resolve(receiveDir);
  if (!fs.existsSync(resolved)) return 0;
  let cleaned = 0;
  const entries = await fsp.readdir(resolved, { withFileTypes: true });
  for (const entry of entries) {
    if (entry.isFile() && entry.name.startsWith('.part-') && entry.name.endsWith('.tmp')) {
      await fsp.unlink(path.join(resolved, entry.name)).catch(() => {});
      cleaned++;
    }
  }
  return cleaned;
}

/**
 * Sanitize an untrusted filename into a safe single-segment basename.
 * Never returns '.', '..', empty strings, or path separators.
 */
export function sanitizeFilename(rawHeader) {
  let decoded = '';
  if (typeof rawHeader === 'string') {
    const trimmed = rawHeader.trim();
    try {
      decoded = decodeURIComponent(trimmed);
    } catch {
      decoded = trimmed;
    }
  }

  const cleaned = decoded
    .replace(/\\/g, '/')
    .replace(/[\x00-\x1f\x7f]/g, '');

  let base = path.posix.basename(cleaned).trim();
  base = base.replace(/^\.+/, '');

  if (!base || base === '.' || base === '..') {
    return `upload-${Date.now()}`;
  }

  const maxLen = 200;
  if (base.length > maxLen) {
    const ext = path.posix.extname(base);
    const stem = base.slice(0, maxLen - ext.length);
    base = `${stem || 'upload'}${ext}`;
  }

  return base;
}

/**
 * Constant-time bearer token check for Phase 1 static token mode.
 */
export function isValidBearerToken(authHeader, expectedToken) {
  if (typeof authHeader !== 'string' || !expectedToken) {
    return false;
  }
  const prefix = 'Bearer ';
  if (!authHeader.startsWith(prefix)) {
    return false;
  }
  const provided = authHeader.slice(prefix.length).trim();
  const a = Buffer.from(provided, 'utf8');
  const b = Buffer.from(expectedToken, 'utf8');
  if (a.length !== b.length) {
    return false;
  }
  return crypto.timingSafeEqual(a, b);
}

/**
 * Atomically publish tempPath into receiveDir without overwriting existing files.
 */
async function publishUniqueFile(tempPath, receiveDir, safeFilename) {
  const resolvedDir = path.resolve(receiveDir);
  const ext = path.extname(safeFilename);
  const stem = ext ? safeFilename.slice(0, -ext.length) : safeFilename;

  for (let attempt = 0; attempt < 10_000; attempt++) {
    const candidateName = attempt === 0 ? safeFilename : `${stem} (${attempt})${ext}`;
    const candidatePath = path.resolve(resolvedDir, candidateName);

    if (!candidatePath.startsWith(resolvedDir + path.sep)) {
      throw new Error('Resolved path escaped receive directory');
    }

    try {
      await fsp.link(tempPath, candidatePath);
      await fsp.unlink(tempPath).catch(() => {});
      return { filename: candidateName, path: candidatePath };
    } catch (err) {
      if (err && err.code === 'EEXIST') {
        continue;
      }
      throw err;
    }
  }

  throw new Error('Could not allocate a unique filename');
}

function sendJson(res, statusCode, payload) {
  if (res.headersSent || res.writableEnded) {
    return;
  }
  const body = JSON.stringify(payload);
  res.writeHead(statusCode, {
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': Buffer.byteLength(body),
    'Cache-Control': 'no-store',
  });
  res.end(body);
}

async function readJsonBody(req, limitBytes) {
  let total = 0;
  const chunks = [];
  for await (const chunk of req) {
    total += chunk.length;
    if (total > limitBytes) {
      const err = new Error(`JSON body exceeds ${limitBytes} bytes`);
      err.code = 'PAYLOAD_TOO_LARGE';
      throw err;
    }
    chunks.push(chunk);
  }
  const raw = Buffer.concat(chunks).toString('utf8');
  if (!raw.trim()) {
    return {};
  }
  try {
    return JSON.parse(raw);
  } catch {
    const err = new Error('Invalid JSON payload');
    err.code = 'INVALID_JSON';
    throw err;
  }
}

function authenticateRequest(req, { authStore, staticToken }) {
  if (authStore) {
    return authStore.verifyBearerHeader(req.headers.authorization);
  }
  if (staticToken && isValidBearerToken(req.headers.authorization, staticToken)) {
    return { deviceId: 'dev-token', deviceName: 'Dev Token' };
  }
  return null;
}

/**
 * Validate, stream to a temp file, enforce maxBytes, atomically publish, and record in inbox.
 */
export async function saveValidatedStream({
  inputStream,
  rawFilename,
  declaredLength = null,
  receiveDir,
  maxBytes = DEFAULT_MAX_BYTES,
  inboxStore = null,
  device = { deviceName: 'Android' },
  clientTransferId = null,
  checkComplete = null,
}) {
  const resolvedReceiveDir = path.resolve(receiveDir);

  if (inboxStore && clientTransferId) {
    const existing = inboxStore.findFileByTransferId(clientTransferId);
    if (existing) {
      inputStream.resume();
      return {
        filename: existing.filename,
        bytes: existing.bytes,
        path: existing.path,
        deduplicated: true,
      };
    }
  }

  if (declaredLength !== null && declaredLength > maxBytes) {
    const err = new Error(`File exceeds maximum allowed size (${maxBytes} bytes)`);
    err.code = 'PAYLOAD_TOO_LARGE';
    throw err;
  }

  const safeFilename = sanitizeFilename(rawFilename);
  const tempName = `.part-${crypto.randomUUID()}.tmp`;
  const tempPath = path.join(resolvedReceiveDir, tempName);

  await fsp.mkdir(resolvedReceiveDir, { recursive: true });

  let receivedBytes = 0;
  const limiter = new Transform({
    transform(chunk, _encoding, callback) {
      receivedBytes += chunk.length;
      if (receivedBytes > maxBytes) {
        const err = new Error(`Upload exceeded maxBytes (${maxBytes})`);
        err.code = 'PAYLOAD_TOO_LARGE';
        callback(err);
        return;
      }
      callback(null, chunk);
    },
  });

  const writeStream = fs.createWriteStream(tempPath, { flags: 'wx' });

  try {
    await pipeline(inputStream, limiter, writeStream);

    if (checkComplete && !checkComplete()) {
      const err = new Error('Upload interrupted before completion');
      err.code = 'INCOMPLETE_UPLOAD';
      throw err;
    }

    if (declaredLength !== null && receivedBytes !== declaredLength) {
      const err = new Error(
        `Content-Length mismatch: expected ${declaredLength}, got ${receivedBytes}`
      );
      err.code = 'INCOMPLETE_UPLOAD';
      throw err;
    }

    const published = await publishUniqueFile(tempPath, resolvedReceiveDir, safeFilename);

    if (inboxStore) {
      inboxStore.addFileItem({
        filename: published.filename,
        filePath: published.path,
        bytes: receivedBytes,
        deviceName: device.deviceName,
        clientTransferId,
      });
    }

    return { filename: published.filename, bytes: receivedBytes, path: published.path };
  } catch (err) {
    await fsp.unlink(tempPath).catch(() => {});
    throw err;
  }
}

async function handleFileUpload(req, res, { resolvedReceiveDir, maxBytes, inboxStore, device }) {
  let declaredLength = null;
  const rawContentLength = req.headers['content-length'];
  if (rawContentLength !== undefined) {
    if (!/^\d+$/.test(String(rawContentLength))) {
      req.resume();
      sendJson(res, 400, { ok: false, error: 'Invalid Content-Length header' });
      return;
    }
    declaredLength = Number(rawContentLength);
    if (declaredLength > maxBytes) {
      req.resume();
      sendJson(res, 413, {
        ok: false,
        error: `File exceeds maximum allowed size (${maxBytes} bytes)`,
        maxBytes,
      });
      return;
    }
  }

  try {
    const rawTransferId = req.headers['x-transfer-id'];
    const clientTransferId =
      typeof rawTransferId === 'string' && rawTransferId.trim()
        ? rawTransferId.trim().slice(0, 128)
        : null;

    const published = await saveValidatedStream({
      inputStream: req,
      rawFilename: req.headers['x-filename'],
      declaredLength,
      receiveDir: resolvedReceiveDir,
      maxBytes,
      inboxStore,
      device,
      clientTransferId,
      checkComplete: () => req.complete,
    });

    sendJson(res, 201, {
      ok: true,
      filename: published.filename,
      bytes: published.bytes,
    });
  } catch (err) {
    if (err && err.code === 'PAYLOAD_TOO_LARGE') {
      sendJson(res, 413, {
        ok: false,
        error: `File exceeds maximum allowed size (${maxBytes} bytes)`,
        maxBytes,
      });
    } else if (err && err.code === 'ENOSPC') {
      sendJson(res, 507, {
        ok: false,
        error: 'Mac disk is full (ENOSPC). Free space and retry.',
      });
    } else if (err && err.code === 'INCOMPLETE_UPLOAD') {
      sendJson(res, 400, { ok: false, error: err.message });
    } else if (err && err.code === 'ERR_STREAM_PREMATURE_CLOSE') {
      if (!res.headersSent && !res.writableEnded) {
        sendJson(res, 499, { ok: false, error: 'Upload aborted by client' });
      }
    } else {
      sendJson(res, 500, { ok: false, error: err ? err.message : 'Upload failed' });
    }
  }
}

function createRequestHandler({
  receiveDir,
  maxBytes = DEFAULT_MAX_BYTES,
  authStore = null,
  inboxStore = null,
  outboxStore = null,
  staticToken = null,
  isLanMode = false,
  isHttps = false,
  onTransferDelta = null,
}) {
  const resolvedReceiveDir = path.resolve(receiveDir);

  return async (req, res) => {
    const urlPath = (req.url || '/').split('?')[0];

    if (req.method === 'GET' && urlPath === '/health') {
      sendJson(res, 200, {
        ok: true,
        service: 'transfer-mac-receiver',
        phase: isHttps ? 2 : 1,
        https: isHttps,
        mode: isHttps
          ? 'https-paired'
          : isLanMode
            ? 'lan-dev-plaintext'
            : 'loopback-dev-plaintext',
        maxBytes,
      });
      return;
    }

    if (authStore && req.method === 'POST' && urlPath === '/v1/pair') {
      try {
        const body = await readJsonBody(req, MAX_PAIR_JSON_BYTES);
        const paired = authStore.exchangePairingSecret({
          secret: body.secret,
          deviceName: body.deviceName,
        });
        if (!paired) {
          sendJson(res, 401, { ok: false, error: 'Invalid or expired pairing secret' });
          return;
        }
        sendJson(res, 201, {
          ok: true,
          deviceId: paired.deviceId,
          deviceName: paired.deviceName,
          deviceToken: paired.deviceToken,
        });
      } catch (err) {
        const status = err.code === 'PAYLOAD_TOO_LARGE' ? 413 : 400;
        sendJson(res, status, { ok: false, error: err.message });
      }
      return;
    }

    if (authStore && req.method === 'POST' && urlPath === '/v1/unpair') {
      const device = authenticateRequest(req, { authStore, staticToken });
      req.resume();
      if (!device) {
        sendJson(res, 401, { ok: false, error: 'Unauthorized' });
        return;
      }
      authStore.revokeDevice(device.deviceId);
      sendJson(res, 200, { ok: true });
      return;
    }

    if (req.method === 'POST' && urlPath === '/v1/files') {
      const device = authenticateRequest(req, { authStore, staticToken });
      if (!device) {
        req.resume();
        sendJson(res, 401, {
          ok: false,
          error: 'Unauthorized: invalid or missing bearer token',
        });
        return;
      }
      if (onTransferDelta) onTransferDelta(1);
      try {
        await handleFileUpload(req, res, {
          resolvedReceiveDir,
          maxBytes,
          inboxStore,
          device,
        });
      } finally {
        if (onTransferDelta) onTransferDelta(-1);
      }
      return;
    }

    if (req.method === 'POST' && urlPath === '/v1/text') {
      const device = authenticateRequest(req, { authStore, staticToken });
      if (!device) {
        req.resume();
        sendJson(res, 401, { ok: false, error: 'Unauthorized' });
        return;
      }
      try {
        const body = await readJsonBody(req, MAX_TEXT_JSON_BYTES);
        if (typeof body.text !== 'string' || !body.text.trim()) {
          sendJson(res, 400, { ok: false, error: 'Field "text" must be a non-empty string' });
          return;
        }
        const title = typeof body.title === 'string' && body.title.trim()
          ? body.title.trim().slice(0, 120)
          : null;

        const clientMessageId =
          typeof body.messageId === 'string' && body.messageId.trim()
            ? body.messageId.trim().slice(0, 128)
            : null;

        let item = null;
        if (inboxStore) {
          item = inboxStore.addTextItem({
            text: body.text,
            title,
            deviceName: device.deviceName,
            clientMessageId,
          });
        }
        sendJson(res, 201, {
          ok: true,
          id: item ? item.id : null,
          bytes: Buffer.byteLength(body.text, 'utf8'),
        });
      } catch (err) {
        const status = err.code === 'PAYLOAD_TOO_LARGE' ? 413 : 400;
        sendJson(res, status, { ok: false, error: err.message });
      }
      return;
    }

    if (outboxStore && req.method === 'GET' && urlPath === '/v1/outbox') {
      const device = authenticateRequest(req, { authStore, staticToken });
      req.resume();
      if (!device) {
        sendJson(res, 401, { ok: false, error: 'Unauthorized' });
        return;
      }
      sendJson(res, 200, { ok: true, items: outboxStore.listPublic() });
      return;
    }

    if (outboxStore && req.method === 'GET' && urlPath.startsWith('/v1/outbox/') && urlPath.endsWith('/download')) {
      const device = authenticateRequest(req, { authStore, staticToken });
      req.resume();
      if (!device) {
        sendJson(res, 401, { ok: false, error: 'Unauthorized' });
        return;
      }
      const parts = urlPath.split('/');
      const id = parts[3];
      const item = outboxStore.getItem(id);
      if (!item || item.type !== 'file' || !item.filePath || !fs.existsSync(item.filePath)) {
        sendJson(res, 404, { ok: false, error: 'Outbox file not found' });
        return;
      }
      const stat = fs.statSync(item.filePath);
      const total = stat.size;
      const rangeHeader = req.headers.range;
      if (rangeHeader) {
        const match = /^bytes=(\d+)-(\d*)$/.exec(String(rangeHeader).trim());
        if (!match) {
          res.writeHead(416, { 'Content-Range': `bytes */${total}` });
          res.end();
          return;
        }
        const start = Number(match[1]);
        const end = match[2] ? Math.min(Number(match[2]), total - 1) : total - 1;
        if (start >= total || start > end) {
          res.writeHead(416, { 'Content-Range': `bytes */${total}` });
          res.end();
          return;
        }
        res.writeHead(206, {
          'Content-Type': 'application/octet-stream',
          'Content-Length': end - start + 1,
          'Content-Range': `bytes ${start}-${end}/${total}`,
          'Accept-Ranges': 'bytes',
        });
        fs.createReadStream(item.filePath, { start, end }).pipe(res);
      } else {
        res.writeHead(200, {
          'Content-Type': 'application/octet-stream',
          'Content-Length': total,
          'Accept-Ranges': 'bytes',
        });
        fs.createReadStream(item.filePath).pipe(res);
      }
      return;
    }

    if (outboxStore && req.method === 'POST' && urlPath.startsWith('/v1/outbox/') && urlPath.endsWith('/ack')) {
      const device = authenticateRequest(req, { authStore, staticToken });
      req.resume();
      if (!device) {
        sendJson(res, 401, { ok: false, error: 'Unauthorized' });
        return;
      }
      const parts = urlPath.split('/');
      const id = parts[3];
      const ok = outboxStore.markAcked(id, device.deviceName);
      sendJson(res, ok ? 200 : 404, { ok });
      return;
    }

    req.resume();
    sendJson(res, 404, { ok: false, error: `Not found: ${req.method} ${urlPath}` });
  };
}

/**
 * Phase 1 HTTP receiver (kept for explicit --dev-http mode and Phase 1 tests).
 */
export function createReceiverServer({
  receiveDir,
  token,
  maxBytes = DEFAULT_MAX_BYTES,
  isLanMode = false,
} = {}) {
  if (!receiveDir) throw new Error('receiveDir is required');
  if (!token) throw new Error('token is required');

  const handler = createRequestHandler({
    receiveDir,
    maxBytes,
    staticToken: token,
    isLanMode,
    isHttps: false,
  });
  return http.createServer(handler);
}

/**
 * Phase 2 authenticated HTTPS receiver.
 */
export function createHttpsReceiverServer({
  receiveDir,
  authStore,
  inboxStore = null,
  outboxStore = null,
  certPem,
  keyPem,
  maxBytes = DEFAULT_MAX_BYTES,
} = {}) {
  if (!receiveDir) throw new Error('receiveDir is required');
  if (!authStore) throw new Error('authStore is required');
  if (!certPem || !keyPem) throw new Error('certPem and keyPem are required');

  let activeTransfers = 0;
  const handler = createRequestHandler({
    receiveDir,
    maxBytes,
    authStore,
    inboxStore,
    outboxStore,
    isHttps: true,
    onTransferDelta: (delta) => {
      activeTransfers = Math.max(0, activeTransfers + delta);
    },
  });
  const server = https.createServer({ cert: certPem, key: keyPem }, (req, res) => {
    req.setTimeout(CHUNK_IDLE_TIMEOUT_MS, () => {
      req.destroy(new Error('Upload idle timeout'));
    });
    if (req.method === 'POST' && (req.url || '').startsWith('/v1/files') && activeTransfers >= MAX_CONCURRENT_UPLOADS) {
      req.resume();
      sendJson(res, 503, { ok: false, error: 'Too many concurrent uploads; retry shortly.' });
      return;
    }
    handler(req, res);
  });
  server.headersTimeout = 15_000;
  server.requestTimeout = 0;
  server.getActiveTransfers = () => activeTransfers;
  return server;
}
