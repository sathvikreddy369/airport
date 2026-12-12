# Changelog

All notable changes in this repository are documented here.

## Unreleased

### Added
- **Reverse USB AOA (Mac → Android):** Added `TRN1` outbox listing, streaming download, and acknowledgment frames (`kind = 3, 4, 5`) in `SubprocessAdapters.swift` and `AoaTransport.kt`, plus multi-chunk stdin draining in `aoa-bridge.c`.
- **Bidirectional Folder Transfers:** Added **Send folder** (`OpenDocumentTree`) on Android, **Choose Folder…** and folder drop on Mac (`Airport.app`), `X-Relative-Path` / `relativePath` sanitization in `FilePipeline.swift`, subfolder preservation in `MediaStore.Downloads`, and **Download All** in **From Mac**.
- **Progress Speed, ETA & Fallback Reason:** Added live smoothed throughput, ETA, and plain-language USB-to-HTTPS fallback reasons in `TransferQueue.kt` and `MainActivity.kt`.
- **Automatic From Mac Refresh, Persistent History & Retention:** Added 4-second **From Mac** auto-refresh, `ReceivedFromMacStore` (so items survive Mac **Clear Delivered**), **Clear From Mac?** confirmation (**Clear & Delete** / **Clear List Only**), and **Auto-delete downloaded Mac files** (`Never` / `1` / `7` / `30` days).
- **Swift Receiver (`swift-receiver/`):** Replaced the Node.js runtime dependency in the Mac app with a bundled SwiftPM + Hummingbird/SwiftNIO/NIOSSL receiver (`TransferReceiver`) supporting >4 GiB streams (10 GiB configurable limit), 64-bit `Range` outbox downloads, USB AOA `TRN1` framing, and BLE text/`BLI1` adapters.
- **Swift Parity Self-Tests:** Added `TransferReceiverSelfTest` covering TLS identity, `AuthStore`, `FilePipeline` 10 GiB & non-overwrite rules, interrupted-write partial cleanup, `InboxStore`/`OutboxStore` persistence & dedup, AOA `TRN1`, and BLE `BLI1`.
- **Airport Branding & Vector Icons:** Added `assets/airport-logo.svg`, generated `mac-app/Resources/AppIcon.icns`, added Android adaptive VectorDrawable launcher icons, and renamed the Mac bundle to `Airport.app` and the Android app label to `Airport`.
- **Android App Lock:** Added optional `BiometricPrompt` lock (fingerprint, face, or device credential) under **Settings → Security → App Lock**.
- **Security & Packaging Hardening:** Enforced TLS 1.2+ (`minimumTLSVersion = .tlsv12`), `POST /v1/pair` rate limiting (`5/60s`), `X-Content-Type-Options: nosniff`, loopback `Origin` checks on `GET /api/*`, `android:usesCleartextTraffic="false"` across debug and release manifests, R8 minification/resource shrinking for Android release builds, and `strip -x` + ad-hoc `codesign` for `Airport.app`.
- **Documentation:** Updated `README.md` and added `docs/ARCHITECTURE.md`, `docs/BUILD_AND_RELEASE.md`, and `docs/SECURITY_AND_STORAGE.md`.

### Changed
- **Mac `.app` Bundler (`mac-app/build.sh`, `mac-app/Sources/main.swift`):** Switched `ReceiverController` from launching `node` + `mac-receiver/src/server.mjs` to launching the bundled `TransferReceiver` binary with `aoa-bridge` and `ble-peripheral`.
- **Android UI/UX (`MainActivity.kt`):** Refined top bar, paired-status header, grouped **Send to Mac** card, and outbox row truncation/alignment while preserving System/Light/Dark/AMOLED themes.
