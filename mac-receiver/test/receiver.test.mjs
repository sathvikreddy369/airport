import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import fs from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import crypto from 'node:crypto';
import { createReceiverServer } from '../src/receiver.mjs';

async function withServer({ maxBytes = 1024 * 1024, token = 'test-secret-token' } = {}, fn) {
  const receiveDir = await fs.mkdtemp(path.join(os.tmpdir(), 'transfer-recv-'));
  const server = createReceiverServer({ receiveDir, token, maxBytes, isLanMode: false });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const addr = server.address();
  const baseUrl = `http://127.0.0.1:${addr.port}`;

  try {
    await fn({ baseUrl, port: addr.port, receiveDir, token });
  } finally {
    await new Promise((resolve) => server.close(resolve));
    await fs.rm(receiveDir, { recursive: true, force: true });
  }
}

test('GET /health reports ok and maxBytes', async () => {
  await withServer({ maxBytes: 4096 }, async ({ baseUrl }) => {
    const res = await fetch(`${baseUrl}/health`);
    assert.equal(res.status, 200);
    const body = await res.json();
    assert.equal(body.ok, true);
    assert.equal(body.maxBytes, 4096);
  });
});

test('POST /v1/files succeeds and saves identical bytes with no temp files left', async () => {
  await withServer({}, async ({ baseUrl, receiveDir, token }) => {
    const payload = crypto.randomBytes(64 * 1024 + 137);
    const res = await fetch(`${baseUrl}/v1/files`, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${token}`,
        'X-Filename': 'dummy%20file.pdf',
        'Content-Type': 'application/octet-stream',
      },
      body: payload,
    });

    assert.equal(res.status, 201);
    const json = await res.json();
    assert.equal(json.ok, true);
    assert.equal(json.filename, 'dummy file.pdf');
    assert.equal(json.bytes, payload.length);

    const saved = await fs.readFile(path.join(receiveDir, 'dummy file.pdf'));
    assert.deepEqual(saved, payload);

    const entries = await fs.readdir(receiveDir);
    assert.deepEqual(entries, ['dummy file.pdf']);
  });
});

test('POST /v1/files rejects invalid or missing token', async () => {
  await withServer({}, async ({ baseUrl, receiveDir }) => {
    const resMissing = await fetch(`${baseUrl}/v1/files`, {
      method: 'POST',
      headers: { 'X-Filename': 'a.txt' },
      body: 'hello',
    });
    assert.equal(resMissing.status, 401);

    const resWrong = await fetch(`${baseUrl}/v1/files`, {
      method: 'POST',
      headers: {
        Authorization: 'Bearer wrong-token',
        'X-Filename': 'a.txt',
      },
      body: 'hello',
    });
    assert.equal(resWrong.status, 401);

    const entries = await fs.readdir(receiveDir);
    assert.deepEqual(entries, []);
  });
});

test('POST /v1/files sanitizes unsafe filenames and stays inside receiveDir', async () => {
  await withServer({}, async ({ baseUrl, receiveDir, token }) => {
    const res1 = await fetch(`${baseUrl}/v1/files`, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${token}`,
        'X-Filename': '../../etc/passwd',
      },
      body: 'safe-content-1',
    });
    assert.equal(res1.status, 201);
    const json1 = await res1.json();
    assert.equal(json1.filename, 'passwd');

    const res2 = await fetch(`${baseUrl}/v1/files`, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${token}`,
        'X-Filename': '..\\..\\secret.txt',
      },
      body: 'safe-content-2',
    });
    assert.equal(res2.status, 201);
    const json2 = await res2.json();
    assert.equal(json2.filename, 'secret.txt');

    const entries = (await fs.readdir(receiveDir)).sort();
    assert.deepEqual(entries, ['passwd', 'secret.txt']);
  });
});

test('POST /v1/files handles duplicate filenames without overwriting', async () => {
  await withServer({}, async ({ baseUrl, receiveDir, token }) => {
    const first = Buffer.from('first-version');
    const second = Buffer.from('second-version');

    const r1 = await fetch(`${baseUrl}/v1/files`, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${token}`,
        'X-Filename': 'report.pdf',
      },
      body: first,
    });
    assert.equal(r1.status, 201);
    assert.equal((await r1.json()).filename, 'report.pdf');

    const r2 = await fetch(`${baseUrl}/v1/files`, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${token}`,
        'X-Filename': 'report.pdf',
      },
      body: second,
    });
    assert.equal(r2.status, 201);
    assert.equal((await r2.json()).filename, 'report (1).pdf');

    assert.deepEqual(await fs.readFile(path.join(receiveDir, 'report.pdf')), first);
    assert.deepEqual(await fs.readFile(path.join(receiveDir, 'report (1).pdf')), second);
  });
});

test('POST /v1/files cleans up temp file on interrupted upload', async () => {
  await withServer({}, async ({ port, receiveDir, token }) => {
    await new Promise((resolve) => {
      const req = http.request({
        hostname: '127.0.0.1',
        port,
        path: '/v1/files',
        method: 'POST',
        headers: {
          Authorization: `Bearer ${token}`,
          'X-Filename': 'partial.pdf',
          'Content-Length': '10000',
        },
      });

      req.on('error', () => resolve());
      req.write(Buffer.alloc(1024, 0x41));
      setTimeout(() => {
        req.destroy(new Error('Simulated client disconnect'));
      }, 30);
    });

    // Give server a moment to unlink temp file after stream premature close.
    await new Promise((r) => setTimeout(r, 50));
    const entries = await fs.readdir(receiveDir);
    assert.deepEqual(entries, []);
  });
});

test('POST /v1/files rejects oversized uploads with and without Content-Length', async () => {
  const maxBytes = 1024;
  await withServer({ maxBytes }, async ({ port, baseUrl, receiveDir, token }) => {
    // Case 1: Declared Content-Length exceeds maxBytes
    const resDeclared = await fetch(`${baseUrl}/v1/files`, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${token}`,
        'X-Filename': 'too-big.bin',
      },
      body: Buffer.alloc(maxBytes + 1, 0x42),
    });
    assert.equal(resDeclared.status, 413);

    // Case 2: Chunked transfer encoding without Content-Length exceeding maxBytes
    const statusChunked = await new Promise((resolve, reject) => {
      const req = http.request(
        {
          hostname: '127.0.0.1',
          port,
          path: '/v1/files',
          method: 'POST',
          headers: {
            Authorization: `Bearer ${token}`,
            'X-Filename': 'chunked-too-big.bin',
            'Transfer-Encoding': 'chunked',
          },
        },
        (res) => {
          res.resume();
          resolve(res.statusCode);
        }
      );
      req.on('error', (err) => {
        // Server may destroy socket after sending 413; ignore ECONNRESET if response arrived.
        if (err.code === 'ECONNRESET') return;
        reject(err);
      });
      req.write(Buffer.alloc(600, 0x43));
      req.write(Buffer.alloc(600, 0x44));
      req.end();
    });

    assert.equal(statusChunked, 413);

    await new Promise((r) => setTimeout(r, 50));
    const entries = await fs.readdir(receiveDir);
    assert.deepEqual(entries, []);
  });
});
