#!/bin/zsh
# Reproducible, isolated regression checks. No installed service is changed.
set -eu
cd "${0:A:h:h}"
swift run DevBoxTests
socket_build=.build/socket-tests
swift build --scratch-path "$socket_build" -Xswiftc -DDEVBOX_SOCKET_TESTS --product devboxd
scripts/test-daemon.py "$socket_build/debug/devboxd"
swift build --scratch-path "$socket_build" -Xswiftc -DDEVBOX_SOCKET_TESTS --product devboxctl
python3 scripts/test-socket-client.py "$socket_build/debug/devboxctl"
scripts/test-local-services.sh
scripts/test-mise.sh
if [[ "${DEVBOX_TEST_NODE_DOWNLOAD:-0}" == 1 ]]; then
  swift build --product devboxctl
  scripts/test-node-install.py .build/debug/devboxctl
fi
