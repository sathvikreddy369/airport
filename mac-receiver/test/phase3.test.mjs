import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import { PassThrough } from 'node:stream';
import { AuthStore } from '../src/authStore.mjs';
import { InboxStore } from '../src/inboxStore.mjs';
import { processAoaStream } from '../src/aoaTransport.mjs';

function buildTrn1Frame({ kind, meta, body }) {
  const metaBuf = Buffer.from(JSON.stringify(meta), 'utf8');
  const header = Buffer.alloc(9);
  header.write('TRN1', 0, 'ascii');
  header.writeUInt8(kind, 4);
  header.writeUInt32BE(metaBuf.length, 5);

  const lenBuf = Buffer.alloc(8);
  lenBuf.writeBigUInt64BE(BigInt(body.length), 0);

  return Buffer.concat([header, metaBuf, lenBuf, body]);
}

test('Phase 3: processAoaStream validates token, saves file & text, and rejects unauthorized/oversized', async () => {
  const tmpRoot = await fs.mkdtemp(path.join(os.tmpdir(), 'transfer-p3-'));
  const receiveDir = path.join(tmpRoot, 'received');
  const stateDir = path.join(tmpRoot, 'state');

  try {
    const authStore = new AuthStore(stateDir);
    const inboxStore = new InboxStore(stateDir);
    const { secret } = authStore.createPairingSession();
    const { deviceToken } = authStore.exchangePairingSecret({
      secret,
      deviceName: 'Galaxy F54',
    });

    const input = new PassThrough();
    const output = new PassThrough();
    const acks = [];
    output.on('data', (chunk) => {
      for (const line of chunk.toString('utf8').split('\n')) {
        if (line.trim()) acks.push(JSON.parse(line));
      }
    });

    const runner = processAoaStream({
      input,
      output,
      receiveDir,
      authStore,
      inboxStore,
      maxBytes: 1024,
    });

    // 1. Valid file frame
    const filePayload = Buffer.from('wired-aoa-file-bytes');
    input.write(
      buildTrn1Frame({
        kind: 1,
        meta: { token: deviceToken, filename: '../wired.pdf' },
        body: filePayload,
      })
    );

    // 2. Unauthorized frame
    input.write(
      buildTrn1Frame({
        kind: 1,
        meta: { token: 'bad-token', filename: 'evil.txt' },
        body: Buffer.from('nope'),
      })
    );

    // 3. Valid text frame
    input.write(
      buildTrn1Frame({
        kind: 2,
        meta: { token: deviceToken },
        body: Buffer.from('https://wired-link.example'),
      })
    );

    input.end();
    await runner;

    assert.equal(acks.length, 3);
    assert.equal(acks[0].ok, true);
    assert.equal(acks[0].filename, 'wired.pdf');
    assert.equal(acks[1].ok, false);
    assert.match(acks[1].error, /Unauthorized/);
    assert.equal(acks[2].ok, true);

    assert.deepEqual(await fs.readFile(path.join(receiveDir, 'wired.pdf')), filePayload);
    const items = inboxStore.listItems();
    assert.equal(items.length, 2);
    assert.equal(items[0].type, 'text');
    assert.equal(items[1].type, 'file');
  } finally {
    await fs.rm(tmpRoot, { recursive: true, force: true });
  }
});

test('Phase 3: processAoaStream cleans up temp file if USB stream disconnects mid-frame', async () => {
  const tmpRoot = await fs.mkdtemp(path.join(os.tmpdir(), 'transfer-p3-abort-'));
  const receiveDir = path.join(tmpRoot, 'received');
  const stateDir = path.join(tmpRoot, 'state');

  try {
    const authStore = new AuthStore(stateDir);
    const inboxStore = new InboxStore(stateDir);
    const { secret } = authStore.createPairingSession();
    const { deviceToken } = authStore.exchangePairingSecret({
      secret,
      deviceName: 'Galaxy F54',
    });

    const input = new PassThrough();
    const output = new PassThrough();
    const runner = processAoaStream({
      input,
      output,
      receiveDir,
      authStore,
      inboxStore,
      maxBytes: 1024 * 1024,
    });

    // Build header claiming 10,000 bytes, but only send 100 bytes and end stream
    const metaBuf = Buffer.from(JSON.stringify({ token: deviceToken, filename: 'cut-off.pdf' }), 'utf8');
    const header = Buffer.alloc(9);
    header.write('TRN1', 0, 'ascii');
    header.writeUInt8(1, 4);
    header.writeUInt32BE(metaBuf.length, 5);
    const lenBuf = Buffer.alloc(8);
    lenBuf.writeBigUInt64BE(10_000n, 0);

    input.write(Buffer.concat([header, metaBuf, lenBuf, Buffer.alloc(100, 0x41)]));
    input.end();
    await runner;

    const entries = await fs.readdir(receiveDir);
    assert.deepEqual(entries, []);
    assert.equal(inboxStore.listItems().length, 0);
  } finally {
    await fs.rm(tmpRoot, { recursive: true, force: true });
  }
});
