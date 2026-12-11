import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

export const DEFAULT_SETTINGS = {
  saveBehavior: 'ask', // 'ask' | 'downloads' | 'stage'
  unsavedRetentionDays: 7, // 0 = never delete, 1, 7, 30
  deleteStagingAfterSave: false,
  autoCopyText: true,
};

export class SettingsStore {
  constructor(stateDir) {
    this.stateDir = path.resolve(stateDir);
    this.settingsPath = path.join(this.stateDir, 'settings.json');
    this.settings = this.#load();
  }

  #load() {
    try {
      if (!fs.existsSync(this.settingsPath)) {
        return { ...DEFAULT_SETTINGS };
      }
      const parsed = JSON.parse(fs.readFileSync(this.settingsPath, 'utf8'));
      return this.#sanitize({ ...DEFAULT_SETTINGS, ...parsed });
    } catch {
      return { ...DEFAULT_SETTINGS };
    }
  }

  #sanitize(raw) {
    const saveBehavior = ['ask', 'downloads', 'stage'].includes(raw.saveBehavior)
      ? raw.saveBehavior
      : DEFAULT_SETTINGS.saveBehavior;
    const days = Number(raw.unsavedRetentionDays);
    const unsavedRetentionDays = Number.isFinite(days) && days >= 0 ? Math.floor(days) : 7;
    return {
      saveBehavior,
      unsavedRetentionDays,
      deleteStagingAfterSave: Boolean(raw.deleteStagingAfterSave),
      autoCopyText: raw.autoCopyText !== false,
    };
  }

  get() {
    return { ...this.settings };
  }

  update(patch) {
    this.settings = this.#sanitize({ ...this.settings, ...patch });
    fs.mkdirSync(this.stateDir, { recursive: true, mode: 0o700 });
    const tmp = `${this.settingsPath}.${crypto.randomUUID()}.tmp`;
    fs.writeFileSync(tmp, JSON.stringify(this.settings, null, 2), { mode: 0o600 });
    fs.renameSync(tmp, this.settingsPath);
    return this.get();
  }
}
