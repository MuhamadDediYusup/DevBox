#!/bin/bash
# Compile the real palette and check it against the reference colors.
set -euo pipefail
cd "$(dirname "$0")/.."

scratch=$(mktemp -d "${TMPDIR:-/tmp}/devbox-palette.XXXXXX")
trap 'rm -rf "$scratch"' EXIT

bundle="$scratch/DevBoxPaletteTests.bundle"
mkdir -p "$bundle/Contents/Resources"
cat > "$bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>dev.muhamad.DevBoxPaletteTests</string>
  <key>CFBundlePackageType</key><string>BNDL</string>
</dict></plist>
PLIST
cp Sources/DevBoxApp/Resources/{logo,mysql,postgresql,redis,nginx}.svg "$bundle/Contents/Resources/"

swiftc -target "$(uname -m)-apple-macosx13.0" -package-name DevBox -module-name DevBoxCore \
  -enable-testing -emit-module -emit-library -emit-module-path "$scratch/DevBoxCore.swiftmodule" \
  -o "$scratch/libDevBoxCore.dylib" Sources/DevBoxCore/*.swift Sources/DevBoxCore/Web/*.swift

swiftc -target "$(uname -m)-apple-macosx13.0" -package-name DevBox -I "$scratch" -L "$scratch" \
  -lDevBoxCore -Xlinker -rpath -Xlinker "$scratch" scripts/palette-probe/main.swift \
  Sources/DevBoxApp/DesignSystem.swift -o "$scratch/palette-tests"

DEVBOX_PALETTE_TEST_BUNDLE="$bundle" "$scratch/palette-tests"
