import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import { PassThrough } from 'node:stream';
import { AuthStore } from '../src/authStore.mjs';
import { InboxStore } from '../src/inboxStore.mjs';
import { MAX_BLE_IMAGE_BYTES, processBleStream } from '../src/bleTransport.mjs';

function wrapLengthPrefixed(payload) {
  const hdr = Buffer.alloc(4);
  hdr.writeUInt32BE(payload.length, 0);
  return Buffer.concat([hdr, payload]);
}

function buildBleImageFrame({ token, filename, imageBytes, sha256 }) {
  const metaBuf = Buffer.from(
    JSON.stringify({ token, filename, size: imageBytes.length, sha256 }),
    'utf8'
  );
  const hdr = Buffer.alloc(8);
  hdr.write('BLI1', 0, 'ascii');
  hdr.writeUInt32BE(metaBuf.length, 4);
  return wrapLengthPrefixed(Buffer.concat([hdr, metaBuf, imageBytes]));
}

test('Phase 4 BLE: authenticates paired peer for text/links and experimental images with SHA-256 check', async () => {
  const tmpRoot = await fs.mkdtemp(path.join(os.tmpdir(), 'transfer-ble-'));
  const receiveDir = path.join(tmpRoot, 'received');
  try {
    const authStore = new AuthStore(tmpRoot);
    const inboxStore = new InboxStore(tmpRoot);
    const { secret } = authStore.createPairingSession();
    const { deviceToken } = authStore.exchangePairingSecret({ secret, deviceName: 'Galaxy F54' });

    const input = new PassThrough();
    const output = new PassThrough();
    const acks = [];
    output.on('data', (chunk) => {
      for (const l of chunk.toString('utf8').split('\n')) {
        if (l.trim()) acks.push(JSON.parse(l));
      }
    });

    const runner = processBleStream({ input, output, receiveDir, authStore, inboxStore });

    // 1. Unauthorized text
    input.write(wrapLengthPrefixed(Buffer.from(JSON.stringify({ token: 'wrong', text: 'https://evil.example' }))));
    // 2. Authorized text
    input.write(wrapLengthPrefixed(Buffer.from(JSON.stringify({ token: deviceToken, text: 'https://ok.example' }))));

    // 3. Valid experimental BLE image (50 KB)
    const img50k = crypto.randomBytes(50 * 1024);
    const sha50k = crypto.createHash('sha256').update(img50k).digest('hex');
    input.write(buildBleImageFrame({ token: deviceToken, filename: 'photo50k.jpg', imageBytes: img50k, sha256: sha50k }));

    // 4. Corrupted SHA-256 BLE image -> must reject and leave no file
    input.write(buildBleImageFrame({ token: deviceToken, filename: 'bad.jpg', imageBytes: img50k, sha256: '0'.repeat(64) }));

    // 5. Oversized BLE image -> must reject
    const tooBig = Buffer.alloc(MAX_BLE_IMAGE_BYTES + 1, 0xaa);
    const shaBig = crypto.createHash('sha256').update(tooBig).digest('hex');
    input.write(buildBleImageFrame({ token: deviceToken, filename: 'huge.jpg', imageBytes: tooBig, sha256: shaBig }));

    input.end();
    await runner;

    assert.equal(acks.length, 5);
    assert.equal(acks[0].ok, false);
    assert.equal(acks[1].ok, true);
    assert.equal(acks[2].ok, true);
    assert.equal(acks[2].filename, 'photo50k.jpg');
    assert.equal(acks[3].ok, false);
    assert.match(acks[3].error, /SHA-256/);
    assert.equal(acks[4].ok, false);
    assert.match(acks[4].error, /exceeds BLE limit/);

    assert.deepEqual(await fs.readFile(path.join(receiveDir, 'photo50k.jpg')), img50k);
    const entries = await fs.readdir(receiveDir);
    assert.deepEqual(entries, ['photo50k.jpg']);
  } finally {
    await fs.rm(tmpRoot, { recursive: true, force: true });
  }
});
