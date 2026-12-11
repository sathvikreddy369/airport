import { spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { PassThrough } from 'node:stream';
import { fileURLToPath } from 'node:url';
import { saveValidatedStream } from './receiver.mjs';

export const MAX_BLE_IMAGE_BYTES = 1_500_000; // 1.5 MiB provisional cap
const BLI_MAGIC = Buffer.from('BLI1', 'ascii');

async function handleBlePayload(payload, { receiveDir, authStore, inboxStore, sendAck }) {
  // Binary BLE image frame: [4B "BLI1"][4B uint32BE metaLen][metaJson][raw image bytes]
  if (payload.length >= 8 && payload.subarray(0, 4).equals(BLI_MAGIC)) {
    const metaLen = payload.readUInt32BE(4);
    if (metaLen > 16 * 1024 || payload.length < 8 + metaLen) {
      sendAck({ ok: false, error: 'Malformed BLE image header' });
      return;
    }

    let meta;
    try {
      meta = JSON.parse(payload.subarray(8, 8 + metaLen).toString('utf8'));
    } catch {
      sendAck({ ok: false, error: 'Invalid BLE image metadata JSON' });
      return;
    }

    const device = authStore.verifyBearerHeader(`Bearer ${meta.token || ''}`);
    if (!device) {
      sendAck({ ok: false, error: 'Unauthorized' });
      return;
    }

    const imageBytes = payload.subarray(8 + metaLen);
    if (imageBytes.length > MAX_BLE_IMAGE_BYTES) {
      sendAck({ ok: false, error: `Image exceeds BLE limit (${MAX_BLE_IMAGE_BYTES} bytes)` });
      return;
    }

    if (typeof meta.size === 'number' && imageBytes.length !== meta.size) {
      sendAck({ ok: false, error: `Size mismatch: expected ${meta.size}, got ${imageBytes.length}` });
      return;
    }

    if (typeof meta.sha256 === 'string') {
      const actualSha = crypto.createHash('sha256').update(imageBytes).digest('hex').toLowerCase();
      if (actualSha !== meta.sha256.toLowerCase()) {
        sendAck({ ok: false, error: 'SHA-256 integrity verification failed' });
        return;
      }
    }

    const stream = new PassThrough();
    const savePromise = saveValidatedStream({
      inputStream: stream,
      rawFilename: meta.filename || 'ble-image.jpg',
      declaredLength: imageBytes.length,
      receiveDir,
      maxBytes: MAX_BLE_IMAGE_BYTES,
      inboxStore,
      device: { deviceName: `${device.deviceName} (BLE)` },
    });
    stream.end(imageBytes);

    try {
      const saved = await savePromise;
      sendAck({ ok: true, filename: saved.filename, bytes: saved.bytes });
    } catch (err) {
      sendAck({ ok: false, error: err.message });
    }
    return;
  }

  // Otherwise UTF-8 JSON text/link message
  let msg;
  try {
    msg = JSON.parse(payload.toString('utf8'));
  } catch {
    sendAck({ ok: false, error: 'Invalid JSON' });
    return;
  }

  const device = authStore.verifyBearerHeader(`Bearer ${msg.token || ''}`);
  if (!device) {
    sendAck({ ok: false, error: 'Unauthorized' });
    return;
  }

  if (typeof msg.text !== 'string' || !msg.text.trim()) {
    sendAck({ ok: false, error: 'Text must be non-empty' });
    return;
  }

  const item = inboxStore
    ? inboxStore.addTextItem({
        text: msg.text,
        title: typeof msg.title === 'string' && msg.title.trim() ? msg.title.trim() : null,
        deviceName: `${device.deviceName} (BLE)`,
        clientMessageId: typeof msg.messageId === 'string' ? msg.messageId.trim() : null,
      })
    : null;

  sendAck({ ok: true, id: item ? item.id : null, bytes: Buffer.byteLength(msg.text, 'utf8') });
}

/**
 * Process length-prefixed [4B uint32BE len][payload] BLE frames from ble-peripheral stdout.
 */
export async function processBleStream({ input, output, receiveDir, authStore, inboxStore = null }) {
  let buf = Buffer.alloc(0);
  const sendAck = (obj) => {
    if (output && !output.writableEnded) {
      output.write(`${JSON.stringify(obj)}\n`);
    }
  };

  for await (const chunk of input) {
    buf = buf.length === 0 ? chunk : Buffer.concat([buf, chunk]);
    while (buf.length >= 4) {
      const msgLen = buf.readUInt32BE(0);
      if (msgLen > 2 * 1024 * 1024) {
        buf = Buffer.alloc(0);
        sendAck({ ok: false, error: 'BLE frame exceeds 2 MiB limit' });
        break;
      }
      if (buf.length < 4 + msgLen) break;

      const payload = buf.subarray(4, 4 + msgLen);
      buf = buf.subarray(4 + msgLen);
      await handleBlePayload(payload, { receiveDir, authStore, inboxStore, sendAck });
    }
  }
}

export function startBlePeripheral({ receiveDir, authStore, inboxStore }) {
  const here = path.dirname(fileURLToPath(import.meta.url));
  const binPath = path.resolve(here, '../native/ble-peripheral');
  if (!fs.existsSync(binPath)) {
    throw new Error(`BLE peripheral binary not found at ${binPath}. Compile native/ble-peripheral.m first.`);
  }

  const child = spawn(binPath, [], { stdio: ['pipe', 'pipe', 'inherit'] });
  processBleStream({
    input: child.stdout,
    output: child.stdin,
    receiveDir,
    authStore,
    inboxStore,
  }).catch((err) => {
    console.error('[ble-transport] Stream error:', err.message);
  });

  return child;
}
