import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import { AuthStore } from '../src/authStore.mjs';
import { InboxStore } from '../src/inboxStore.mjs';
import { OutboxStore } from '../src/outboxStore.mjs';
import { createInboxUiServer } from '../src/inboxUi.mjs';
import { reconcileStalePartials } from '../src/receiver.mjs';

test('Cleanup: reconcileStalePartials removes .part-*.tmp and preserves completed files', async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'transfer-reconcile-'));
  try {
    await fs.writeFile(path.join(dir, '.part-123.tmp'), 'partial');
    await fs.writeFile(path.join(dir, 'keep.pdf'), 'complete');
    const cleaned = await reconcileStalePartials(dir);
    assert.equal(cleaned, 1);
    const entries = await fs.readdir(dir);
    assert.deepEqual(entries, ['keep.pdf']);
  } finally {
    await fs.rm(dir, { recursive: true, force: true });
  }
});

test('Cleanup: OutboxStore.clearDelivered reclaims delivered files and keeps pending items', async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'transfer-outbox-clean-'));
  try {
    const outbox = new OutboxStore(dir);
    const f1 = path.join(dir, 'a.bin');
    const f2 = path.join(dir, 'b.bin');
    await fs.writeFile(f1, 'aaa');
    await fs.writeFile(f2, 'bbb');

    const delivered = outbox.addFile({ filename: 'a.bin', tempFilePath: f1, bytes: 3 });
    const pending = outbox.addFile({ filename: 'b.bin', tempFilePath: f2, bytes: 3 });
    outbox.markAcked(delivered.id, 'Galaxy F54');

    const removed = outbox.clearDelivered();
    assert.equal(removed, 1);
    assert.equal(outbox.listPublic().length, 1);
    assert.equal(outbox.listPublic()[0].id, pending.id);

    const stagedFiles = await fs.readdir(outbox.outboxFilesDir);
    assert.equal(stagedFiles.length, 1);
    assert.ok(stagedFiles[0].endsWith('b.bin'));
  } finally {
    await fs.rm(dir, { recursive: true, force: true });
  }
});

test('Security: InboxUiServer enforces loopback Origin, X-Control-Token, and clear-history preserves saved files', async () => {
  const root = await fs.mkdtemp(path.join(os.tmpdir(), 'transfer-ui-sec-'));
  const receiveDir = path.join(root, 'received');
  const savedDir = path.join(root, 'user-saved');
  await fs.mkdir(receiveDir, { recursive: true });
  await fs.mkdir(savedDir, { recursive: true });

  const authStore = new AuthStore(root);
  const inboxStore = new InboxStore(root);
  const outboxStore = new OutboxStore(root);
  const uiToken = 'secret-ui-token-123';

  const savedFile = path.join(savedDir, 'important.pdf');
  await fs.writeFile(savedFile, 'important');
  const staged = path.join(receiveDir, 'important.pdf');
  await fs.writeFile(staged, 'important');
  const item = inboxStore.addFileItem({ filename: 'important.pdf', filePath: staged, bytes: 9, deviceName: 'F54' });
  inboxStore.markSaved(item.id, savedFile);

  const server = createInboxUiServer({
    receiveDir,
    authStore,
    inboxStore,
    outboxStore,
    fingerprint256: 'A'.repeat(64),
    uiToken,
    getReceiverInfo: () => ({ port: 8765, lanUrls: [] }),
  });

  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const { port } = server.address();

  try {
    // 1. Missing token -> 401
    const noTok = await fetch(`http://127.0.0.1:${port}/api/inbox/clear-history`, { method: 'POST' });
    assert.equal(noTok.status, 401);

    // 2. Cross-origin -> 403
    const badOrigin = await fetch(`http://127.0.0.1:${port}/api/inbox/clear-history`, {
      method: 'POST',
      headers: { Origin: 'https://evil.example', 'X-Control-Token': uiToken },
    });
    assert.equal(badOrigin.status, 403);

    // 3. Valid token -> 200 and user-saved file is untouched
    const okRes = await fetch(`http://127.0.0.1:${port}/api/inbox/clear-history`, {
      method: 'POST',
      headers: { 'X-Control-Token': uiToken },
    });
    assert.equal(okRes.status, 200);
    assert.equal(inboxStore.listItems().length, 0);
    assert.equal(await fs.readFile(savedFile, 'utf8'), 'important');
  } finally {
    await new Promise((r) => server.close(r));
    await fs.rm(root, { recursive: true, force: true });
  }
});
