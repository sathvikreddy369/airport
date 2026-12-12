<p align="center">
  <img src="assets/airport-logo.svg" alt="Airport logo — obsidian squircle with runway centerline and opposing sky-blue and white jet arrows" width="96" height="96" />
</p>

<h1 align="center">Airport</h1>

<p align="center">
  Local-only, two-way file, link, and clipboard transfer between Android and macOS.<br />
  USB AOA (wired) · Pinned local HTTPS (hotspot / Wi-Fi) · Bluetooth LE (text &amp; links)
</p>

---

**Airport** transfers files, text, and links directly between an Android phone and a Mac without cloud relays, accounts, or telemetry. The Mac app (`Airport.app`) runs **on demand**—open it when you want to transfer, quit it when you are done—and all traffic stays strictly between your two devices.

> **Tested hardware:** Android device (`arm64`) and Apple Silicon Mac (`macOS 14+`).

---

## Screenshots

<table>
  <tr>
    <td align="center" width="64%">
      <img src="docs/images/mac-airport.png" alt="Airport Mac app showing Ready to receive status, USB and BLE running, drop zone, and incoming history" width="100%" /><br />
      <sub><strong>1. Mac (`Airport.app`):</strong> On-demand receiver showing <em>Ready to receive</em>, file/folder drop zone, <em>Choose Files…</em>, <em>Choose Folder…</em>, <em>Send Clipboard</em>, and auto-copied incoming items (IP and device model redacted).</sub>
    </td>
    <td align="center" width="36%">
      <img src="docs/images/android-main.png" alt="Airport Android app in AMOLED black showing Mac Paired, USB Ready, Send to Mac, and From Mac" width="100%" /><br />
      <sub><strong>2. Android (`Airport`):</strong> Paired status (<em>USB Ready</em>), <em>Send to Mac</em> actions, and <em>From Mac</em> outbox pull (IP and TLS fingerprint redacted).</sub>
    </td>
  </tr>
</table>

## How Transfers Flow

```mermaid
flowchart LR
    A["Android Share / Picker"] -->|"USB AOA (wired) or Pinned HTTPS"| B["Airport.app (Ready to receive)"]
    A -->|"BLE (text/links when offline)"| B
    B -->|"Auto-copy enabled"| C["Mac Clipboard (⌘V ready)"]
    B -->|"File saved atomically"| D["Finder (Reveal in Finder)"]
    E["Mac Drop / Choose Files / Send Clipboard"] -->|"Waiting for phone"| F["Mac Outbox"]
    F -->|"Android: Check Mac → Download / Copy → ACK"| G["Delivered"]
```

---

## Quick Start

1. **Build the Mac app** (requires Apple Command Line Tools and `brew install libusb`; no full Xcode or Node.js required):
   ```bash
   ./mac-app/build.sh
   ```
   Output: `mac-app/build/Airport.app` (ad-hoc signed for local use; see [Build and Release](docs/BUILD_AND_RELEASE.md)).
2. **Build and install the Android APK** (`app-release.apk` is R8-minified to ~2.2 MB using the local debug keystore for easy updates; see [Build and Release](docs/BUILD_AND_RELEASE.md)):
   ```bash
   cd android
   ./gradlew assembleRelease
   adb install -r app/build/outputs/apk/release/app-release.apk
   ```
3. **Open Airport on Mac:** Double-click `mac-app/build/Airport.app` in Finder and wait for **Ready to receive**.
4. **Pair your phone:** In `Airport.app`, open **Settings… → New Pairing QR**. On Android, open **Airport**, tap **Scan Pairing QR**, and scan the code.
5. **Send your first file:** On Android, tap **Send files** (or use Android **Share → Airport**) and pick a dummy file. On Mac, click **Reveal in Finder** (or **Save…**).

---

## Usage Walkthroughs

### Send files or a folder from Android over USB (Wi-Fi off)
1. Open `Airport.app` on your Mac and wait for **Ready to receive**.
2. Connect your phone with a data-capable USB-C cable and grant the Android USB accessory prompt if shown.
3. On Android, tap **Send files**, **Send folder**, or **Share → Airport**. Airport automatically uses **USB AOA** when wired and permitted, showing live speed, ETA, and `Delivered via USB` (or a plain-language reason if it fell back to Wi-Fi HTTPS).

### Send both ways over hotspot HTTPS
1. Connect your Mac to your phone's hotspot (or the same local Wi-Fi network) and open `Airport.app`.
2. **Phone → Mac:** Tap **Send files**, **Send folder**, or **Share → Airport** on Android. If your Mac's LAN IP changed, tap **Address** in **Mac Paired** to update it without re-pairing.
3. **Mac → Phone:** Drag files or folders into `Airport.app`, or click **Choose Files…** / **Choose Folder…**.

