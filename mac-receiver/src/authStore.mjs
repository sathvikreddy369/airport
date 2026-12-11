import crypto from 'node:crypto';
import EventEmitter from 'node:events';
import fs from 'node:fs';
import path from 'node:path';

const DEFAULT_PAIR_TTL_MS = 5 * 60 * 1000; // 5 minutes

function sha256Hex(value) {
  return crypto.createHash('sha256').update(value, 'utf8').digest('hex');
}

function timingSafeHexEqual(aHex, bHex) {
  if (typeof aHex !== 'string' || typeof bHex !== 'string') return false;
  if (aHex.length !== bHex.length) return false;
  return crypto.timingSafeEqual(Buffer.from(aHex, 'utf8'), Buffer.from(bHex, 'utf8'));
}

export class AuthStore extends EventEmitter {
  constructor(stateDir) {
    super();
    this.stateDir = path.resolve(stateDir);
    this.devicesPath = path.join(this.stateDir, 'paired-devices.json');
    this.pairingSessions = new Map(); // secretHash -> { secretHash, expiresAt }
    this.devices = this.#loadDevices();
  }

  #loadDevices() {
    try {
      if (!fs.existsSync(this.devicesPath)) return [];
      const raw = fs.readFileSync(this.devicesPath, 'utf8');
      const parsed = JSON.parse(raw);
      return Array.isArray(parsed) ? parsed : [];
    } catch {
      return [];
    }
  }

  #saveDevices() {
    fs.mkdirSync(this.stateDir, { recursive: true, mode: 0o700 });
    const tmp = `${this.devicesPath}.${crypto.randomUUID()}.tmp`;
    fs.writeFileSync(tmp, JSON.stringify(this.devices, null, 2), { mode: 0o600 });
    fs.renameSync(tmp, this.devicesPath);
    this.emit('change');
  }

  #pruneExpiredSessions() {
    const now = Date.now();
    for (const [key, session] of this.pairingSessions.entries()) {
      if (session.expiresAt <= now) {
        this.pairingSessions.delete(key);
      }
    }
  }

  createPairingSession(ttlMs = DEFAULT_PAIR_TTL_MS) {
    this.#pruneExpiredSessions();
    const secret = crypto.randomBytes(24).toString('hex');
    const secretHash = sha256Hex(secret);
    const expiresAt = Date.now() + ttlMs;
    this.pairingSessions.set(secretHash, { secretHash, expiresAt });
    return { secret, expiresAt };
  }

  exchangePairingSecret({ secret, deviceName }) {
    this.#pruneExpiredSessions();
    if (typeof secret !== 'string' || !secret.trim()) {
      return null;
    }

    const candidateHash = sha256Hex(secret.trim());
    let matchedKey = null;
    for (const key of this.pairingSessions.keys()) {
      if (timingSafeHexEqual(candidateHash, key)) {
        matchedKey = key;
        break;
      }
    }

    if (!matchedKey) {
      return null;
    }

    // Single-use pairing secret
    this.pairingSessions.delete(matchedKey);

    const deviceId = crypto.randomUUID();
    const deviceToken = crypto.randomBytes(32).toString('hex');
    const cleanName =
      typeof deviceName === 'string' && deviceName.trim()
        ? deviceName.trim().slice(0, 64)
        : 'Android Device';

    this.devices.push({
      deviceId,
      deviceName: cleanName,
      tokenHash: sha256Hex(deviceToken),
      createdAt: new Date().toISOString(),
    });
    this.#saveDevices();

    return { deviceId, deviceName: cleanName, deviceToken };
  }

  verifyBearerHeader(authHeader) {
    if (typeof authHeader !== 'string' || !authHeader.startsWith('Bearer ')) {
      return null;
    }
    const token = authHeader.slice('Bearer '.length).trim();
    if (!token) return null;
    const candidateHash = sha256Hex(token);

    for (const device of this.devices) {
      if (timingSafeHexEqual(candidateHash, device.tokenHash)) {
        return {
          deviceId: device.deviceId,
          deviceName: device.deviceName,
          createdAt: device.createdAt,
        };
      }
    }
    return null;
  }

  revokeDevice(deviceId) {
    const before = this.devices.length;
    this.devices = this.devices.filter((d) => d.deviceId !== deviceId);
    if (this.devices.length !== before) {
      this.#saveDevices();
      return true;
    }
    return false;
  }

  listDevices() {
    return this.devices.map(({ deviceId, deviceName, createdAt }) => ({
      deviceId,
      deviceName,
      createdAt,
    }));
  }
}
