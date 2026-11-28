#!/bin/bash
# Build Token Monitor. Usage: ./build.sh [--no-open]
set -euo pipefail
cd "$(dirname "$0")"

APP="TokenMonitor.app"
BIN="$APP/Contents/MacOS/TokenMonitor"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

# The Command Line Tools SDK ships sqlite3.h but no clang module for it; generate one.
SDKPATH=$(xcrun --show-sdk-path)
mkdir -p build-tmp
cat > build-tmp/sqlite3.modulemap <<EOF
module sqlite3 {
    header "$SDKPATH/usr/include/sqlite3.h"
    export *
}
EOF

swiftc -O -target arm64-apple-macosx13.0 \
    Sources/ByteTable.swift \
    Sources/BPE.swift \
    Sources/Journal.swift \
    Sources/LiveAPI.swift \
    Sources/Pricing.swift \
    Sources/Metrics.swift \
    Sources/App.swift \
    Sources/main.swift \
    -o "$BIN" \
    -Xcc -fmodule-map-file="$(pwd)/build-tmp/sqlite3.modulemap" \
    -framework SwiftUI -framework AppKit -framework ServiceManagement -lsqlite3

# Ad-hoc code signing: gives the app a stable local identity so macOS can
# manage it as a login item and persist privacy permissions across launches.
codesign --force --sign - "$BIN"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.annindyadas.tokenmonitor</string>
    <key>CFBundleName</key>
    <string>TokenMonitor</string>
    <key>CFBundleDisplayName</key>
    <string>Token Monitor</string>
    <key>CFBundleExecutable</key>
    <string>TokenMonitor</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>2.1.0</string>
    <key>CFBundleVersion</key>
    <string>3</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

echo "Built $BIN"
if [ "${1:-}" != "--no-open" ]; then
    open "$APP"
fi
