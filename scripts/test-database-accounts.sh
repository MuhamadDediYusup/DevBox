#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

scratch=$(mktemp -d "${TMPDIR:-/tmp}/devbox-database-accounts.XXXXXX")
trap 'rm -rf "$scratch"' EXIT

swiftc -target "$(uname -m)-apple-macosx13.0" -package-name DevBox -module-name DevBoxCore \
  -enable-testing -emit-module -emit-library -emit-module-path "$scratch/DevBoxCore.swiftmodule" \
  -o "$scratch/libDevBoxCore.dylib" Sources/DevBoxCore/*.swift Sources/DevBoxCore/Web/*.swift
swiftc -target "$(uname -m)-apple-macosx13.0" -I "$scratch" -L "$scratch" -lDevBoxCore \
  -Xlinker -rpath -Xlinker "$scratch" scripts/database-accounts/main.swift -o "$scratch/account-tests"

DEVBOX_REAL_HOME="$HOME" DEVBOX_HOME="$scratch/home/Library/Application Support/DevBox" \
  python3 scripts/database-accounts/check.py "$scratch/account-tests"
