#!/bin/zsh
# Package build/DevBox.app into build/DevBox.dmg (drag-to-Applications layout).
# Uses only hdiutil. The app is ad-hoc signed, not notarized.
set -e
cd "$(dirname "$0")/.."
APP=build/DevBox.app
DMG=build/DevBox.dmg
[[ -d "$APP" ]] || ./build-app.sh
STAGE=$(mktemp -d /tmp/devbox-dmg.XXXXXX)
trap 'rm -rf "$STAGE"' EXIT
cp -R "$APP" "$STAGE/DevBox.app"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -volname DevBox -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
echo "Built $DMG"
