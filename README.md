# Transfer (Daily-Use Mac `.app` + Android App)

Local two-way file, link, and clipboard transfer between a **Samsung Galaxy F54** and an **Apple Silicon MacBook Air M4**.

## Project Structure

- `mac-app/` — Native AppKit `.app` (`Transfer.app`) built with `swiftc` (no full Xcode required). Bundles and owns the Swift receiver (`TransferReceiver`) and native USB/BLE helpers on-demand with no Node runtime dependency.
- `swift-receiver/` — SwiftPM + Hummingbird/SwiftNIO HTTPS/AOA/BLE receiver (`TransferReceiver`, `TransferReceiverCore`, `TransferReceiverSelfTest`) supporting >4 GiB transfers (10 GiB default per-file limit).
- `mac-receiver/` — Legacy Node.js receiver baseline + `node:test` suite + C/Objective-C native helpers (`native/aoa-bridge.c`, `native/ble-peripheral.m`).
- `android/` — Kotlin + Jetpack Compose + OkHttp Android app (`com.sathvik.transfer`) with pinned-fingerprint HTTPS, Android Keystore storage, QR pairing, Share Sheet, USB AOA, on-demand BLE text/links, and experimental BLE image transfer.
- `PLAN.md` — Roadmap and verified hardware checks.

## Runtime & Build Dependencies (Mac)

- **macOS 14+** (Apple Silicon)
- **Apple Command Line Tools** (`swift`, `swiftc`, `clang`, `openssl`) — no full Xcode required
- **libusb 1.0** (`brew install libusb`, used by `aoa-bridge`)
- **No Node.js runtime dependency** for `Transfer.app`

## 1. Build & Launch the Native Mac App

One build command compiles `TransferReceiver` (SwiftPM release), `aoa-bridge`, `ble-peripheral`, and `TransferMacApp`, and bundles everything into `Transfer.app`:

```bash
./mac-app/build.sh
```

Output bundle:
`mac-app/build/Transfer.app`

Open `mac-app/build/Transfer.app` from **Finder** (no Terminal or Node needed).
- Opening `Transfer.app` starts its owned `TransferReceiver` (`8765` HTTPS, `8766` loopback UI/control, `--aoa`, `--ble`).
- Quitting or closing the main window stops only the app-owned receiver and its USB/BLE helpers.
- If port `8765` or `8766` is already occupied, `Transfer.app` shows **Unavailable** with **Retry** and leaves the external process untouched.

## 2. Run Swift Receiver Self-Tests

```bash
cd swift-receiver
swift run TransferReceiverSelfTest
```

## 3. Build & Install the Android App

```bash
cd android
./gradlew assembleDebug assembleRelease
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

## 4. Real-Device Verification Checklist

1. **App lifecycle & persistence:** Quit any terminal receiver on `8765`/`8766`, open `mac-app/build/Transfer.app` from Finder, transfer a file, quit (`⌘Q`), verify `lsof -nP -iTCP:8765` is empty, then relaunch and confirm pairing & queued outbox items remain.
2. **Paste-ready text:** Share a link/text from Android → Mac, paste with `⌘V` into another Mac app, then disable **Auto-copy incoming text** in **Settings…** and verify **Copy** still works.
3. **Mac → Phone:** Drop a file or click **Send Clipboard** in `Transfer.app` (shows **Waiting for phone**), then tap **Check Mac** → **Save** / **Copy** on the F54 (Mac updates to **Delivered**).
4. **Unreachable & conflict checks:** Send while `Transfer.app` is closed (shows *“Can’t reach your Mac. Open or wake the Mac app, then tap Retry.”*), open `Transfer.app`, tap **Retry**. Also test quitting during an active upload (**Keep Open** / **Quit and Cancel**) and starting with port `8765` occupied.
5. **Experimental BLE images (Wi-Fi off, no cable):** Tap **Send Image via Bluetooth (Exp. ≤1.5 MB)** on F54 with ~50 KB, ~250 KB, and ~1 MB images and verify elapsed time and byte-for-byte integrity.
