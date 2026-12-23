#!/bin/bash
# Build RealTimeNote.app and package distributable DMG, ZIP, and SHA256SUMS.txt.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"

VERSION="${1:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/Resources/Info.plist")}"
DIST_DIR="$ROOT/build/release-v${VERSION}"
DMG_STAGING="$DIST_DIR/dmg-root"
DMG_PATH="$DIST_DIR/RealTimeNote-v${VERSION}-arm64.dmg"
ZIP_PATH="$DIST_DIR/RealTimeNote-v${VERSION}-arm64.zip"
CHECKSUM_PATH="$DIST_DIR/SHA256SUMS.txt"

bash "$ROOT/scripts/build_app.sh"

rm -rf "$DIST_DIR"
mkdir -p "$DMG_STAGING"

# Create ZIP preserving macOS resource forks & code signature
ditto -c -k --sequesterRsrc --keepParent "$ROOT/build/RealTimeNote.app" "$ZIP_PATH"

# Create drag-to-Applications DMG
cp -R "$ROOT/build/RealTimeNote.app" "$DMG_STAGING/"
ln -s /Applications "$DMG_STAGING/Applications"
hdiutil create \
  -volname "RealTimeNote v${VERSION}" \
  -srcfolder "$DMG_STAGING" \
  -ov -format UDZO \
  "$DMG_PATH" >/dev/null
rm -rf "$DMG_STAGING"

# Generate SHA256 checksums
(cd "$DIST_DIR" && shasum -a 256 "$(basename "$DMG_PATH")" "$(basename "$ZIP_PATH")" > "$CHECKSUM_PATH")

echo "Packaged release artifacts in: $DIST_DIR"
ls -lh "$DMG_PATH" "$ZIP_PATH" "$CHECKSUM_PATH"
cat "$CHECKSUM_PATH"
