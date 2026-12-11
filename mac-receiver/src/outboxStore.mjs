import crypto from 'node:crypto';
import EventEmitter from 'node:events';
import fs from 'node:fs';
import path from 'node:path';

export class OutboxStore extends EventEmitter {
  constructor(stateDir) {
    super();
    this.stateDir = path.resolve(stateDir);
    this.outboxFilesDir = path.join(this.stateDir, 'outbox-files');
    this.outboxPath = path.join(this.stateDir, 'outbox.json');
    this.#reconcileTempFiles();
    this.items = this.#load();
  }

  #reconcileTempFiles() {
    try {
      if (!fs.existsSync(this.outboxFilesDir)) return;
      for (const name of fs.readdirSync(this.outboxFilesDir)) {
        if (name.startsWith('.tmp-')) {
          fs.unlinkSync(path.join(this.outboxFilesDir, name));
        }
      }
    } catch {
      // ignore cleanup errors on startup
    }
  }

  #load() {
    try {
      if (!fs.existsSync(this.outboxPath)) return [];
      const parsed = JSON.parse(fs.readFileSync(this.outboxPath, 'utf8'));
      if (!Array.isArray(parsed)) return [];
      return parsed.filter((item) => {
        if (item.type === 'file') {
          return item.filePath && fs.existsSync(item.filePath);
        }
        return item.type === 'text' && typeof item.text === 'string';
      });
    } catch {
      return [];
    }
  }

  #save() {
    fs.mkdirSync(this.stateDir, { recursive: true, mode: 0o700 });
    const tmp = `${this.outboxPath}.${crypto.randomUUID()}.tmp`;
    fs.writeFileSync(tmp, JSON.stringify(this.items, null, 2), { mode: 0o600 });
    fs.renameSync(tmp, this.outboxPath);
    this.emit('change');
  }

  addFile({ filename, tempFilePath, bytes }) {
    fs.mkdirSync(this.outboxFilesDir, { recursive: true, mode: 0o700 });
    const id = crypto.randomUUID();
    const safeName = path.basename(filename || 'file');
    const storedPath = path.join(this.outboxFilesDir, `${id}-${safeName}`);
    fs.renameSync(tempFilePath, storedPath);

    const item = {
      id,
      type: 'file',
      filename: safeName,
      filePath: storedPath,
      bytes,
      createdAt: new Date().toISOString(),
      ackedBy: [],
    };
    this.items.unshift(item);
    this.#save();
    return item;
  }

  addText({ text }) {
    const item = {
      id: crypto.randomUUID(),
      type: 'text',
      text,
      bytes: Buffer.byteLength(text, 'utf8'),
      createdAt: new Date().toISOString(),
      ackedBy: [],
    };
    this.items.unshift(item);
    this.#save();
    return item;
  }

  listPublic() {
    return this.items.map(({ id, type, filename, text, bytes, createdAt, ackedBy }) => ({
      id,
      type,
      filename: filename || null,
      text: text || null,
      bytes,
      createdAt,
      delivered: ackedBy.length > 0,
    }));
  }

  getItem(id) {
    return this.items.find((i) => i.id === id) || null;
  }

  markAcked(id, deviceName) {
    const item = this.getItem(id);
    if (!item) return false;
    if (!item.ackedBy.includes(deviceName)) {
      item.ackedBy.push(deviceName);
      this.#save();
    }
    return true;
  }

  removeItem(id) {
    const idx = this.items.findIndex((i) => i.id === id);
    if (idx === -1) return false;
    const [removed] = this.items.splice(idx, 1);
    if (removed.filePath) {
      fs.unlink(removed.filePath, () => {});
    }
    this.#save();
    return true;
  }

  clearDelivered() {
    const remaining = [];
    let removedCount = 0;
    for (const item of this.items) {
      if (item.ackedBy && item.ackedBy.length > 0) {
        if (item.filePath) {
          fs.unlink(item.filePath, () => {});
        }
        removedCount++;
      } else {
        remaining.push(item);
      }
    }
    if (removedCount > 0) {
      this.items = remaining;
      this.#save();
    }
    return removedCount;
  }
}
