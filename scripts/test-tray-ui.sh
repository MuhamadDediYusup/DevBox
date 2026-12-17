#!/bin/bash
# Compile the real AppKit tray with isolated in-memory services and test its UI.
set -euo pipefail
cd "$(dirname "$0")/.."

scratch=$(mktemp -d "${TMPDIR:-/tmp}/devbox-tray-ui.XXXXXX")
trap 'rm -rf "$scratch"' EXIT

resource_bundle="$scratch/DevBoxTrayTests.bundle"
mkdir -p "$resource_bundle/Contents/Resources"
cat > "$resource_bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>dev.muhamad.DevBoxTrayTests</string>
  <key>CFBundlePackageType</key><string>BNDL</string>
</dict></plist>
PLIST
cp Sources/DevBoxApp/Resources/{logo,mysql,postgresql,redis,nginx}.svg "$resource_bundle/Contents/Resources/"

swiftc -package-name DevBox -module-name DevBoxCore -enable-testing -emit-module -emit-library \
  -emit-module-path "$scratch/DevBoxCore.swiftmodule" -o "$scratch/libDevBoxCore.dylib" \
  Sources/DevBoxCore/*.swift Sources/DevBoxCore/Web/*.swift

swiftc -I "$scratch" -L "$scratch" -lDevBoxCore -Xlinker -rpath -Xlinker "$scratch" \
  scripts/tray-ui/main.swift Sources/DevBoxApp/DesignSystem.swift Sources/DevBoxApp/TrayPopover.swift \
  -o "$scratch/tray-ui-tests"

DEVBOX_HOME="$scratch/runtime" \
DEVBOX_TRAY_TEST_BUNDLE="$resource_bundle" \
DEVBOX_TRAY_TEST_ROOT="$scratch" \
  "$scratch/tray-ui-tests"
