#!/bin/bash
# Build Token Monitor. Usage: ./build.sh [--no-open]
set -euo pipefail
cd "$(dirname "$0")"

APP="BionicTokenMonitor.app"
BIN="$APP/Contents/MacOS/BionicTokenMonitor"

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
# Clear extended attributes first: the com.apple.provenance xattr that modern
# macOS stamps on freshly written files makes codesign fail with "resource
# fork / detritus not allowed".
xattr -cr "$APP" 2>/dev/null || true
codesign --force --sign - "$BIN"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.annindyadas.tokenmonitor</string>
    <key>CFBundleName</key>
    <string>BionicTokenMonitor</string>
    <key>CFBundleDisplayName</key>
    <string>Bionic Token Monitor</string>
    <key>CFBundleExecutable</key>
    <string>BionicTokenMonitor</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.2</string>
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

# Update login item if it was registered under the old name
if [ -d ~/Library/LoginItems/TokenMonitor.app ]; then
    rm -rf ~/Library/LoginItems/TokenMonitor.app
    cp -R "$APP" ~/Library/LoginItems/
    echo "Updated login item to $APP"
fi
