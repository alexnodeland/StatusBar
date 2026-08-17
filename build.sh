#!/bin/bash
# build.sh — Compile StatusBarApp into a macOS .app bundle
#
# Usage:
#   chmod +x build.sh
#   ./build.sh                           # Dev build (arm64 only, fast)
#   ./build.sh --release                 # Universal binary (arm64 + x86_64) + ZIP
#   ./build.sh --release --version v1.0  # Release build with version injected
#   ./build.sh --sparkle                 # Build with Sparkle auto-update framework
#
# Environment variables:
#   CODESIGN_IDENTITY  — Developer ID for signing (omit for ad-hoc)
#   NOTARIZE_PROFILE   — Keychain profile for notarytool (requires CODESIGN_IDENTITY)
#
# After building, the app will be at ./build/StatusBar.app
# You can double-click it or run: open ./build/StatusBar.app

set -euo pipefail

# Run from the repo root regardless of invocation directory
cd "$(dirname "$0")"

APP_NAME="StatusBar"
BUILD_DIR="./build"
APP_BUNDLE="${BUILD_DIR}/${APP_NAME}.app"
CONTENTS="${APP_BUNDLE}/Contents"
MACOS="${CONTENTS}/MacOS"
RESOURCES="${CONTENTS}/Resources"

RELEASE=false
VERSION=""
SPARKLE=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --release)
            RELEASE=true
            shift
            ;;
        --version)
            VERSION="$2"
            shift 2
            ;;
        --sparkle)
            SPARKLE=true
            shift
            ;;
        *)
            echo "Unknown option: $1"
            exit 1
            ;;
    esac
done

echo "🔨 Building ${APP_NAME}..."

# Clean
rm -rf "${BUILD_DIR}"
mkdir -p "${MACOS}"
mkdir -p "${RESOURCES}"

# Protocol list for Swift const-value extraction (App Intents discovery)
CONST_PROTOCOLS="${BUILD_DIR}/const_protocols.json"
cat > "${CONST_PROTOCOLS}" <<'PROTOEOF'
["AppIntent","EntityQuery","AppEntity","TransientAppEntity","AppEnum","AppShortcutsProvider","DynamicOptionsProvider","EntityPropertyQuery","EnumerableEntityQuery","EntityStringQuery","IntentParameterDependency","AnyResolverProviding","Resolvers","ControlValueProvider","AppIntentsPackage"]
PROTOEOF

