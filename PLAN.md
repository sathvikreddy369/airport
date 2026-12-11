# Transfer App Plan

Personal Android-to-Mac file and clipboard transfer app.
Target devices: **Android device** (Android) and **Apple Silicon Mac** (macOS).

## Hardware & Environment Assumptions

- **Local network (Phase 1 & 2):** Apple Silicon Mac connects to the Android device's personal Wi-Fi hotspot.
- **Tooling:** Node.js (`v22.20.0`), JDK 21, Android SDK (`android-35` / `android-36`, build-tools `34.0.0` / `36.0.0` / `37.0.0`), Gradle 8.9 wrapper. Full Xcode is out of scope.
- **Privacy & constraints:** Local-only transfers (no cloud relay, no accounts, no telemetry, no background clipboard monitoring, no persistent Android discovery).

## Phase 1 · Prove the hotspot transfer (Current)

- **Mac receiver (`mac-receiver/`):** Node.js HTTP server (`GET /health`, `POST /v1/files`) using built-in modules. Defaults to `127.0.0.1`; explicit `--lan` / `--bind` development mode for private hotspot testing with a randomly generated bearer token. Streams uploads directly to a temp file in the receive directory, enforces a byte limit even without `Content-Length`, sanitizes filenames, prevents overwrites with duplicate suffixes, and cleans up incomplete/cancelled uploads.
- **Android sender (`android/`):** Kotlin + Jetpack Compose + OkHttp app. Configures Mac IP/port and test token, tests `/health`, picks a file via system document picker (`content://` URI), streams bytes off the UI thread with determinate/indeterminate progress, cancellation, and actionable errors.

### Verified Hardware Checks (Phase 1)

- [x] **Hotspot Reachability:** Verified Android device reaches `GET /health` on `http://192.0.2.10:8765` (example hotspot IP) over its own hotspot (`200 OK`, `lan-dev-plaintext`).
- [x] **Android → Mac File Transfer:** Transferred a sample image (`73,037` bytes, SHA-256 verified) from the Android app to [mac-receiver/received](file:///Users/sathvikreddy/Documents/projects/transfer/mac-receiver/received).

## Phase 2 · Make it a daily-use app (Verified)

- Authenticated HTTPS (`createHttpsReceiverServer`), per-install ECDSA P-256 identity, QR pairing with single-use secret + pinned SHA-256 fingerprint, Android Keystore credential storage, unpair action, Share Sheet (`ACTION_SEND` / `ACTION_SEND_MULTIPLE`), sequential queue, and loopback Mac Inbox UI (`http://127.0.0.1:8766`) with **Reveal in Finder** and **Copy**.
- **Verified on Android device:** QR-paired over HTTPS, sent text (`"hello"`, 5 bytes) and sample image (`40,958` bytes) to [mac-receiver/received](file:///Users/sathvikreddy/Documents/projects/transfer/mac-receiver/received).

## Phase 3 · Validate and add wired transfer

- **Hardware check (USB Tethering):** **FAILED on macOS.** With USB tethering enabled on the Android device, `ioreg` shows the RNDIS interface as `!registered, !matched`, and no `enX` network interface is created on macOS.
- **Hardware check (AOA v1):** **PASSED on Android + Mac.** `prototypes/aoa-usb/mac-aoa-host` switched the Android device into AOA mode (`IN=0x81`, `OUT=0x01`) and received `1,048,576` bytes. Integrated `aoa-bridge` + `AoaTransport` verified with a 49 MB sample PDF transferred via USB.
- **Integration:** Add `mac-receiver/native/aoa-bridge.c` + `aoaTransport.mjs` and Android `AoaTransport.kt`, reusing `AuthStore`, `sanitizeFilename`, `publishUniqueFile`, `InboxStore`, and `TransferQueue`.

## Phase 4 · Add Bluetooth and reverse sending

- **Mac → Android (Verified on Android):** Implemented `OutboxStore` + authenticated `GET /v1/outbox`, `GET /v1/outbox/:id/download` (with `Range` resume), and `POST /v1/outbox/:id/ack`, plus **Send to Android** in the Mac Inbox UI and **From Mac (Outbox)** (`Downloads/Transfer/` + clipboard) on Android. Verified with a `2,448,593`-byte sample image (`delivered: true`).
- **BLE Small Text/Links (Verified on Android):** Implemented CoreBluetooth peripheral (`mac-receiver/native/ble-peripheral.m`, `bleTransport.mjs`) and on-demand Android BLE GATT client (`BleTransport.kt`) with paired `deviceToken` authentication.
  - **Mac awake:** Passed (`"ttfgggh"`, `"36"`).
  - **Mac locked but awake:** Passed.
  - **Mac asleep:** Failed (expected — CoreBluetooth peripheral advertising stops during macOS sleep).
- **BLE Experimental Images (Hardware Check):** Too slow in real-world Android ↔ Mac testing (GATT write-with-response per 240B chunk). **Decision:** Keep bulk files strictly on **1st: USB AOA**, **2nd: Hotspot Wi-Fi HTTPS**, and reserve **BLE for small text/links**.
