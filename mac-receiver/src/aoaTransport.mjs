import { spawn } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { PassThrough } from 'node:stream';
import { fileURLToPath } from 'node:url';
import { DEFAULT_MAX_BYTES, saveValidatedStream } from './receiver.mjs';

const MAGIC = Buffer.from('TRN1', 'ascii');
const KIND_FILE = 1;
const KIND_TEXT = 2;
const MAX_META_BYTES = 16 * 1024;
const MAX_TEXT_BYTES = 1024 * 1024;

/**
 * Process a framed TRN1 stream (from aoa-bridge stdout or tests) and write JSON-line ACKs.
 */
export async function processAoaStream({
  input,
  output,
  receiveDir,
  authStore,
  inboxStore = null,
  maxBytes = DEFAULT_MAX_BYTES,
}) {
  let buf = Buffer.alloc(0);
  let state = 'WAIT_HEADER'; // WAIT_HEADER | WAIT_META | STREAM_BODY
  let currentKind = 0;
  let currentMetaLen = 0;
  let currentMeta = null;
  let remainingBody = 0n;
  let bodyStream = null;
  let bodyPromise = null;
  let textChunks = [];
  let authorizedDevice = null;

  const sendAck = (obj) => {
    if (output && !output.writableEnded) {
      output.write(`${JSON.stringify(obj)}\n`);
    }
  };

  const resetFrame = () => {
    state = 'WAIT_HEADER';
    currentKind = 0;
    currentMetaLen = 0;
    currentMeta = null;
    remainingBody = 0n;
    bodyStream = null;
    bodyPromise = null;
    textChunks = [];
    authorizedDevice = null;
  };

  try {
    for await (const chunk of input) {
      buf = buf.length === 0 ? chunk : Buffer.concat([buf, chunk]);

      while (true) {
        if (state === 'WAIT_HEADER') {
          const idx = buf.indexOf(MAGIC);
          if (idx === -1) {
            if (buf.length > 3) buf = buf.subarray(buf.length - 3);
            break;
          }
          if (idx > 0) {
            buf = buf.subarray(idx);
          }
          if (buf.length < 9) break;
          currentKind = buf[4];
          currentMetaLen = buf.readUInt32BE(5);
          if (currentMetaLen > MAX_META_BYTES) {
            buf = buf.subarray(4);
            continue;
          }
          buf = buf.subarray(9);
          state = 'WAIT_META';
        }

        if (state === 'WAIT_META') {
          if (buf.length < currentMetaLen + 8) break;
          const metaStr = buf.subarray(0, currentMetaLen).toString('utf8');
          currentMeta = JSON.parse(metaStr);
          remainingBody = buf.readBigUInt64BE(currentMetaLen);
          buf = buf.subarray(currentMetaLen + 8);

          authorizedDevice = authStore.verifyBearerHeader(`Bearer ${currentMeta.token || ''}`);
          state = 'STREAM_BODY';

          if (authorizedDevice && currentKind === KIND_FILE) {
            if (remainingBody > BigInt(maxBytes)) {
              bodyStream = null;
              bodyPromise = Promise.reject(
                Object.assign(new Error(`File exceeds maximum allowed size (${maxBytes} bytes)`), {
                  code: 'PAYLOAD_TOO_LARGE',
                })
              );
              bodyPromise.catch(() => {});
            } else {
              bodyStream = new PassThrough();
              bodyStream.on('error', () => {});
              bodyPromise = saveValidatedStream({
                inputStream: bodyStream,
                rawFilename: currentMeta.filename,
                declaredLength: Number(remainingBody),
                receiveDir,
                maxBytes,
                inboxStore,
                device: { deviceName: `${authorizedDevice.deviceName} (USB)` },
                clientTransferId: currentMeta.transferId || null,
              });
              bodyPromise.catch(() => {});
            }
          }
        }

        if (state === 'STREAM_BODY') {
          const take =
            remainingBody <= BigInt(buf.length) ? Number(remainingBody) : buf.length;

          if (take > 0) {
            const slice = buf.subarray(0, take);
            buf = buf.subarray(take);
            remainingBody -= BigInt(take);

            if (authorizedDevice) {
              if (currentKind === KIND_FILE && bodyStream) {
                bodyStream.write(slice);
              } else if (currentKind === KIND_TEXT) {
                const soFar = textChunks.reduce((acc, c) => acc + c.length, 0) + slice.length;
                if (soFar <= MAX_TEXT_BYTES) {
                  textChunks.push(slice);
                }
              }
            }
          }

          if (remainingBody > 0n) {
            break;
          }

          if (!authorizedDevice) {
            sendAck({ ok: false, error: 'Unauthorized' });
          } else if (currentKind === KIND_FILE) {
            if (bodyStream) bodyStream.end();
            try {
              const saved = await bodyPromise;
              sendAck({ ok: true, filename: saved.filename, bytes: saved.bytes });
            } catch (err) {
              sendAck({ ok: false, error: err.message });
            }
          } else if (currentKind === KIND_TEXT) {
            const text = Buffer.concat(textChunks).toString('utf8');
            if (!text.trim()) {
              sendAck({ ok: false, error: 'Text must be non-empty' });
            } else {
              const item = inboxStore
                ? inboxStore.addTextItem({
                    text,
                    title: currentMeta.title || null,
                    deviceName: `${authorizedDevice.deviceName} (USB)`,
                    clientMessageId: currentMeta.messageId || null,
                  })
                : null;
              sendAck({ ok: true, id: item ? item.id : null, bytes: Buffer.byteLength(text, 'utf8') });
            }
          } else {
            sendAck({ ok: false, error: `Unknown frame kind: ${currentKind}` });
          }

          resetFrame();
        }
      }
    }
  } finally {
    // If stream ended mid-frame (e.g. USB disconnect), abort in-flight file stream so temp file is deleted.
    if (bodyStream && !bodyStream.writableEnded) {
      bodyStream.destroy(new Error('USB AOA stream closed before transfer completed'));
      if (bodyPromise) {
        await bodyPromise.catch(() => {});
      }
    }
  }
}

export function startAoaBridge({ receiveDir, authStore, inboxStore, maxBytes }) {
  const here = path.dirname(fileURLToPath(import.meta.url));
  const binPath = path.resolve(here, '../native/aoa-bridge');
  if (!fs.existsSync(binPath)) {
    throw new Error(`AOA bridge binary not found at ${binPath}. Compile native/aoa-bridge.c first.`);
  }

  let stopped = false;
  let currentChild = null;

  const launch = () => {
    if (stopped) return;
    const child = spawn(binPath, [], { stdio: ['pipe', 'pipe', 'inherit'] });
    currentChild = child;

    processAoaStream({
      input: child.stdout,
      output: child.stdin,
      receiveDir,
      authStore,
      inboxStore,
      maxBytes,
    }).catch((err) => {
      console.error('[aoa-transport] Stream error:', err.message);
    });

    child.on('exit', () => {
      if (currentChild === child) currentChild = null;
      if (!stopped) {
        setTimeout(launch, 600);
      }
    });
  };

  launch();

  return {
    kill(signal = 'SIGTERM') {
      stopped = true;
      if (currentChild) currentChild.kill(signal);
    },
  };
}
