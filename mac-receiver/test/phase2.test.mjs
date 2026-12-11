import test from 'node:test';
import assert from 'node:assert/strict';
import https from 'node:https';
import fs from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import crypto from 'node:crypto';
import { ensureIdentity } from '../src/identity.mjs';
import { AuthStore } from '../src/authStore.mjs';
import { InboxStore } from '../src/inboxStore.mjs';
import { createHttpsReceiverServer } from '../src/receiver.mjs';
import { createInboxUiServer } from '../src/inboxUi.mjs';

function httpsRequest({ port, path: reqPath, method = 'GET', headers = {}, body = null, expectedFingerprint }) {
  return new Promise((resolve, reject) => {
    const req = https.request(
      {
        hostname: '127.0.0.1',
        port,
        path: reqPath,
        method,
        headers,
        rejectUnauthorized: false, // Verified manually via leaf cert SHA-256 fingerprint below
      },
      (res) => {
        const peerCert = res.socket.getPeerCertificate();
        const actualFp = crypto
          .createHash('sha256')
          .update(peerCert.raw)
          .digest('hex')
          .toUpperCase();
        if (expectedFingerprint && actualFp !== expectedFingerprint) {
          res.destroy();
          reject(new Error(`Fingerprint mismatch: ${actualFp} !== ${expectedFingerprint}`));
          return;
        }
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          const text = Buffer.concat(chunks).toString('utf8');
          resolve({ status: res.statusCode, body: text ? JSON.parse(text) : null });
        });
      }
    );
    req.on('error', reject);
    if (body !== null) {
      req.write(body);
    }
    req.end();
  });
}

async function withPhase2Server(fn) {
  const tmpRoot = await fs.mkdtemp(path.join(os.tmpdir(), 'transfer-p2-'));
  const receiveDir = path.join(tmpRoot, 'received');
  const stateDir = path.join(tmpRoot, 'state');

  const identity = ensureIdentity(stateDir);
  const authStore = new AuthStore(stateDir);
  const inboxStore = new InboxStore(stateDir);
  const server = createHttpsReceiverServer({
    receiveDir,
    authStore,
    inboxStore,
    certPem: identity.certPem,
    keyPem: identity.keyPem,
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();

  try {
    await fn({ port, receiveDir, stateDir, identity, authStore, inboxStore });
  } finally {
    await new Promise((resolve) => server.close(resolve));
    await fs.rm(tmpRoot, { recursive: true, force: true });
  }
}

test('Phase 2: identity generates valid ECDSA cert and 64-char SHA-256 fingerprint', async () => {
  const tmpDir = await fs.mkdtemp(path.join(os.tmpdir(), 'transfer-id-'));
  try {
    const id1 = ensureIdentity(tmpDir);
    assert.match(id1.fingerprint256, /^[0-9A-F]{64}$/);
    const id2 = ensureIdentity(tmpDir);
    assert.equal(id1.fingerprint256, id2.fingerprint256);
  } finally {
    await fs.rm(tmpDir, { recursive: true, force: true });
  }
});

test('Phase 2: HTTPS pair, single-use secret, file & text upload, inbox, and unpair', async () => {
  await withPhase2Server(async ({ port, receiveDir, identity, authStore, inboxStore }) => {
    const fp = identity.fingerprint256;

    // 1. Health check over HTTPS with pinned fingerprint
    const health = await httpsRequest({ port, path: '/health', expectedFingerprint: fp });
    assert.equal(health.status, 200);
    assert.equal(health.body.https, true);

    // 2. Pair with single-use secret
    const { secret } = authStore.createPairingSession(60_000);
    const pairRes = await httpsRequest({
      port,
      path: '/v1/pair',
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ secret, deviceName: 'Galaxy F54' }),
      expectedFingerprint: fp,
    });
    assert.equal(pairRes.status, 201);
    const { deviceToken } = pairRes.body;
    assert.ok(deviceToken);

    // Reusing same secret must fail
    const replayRes = await httpsRequest({
      port,
      path: '/v1/pair',
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ secret, deviceName: 'Attacker' }),
      expectedFingerprint: fp,
    });
    assert.equal(replayRes.status, 401);

    // 3. Upload file over HTTPS
    const pdfBytes = Buffer.from('%PDF-1.4\nhello phase 2\n');
    const fileRes = await httpsRequest({
      port,
      path: '/v1/files',
      method: 'POST',
      headers: {
        Authorization: `Bearer ${deviceToken}`,
        'X-Filename': 'notes.pdf',
        'Content-Length': String(pdfBytes.length),
      },
      body: pdfBytes,
      expectedFingerprint: fp,
    });
    assert.equal(fileRes.status, 201);
    assert.equal(fileRes.body.filename, 'notes.pdf');
    assert.deepEqual(await fs.readFile(path.join(receiveDir, 'notes.pdf')), pdfBytes);

    // 4. Upload text/link over HTTPS
    const textRes = await httpsRequest({
      port,
      path: '/v1/text',
      method: 'POST',
      headers: {
        Authorization: `Bearer ${deviceToken}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ text: 'https://example.com/test' }),
      expectedFingerprint: fp,
    });
    assert.equal(textRes.status, 201);

    const items = inboxStore.listItems();
    assert.equal(items.length, 2);
    assert.equal(items[0].type, 'text');
    assert.equal(items[1].type, 'file');

    // 5. Unpair revokes token
    const unpairRes = await httpsRequest({
      port,
      path: '/v1/unpair',
      method: 'POST',
      headers: { Authorization: `Bearer ${deviceToken}` },
      expectedFingerprint: fp,
    });
    assert.equal(unpairRes.status, 200);

    const afterUnpair = await httpsRequest({
      port,
      path: '/v1/text',
      method: 'POST',
      headers: {
        Authorization: `Bearer ${deviceToken}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ text: 'should fail' }),
      expectedFingerprint: fp,
    });
    assert.equal(afterUnpair.status, 401);
  });
});

test('Phase 2: Inbox UI server exposes state and generates SVG pairing QR', async () => {
  await withPhase2Server(async ({ port, receiveDir, identity, authStore, inboxStore }) => {
    const uiServer = createInboxUiServer({
      receiveDir,
      authStore,
      inboxStore,
      fingerprint256: identity.fingerprint256,
      getReceiverInfo: () => ({ port, lanUrls: [{ name: 'en0', address: '10.254.193.76' }] }),
    });
    await new Promise((resolve) => uiServer.listen(0, '127.0.0.1', resolve));
    const uiPort = uiServer.address().port;

    try {
      const pairRes = await fetch(`http://127.0.0.1:${uiPort}/api/pair/start`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ host: '10.254.193.76' }),
      });
      assert.equal(pairRes.status, 200);
      const pairJson = await pairRes.json();
      assert.ok(pairJson.activePair.uri.startsWith('transfer://pair?'));
      assert.ok(pairJson.activePair.svg.includes('<svg'));
    } finally {
      await new Promise((resolve) => uiServer.close(resolve));
    }
  });
});
