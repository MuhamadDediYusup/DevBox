#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

scratch=$(mktemp -d "${TMPDIR:-/tmp}/devbox-tunnel-readiness.XXXXXX")
trap 'rm -rf "$scratch"' EXIT

bundle="$scratch/DevBoxTests.bundle"
mkdir -p "$bundle/Contents/Resources"
printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' \
  '<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>dev.devbox.tunnel-tests</string>' \
  '<key>CFBundlePackageType</key><string>BNDL</string></dict></plist>' > "$bundle/Contents/Info.plist"
cp Sources/DevBoxApp/Resources/{logo,mysql,postgresql,redis,nginx}.svg "$bundle/Contents/Resources/"

swiftc -target "$(uname -m)-apple-macosx13.0" -package-name DevBox -module-name DevBoxCore -enable-testing -emit-module -emit-library \
  -emit-module-path "$scratch/DevBoxCore.swiftmodule" -o "$scratch/libDevBoxCore.dylib" \
  Sources/DevBoxCore/*.swift Sources/DevBoxCore/Web/*.swift

swiftc -target "$(uname -m)-apple-macosx13.0" -package-name DevBox -I "$scratch" -L "$scratch" -lDevBoxCore -Xlinker -rpath -Xlinker "$scratch" \
  scripts/tunnel-readiness/main.swift Sources/DevBoxApp/DevBoxApp.swift Sources/DevBoxApp/WebTabs.swift \
  Sources/DevBoxApp/StartupSettings.swift Sources/DevBoxApp/MainWindow.swift Sources/DevBoxApp/AddInstanceSheet.swift Sources/DevBoxApp/AddServiceSheet.swift Sources/DevBoxApp/RuntimesTab.swift \
  Sources/DevBoxApp/DatabaseAccountSheet.swift \
  Sources/DevBoxApp/ProjectDetailWindow.swift Sources/DevBoxApp/DesignSystem.swift \
  Sources/DevBoxApp/SetupAssistant.swift Sources/DevBoxApp/QuickTunnelController.swift \
  Sources/DevBoxApp/WebStateMonitor.swift Sources/DevBoxApp/TrayPopover.swift \
  -o "$scratch/tunnel-readiness-tests"

DEVBOX_HOME="$scratch/home/Library/Application Support/DevBox" \
DEVBOX_TEST_BUNDLE="$bundle" DEVBOX_TEST_ROOT="$scratch" "$scratch/tunnel-readiness-tests"
