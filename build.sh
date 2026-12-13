#!/bin/bash
set -euo pipefail

APP_NAME="InternalDisplayOff"
BUILD_DIR="build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"

# Version comes from VERSION.md (single source of truth).
# First matching line, e.g. "1.1.0". CFBundleVersion uses the commit count so
# successive builds sort correctly.
RAW_VERSION=$(grep -m1 -E '^[0-9]+\.[0-9]+\.[0-9]+' VERSION.md | tr -d '[:space:]')
if [ -z "${RAW_VERSION:-}" ]; then
    echo "Could not read a version from VERSION.md (expected e.g. 1.1.0)" >&2
    exit 1
fi
VERSION="$RAW_VERSION"
BUILD=$(git rev-list --count HEAD 2>/dev/null || echo 1)
echo "Version: $VERSION (build $BUILD)"

echo "Building $APP_NAME..."
mkdir -p "$BUILD_DIR"

# Compile via SwiftPM - the same manifest used for `swift test`, so there is
# a single source of truth for the file list and link settings.
echo "Compiling with SwiftPM (release)..."
swift build -c release --product InternalDisplayOffApp
BIN_PATH="$(swift build -c release --product InternalDisplayOffApp --show-bin-path)"
EXECUTABLE="$BIN_PATH/InternalDisplayOffApp"

# Update the app bundle only after compilation succeeds.
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
sed -e "s/__VERSION__/$VERSION/g" -e "s/__BUILD__/$BUILD/g" Resources/Info.plist > "$APP_BUNDLE/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP_BUNDLE/Contents/Resources/"
cp "$EXECUTABLE" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"

# Sign with a stable local certificate so Accessibility TCC entries persist across rebuilds.
# Without a stable cert, macOS treats each build as a new app and revokes permissions.
#
# One-time setup (run once per machine):
#   1. Open Keychain Access
#   2. Keychain Access menu -> Certificate Assistant -> Create a Certificate...
#   3. Name: "InternalDisplayOff Dev", Identity Type: Self Signed Root,
#      Certificate Type: Code Signing -> Create
#   Then re-run build.sh - it will use the cert automatically.
CERT="InternalDisplayOff Dev"
if security find-identity -v -p codesigning | grep -q "$CERT"; then
    codesign --force --deep --sign "$CERT" "$APP_BUNDLE"
else
    echo "Certificate 'InternalDisplayOff Dev' not found - using ad-hoc signing."
    echo "Accessibility permission will need to be re-granted after each build."
    echo "See build.sh for one-time certificate setup instructions."
    codesign --force --deep --sign - "$APP_BUNDLE"
fi

# Replace the installed app without nesting: cp -r into an existing bundle creates a copy inside it.
install_app() {
    local installed="/Applications/$APP_NAME.app"
    local staging="/Applications/.$APP_NAME.staging.app"
    local previous="/Applications/.$APP_NAME.previous.app"

    pkill -x "$APP_NAME" 2>/dev/null || true
    rm -rf "$staging"
    ditto "$APP_BUNDLE" "$staging"
    codesign --verify --deep --strict "$staging"

    rm -rf "$previous"
    if [ -e "$installed" ]; then
        mv "$installed" "$previous"
    fi
    mv "$staging" "$installed"
    codesign --verify --deep --strict "$installed"
    rm -rf "$previous"

    echo "Installed: $installed"
    open "$installed"
}

echo "Build successful!"
echo "App bundle: $APP_BUNDLE"
echo ""
echo "To run:"
echo "  open $APP_BUNDLE"
echo ""
echo "To install to /Applications and relaunch:"
echo "  ./build.sh --install"
echo ""
echo "Note: You may need to grant Accessibility permissions"
echo "   in System Settings -> Privacy & Security -> Accessibility"
echo "   for the global keyboard shortcut to work."

if [ "${1:-}" = "--install" ]; then
    install_app
fi
