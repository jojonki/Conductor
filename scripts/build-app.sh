#!/bin/bash
# Builds Conductor.app into ./dist from the SwiftPM release build.
set -euo pipefail

cd "$(dirname "$0")/.."

VERSION="${VERSION:-1.0.0}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"
ARCHS="${ARCHS:-}"

BUILD_ARGS=(-c release)
if [ -n "$ARCHS" ]; then
    for arch in $ARCHS; do
        BUILD_ARGS+=(--arch "$arch")
    done
fi

swift build "${BUILD_ARGS[@]}"
BIN_DIR=$(swift build "${BUILD_ARGS[@]}" --show-bin-path)

APP="dist/Conductor.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$BIN_DIR/Conductor" "$APP/Contents/MacOS/Conductor"
cp -R "$BIN_DIR/Conductor_Conductor.bundle" "$APP/Contents/Resources/"
cp assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>Conductor</string>
    <key>CFBundleIdentifier</key>
    <string>com.jonki.conductor</string>
    <key>CFBundleName</key>
    <string>Conductor</string>
    <key>CFBundleDisplayName</key>
    <string>Conductor</string>
    <key>CFBundleShortVersionString</key>
    <string>VERSION_PLACEHOLDER</string>
    <key>CFBundleVersion</key>
    <string>BUILD_PLACEHOLDER</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP/Contents/Info.plist"

# Prefer a real signing identity: its designated requirement is stable across
# rebuilds, so TCC permissions (Accessibility etc.) survive. Ad-hoc signing
# changes the cdhash every build and silently invalidates granted permissions.
IDENTITY="${CODESIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
    IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null \
        | sed -n 's/.*"\(Apple Development[^"]*\)".*/\1/p' | head -1)
fi
if [ "$IDENTITY" = "-" ]; then
    codesign --force --deep --sign - "$APP"
    echo "Signed ad-hoc (permissions will reset on every rebuild)"
elif [ -n "$IDENTITY" ]; then
    codesign --force --deep --options runtime --sign "$IDENTITY" \
        --identifier com.jonki.conductor "$APP"
    echo "Signed with: $IDENTITY"
else
    codesign --force --deep --sign - "$APP"
    echo "Signed ad-hoc (permissions will reset on every rebuild)"
fi

echo "Built $APP"
