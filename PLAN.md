# Transfer App Plan

Personal Android-to-Mac file and clipboard transfer app.
Target devices: **Samsung Galaxy F54** (Android) and **Apple Silicon MacBook Air M4** (macOS).

## Hardware & Environment Assumptions

- **Local network (Phase 1 & 2):** MacBook Air M4 connects to the Samsung Galaxy F54's personal Wi-Fi hotspot.
- **Tooling:** Node.js (`v22.20.0`), JDK 21, Android SDK (`android-35` / `android-36`, build-tools `34.0.0` / `36.0.0` / `37.0.0`), Gradle 8.9 wrapper. Full Xcode is out of scope.
- **Privacy & constraints:** Local-only transfers (no cloud relay, no accounts, no telemetry, no background clipboard monitoring, no persistent Android discovery).

## Phase 1 · Prove the hotspot transfer (Current)

- **Mac receiver (`mac-receiver/`):** Node.js HTTP server (`GET /health`, `POST /v1/files`) using built-in modules. Defaults to `127.0.0.1`; explicit `--lan` / `--bind` development mode for private hotspot testing with a randomly generated bearer token. Streams uploads directly to a temp file in the receive directory, enforces a byte limit even without `Content-Length`, sanitizes filenames, prevents overwrites with duplicate suffixes, and cleans up incomplete/cancelled uploads.
- **Android sender (`android/`):** Kotlin + Jetpack Compose + OkHttp app. Configures Mac IP/port and test token, tests `/health`, picks a file via system document picker (`content://` URI), streams bytes off the UI thread with determinate/indeterminate progress, cancellation, and actionable errors.

### Verified Hardware Checks (Phase 1)

- [x] **F54 Hotspot Reachability:** Verified `SM_E546B` (Samsung Galaxy F54) reaches `GET /health` on `http://10.254.193.76:8765` over its own hotspot (`200 OK`, `lan-dev-plaintext`).
- [x] **F54 → Mac File Transfer:** Transferred `IMG-20261211-WA0001.jpg` (73,037 bytes, SHA-256 `66acd55fcb65b6be309f6db61348f90ad24f41260e5c47e9e15c5d46454f64a1`) from the F54 app to [mac-receiver/received](file:///Users/sathvikreddy/Documents/projects/transfer/mac-receiver/received). (Dummy PDF transfer can also be run anytime using `/sdcard/Download/dummy-transfer-test.pdf`.)

## Phase 2 · Make it a daily-use app (Verified)

- Authenticated HTTPS (`createHttpsReceiverServer`), per-install ECDSA P-256 identity, QR pairing with single-use secret + pinned SHA-256 fingerprint, Android Keystore credential storage, unpair action, Share Sheet (`ACTION_SEND` / `ACTION_SEND_MULTIPLE`), sequential queue, and loopback Mac Inbox UI (`http://127.0.0.1:8766`) with **Reveal in Finder** and **Copy**.
- **Verified on F54 (`samsung SM-E546B`):** QR-paired over HTTPS, sent text (`"hello"`, 5 bytes) and file (`IMG-20261209-WA0002.jpg`, 40,958 bytes) to [mac-receiver/received](file:///Users/sathvikreddy/Documents/projects/transfer/mac-receiver/received).

## Phase 3 · Validate and add wired transfer

- **Hardware check (USB Tethering):** **FAILED on macOS.** With USB tethering enabled on the F54, `ioreg` shows `SAMSUNG_Android` (`idVendor=0x04e8`, `idProduct=0x6864`, RNDIS) as `!registered, !matched`, and no `enX` network interface is created on macOS.
- **Hardware check (AOA v1):** **PASSED on F54 + Mac.** `prototypes/aoa-usb/mac-aoa-host` switched `04e8:6860` (`SM_E546B`, AOA v2) into `18d1:2d01` (`IN=0x81`, `OUT=0x01`) and received `1,048,576` bytes. Integrated `aoa-bridge` + `AoaTransport` verified with `POLITY by Maths Mania.pdf` (49M) transferred via USB.
- **Integration:** Add `mac-receiver/native/aoa-bridge.c` + `aoaTransport.mjs` and Android `AoaTransport.kt`, reusing `AuthStore`, `sanitizeFilename`, `publishUniqueFile`, `InboxStore`, and `TransferQueue`.

## Phase 4 · Add Bluetooth and reverse sending

- **Mac → Android (Verified on F54):** Implemented `OutboxStore` + authenticated `GET /v1/outbox`, `GET /v1/outbox/:id/download` (with `Range` resume), and `POST /v1/outbox/:id/ack`, plus **Send to Android** in the Mac Inbox UI and **From Mac (Outbox)** (`Downloads/Transfer/` + clipboard) on Android. Verified on `samsung SM-E546B` (`Golden Sunrise Over Varanasi Ghats.png`, `2,448,593` bytes, `delivered: true`).
- **BLE Small Text/Links (Verified on F54):** Implemented CoreBluetooth peripheral (`mac-receiver/native/ble-peripheral.m`, `bleTransport.mjs`) and on-demand Android BLE GATT client (`BleTransport.kt`) with paired `deviceToken` authentication.
  - **Mac awake:** Passed (`"ttfgggh"`, `"36"`).
  - **Mac locked but awake:** Passed.
  - **Mac asleep:** Failed (expected — CoreBluetooth peripheral advertising stops during macOS sleep).
- **BLE Experimental Images (Hardware Check):** Too slow in real-world F54 ↔ Mac testing (GATT write-with-response per 240B chunk). **Decision:** Keep bulk files strictly on **1st: USB AOA**, **2nd: Hotspot Wi-Fi HTTPS**, and reserve **BLE for small text/links**.
