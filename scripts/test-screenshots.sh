#!/bin/bash
# Renders the real AppKit window, pages, sheet and menu-bar popover with
# in-memory fixtures, asserts they render content, and writes the PNGs used by
# README.md into docs/screenshots/.
set -euo pipefail
cd "$(dirname "$0")/.."

scratch=$(mktemp -d "${TMPDIR:-/tmp}/devbox-screenshots.XXXXXX")
trap 'rm -rf "$scratch"' EXIT

resource_bundle="$scratch/DevBoxScreenshotTests.bundle"
mkdir -p "$resource_bundle/Contents/Resources"
printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' \
  '<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>dev.devbox.screenshot-tests</string>' \
  '<key>CFBundlePackageType</key><string>BNDL</string></dict></plist>' > "$resource_bundle/Contents/Info.plist"
cp Sources/DevBoxApp/Resources/{logo,mysql,postgresql,redis,nginx}.svg "$resource_bundle/Contents/Resources/"

target="$(uname -m)-apple-macosx13.0"
swiftc -target "$target" -package-name DevBox -module-name DevBoxCore -enable-testing \
  -emit-module -emit-library -emit-module-path "$scratch/DevBoxCore.swiftmodule" \
  -o "$scratch/libDevBoxCore.dylib" Sources/DevBoxCore/*.swift Sources/DevBoxCore/Web/*.swift

swiftc -target "$target" -package-name DevBox -I "$scratch" -L "$scratch" \
  -lDevBoxCore -Xlinker -rpath -Xlinker "$scratch" scripts/screenshots/main.swift \
  Sources/DevBoxApp/MainWindow.swift Sources/DevBoxApp/WebTabs.swift \
  Sources/DevBoxApp/DesignSystem.swift Sources/DevBoxApp/TrayPopover.swift \
  Sources/DevBoxApp/AddInstanceSheet.swift Sources/DevBoxApp/AddServiceSheet.swift Sources/DevBoxApp/RuntimesTab.swift Sources/DevBoxApp/DatabaseAccountSheet.swift \
  Sources/DevBoxApp/ProjectDetailWindow.swift Sources/DevBoxApp/QuickTunnelController.swift \
  -o "$scratch/screenshot-tests"

# An isolated DEVBOX_HOME keeps WebSettings/Store reads away from the real app.
DEVBOX_HOME="$scratch/home" \
DEVBOX_SCREENSHOT_BUNDLE="$resource_bundle" \
DEVBOX_SCREENSHOT_BIN="$scratch/bin" \
DEVBOX_SCREENSHOT_DIR="${DEVBOX_SCREENSHOT_DIR:-docs/screenshots}" \
  "$scratch/screenshot-tests"
