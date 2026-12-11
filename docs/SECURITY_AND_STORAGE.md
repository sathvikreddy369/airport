# Security and Storage

## Pairing & Authentication

- **QR Pairing (`POST /v1/pair`):** `Airport.app` generates a single-use secret (5-minute TTL) encoded in `transfer://pair?host=...&port=...&fp=...&secret=...`.
- **Brute-Force Protection:** `POST /v1/pair` enforces a sliding rate limit of **5 failed attempts per 60 seconds** (`429 Too Many Requests`).
- **Bearer Tokens:** Pairing issues a per-device bearer token stored on the Mac as a SHA-256 hash (`~/.transfer-mac/paired-devices.json`) and verified with constant-time comparison (`timingSafeEqual`).
- **Revocation / Unpair:** Android **Unpair** calls `POST /v1/unpair` and clears local Keystore state; Mac **Settings → Revoke Paired Devices** removes all paired device records.

## Transport Safeguards

- **Pinned HTTPS (`:8765`):** `TransferReceiver` generates a per-install P-256 ECDSA certificate (`cert.pem`, `key.pem`) and enforces TLS 1.2+ (`minimumTLSVersion = .tlsv12`). Android pins the 64-char SHA-256 DER fingerprint (`PinnedTls.kt`) and blocks cleartext HTTP (`android:usesCleartextTraffic="false"` in both debug and release manifests).
- **USB AOA (`TRN1`):** Every frame carries the bearer token in its metadata header and enforces `defaultMaxBytes` (`10 GiB`). Mid-frame disconnects abort and unlink the partial temp file.
- **Bluetooth LE (`ble-peripheral`):** Authenticates the paired token before accepting text/links or experimental `BLI1` images (`MAX_IMAGE_BYTES = 1_500_000`, SHA-256 integrity verified).
- **Loopback Control API (`127.0.0.1:8766`):** `LoopbackSecurityMiddleware` rejects non-loopback `Host` headers, enforces loopback `Origin` on `/api/*`, requires a per-launch `0600` `X-Control-Token` (`~/.transfer-mac/ui-token`) on `POST /api/*`, and sets `Cache-Control: no-store` and `X-Content-Type-Options: nosniff`.

## Clipboard & App Lock

- **Auto-Copy & Replay Protection:** Incoming text/links are written to `NSPasteboard.general` only after peer authentication and only when **Auto-copy incoming text** is enabled. `InboxStore` deduplicates by `clientMessageId` so retries or reconnects never overwrite newer Mac clipboard contents.
- **Android App Lock:** Disabled by default; enable in **Settings → Security → App Lock**. Uses `BiometricPrompt` (`BIOMETRIC_STRONG | BIOMETRIC_WEAK | DEVICE_CREDENTIAL`) on launch and return from background, while suppressing re-lock during in-app system file pickers and QR scanning.

## Storage Paths & Cleanup Controls

| Platform | Location | Contents |
| :--- | :--- | :--- |
| **Mac state** | `~/.transfer-mac/` | `cert.pem`, `key.pem`, `paired-devices.json`, `inbox.json`, `outbox.json`, `outbox-files/`, `settings.json`, `ui-token` |
| **Mac receive dir** | Configured in `Airport.app` (default `Downloads/Airport` or legacy `mac-receiver/received`) | Staged incoming files and temporary `.partial-<uuid>.part` files during active uploads |
| **Android** | App-private `SharedPreferences` + `AndroidKeyStore` | AES-256-GCM encrypted pairing (`transfer_pairing_prefs`), settings (`transfer_app_settings`), theme (`transfer_theme_prefs`); `android:allowBackup="false"` |

### What Cleanup Controls Delete
- **Clear History (Mac):** Clears `inbox.json` history entries; preserves user-saved files, active transfers, pending outbox items, and pairing data.
- **Clear Delivered (Mac):** Deletes only acknowledged (`ackedBy` non-empty) outbox entries and their staged files in `outbox-files/`; preserves pending **Waiting for phone** items.
- **Unsaved File Retention (`unsavedRetentionDays`):** Configurable in Mac **Settings** (`0` = never delete); `reconcileExpiredUnsaved` removes expired **unsaved** staging files on startup without touching saved files.
- **Startup Partial Cleanup:** `reconcileStalePartials` deletes abandoned `.partial-*` / `.part-*` files on launch. Failed or cancelled transfers unlink their own partial file immediately and retry from byte `0`.

## Known Limitations & Reporting
- **Limitations:** `Airport.app` is ad-hoc signed; Android release APK is unsigned until a `signingConfig` is added; Mac → Phone USB AOA is not implemented; no automated security contact is declared in this repository yet (add a `SECURITY.md` or enable GitHub Private Vulnerability Reporting before making the repository public).
- **Reset Pairing:** On Android tap **Unpair** in **Settings** (or **Mac Paired → Unpair**). On Mac click **Revoke Paired Devices** in **Settings…** or remove `~/.transfer-mac/paired-devices.json`.