SWIFT_FLAGS=(
    Sources/*.swift
    -parse-as-library
    -framework SwiftUI
    -framework AppKit
    -framework UserNotifications
    -framework Carbon
    -O
    -whole-module-optimization
    -module-name StatusBar
    -Xfrontend -const-gather-protocols-file -Xfrontend "${CONST_PROTOCOLS}"
    -emit-const-values
)

# Sparkle auto-update framework (optional)
if [ "$SPARKLE" = true ] && [ -d "Vendor/Sparkle.framework" ]; then
    echo "  Including Sparkle.framework..."
    SWIFT_FLAGS+=(-F Vendor -framework Sparkle)
    SWIFT_FLAGS+=(-Xlinker -rpath -Xlinker @executable_path/../Frameworks)
fi

if [ "$RELEASE" = true ]; then
    echo "📦 Release build (universal binary)..."

    # Compile arm64
    echo "  Compiling arm64..."
    xcrun swiftc "${SWIFT_FLAGS[@]}" \
        -target arm64-apple-macosx26.0 \
        -o "${BUILD_DIR}/${APP_NAME}-arm64"

    # Compile x86_64
    echo "  Compiling x86_64..."
    xcrun swiftc "${SWIFT_FLAGS[@]}" \
        -target x86_64-apple-macosx26.0 \
        -o "${BUILD_DIR}/${APP_NAME}-x86_64"

    # Merge into universal binary
    echo "  Creating universal binary..."
    lipo -create \
        "${BUILD_DIR}/${APP_NAME}-arm64" \
        "${BUILD_DIR}/${APP_NAME}-x86_64" \
        -output "${MACOS}/${APP_NAME}"

    # Clean up arch-specific binaries
    rm "${BUILD_DIR}/${APP_NAME}-arm64" "${BUILD_DIR}/${APP_NAME}-x86_64"
else
    # Dev build — arm64 only (fast)
    xcrun swiftc "${SWIFT_FLAGS[@]}" \
        -target arm64-apple-macosx26.0 \
        -o "${MACOS}/${APP_NAME}"
fi

# Const-values are emitted beside the binary; stash them for the
# App Intents metadata step (a stray file in MacOS/ breaks codesign)
[ -f "${MACOS}/StatusBar.swiftconstvalues" ] && mv "${MACOS}/StatusBar.swiftconstvalues" "${BUILD_DIR}/StatusBar.swiftconstvalues"

# Build the statusbar CLI (bundled as statusbar-cli; APFS is
# case-insensitive, so it must not collide with the StatusBar app binary)
CLI_SOURCES=(
    cli/main.swift
    cli/CLIFetcher.swift
    Sources/Models.swift
    Sources/ProviderMappings.swift
    Sources/Helpers.swift
    Sources/Constants.swift
    Sources/StatusCache.swift
)
echo "🔧 Building statusbar CLI..."
if [ "$RELEASE" = true ]; then
    xcrun swiftc -O -parse-as-library "${CLI_SOURCES[@]}" \
        -target arm64-apple-macosx26.0 -o "${BUILD_DIR}/cli-arm64"
    xcrun swiftc -O -parse-as-library "${CLI_SOURCES[@]}" \
        -target x86_64-apple-macosx26.0 -o "${BUILD_DIR}/cli-x86_64"
    lipo -create "${BUILD_DIR}/cli-arm64" "${BUILD_DIR}/cli-x86_64" \
        -output "${MACOS}/statusbar-cli"
    rm "${BUILD_DIR}/cli-arm64" "${BUILD_DIR}/cli-x86_64"
else
    xcrun swiftc -O -parse-as-library "${CLI_SOURCES[@]}" \
        -target arm64-apple-macosx26.0 -o "${MACOS}/statusbar-cli"
fi

# Copy Info.plist
cp Info.plist "${CONTENTS}/Info.plist"

# Determine version: explicit --version flag > latest git tag > Info.plist default
if [ -z "$VERSION" ]; then
    VERSION=$(git describe --tags --abbrev=0 2>/dev/null || true)
fi

# Inject version into the copied Info.plist (source file untouched)
if [ -n "$VERSION" ]; then
    # Strip leading 'v' if present (v1.0.0 → 1.0.0)
    CLEAN_VERSION="${VERSION#v}"
    echo "  Setting version to ${CLEAN_VERSION}..."
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString '${CLEAN_VERSION}'" "${CONTENTS}/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion '${CLEAN_VERSION}'" "${CONTENTS}/Info.plist"
fi

# Copy app icon if it exists
if [ -f "${APP_NAME}.icns" ]; then
    cp "${APP_NAME}.icns" "${RESOURCES}/"
fi

# Copy bundled images
for img in *.png; do
    case "$img" in icon.png|github.png) continue ;; esac
    [ -f "$img" ] && cp "$img" "${RESOURCES}/"
done

# Copy scripting definition for AppleScript support
[ -f "StatusBar.sdef" ] && cp StatusBar.sdef "${RESOURCES}/"

# Build and embed the widget extension (desktop/Notification Center widget)
WIDGET_APPEX="${CONTENTS}/PlugIns/StatusBarWidget.appex"
WIDGET_SOURCES=(
    widget/StatusBarWidget.swift
    Sources/StatusCache.swift
    Sources/Models.swift
    Sources/Helpers.swift
    Sources/Constants.swift
)
echo "🧩 Building widget extension..."
mkdir -p "${WIDGET_APPEX}/Contents/MacOS"
if [ "$RELEASE" = true ]; then
    xcrun swiftc -O -parse-as-library -application-extension "${WIDGET_SOURCES[@]}" \
        -framework WidgetKit -framework SwiftUI \
        -target arm64-apple-macosx26.0 -o "${BUILD_DIR}/widget-arm64"
    xcrun swiftc -O -parse-as-library -application-extension "${WIDGET_SOURCES[@]}" \
        -framework WidgetKit -framework SwiftUI \
        -target x86_64-apple-macosx26.0 -o "${BUILD_DIR}/widget-x86_64"
    lipo -create "${BUILD_DIR}/widget-arm64" "${BUILD_DIR}/widget-x86_64" \
        -output "${WIDGET_APPEX}/Contents/MacOS/StatusBarWidget"
    rm "${BUILD_DIR}/widget-arm64" "${BUILD_DIR}/widget-x86_64"
else
    xcrun swiftc -O -parse-as-library -application-extension "${WIDGET_SOURCES[@]}" \
        -framework WidgetKit -framework SwiftUI \
        -target arm64-apple-macosx26.0 -o "${WIDGET_APPEX}/Contents/MacOS/StatusBarWidget"
fi
# Stray const-values from the widget compile would break codesign
rm -f "${WIDGET_APPEX}/Contents/MacOS/"*.swiftconstvalues
cat > "${WIDGET_APPEX}/Contents/Info.plist" <<'WIDGETPLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>com.statusbar.app.widget</string>
    <key>CFBundleName</key><string>StatusBarWidget</string>
    <key>CFBundleDisplayName</key><string>StatusBar</string>
    <key>CFBundleExecutable</key><string>StatusBarWidget</string>
    <key>CFBundlePackageType</key><string>XPC!</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleSupportedPlatforms</key>
    <array><string>MacOSX</string></array>
    <key>CFBundleShortVersionString</key><string>1.1</string>
    <key>CFBundleVersion</key><string>2</string>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>NSExtension</key>
    <dict>
        <key>NSExtensionPointIdentifier</key>
        <string>com.apple.widgetkit-extension</string>
    </dict>
</dict>
</plist>
WIDGETPLIST

# Extract App Intents metadata so Shortcuts/Spotlight can discover intents
if [ -f "${BUILD_DIR}/StatusBar.swiftconstvalues" ] && xcrun --find appintentsmetadataprocessor > /dev/null 2>&1; then
    echo "🎛  Extracting App Intents metadata..."
    ls Sources/*.swift > "${BUILD_DIR}/appintents-sources.list"
    echo "${BUILD_DIR}/StatusBar.swiftconstvalues" > "${BUILD_DIR}/appintents-constvals.list"
    XCODE_BUILD_VERSION=$(xcodebuild -version 2>/dev/null | awk '/Build version/{print $3}')
    xcrun appintentsmetadataprocessor \
        --output "${RESOURCES}" \
        --toolchain-dir "$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain" \
        --module-name StatusBar \
        --sdk-root "$(xcrun --show-sdk-path)" \
        --xcode-version "${XCODE_BUILD_VERSION:-17A400}" \
        --platform-family macOS \
        --deployment-target 26.0 \
        --target-triple arm64-apple-macosx26.0 \
        --source-file-list "${BUILD_DIR}/appintents-sources.list" \
        --swift-const-vals-list "${BUILD_DIR}/appintents-constvals.list" \
        --binary-file "${MACOS}/${APP_NAME}" \
        --force --quiet-warnings > /dev/null 2>&1 \
        && echo "  Metadata.appintents written" \
        || echo "  ⚠️  App Intents metadata extraction failed (intents won't appear in Shortcuts)"
fi

# Copy Sparkle.framework into the app bundle if enabled
if [ "$SPARKLE" = true ] && [ -d "Vendor/Sparkle.framework" ]; then
    mkdir -p "${CONTENTS}/Frameworks"
    cp -R Vendor/Sparkle.framework "${CONTENTS}/Frameworks/"
fi

# Code signing
if [ -n "${CODESIGN_IDENTITY:-}" ]; then
    echo "🔏 Signing with identity: ${CODESIGN_IDENTITY}..."

    # Sign embedded frameworks first
    if [ -d "${CONTENTS}/Frameworks/Sparkle.framework" ]; then
        codesign --force --sign "$CODESIGN_IDENTITY" --options runtime --timestamp \
            "${CONTENTS}/Frameworks/Sparkle.framework"
    fi

    [ -d "${WIDGET_APPEX}" ] && codesign --force --sign "$CODESIGN_IDENTITY" --options runtime --timestamp \
        --entitlements widget/StatusBarWidget.entitlements "${WIDGET_APPEX}"
    codesign --force --sign "$CODESIGN_IDENTITY" --options runtime --timestamp \
        "${MACOS}/statusbar-cli"
    codesign --force --sign "$CODESIGN_IDENTITY" --options runtime \
        --entitlements StatusBar.entitlements --timestamp "${APP_BUNDLE}"
else
    # Ad-hoc signing (local development)
    [ -d "${WIDGET_APPEX}" ] && codesign --force --sign - --options runtime \
        --entitlements widget/StatusBarWidget.entitlements "${WIDGET_APPEX}"
    codesign --force --sign - --options runtime "${MACOS}/statusbar-cli"
    codesign --force --sign - --options runtime --entitlements StatusBar.entitlements "${APP_BUNDLE}"
fi

echo "✅ Built successfully: ${APP_BUNDLE}"

if [ "$RELEASE" = true ]; then
    lipo -info "${MACOS}/${APP_NAME}"

    # Create ZIP preserving macOS extended attributes and code signatures
    ZIP_NAME="${APP_NAME}-${VERSION:-universal}.zip"
    echo "📦 Creating ${ZIP_NAME}..."
    ditto -c -k --keepParent "${APP_BUNDLE}" "${BUILD_DIR}/${ZIP_NAME}"
    echo "✅ Archive: ${BUILD_DIR}/${ZIP_NAME}"

    # Notarize if profile is configured
    if [ -n "${CODESIGN_IDENTITY:-}" ] && [ -n "${NOTARIZE_PROFILE:-}" ]; then
        echo "📋 Notarizing..."
        xcrun notarytool submit "${BUILD_DIR}/${ZIP_NAME}" \
            --keychain-profile "$NOTARIZE_PROFILE" --wait
        xcrun stapler staple "${APP_BUNDLE}"
        # Re-create ZIP with stapled app
        rm "${BUILD_DIR}/${ZIP_NAME}"
        ditto -c -k --keepParent "${APP_BUNDLE}" "${BUILD_DIR}/${ZIP_NAME}"
        echo "✅ Notarized and stapled"
    fi

    # Create DMG with a drag-to-Applications layout
    DMG_NAME="${APP_NAME}-${VERSION:-universal}.dmg"
    echo "📀 Creating ${DMG_NAME}..."
    DMG_STAGING="${BUILD_DIR}/dmg-staging"
    rm -rf "${DMG_STAGING}" "${BUILD_DIR}/${DMG_NAME}"
    mkdir -p "${DMG_STAGING}"
    cp -R "${APP_BUNDLE}" "${DMG_STAGING}/"
    ln -s /Applications "${DMG_STAGING}/Applications"
    hdiutil create -volname "${APP_NAME}" -srcfolder "${DMG_STAGING}" \
        -format UDZO -quiet "${BUILD_DIR}/${DMG_NAME}"
    rm -rf "${DMG_STAGING}"
    echo "✅ Disk image: ${BUILD_DIR}/${DMG_NAME}"
else
    echo ""
    echo "Run with:  open ${APP_BUNDLE}"
    echo "Or:        ${MACOS}/${APP_NAME}"
fi
