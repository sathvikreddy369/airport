import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import QRCode from 'qrcode';
import { startAoaBridge } from './aoaTransport.mjs';
import { AuthStore } from './authStore.mjs';
import { startBlePeripheral } from './bleTransport.mjs';
import { ensureIdentity } from './identity.mjs';
import { createInboxUiServer } from './inboxUi.mjs';
import { InboxStore } from './inboxStore.mjs';
import { OutboxStore } from './outboxStore.mjs';
import { SettingsStore } from './settingsStore.mjs';
import {
  createHttpsReceiverServer,
  createReceiverServer,
  DEFAULT_MAX_BYTES,
  DEFAULT_PORT,
  reconcileStalePartials,
} from './receiver.mjs';

const DEFAULT_UI_PORT = 8766;

function parseArgs(argv) {
  const opts = {
    devHttp: false,
    lan: false,
    bind: null,
    port: DEFAULT_PORT,
    uiPort: DEFAULT_UI_PORT,
    dir: path.resolve(process.cwd(), 'received'),
    stateDir: path.join(os.homedir(), '.transfer-mac'),
    maxBytes: DEFAULT_MAX_BYTES,
    token: null,
    pair: false,
    aoa: false,
    ble: false,
  };

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--dev-http') {
      opts.devHttp = true;
    } else if (arg === '--lan') {
      opts.lan = true;
      opts.devHttp = true;
    } else if (arg === '--aoa') {
      opts.aoa = true;
    } else if (arg === '--ble') {
      opts.ble = true;
    } else if (arg === '--bind' && argv[i + 1]) {
      opts.bind = argv[++i];
    } else if (arg === '--port' && argv[i + 1]) {
      opts.port = Number(argv[++i]);
    } else if (arg === '--ui-port' && argv[i + 1]) {
      opts.uiPort = Number(argv[++i]);
    } else if (arg === '--dir' && argv[i + 1]) {
      opts.dir = path.resolve(argv[++i]);
    } else if (arg === '--state-dir' && argv[i + 1]) {
      opts.stateDir = path.resolve(argv[++i]);
    } else if (arg === '--max-bytes' && argv[i + 1]) {
      opts.maxBytes = Number(argv[++i]);
    } else if (arg === '--token' && argv[i + 1]) {
      opts.token = argv[++i];
    } else if (arg === '--pair') {
      opts.pair = true;
    } else if (arg === '--help' || arg === '-h') {
      console.log(`Usage: node src/server.mjs [options]

Default (Phase 2): Authenticated HTTPS + Local Mac Inbox UI.
Options:
  --bind <ip>          Bind address (default: 0.0.0.0 in HTTPS mode)
  --port <port>        HTTPS receiver port (default: ${DEFAULT_PORT})
  --ui-port <port>     Loopback Inbox UI port (default: ${DEFAULT_UI_PORT})
  --dir <path>         Receive directory (default: ./received)
  --state-dir <path>   Identity/pairing/inbox state dir (default: ~/.transfer-mac)
  --max-bytes <bytes>  Max upload size in bytes (default: ${DEFAULT_MAX_BYTES})
  --pair               Print a 5-minute pairing QR code in the terminal on startup

Phase 1 Development Mode (plaintext HTTP):
  --dev-http           Use plaintext HTTP instead of HTTPS (loopback by default)
  --lan                Implies --dev-http and binds 0.0.0.0
  --token <token>      Explicit bearer token for --dev-http
`);
      process.exit(0);
    } else {
      console.error(`Unknown or incomplete argument: ${arg}`);
      process.exit(1);
    }
  }

  return opts;
}

function getLanIPv4Addresses() {
  const ifaces = os.networkInterfaces();
  const addrs = [];
  for (const [name, entries] of Object.entries(ifaces)) {
    if (!entries) continue;
    for (const entry of entries) {
      if (entry.family === 'IPv4' && !entry.internal) {
        addrs.push({ name, address: entry.address });
      }
    }
  }
  return addrs;
}

const opts = parseArgs(process.argv.slice(2));

