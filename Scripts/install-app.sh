#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_CONFIG="${1:-release}"
SOURCE_APP="$PROJECT_DIR/build/Glider.app"
DEST_APP="/Applications/Glider.app"

echo "=== Building Glider (${BUILD_CONFIG}) ==="
bash "$PROJECT_DIR/Scripts/build-app.sh" "$BUILD_CONFIG"

if [[ ! -d "$SOURCE_APP" ]]; then
  echo "Error: expected built bundle at $SOURCE_APP" >&2
  exit 1
fi

echo "=== Installing to ${DEST_APP} ==="
# Quit running Glider cleanly if active so binary replacement is atomic
if pgrep -x "Glider" >/dev/null 2>&1; then
  echo "Stopping running Glider instance..."
  osascript -e 'tell application id "com.suryansh.glider" to quit' 2>/dev/null || true
  sleep 1
  pkill -x "Glider" 2>/dev/null || true
fi

rm -rf "$DEST_APP"
ditto "$SOURCE_APP" "$DEST_APP"
xattr -cr "$DEST_APP" 2>/dev/null || true

echo "=== Verifying Signature & Bundle ID ==="
codesign --verify --deep --strict "$DEST_APP"
codesign -dv "$DEST_APP" 2>&1 | grep -E 'Identifier=|Authority=|Signature=' || true

echo "=== Refreshing LaunchServices & Spotlight ==="
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "$LSREGISTER" ]]; then
  "$LSREGISTER" -f "$DEST_APP" || true
fi
mdimport "$DEST_APP" 2>/dev/null || true

echo "Installed and registered: $DEST_APP"
