#!/bin/bash
set -e

APP_NAME="InternalDisplayOff"
BUILD_DIR="build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
SDK_DIR="$(dirname "$SDKROOT")"
COMPATIBLE_SDK="$SDK_DIR/MacOSX26.sdk"
if [ -d "$COMPATIBLE_SDK" ]; then
    SDKROOT="$COMPATIBLE_SDK"
fi
TEMP_EXECUTABLE="$BUILD_DIR/.${APP_NAME}-build-$$"

echo "🔨 Building $APP_NAME..."
mkdir -p "$BUILD_DIR"
trap 'rm -f "$TEMP_EXECUTABLE"' EXIT

# Detect architecture
ARCH=$(uname -m)
if [ "$ARCH" = "arm64" ]; then
    TARGET="arm64-apple-macosx13.0"
else
    TARGET="x86_64-apple-macosx13.0"
fi

echo "📐 Target architecture: $TARGET"
echo "🧰 SDK: $SDKROOT"

# Compile all Swift files
echo "⚙️  Compiling Swift sources..."
swiftc \
    -sdk "$SDKROOT" \
    -swift-version 5 \
    -o "$TEMP_EXECUTABLE" \
    -target "$TARGET" \
    -framework Cocoa \
    -framework CoreGraphics \
    -framework ApplicationServices \
    -framework SwiftUI \
    -framework Carbon \
    -framework ServiceManagement \
    -framework Combine \
    -framework IOKit \
    -O \
    -parse-as-library \
    Sources/BrightnessController.swift \
    Sources/DisplayManager.swift \
    Sources/SceneManager.swift \
    Sources/AutoQuitManager.swift \
    Sources/LaunchManager.swift \
    Sources/ToastManager.swift \
    Sources/DisplayMapView.swift \
    Sources/SceneListView.swift \
    Sources/PopoverView.swift \
    Sources/AppDelegate.swift \
    Sources/InternalDisplayOffApp.swift

# Update the app bundle only after compilation succeeds.
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp Resources/Info.plist "$APP_BUNDLE/Contents/"
cp Resources/AppIcon.icns "$APP_BUNDLE/Contents/Resources/"
mv "$TEMP_EXECUTABLE" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
trap - EXIT

# Sign with a stable local certificate so Accessibility TCC entries persist across rebuilds.
# Without a stable cert, macOS treats each build as a new app and revokes permissions.
#
# One-time setup (run once per machine):
#   1. Open Keychain Access
#   2. Keychain Access menu → Certificate Assistant → Create a Certificate...
#   3. Name: "InternalDisplayOff Dev", Identity Type: Self Signed Root,
#      Certificate Type: Code Signing → Create
#   Then re-run build.sh — it will use the cert automatically.
CERT="InternalDisplayOff Dev"
if security find-identity -v -p codesigning | grep -q "$CERT"; then
    codesign --force --deep --sign "$CERT" "$APP_BUNDLE"
else
    echo "⚠️  Certificate 'InternalDisplayOff Dev' not found — using ad-hoc signing."
    echo "   Accessibility permission will need to be re-granted after each build."
    echo "   See build.sh for one-time certificate setup instructions."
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

    echo "📥 Installed: $installed"
    open "$installed"
}

echo "✅ Build successful!"
echo "📦 App bundle: $APP_BUNDLE"
echo ""
echo "To run:"
echo "  open $APP_BUNDLE"
echo ""
echo "To install to /Applications and relaunch:"
echo "  ./build.sh --install"
echo ""
echo "⚠️  Note: You may need to grant Accessibility permissions"
echo "   in System Settings → Privacy & Security → Accessibility"
echo "   for the global keyboard shortcut (⌃⌘D) to work."

if [ "${1:-}" = "--install" ]; then
    install_app
fi
