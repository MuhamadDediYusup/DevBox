#!/bin/zsh
# Switches and removes versions with the installed mise, on stand-in Node builds in a
# temporary home. Your own mise config and tools are never read or changed.
set -eu
cd "${0:A:h:h}"
mise=$(command -v mise || true)
[[ -n "$mise" ]] || { echo "SKIP mise: not installed"; exit 0; }
swift build --product devboxctl
ctl="$PWD/.build/debug/devboxctl"

real_config="${MISE_CONFIG_DIR:-$HOME/.config/mise}/config.toml"
fingerprint() { [[ -f "$real_config" ]] && stat -f '%m %z' "$real_config" || echo none }
before=$(fingerprint)

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
# DevBox runs mise from the home folder it derives from DEVBOX_HOME. Any other layout
# falls back to the real home, where mise would also load the real config.
export HOME="$scratch/home"
export DEVBOX_HOME="$HOME/Library/Application Support/DevBox"
export MISE_DATA_DIR="$scratch/data" MISE_CONFIG_DIR="$scratch/config"
export MISE_CACHE_DIR="$scratch/cache" MISE_STATE_DIR="$scratch/state"
mkdir -p "$DEVBOX_HOME" "$MISE_CONFIG_DIR"
for version in 22.20.0 24.24.0; do
  mkdir -p "$MISE_DATA_DIR/installs/node/$version/bin"
  printf '#!/bin/sh\n' > "$MISE_DATA_DIR/installs/node/$version/bin/node"
  chmod +x "$MISE_DATA_DIR/installs/node/$version/bin/node"
done
config="$MISE_CONFIG_DIR/config.toml"
printf '[tools]\nnode = { version = "22.20.0", postinstall = "echo ready" }\n' > "$config"

fail() { echo "FAIL $1"; exit 1; }
[[ "$(cd "$HOME" && "$mise" config ls 2>/dev/null)" != *"$real_config"* ]] || fail "the real mise config is visible"
"$ctl" runtime list | grep -q 'mise:node.*22\.20\.0\*' || fail "the default is listed"
! "$ctl" runtime remove node 22.20.0 || fail "the default was removed while another version exists"
"$ctl" runtime use node 24.24.0
grep -q 'version = "24.24.0", postinstall = "echo ready"' "$config" || fail "switching lost the tool's options"
"$ctl" runtime remove node 22.20.0
[[ ! -e "$MISE_DATA_DIR/installs/node/22.20.0" ]] || fail "the removed version is still on disk"
"$ctl" runtime remove node 24.24.0
! grep -q node "$config" || fail "the last version is still in the config"
[[ "$(fingerprint)" == "$before" ]] || fail "the real mise config was touched"
echo "PASS mise"
