# Build and Release Guide

## Verified Prerequisites

### macOS
- **OS:** macOS 14+ (Apple Silicon)
- **Tooling:** Apple Command Line Tools (`swift`, `swiftc`, `clang`, `openssl`, `strip`, `codesign`, `iconutil`, `sips`, `qlmanage`) — **full Xcode is not required**
- **Libraries:** `libusb` (`brew install libusb`, headers/libs in `/opt/homebrew/include` and `/opt/homebrew/lib`)
- **Runtime:** **No Node.js dependency** for `Airport.app` (Node 20+ is only needed if running the legacy `mac-receiver/test/*.test.mjs` suite)

### Android
- **JDK:** Java 17
- **Android SDK:** `compileSdk = 35`, `targetSdk = 35`, `minSdk = 26`
- **Gradle:** Wrapper included (`android/gradlew`)

---

## Build Commands & Artifact Paths

### 1. Mac Bundle (`Airport.app`)
```bash
./mac-app/build.sh
```
What `mac-app/build.sh` does:
1. Compiles `TransferReceiver` in release mode (`swift build -c release --product TransferReceiver`).
2. Compiles `aoa-bridge` and `ble-peripheral` with `clang -O2`.
3. Compiles `TransferMacApp` (`mac-app/Sources/main.swift`) with `swiftc -O`.
4. Bundles the 4 binaries + `mac-app/Resources/AppIcon.icns` into `mac-app/build/Airport.app`, strips local symbols (`strip -x`), removes `.DS_Store`/`._*`, and applies an ad-hoc signature (`codesign --force --deep --sign -`).

Verify signature:
```bash
codesign --verify --deep --strict mac-app/build/Airport.app
```

### 2. Swift Receiver Self-Tests
```bash
cd swift-receiver
swift run TransferReceiverSelfTest
```
*(Uses an executable target rather than `swift test` so tests run with Apple Command Line Tools alone, without `XCTest.framework`.)*

### 3. Android Debug & Release APKs
```bash
cd android
./gradlew assembleDebug assembleRelease
```
- **Debug APK:** `android/app/build/outputs/apk/debug/app-debug.apk` (~13 MB, signed with the Android debug keystore)
- **Release APK:** `android/app/build/outputs/apk/release/app-release-unsigned.apk` (`2.1 MB`, R8-minified and resource-shrunk via `android/app/proguard-rules.pro`)

---

## Debug Install vs. Signed Release vs. Local Mac Bundle

| Artifact | Signing | Install / Update Behavior |
| :--- | :--- | :--- |
| **Android Debug APK** | Standard Android debug key | Installs directly over prior debug builds with `adb install -r app/build/outputs/apk/debug/app-debug.apk`, preserving Keystore pairing and settings. |
| **Android Release APK** | **Unsigned** (no `signingConfig` in `build.gradle.kts`) | Cannot be installed on Android until signed with a release keystore (`apksigner` or a configured `signingConfig`). Switching from debug to a release-signed package requires uninstalling the debug build first (signature change). |
| **Mac `Airport.app`** | Ad-hoc local signature (`codesign --sign -`) | Runs directly from Finder on the build machine. Not Developer ID signed or notarized for distribution to other Macs. |

---

## Release Smoke Test Checklist
1. Quit any process on `8765`/`8766`, launch `mac-app/build/Airport.app` from Finder, and confirm **Ready to receive**.
2. Confirm existing pairing and queued outbox items remain intact; quit `Airport.app` (`⌘Q`) and verify `lsof -nP -iTCP:8765 -iTCP:8766` is empty.
3. Verify Phone → Mac file and auto-copied text (`⌘V`) over hotspot HTTPS and USB AOA (Wi-Fi off).
4. Verify Mac → Phone **From Mac** delivery (**Waiting for phone** → **Delivered**).
5. Verify Android **App Lock** (`Settings → Security → App Lock`) and **AMOLED black** theme.
