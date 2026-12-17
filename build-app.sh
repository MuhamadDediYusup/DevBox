#!/bin/zsh
# Build DevBox.app bundle (unsigned — for local dev only).
set -e
cd "$(dirname "$0")"
# SwiftPM (6.4) only materializes one --product when several are requested in
# one invocation, silently skipping the rest — so build them one at a time.
swift build -c release --product DevBoxApp
swift build -c release --product devboxctl
swift build -c release --product devboxd
APP=${DEVBOX_APP_OUTPUT:-build/DevBox.app}
PARENT=${APP:h}
NAME=${APP:t}
STAGING="$PARENT/.${NAME}.staging.$$"
BACKUP="$PARENT/.${NAME}.backup.$$"
mkdir -p "$PARENT"
cleanup() {
  if [[ -e "$BACKUP" ]]; then
    if [[ ! -e "$APP" ]]; then
      mv "$BACKUP" "$APP"
    else
      rm -rf "$BACKUP"
    fi
  fi
  rm -rf "$STAGING"
}
trap cleanup EXIT
rm -rf "$STAGING"
mkdir -p "$STAGING/Contents/MacOS"
cp .build/release/DevBoxApp "$STAGING/Contents/MacOS/DevBox"
cp .build/release/devboxctl "$STAGING/Contents/MacOS/devboxctl"
cp .build/release/devboxd "$STAGING/Contents/MacOS/devboxd"
# Bundle.module resolves to Contents/Resources/<Package>_<Target>.bundle; without
# it DevBoxApp aborts at launch ("unable to find bundle"). AppIcon.icns sits next
# to it as the Finder/Dock bundle icon (CFBundleIconFile below).
mkdir -p "$STAGING/Contents/Resources"
cp -R .build/release/DevBox_DevBoxApp.bundle "$STAGING/Contents/Resources/"
cp .build/release/DevBox_DevBoxApp.bundle/Contents/Resources/AppIcon.icns "$STAGING/Contents/Resources/AppIcon.icns"
cat > "$STAGING/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>DevBox</string>
  <key>CFBundleIdentifier</key><string>dev.muhamad.DevBox</string>
  <key>CFBundleExecutable</key><string>DevBox</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.2.0</string>
  <key>CFBundleVersion</key><string>5</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
EOF
# Use the bundle icon without Finder resource forks, which invalidate code signing.
# ServiceManagement login registration requires a signed app bundle. Ad hoc
# signing supports local builds; distribution still needs a Developer ID.
xattr -cr "$STAGING"
codesign --force --deep --sign - "$STAGING"
if [[ -e "$APP" ]]; then mv "$APP" "$BACKUP"; fi
mv "$STAGING" "$APP"
rm -rf "$BACKUP"
trap - EXIT
echo "Built $APP"
echo
echo "Open the app: it installs its helper on first launch (password prompt)."
echo "Package: scripts/make-dmg.sh"
