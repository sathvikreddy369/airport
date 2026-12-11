import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import { InboxStore } from '../src/inboxStore.mjs';
import { SettingsStore } from '../src/settingsStore.mjs';

test('SettingsStore persists saveBehavior, unsavedRetentionDays, deleteStagingAfterSave, and autoCopyText', async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'transfer-settings-'));
  try {
    const s1 = new SettingsStore(dir);
    assert.equal(s1.get().unsavedRetentionDays, 7);
    assert.equal(s1.get().saveBehavior, 'ask');

    s1.update({ saveBehavior: 'downloads', unsavedRetentionDays: 0, deleteStagingAfterSave: true, autoCopyText: false });

    const s2 = new SettingsStore(dir);
    assert.deepEqual(s2.get(), {
      saveBehavior: 'downloads',
      unsavedRetentionDays: 0,
      deleteStagingAfterSave: true,
      autoCopyText: false,
    });
  } finally {
    await fs.rm(dir, { recursive: true, force: true });
  }
});

test('InboxStore.reconcileExpiredUnsaved deletes only expired unsaved files and keeps saved/recent/never-expire files', async () => {
  const root = await fs.mkdtemp(path.join(os.tmpdir(), 'transfer-ret-'));
  const receiveDir = path.join(root, 'received');
  await fs.mkdir(receiveDir, { recursive: true });
  try {
    const inbox = new InboxStore(root);
    const oldUnsavedPath = path.join(receiveDir, 'old-unsaved.pdf');
    const oldSavedPath = path.join(receiveDir, 'old-saved.pdf');
    const recentUnsavedPath = path.join(receiveDir, 'recent.pdf');
    await fs.writeFile(oldUnsavedPath, '1');
    await fs.writeFile(oldSavedPath, '2');
    await fs.writeFile(recentUnsavedPath, '3');

    const i1 = inbox.addFileItem({ filename: 'old-unsaved.pdf', filePath: oldUnsavedPath, bytes: 1, deviceName: 'F54' });
    const i2 = inbox.addFileItem({ filename: 'old-saved.pdf', filePath: oldSavedPath, bytes: 1, deviceName: 'F54' });
    const i3 = inbox.addFileItem({ filename: 'recent.pdf', filePath: recentUnsavedPath, bytes: 1, deviceName: 'F54' });
    inbox.markSaved(i2.id, '/tmp/user-saved.pdf');

    const tenDaysAgo = new Date(Date.now() - 10 * 24 * 60 * 60 * 1000).toISOString();
    i1.receivedAt = tenDaysAgo;
    i2.receivedAt = tenDaysAgo;

    // retentionDays = 0 (Never) must delete nothing
    assert.equal(inbox.reconcileExpiredUnsaved(0), 0);

    // retentionDays = 7 must delete only old-unsaved.pdf
    const deleted = inbox.reconcileExpiredUnsaved(7);
    assert.equal(deleted, 1);
    const remaining = (await fs.readdir(receiveDir)).sort();
    assert.deepEqual(remaining, ['old-saved.pdf', 'recent.pdf']);
    assert.equal(inbox.listItems().length, 2);
  } finally {
    await fs.rm(root, { recursive: true, force: true });
  }
});
