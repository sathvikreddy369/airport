import crypto from 'node:crypto';
import EventEmitter from 'node:events';
import fs from 'node:fs';
import path from 'node:path';

const MAX_INBOX_ITEMS = 200;

export class InboxStore extends EventEmitter {
  constructor(stateDir) {
    super();
    this.stateDir = path.resolve(stateDir);
    this.inboxPath = path.join(this.stateDir, 'inbox.json');
    this.items = this.#load();
  }

  #load() {
    try {
      if (!fs.existsSync(this.inboxPath)) return [];
      const parsed = JSON.parse(fs.readFileSync(this.inboxPath, 'utf8'));
      return Array.isArray(parsed) ? parsed : [];
    } catch {
      return [];
    }
  }

  #save() {
    fs.mkdirSync(this.stateDir, { recursive: true, mode: 0o700 });
    const tmp = `${this.inboxPath}.${crypto.randomUUID()}.tmp`;
    fs.writeFileSync(tmp, JSON.stringify(this.items, null, 2), { mode: 0o600 });
    fs.renameSync(tmp, this.inboxPath);
    this.emit('change');
  }

  findFileByTransferId(clientTransferId) {
    if (!clientTransferId) return null;
    return (
      this.items.find(
        (i) =>
          i.type === 'file' &&
          i.clientTransferId === clientTransferId &&
          i.path &&
          fs.existsSync(i.path)
      ) || null
    );
  }

  addFileItem({ filename, filePath, bytes, deviceName, clientTransferId = null }) {
    const existing = this.findFileByTransferId(clientTransferId);
    if (existing) {
      return existing;
    }
    const item = {
      id: crypto.randomUUID(),
      clientTransferId,
      type: 'file',
      filename,
      path: path.resolve(filePath),
      bytes,
      deviceName: deviceName || 'Android',
      receivedAt: new Date().toISOString(),
    };
    this.items.unshift(item);
    if (this.items.length > MAX_INBOX_ITEMS) {
      this.items.length = MAX_INBOX_ITEMS;
    }
    this.#save();
    return item;
  }

  addTextItem({ text, title, deviceName, clientMessageId = null }) {
    if (clientMessageId) {
      const existing = this.items.find(
        (i) => i.type === 'text' && i.clientMessageId === clientMessageId
      );
      if (existing) {
        return existing;
      }
    }
    const item = {
      id: crypto.randomUUID(),
      clientMessageId,
      type: 'text',
      title: title || null,
      text,
      bytes: Buffer.byteLength(text, 'utf8'),
      deviceName: deviceName || 'Android',
      receivedAt: new Date().toISOString(),
    };
    this.items.unshift(item);
    if (this.items.length > MAX_INBOX_ITEMS) {
      this.items.length = MAX_INBOX_ITEMS;
    }
    this.#save();
    return item;
  }

  listItems() {
    return this.items;
  }

  getItem(id) {
    return this.items.find((item) => item.id === id) || null;
  }

  markSaved(id, savedPath) {
    const item = this.getItem(id);
    if (!item) return null;
    item.savedPath = path.resolve(savedPath);
    item.savedAt = new Date().toISOString();
    this.#save();
    return item;
  }

  clearItems() {
    this.items = [];
    this.#save();
  }

  /**
   * Delete staged files for unsaved file items older than retentionDays.
   * Never deletes files with savedPath or when retentionDays <= 0.
   */
  reconcileExpiredUnsaved(retentionDays, nowMs = Date.now()) {
    if (!Number.isFinite(retentionDays) || retentionDays <= 0) return 0;
    const maxAgeMs = retentionDays * 24 * 60 * 60 * 1000;
    let deleted = 0;
    let changed = false;

    const kept = [];
    for (const item of this.items) {
      if (item.type === 'file' && !item.savedPath && item.receivedAt) {
        const ageMs = nowMs - Date.parse(item.receivedAt);
        if (Number.isFinite(ageMs) && ageMs >= maxAgeMs) {
          if (item.path && fs.existsSync(item.path)) {
            try {
              fs.unlinkSync(item.path);
              deleted++;
            } catch {
              // ignore
            }
          }
          changed = true;
          continue;
        }
      }
      kept.push(item);
    }

    if (changed) {
      this.items = kept;
      this.#save();
    }
    return deleted;
  }
}