### Send a link ready for `⌘V` on the Mac
1. Ensure `Airport.app` is open (**Auto-copy incoming text** is enabled by default in **Settings…**).
2. On Android, tap **Paste & send**, **Compose text**, or **Share → Airport** from a browser.
3. Once authenticated delivery finishes, paste immediately on the Mac with `⌘V` (or use the inbox row's **Copy** button if auto-copy is disabled).

### Mac → Android (**From Mac**)
1. Drop files/folders into `Airport.app`, click **Choose Files…** / **Choose Folder…**, or click **Send Clipboard**. Items appear on Mac as **Waiting for phone**.
2. On Android, **From Mac** refreshes automatically every 4 seconds while open (or tap **Check Mac**), preferring **USB AOA** when wired and falling back to HTTPS.
3. Tap **Download**, **Download All**, or **Copy** (for text). Once Android finishes saving (preserving folder subfolders under `Downloads/Transfer/`), it sends an acknowledgment and the Mac updates to **Delivered**.
4. Downloaded/copied items remain visible on Android even after clicking **Clear Delivered** on the Mac; tap **Clear** on Android to **Clear & Delete** downloaded files or **Clear List Only**.

### When the Mac app must be open & retrying failures
- `Airport.app` must be open (and the Mac awake, or locked-but-awake for BLE text) to receive transfers or serve **From Mac**.
- Failed or cancelled transfers delete partial temporary data and reset to **Send Again** / **Download Again** from byte `0` (or **Select File Again** if Android lost URI permission).

---

## Transport Matrix

| Transport | Direction | Supported Data | Prerequisites | Configured Limit | Tested / Notes |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **USB AOA** | Phone ↔ Mac | Files, folders (`relativePath`), UTF-8 text/links | Data USB-C cable, USB permission on Android, `libusb` on Mac | `10 GiB` / file (`1 MiB` text) | Phone → Mac verified on Android ↔ Mac with a 50 MB PDF; Mac → Phone `TRN1` outbox pull (`kind = 3, 4, 5`) implemented & compiled. |
| **Pinned HTTPS** | Phone ↔ Mac | Files, UTF-8 text/links | Mac & phone on hotspot/LAN, QR pairing | `10 GiB` / file (4 concurrent uploads) | Loopback Swift benchmark: **4.10 GiB** (`4,404,019,200` B) at **537.1 MB/s**, **26.1 MB** peak RSS, SHA-256 matched (`0` partials). *Loopback HTTPS speed is not phone-to-Mac Wi-Fi speed.* |
| **Bluetooth LE** | Phone → Mac | UTF-8 text/links | Bluetooth enabled, Mac awake or locked-awake | `1 MiB` text | Verified on Android ↔ Mac while locked & awake; fails when Mac sleeps. |
| **BLE Images *(Experimental)*** | Phone → Mac | Small images (`BLI1`) | Bluetooth enabled, explicit manual send | `1.5 MiB` (`1,500,000` B) | Verified in Swift/Node protocol tests; too slow in practice compared to USB or HTTPS. |

---

## Documentation & Troubleshooting

- [Architecture & Protocol](docs/ARCHITECTURE.md) — Component layout, Mac → Android outbox flow, framing (`TRN1`/`BLI1`), and legacy Node baseline.
- [Build & Release](docs/BUILD_AND_RELEASE.md) — Prerequisites, build artifacts, signing differences, and release smoke tests.
- [Security & Storage](docs/SECURITY_AND_STORAGE.md) — Pairing, TLS pinning, App Lock, storage paths, cleanup controls, and resetting pairing.
- [Changelog](CHANGELOG.md) — Unreleased changes in this repository.

### Troubleshooting
- **Can't reach Mac:** Confirm `Airport.app` is open and shows **Ready to receive**, both devices are on the same hotspot/LAN, and update the host IP via **Address** on Android if the hotspot IP changed.
- **Mac asleep:** BLE text works when the Mac is awake or locked-but-awake, and fails when the Mac is asleep. Wake the Mac and tap **Send Again**.
- **Port conflict (`8765` or `8766`):** `Airport.app` shows **Unavailable** and leaves any external process running. Stop the conflicting process and click **Retry**.
- **USB accessory not opening:** Reconnect the USB-C cable, confirm **Prefer USB (AOA)** is enabled in Android **Settings**, and tap **Grant USB Permission** if prompted.
- **Failed transfer:** Partial temp files are removed automatically; tap **Send Again** / **Download Again** (or **Select File Again** if Android lost file permission).
