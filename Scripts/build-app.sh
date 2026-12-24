#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Glider"
BUNDLE_ID="com.suryansh.glider"
BUILD_CONFIG="${1:-debug}"
SCRATCH_DIR="$PROJECT_DIR/.build"
SPM_DIR="$SCRATCH_DIR/spm"
APP_BUNDLE="$PROJECT_DIR/build/${APP_NAME}.app"
SU_FEED_URL="${GLIDER_SU_FEED_URL:-REPLACE_WITH_SPARKLE_APPCAST_URL}"
SU_PUBLIC_ED_KEY="${GLIDER_SU_PUBLIC_ED_KEY:-REPLACE_WITH_SPARKLE_EDDSA_PUBLIC_KEY}"

# CommandLineTools ships without SwiftUIMacros plugin required by MacOSX27.3.sdk's @State macro.
# Using MacOSX26.5.sdk gives full macOS 26 Liquid Glass and SpeechAnalyzer APIs with zero Xcode.app dependency.
if [[ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]]; then
  export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
fi

mkdir -p "$SPM_DIR/cache" "$SPM_DIR/config" "$SPM_DIR/security"

cd "$PROJECT_DIR"

SPM_FLAGS=(
  --disable-sandbox
  --scratch-path "$SCRATCH_DIR"
  --cache-path "$SPM_DIR/cache"
  --config-path "$SPM_DIR/config"
  --security-path "$SPM_DIR/security"
)

echo "Building ${APP_NAME} (${BUILD_CONFIG}) using SDK: ${SDKROOT:-default}..."
swift build -c "$BUILD_CONFIG" "${SPM_FLAGS[@]}"

BIN_DIR="$(swift build -c "$BUILD_CONFIG" "${SPM_FLAGS[@]}" --show-bin-path)"
EXECUTABLE="$BIN_DIR/$APP_NAME"

if [[ ! -f "$EXECUTABLE" ]]; then
  echo "Error: compiled binary not found at $EXECUTABLE" >&2
  exit 1
fi

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources" "$APP_BUNDLE/Contents/Frameworks"

cp "$EXECUTABLE" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
chmod +x "$APP_BUNDLE/Contents/MacOS/$APP_NAME"

# Embed AppIcon.icns
if [[ -f "$PROJECT_DIR/Assets/AppIcon.icns" ]]; then
  cp "$PROJECT_DIR/Assets/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

