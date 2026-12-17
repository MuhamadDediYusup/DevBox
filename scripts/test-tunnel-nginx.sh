#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

scratch=$(mktemp -d "${TMPDIR:-/tmp}/devbox-tunnel-nginx.XXXXXX")
trap 'rm -rf "$scratch"' EXIT

swiftc -package-name DevBox -module-name DevBoxCore -enable-testing -emit-module -emit-library \
  -emit-module-path "$scratch/DevBoxCore.swiftmodule" -o "$scratch/libDevBoxCore.dylib" \
  Sources/DevBoxCore/*.swift Sources/DevBoxCore/Web/*.swift

swiftc -I "$scratch" -L "$scratch" -lDevBoxCore -Xlinker -rpath -Xlinker "$scratch" \
  scripts/tunnel-nginx/main.swift -o "$scratch/tunnel-nginx-config"

DEVBOX_HOME="$scratch/home/Library/Application Support/DevBox" \
  python3 scripts/tunnel-nginx/check.py "$scratch/tunnel-nginx-config"
