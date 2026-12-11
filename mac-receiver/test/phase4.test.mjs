import test from 'node:test';
import assert from 'node:assert/strict';
import https from 'node:https';
import fs from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import { ensureIdentity } from '../src/identity.mjs';
import { AuthStore } from '../src/authStore.mjs';
import { InboxStore } from '../src/inboxStore.mjs';
import { OutboxStore } from '../src/outboxStore.mjs';
import { createHttpsReceiverServer } from '../src/receiver.mjs';

function httpsReq({ port, reqPath, method = 'GET', headers = {}, body = null }) {
  return new Promise((resolve, reject) => {
    const req = https.request(
      { hostname: '127.0.0.1', port, path: reqPath, method, headers, rejectUnauthorized: false },
      (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, buf: Buffer.concat(chunks) }));
      }
    );
    req.on('error', reject);
    if (body) req.write(body);
    req.end();
  });
}

test('Phase 4: Mac -> Android outbox list, full & Range download, and ack', async () => {
  const tmpRoot = await fs.mkdtemp(path.join(os.tmpdir(), 'transfer-p4-'));
  const receiveDir = path.join(tmpRoot, 'received');
  const stateDir = path.join(tmpRoot, 'state');

  const identity = ensureIdentity(stateDir);
  const authStore = new AuthStore(stateDir);
  const inboxStore = new InboxStore(stateDir);
  const outboxStore = new OutboxStore(stateDir);

  const server = createHttpsReceiverServer({
    receiveDir,
    authStore,
    inboxStore,
    outboxStore,
    certPem: identity.certPem,
    keyPem: identity.keyPem,
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();

  try {
    const { secret } = authStore.createPairingSession();
    const { deviceToken } = authStore.exchangePairingSecret({ secret, deviceName: 'Galaxy F54' });

    const tmpFile = path.join(tmpRoot, 'sample.bin');
    const payload = Buffer.from('0123456789ABCDEF');
    await fs.writeFile(tmpFile, payload);
    const fileItem = outboxStore.addFile({ filename: 'sample.bin', tempFilePath: tmpFile, bytes: payload.length });
    const textItem = outboxStore.addText({ text: 'https://transfer.local/ok' });

    const listRes = await httpsReq({
      port,
      reqPath: '/v1/outbox',
      headers: { Authorization: `Bearer ${deviceToken}` },
    });
    assert.equal(listRes.status, 200);
    const listJson = JSON.parse(listRes.buf.toString('utf8'));
    assert.equal(listJson.items.length, 2);

    // Full download
    const fullRes = await httpsReq({
      port,
      reqPath: `/v1/outbox/${fileItem.id}/download`,
      headers: { Authorization: `Bearer ${deviceToken}` },
    });
    assert.equal(fullRes.status, 200);
    assert.deepEqual(fullRes.buf, payload);

    // Range download (resumable)
    const rangeRes = await httpsReq({
      port,
      reqPath: `/v1/outbox/${fileItem.id}/download`,
      headers: { Authorization: `Bearer ${deviceToken}`, Range: 'bytes=10-' },
    });
    assert.equal(rangeRes.status, 206);
    assert.equal(rangeRes.buf.toString('utf8'), 'ABCDEF');

    // Ack
    const ackRes = await httpsReq({
      port,
      reqPath: `/v1/outbox/${textItem.id}/ack`,
      method: 'POST',
      headers: { Authorization: `Bearer ${deviceToken}` },
    });
    assert.equal(ackRes.status, 200);
    assert.equal(outboxStore.listPublic().find((i) => i.id === textItem.id).delivered, true);
  } finally {
    await new Promise((resolve) => server.close(resolve));
    await fs.rm(tmpRoot, { recursive: true, force: true });
  }
});