# Copy any SwiftPM resource bundles (e.g. KeyboardShortcuts localization bundle)
for bundle in "$BIN_DIR"/*.bundle; do
  if [[ -d "$bundle" ]]; then
    cp -R "$bundle" "$APP_BUNDLE/Contents/Resources/"
  fi
done

# Embed Sparkle.framework and ensure @executable_path/../Frameworks rpath is present
SPARKLE_FRAMEWORK=""
for candidate in \
  "$BIN_DIR/Sparkle.framework" \
  "$PROJECT_DIR/Packages/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" \
  "$SCRATCH_DIR/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"; do
  if [[ -d "$candidate" ]]; then
    SPARKLE_FRAMEWORK="$candidate"
    break
  fi
done

if [[ -z "$SPARKLE_FRAMEWORK" ]]; then
  SPARKLE_FRAMEWORK="$(find "$SCRATCH_DIR" -maxdepth 6 -type d -name "Sparkle.framework" 2>/dev/null | head -n 1 || true)"
fi

if [[ -n "$SPARKLE_FRAMEWORK" && -d "$SPARKLE_FRAMEWORK" ]]; then
  echo "Embedding Sparkle.framework from $SPARKLE_FRAMEWORK..."
  ditto "$SPARKLE_FRAMEWORK" "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework"
  if ! otool -l "$APP_BUNDLE/Contents/MacOS/$APP_NAME" | grep -q "@executable_path/../Frameworks"; then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
  fi
else
  echo "Warning: Sparkle.framework not found in build outputs." >&2
fi

cat > "$APP_BUNDLE/Contents/Info.plist" << EOF_PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>Glider</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.suryansh.glider</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Glider</string>
    <key>CFBundleDisplayName</key>
    <string>Glider</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>10</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Glider uses your microphone for free, on-device speech recognition via Apple SpeechAnalyzer.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>Glider uses Apple's on-device Speech framework to transcribe commands locally and fire instant reflexes.</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>Glider optionally captures a downscaled screenshot as a fallback only when Accessibility does not expose an on-screen element.</string>
    <key>SUFeedURL</key>
    <string>${SU_FEED_URL}</string>
    <key>SUPublicEDKey</key>
    <string>${SU_PUBLIC_ED_KEY}</string>
    <key>SUEnableAutomaticChecks</key>
    <true/>
</dict>
</plist>
EOF_PLIST

plutil -lint "$APP_BUNDLE/Contents/Info.plist"
xattr -cr "$APP_BUNDLE" 2>/dev/null || true

# Resolve a stable code-signing identity so macOS TCC permissions persist across rebuilds:
# 1. Explicit GLIDER_SIGN_IDENTITY env override
# 2. Existing Apple Development / Developer ID Application identity in Keychain
# 3. Dedicated local "GliderDev" self-signed code-signing identity (auto-created if missing)
# 4. Ad-hoc fallback ("-") only if Keychain import is blocked
SIGN_IDENTITY="${GLIDER_SIGN_IDENTITY:-}"

if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development|Developer ID Application/{print $2; exit}' || true)"
fi

if [[ -z "$SIGN_IDENTITY" ]]; then
  if security find-certificate -c "GliderDev" "$HOME/Library/Keychains/login.keychain-db" >/dev/null 2>&1 \
     || security find-identity -p codesigning 2>/dev/null | grep -q '"GliderDev"'; then
    SIGN_IDENTITY="GliderDev"
  else
    if bash "$PROJECT_DIR/Scripts/setup-signing.sh" "GliderDev" 2>/dev/null; then
      SIGN_IDENTITY="GliderDev"
    fi
  fi
fi

sign_bundle() {
  local identity="$1"
  if [[ -d "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework" ]]; then
    local fw="$APP_BUNDLE/Contents/Frameworks/Sparkle.framework/Versions/B"
    for nested in \
      "$fw/XPCServices/Installer.xpc" \
      "$fw/XPCServices/Downloader.xpc" \
      "$fw/Autoupdate" \
      "$fw/Updater.app"; do
      if [[ -e "$nested" ]]; then
        codesign --force --sign "$identity" "$nested"
      fi
    done
    codesign --force --sign "$identity" "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework"
  fi
  codesign --force --sign "$identity" --identifier "$BUNDLE_ID" "$APP_BUNDLE"
}

if [[ -n "$SIGN_IDENTITY" ]]; then
  echo "Signing ${APP_NAME}.app with stable identity: ${SIGN_IDENTITY}..."
  if ! sign_bundle "$SIGN_IDENTITY" 2>/dev/null; then
    echo "Warning: Signing with '${SIGN_IDENTITY}' failed (Keychain may be locked); falling back to ad-hoc." >&2
    SIGN_IDENTITY="-"
    sign_bundle "-"
  fi
else
  echo "Warning: No stable certificate available; falling back to ad-hoc signing." >&2
  SIGN_IDENTITY="-"
  sign_bundle "-"
fi

codesign --verify --deep --strict "$APP_BUNDLE"
echo "--- Code Signing Verification ---"
codesign -dv --verbose=2 "$APP_BUNDLE" 2>&1 | grep -E 'Identifier=|Authority=|Signature=|TeamIdentifier=' || true
codesign -dr - "$APP_BUNDLE" 2>&1 || true
echo "Bundled, signed (${SIGN_IDENTITY}) & verified: $APP_BUNDLE"
