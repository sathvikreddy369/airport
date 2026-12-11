#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Transfer.app"
BUILD_DIR="$ROOT_DIR/mac-app/build"
APP_DIR="$BUILD_DIR/$APP_NAME"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RES_DIR="$CONTENTS_DIR/Resources"

NODE_BIN="${TRANSFER_NODE_BIN:-$(command -v node || true)}"
if [[ -z "$NODE_BIN" ]]; then
  echo "Error: node not found in PATH. Set TRANSFER_NODE_BIN=/path/to/node." >&2
  exit 1
fi

echo "Compiling native Mac helpers (aoa-bridge, ble-peripheral)..."
(cd "$ROOT_DIR/mac-receiver" && \
  clang -O2 -Wall -Wextra -I/opt/homebrew/include -L/opt/homebrew/lib -lusb-1.0 native/aoa-bridge.c -o native/aoa-bridge && \
  clang -O2 -fobjc-arc -Wall -Wextra -framework Foundation -framework CoreBluetooth native/ble-peripheral.m -o native/ble-peripheral)

echo "Building $APP_NAME with swiftc..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RES_DIR"

swiftc -O \
  -framework AppKit \
  -framework CoreImage \
  -framework Foundation \
  "$ROOT_DIR/mac-app/Sources/main.swift" \
  -o "$MACOS_DIR/TransferMacApp"

cat > "$CONTENTS_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>TransferMacApp</string>
  <key>CFBundleIdentifier</key>
  <string>com.sathvik.transfer.mac</string>
  <key>CFBundleName</key>
  <string>Transfer</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.3.0</string>
  <key>CFBundleVersion</key>
  <string>3</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
  <key>NSBluetoothAlwaysUsageDescription</key>
  <string>Transfer uses Bluetooth LE to receive small text and links from your paired Android phone.</string>
  <key>TransferNodePath</key>
  <string>$NODE_BIN</string>
  <key>TransferReceiverDir</key>
  <string>$ROOT_DIR/mac-receiver</string>
</dict>
</plist>
EOF

echo "Built: $APP_DIR"
