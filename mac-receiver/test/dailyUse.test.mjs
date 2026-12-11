import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import { InboxStore } from '../src/inboxStore.mjs';
import { OutboxStore } from '../src/outboxStore.mjs';
import { saveValidatedStream } from '../src/receiver.mjs';
import { PassThrough } from 'node:stream';

test('Daily-use: OutboxStore persists queued files & text across relaunches', async () => {
  const tmpRoot = await fs.mkdtemp(path.join(os.tmpdir(), 'transfer-persist-'));
  try {
    const outbox1 = new OutboxStore(tmpRoot);
    const tmpFile = path.join(tmpRoot, 'doc.pdf');
    await fs.writeFile(tmpFile, Buffer.from('%PDF-1.4\nhello'));
    const f = outbox1.addFile({ filename: 'doc.pdf', tempFilePath: tmpFile, bytes: 14 });
    const t = outbox1.addText({ text: 'https://example.com/1' });

    // Simulate app relaunch with a fresh OutboxStore
    const outbox2 = new OutboxStore(tmpRoot);
    const items = outbox2.listPublic();
    assert.equal(items.length, 2);
    assert.equal(items[0].id, t.id);
    assert.equal(items[1].id, f.id);
    assert.equal(items[1].filename, 'doc.pdf');
  } finally {
    await fs.rm(tmpRoot, { recursive: true, force: true });
  }
});

test('Daily-use: InboxStore deduplicates text retries by clientMessageId', async () => {
  const tmpRoot = await fs.mkdtemp(path.join(os.tmpdir(), 'transfer-dedup-'));
  try {
    const inbox = new InboxStore(tmpRoot);
    const first = inbox.addTextItem({
      text: '  hello\nworld 🚀 ',
      deviceName: 'Galaxy F54',
      clientMessageId: 'msg-123',
    });
    const retry = inbox.addTextItem({
      text: '  hello\nworld 🚀 ',
      deviceName: 'Galaxy F54',
      clientMessageId: 'msg-123',
    });

    assert.equal(first.id, retry.id);
    assert.equal(inbox.listItems().length, 1);
    assert.equal(inbox.listItems()[0].text, '  hello\nworld 🚀 ');
  } finally {
    await fs.rm(tmpRoot, { recursive: true, force: true });
  }
});

test('Daily-use: saveValidatedStream deduplicates file retry after lost ACK by clientTransferId', async () => {
  const tmpRoot = await fs.mkdtemp(path.join(os.tmpdir(), 'transfer-file-dedup-'));
  const receiveDir = path.join(tmpRoot, 'received');
  try {
    const inbox = new InboxStore(tmpRoot);
    const s1 = new PassThrough();
    const p1 = saveValidatedStream({
      inputStream: s1,
      rawFilename: 'report.pdf',
      declaredLength: 5,
      receiveDir,
      inboxStore: inbox,
      clientTransferId: 'xfer-999',
    });
    s1.end(Buffer.from('hello'));
    const r1 = await p1;

    const s2 = new PassThrough();
    const p2 = saveValidatedStream({
      inputStream: s2,
      rawFilename: 'report.pdf',
      declaredLength: 5,
      receiveDir,
      inboxStore: inbox,
      clientTransferId: 'xfer-999',
    });
    s2.end(Buffer.from('hello'));
    const r2 = await p2;

    assert.equal(r1.filename, 'report.pdf');
    assert.equal(r2.filename, 'report.pdf');
    assert.equal(r2.deduplicated, true);
    assert.equal((await fs.readdir(receiveDir)).length, 1);
    assert.equal(inbox.listItems().length, 1);
  } finally {
    await fs.rm(tmpRoot, { recursive: true, force: true });
  }
});
