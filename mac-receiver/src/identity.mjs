import { execFileSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

/**
 * Compute uppercase SHA-256 hex fingerprint (no colons) from a PEM certificate.
 */
export function getCertFingerprint256(certPem) {
  const x509 = new crypto.X509Certificate(certPem);
  return x509.fingerprint256.replace(/:/g, '').toUpperCase();
}

/**
 * Load or generate a per-install ECDSA P-256 TLS identity in stateDir.
 */
export function ensureIdentity(stateDir) {
  const resolvedDir = path.resolve(stateDir);
  fs.mkdirSync(resolvedDir, { recursive: true, mode: 0o700 });

  const keyPath = path.join(resolvedDir, 'key.pem');
  const certPath = path.join(resolvedDir, 'cert.pem');

  if (!fs.existsSync(keyPath) || !fs.existsSync(certPath)) {
    execFileSync(
      'openssl',
      [
        'req',
        '-x509',
        '-newkey',
        'ec',
        '-pkeyopt',
        'ec_paramgen_curve:prime256v1',
        '-nodes',
        '-days',
        '3650',
        '-subj',
        '/CN=transfer-mac',
        '-keyout',
        keyPath,
        '-out',
        certPath,
      ],
      { stdio: 'pipe' }
    );
    fs.chmodSync(keyPath, 0o600);
  }

  const keyPem = fs.readFileSync(keyPath, 'utf8');
  const certPem = fs.readFileSync(certPath, 'utf8');
  const fingerprint256 = getCertFingerprint256(certPem);

  return { keyPem, certPem, fingerprint256, keyPath, certPath };
}