if (opts.devHttp) {
  const host = opts.bind || (opts.lan ? '0.0.0.0' : '127.0.0.1');
  const isLanMode = host !== '127.0.0.1' && host !== '::1';
  const token = opts.token || crypto.randomBytes(16).toString('hex');

  const server = createReceiverServer({
    receiveDir: opts.dir,
    token,
    maxBytes: opts.maxBytes,
    isLanMode,
  });

  server.listen(opts.port, host, () => {
    const addr = server.address();
    const actualPort = typeof addr === 'object' && addr ? addr.port : opts.port;
    console.log('============================================================');
    console.log(
      isLanMode
        ? 'WARNING: DEVELOPMENT MODE (PLAINTEXT HTTP OVER LAN)'
        : 'Transfer Mac Receiver (Phase 1 · Loopback Dev Mode)'
    );
    console.log('============================================================');
    console.log(`Listening on : http://${host}:${actualPort}`);
    console.log(`Receive dir  : ${opts.dir}`);
    console.log(`Test token   : ${token}`);
    console.log('============================================================');
  });
} else {
  const host = opts.bind || '0.0.0.0';
  const identity = ensureIdentity(opts.stateDir);
  const authStore = new AuthStore(opts.stateDir);
  const inboxStore = new InboxStore(opts.stateDir);
  const outboxStore = new OutboxStore(opts.stateDir);
  const settingsStore = new SettingsStore(opts.stateDir);

  const cleanedPartials = await reconcileStalePartials(opts.dir);
  const expiredUnsaved = inboxStore.reconcileExpiredUnsaved(settingsStore.get().unsavedRetentionDays);
  const notices = [];
  if (cleanedPartials > 0) notices.push(`Cleaned up ${cleanedPartials} interrupted partial(s)`);
  if (expiredUnsaved > 0) notices.push(`Removed ${expiredUnsaved} expired unsaved file(s)`);
  const startupNotice = notices.length > 0 ? notices.join(' · ') : null;

  const uiToken = crypto.randomBytes(24).toString('hex');
  fs.mkdirSync(opts.stateDir, { recursive: true, mode: 0o700 });
  fs.writeFileSync(path.join(opts.stateDir, 'ui-token'), uiToken, { mode: 0o600 });

  const httpsServer = createHttpsReceiverServer({
    receiveDir: opts.dir,
    authStore,
    inboxStore,
    outboxStore,
    certPem: identity.certPem,
    keyPem: identity.keyPem,
    maxBytes: opts.maxBytes,
  });

  let actualPort = opts.port;
  let aoaStatus = opts.aoa ? 'starting' : 'disabled';
  let bleStatus = opts.ble ? 'starting' : 'disabled';

  const uiServer = createInboxUiServer({
    receiveDir: opts.dir,
    authStore,
    inboxStore,
    outboxStore,
    settingsStore,
    fingerprint256: identity.fingerprint256,
    uiToken,
    getReceiverInfo: () => ({
      port: actualPort,
      lanUrls: getLanIPv4Addresses(),
    }),
    getStatus: () => ({
      activeTransfers: httpsServer.getActiveTransfers(),
      aoaStatus,
      bleStatus,
      startupNotice,
    }),
  });

  httpsServer.listen(opts.port, host, async () => {
    const addr = httpsServer.address();
    actualPort = typeof addr === 'object' && addr ? addr.port : opts.port;
    const lanAddrs = getLanIPv4Addresses();

    uiServer.listen(opts.uiPort, '127.0.0.1', async () => {
      const uiAddr = uiServer.address();
      const actualUiPort = typeof uiAddr === 'object' && uiAddr ? uiAddr.port : opts.uiPort;

      console.log('============================================================');
      console.log('Transfer Mac Receiver (Phase 2 · Authenticated HTTPS)');
      console.log('============================================================');
      for (const item of lanAddrs) {
        console.log(`HTTPS LAN    : https://${item.address}:${actualPort} (${item.name})`);
      }
      console.log(`Mac Inbox UI : http://127.0.0.1:${actualUiPort}`);
      console.log(`Receive dir  : ${opts.dir}`);
      console.log(`State dir    : ${opts.stateDir}`);
      console.log(`Cert SHA-256 : ${identity.fingerprint256}`);
      console.log('============================================================');

      if (opts.pair) {
        const primaryHost = lanAddrs[0] ? lanAddrs[0].address : '127.0.0.1';
        const pair = await uiServer.startPairing(primaryHost);
        const qrText = await QRCode.toString(pair.uri, { type: 'terminal', small: true });
        console.log('Scan this QR code with the Transfer Android app (valid 5 min):');
        console.log(qrText);
        console.log(`Pairing URI: ${pair.uri}`);
        console.log('============================================================');
      }
    });
  });

  let aoaChild = null;
  if (opts.aoa) {
    aoaChild = startAoaBridge({
      receiveDir: opts.dir,
      authStore,
      inboxStore,
      maxBytes: opts.maxBytes,
    });
    aoaStatus = 'running';
    console.log('[aoa] USB AOA bridge started (no USB debugging required)');
  }

  let bleChild = null;
  if (opts.ble) {
    bleChild = startBlePeripheral({ receiveDir: opts.dir, authStore, inboxStore });
    bleStatus = 'running';
    bleChild.on('exit', () => {
      bleStatus = 'stopped';
      uiServer.bumpRevision();
    });
    console.log('[ble] CoreBluetooth BLE peripheral started');
  }

  for (const signal of ['SIGINT', 'SIGTERM']) {
    process.on(signal, () => {
      if (aoaChild) aoaChild.kill('SIGTERM');
      if (bleChild) bleChild.kill('SIGTERM');
      uiServer.close();
      httpsServer.close(() => process.exit(0));
    });
  }
}
