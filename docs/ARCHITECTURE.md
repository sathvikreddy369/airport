# Airport Architecture

## Active Components

| Layer | Location | Role |
| :--- | :--- | :--- |
| **Android Client** | `android/app/src/main/java/com/sathvik/transfer/` | Jetpack Compose UI (`MainActivity.kt`), upload queue (`TransferQueue.kt`), pinned HTTPS client (`TransferClient.kt`, `PinnedTls.kt`), USB AOA (`AoaTransport.kt`), BLE GATT (`BleTransport.kt`), Keystore pairing (`PairingStore.kt`), settings/themes (`AppSettingsStore.kt`, `Theme.kt`). |
| **Mac AppKit UI** | `mac-app/Sources/main.swift` | Finder-launchable `Airport.app` (`TransferMacApp`). Owns the `TransferReceiver` child process, polls/streams `/api/state` and `/events`, manages drop zone, inbox/outbox UI, and settings. |
| **Swift Receiver** | `swift-receiver/Sources/TransferReceiverCore/` | Hummingbird/SwiftNIO HTTPS server (`:8765`), loopback UI/control server (`127.0.0.1:8766`), TLS identity (`Identity.swift`), atomic file pipeline (`FilePipeline.swift`), JSON stores (`Stores.swift`), and helper adapters (`SubprocessAdapters.swift`). |
| **Native Helpers** | `mac-app/native/` | `aoa-bridge.c` (`libusb-1.0` USB AOA host bridge, `TRN1` 64-bit framing) and `ble-peripheral.m` (CoreBluetooth GATT peripheral for text & `BLI1` images). |

---

## Mac → Android Outbox Delivery Flow

```mermaid
sequenceDiagram
    participant MacUI as Airport.app (AppKit)
    participant Swift as TransferReceiver (Loopback :8766 / HTTPS :8765)
    participant Phone as Android (Airport)

    MacUI->>Swift: POST /api/outbox/files or /text (X-Control-Token)
    Swift->>Swift: Stage payload in ~/.transfer-mac/outbox-files/
    Swift-->>MacUI: SSE /events (State: Waiting for phone)
    Phone->>Swift: GET /v1/outbox (HTTPS) or TRN1 kind=3 (USB AOA)
    Swift-->>Phone: Pending item list (with optional relativePath)
    Phone->>Swift: GET /v1/outbox/{id}/download or TRN1 kind=4 (USB AOA)
    Swift-->>Phone: Streamed file bytes
    Phone->>Phone: Save to Downloads/Transfer[/subfolder] or SAF URI + ReceivedFromMacStore
    Phone->>Swift: POST /v1/outbox/{id}/ack or TRN1 kind=5 (USB AOA)
    Swift->>Swift: Mark item Delivered in outbox.json
    Swift-->>MacUI: SSE /events (State: Delivered)
```

---

## Process Lifecycle & Storage Boundaries

- **On-demand ownership:** Launching `Airport.app` starts `TransferReceiver`, which spawns `aoa-bridge` and `ble-peripheral` as managed subprocesses. Quitting `Airport.app` sends termination signals to `TransferReceiver` and stops all app-owned helpers, releasing ports `8765` and `8766`.
- **Port conflict safety:** If `8765` or `8766` is already bound before `Airport.app` starts, `ReceiverController` enters **Unavailable** without killing the external process.
- **State isolation:** Mac persistent state lives in `~/.transfer-mac/`, separate from user-saved files in `<receiveDir>` or user-chosen Finder destinations. Partial uploads (`<receiveDir>/.partial-<uuid>.part`) never enter `inbox.json` until the full stream succeeds and links atomically.
