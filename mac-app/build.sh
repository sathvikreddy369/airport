#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Airport.app"
BUILD_DIR="$ROOT_DIR/mac-app/build"
APP_DIR="$BUILD_DIR/$APP_NAME"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RES_DIR="$CONTENTS_DIR/Resources"

echo "Building Swift receiver (TransferReceiver) in release mode..."
(cd "$ROOT_DIR/swift-receiver" && swift build -c release --product TransferReceiver)

echo "Compiling native Mac helpers (aoa-bridge, ble-peripheral)..."
(cd "$ROOT_DIR/mac-receiver" && \
  clang -O2 -Wall -Wextra -I/opt/homebrew/include -L/opt/homebrew/lib -lusb-1.0 native/aoa-bridge.c -o native/aoa-bridge && \
  clang -O2 -fobjc-arc -Wall -Wextra -framework Foundation -framework CoreBluetooth native/ble-peripheral.m -o native/ble-peripheral)

echo "Building $APP_NAME with swiftc..."
rm -rf "$APP_DIR" "$BUILD_DIR/Transfer.app"
mkdir -p "$MACOS_DIR" "$RES_DIR"

cp "$ROOT_DIR/swift-receiver/.build/release/TransferReceiver" "$MACOS_DIR/TransferReceiver"
cp "$ROOT_DIR/mac-receiver/native/aoa-bridge" "$MACOS_DIR/aoa-bridge"
cp "$ROOT_DIR/mac-receiver/native/ble-peripheral" "$MACOS_DIR/ble-peripheral"
chmod +x "$MACOS_DIR/TransferReceiver" "$MACOS_DIR/aoa-bridge" "$MACOS_DIR/ble-peripheral"
if [[ -f "$ROOT_DIR/mac-app/Resources/AppIcon.icns" ]]; then
  cp "$ROOT_DIR/mac-app/Resources/AppIcon.icns" "$RES_DIR/AppIcon.icns"
fi

swiftc -O \
  -framework AppKit \
  -framework CoreImage \
  -framework Foundation \
  "$ROOT_DIR/mac-app/Sources/main.swift" \
  -o "$MACOS_DIR/TransferMacApp"

strip -x "$MACOS_DIR/TransferReceiver" "$MACOS_DIR/TransferMacApp" "$MACOS_DIR/aoa-bridge" "$MACOS_DIR/ble-peripheral"
find "$APP_DIR" -name '.DS_Store' -delete
find "$APP_DIR" -name '._*' -delete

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
  <string>Airport</string>
  <key>CFBundleDisplayName</key>
  <string>Airport</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon.icns</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.4.0</string>
  <key>CFBundleVersion</key>
  <string>4</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
  <key>NSBluetoothAlwaysUsageDescription</key>
  <string>Transfer uses Bluetooth LE to receive small text and links from your paired Android phone.</string>
</dict>
</plist>
EOF

codesign --force --deep --sign - "$APP_DIR"
touch "$APP_DIR"
echo "Built: $APP_DIR"
