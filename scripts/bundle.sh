#!/bin/zsh
# Builds Cutboard.app from the Swift package.
#   ./scripts/bundle.sh           — release build
#   ./scripts/bundle.sh debug     — debug build
set -euo pipefail
cd "$(dirname "$0")/.."

if [ ! -f Vendor/TinyASR/libtinyasr.dylib ]; then
    ./scripts/build-tinyasr.sh
fi

CONFIG="${1:-release}"
swift build -c "$CONFIG"
BIN="$(swift build -c "$CONFIG" --show-bin-path)/Cutboard"

APP="build/Cutboard.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/Cutboard"
cp Vendor/TinyASR/libtinyasr.dylib "$APP/Contents/Frameworks/libtinyasr.dylib"

if [ ! -f Resources/AppIcon.icns ] && [ -f Resources/AppIcon-source.png ]; then
    ICONSET="$(mktemp -d)/AppIcon.iconset"
    swift scripts/make-icon.swift Resources/AppIcon-source.png "$ICONSET"
    iconutil -c icns "$ICONSET" -o Resources/AppIcon.icns
fi
if [ -f Resources/AppIcon.icns ]; then
    cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
fi

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Cutboard</string>
    <key>CFBundleDisplayName</key><string>Cutboard</string>
    <key>CFBundleIdentifier</key><string>app.cutboard.Cutboard</string>
    <key>CFBundleExecutable</key><string>Cutboard</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSAppSleepDisabled</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key><string>Movie</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSHandlerRank</key><string>Alternate</string>
            <key>LSItemContentTypes</key><array><string>public.movie</string><string>public.audio</string></array>
        </dict>
        <dict>
            <key>CFBundleTypeName</key><string>FCPXML Timeline</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSHandlerRank</key><string>Alternate</string>
            <key>CFBundleTypeExtensions</key><array><string>fcpxml</string><string>fcpxmld</string></array>
        </dict>
    </array>
</dict>
</plist>
PLIST

SIGN_IDENTITY="${CUTBOARD_SIGN_IDENTITY:-}"
if [ -z "$SIGN_IDENTITY" ]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
        | awk -F'"' '/Apple Development:|Developer ID Application:/ { print $2; exit }')"
fi

if [ -n "$SIGN_IDENTITY" ]; then
    if codesign --force --sign "$SIGN_IDENTITY" "$APP/Contents/Frameworks/libtinyasr.dylib" >/dev/null 2>&1 \
        && codesign --force --sign "$SIGN_IDENTITY" "$APP" >/dev/null 2>&1; then
        echo "Signed with: $SIGN_IDENTITY"
    else
        echo "Warning: signing with '$SIGN_IDENTITY' failed; falling back to ad-hoc signature." >&2
        codesign --force --sign - "$APP/Contents/Frameworks/libtinyasr.dylib" >/dev/null 2>&1 || true
        codesign --force --sign - "$APP" >/dev/null 2>&1 || true
    fi
else
    codesign --force --sign - "$APP/Contents/Frameworks/libtinyasr.dylib" >/dev/null 2>&1 || true
    codesign --force --sign - "$APP" >/dev/null 2>&1 || true
fi
echo "Done: $APP"
