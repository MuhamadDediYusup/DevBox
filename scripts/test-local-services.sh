#!/bin/bash
# Drives `devboxctl service` against stand-in binaries in a temporary Homebrew
# prefix and DEVBOX_HOME: add, detect, restart, port conflict, stop.
set -euo pipefail
cd "$(dirname "$0")/.."

for port in 8025 1025 7700 11211; do
  if nc -z 127.0.0.1 "$port" 2>/dev/null; then
    echo "SKIP local services: port $port is in use on this Mac"
    exit 0
  fi
done

swift build --product devboxctl
ctl="$(swift build --show-bin-path)/devboxctl"
scratch=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/devbox-local-services.XXXXXX")" && pwd -P)
blocker=""
cleanup() {
  for id in mailpit meilisearch memcached; do
    DEVBOX_HOME="$scratch/home" HOMEBREW_PREFIX="$scratch/brew" "$ctl" service stop "$id" >/dev/null 2>&1 || true
  done
  [[ -n "$blocker" ]] && kill "$blocker" 2>/dev/null || true
  rm -rf "$scratch"
}
trap cleanup EXIT

# Listens on every loopback address it is given, or on memcached's -p port.
cat > "$scratch/listener.c" <<'C'
#include <arpa/inet.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
static void serve(int port) {
  int fd = socket(AF_INET, SOCK_STREAM, 0), on = 1;
  setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
  struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
  if (bind(fd, (struct sockaddr *)&a, sizeof a) || listen(fd, 64)) exit(1);
}
int main(int argc, char **argv) {
  for (int i = 1; i < argc; i++) {
    if (!strncmp(argv[i], "127.0.0.1:", 10)) serve(atoi(argv[i] + 10));
    if (!strcmp(argv[i], "-p") && i + 1 < argc) serve(atoi(argv[i + 1]));
  }
  for (;;) pause();
}
C
cc -o "$scratch/listener" "$scratch/listener.c"
mkdir -p "$scratch/brew/bin" "$scratch/home"
for name in mailpit meilisearch memcached; do
  mkdir -p "$scratch/brew/opt/$name/bin"
  cp "$scratch/listener" "$scratch/brew/opt/$name/bin/$name"
done

export DEVBOX_HOME="$scratch/home" HOMEBREW_PREFIX="$scratch/brew"
check() { if "${@:2}"; then echo "PASS: $1"; else echo "FAIL: $1"; exit 1; fi; }
refuses() { ! "$@" >/dev/null 2>&1; }
closed() { ! nc -z 127.0.0.1 "$1" 2>/dev/null; }

check "a service must be added before it can start" refuses "$ctl" service start mailpit
for id in mailpit meilisearch memcached; do
  check "$id is added and started" "$ctl" service add "$id"
done
check "Mailpit web port answers" nc -z 127.0.0.1 8025
check "Mailpit SMTP port answers" nc -z 127.0.0.1 1025
check "starting twice is harmless" "$ctl" service start mailpit
check "the catalog marks it installed" grep -q "mailpit.*\[installed\]" <("$ctl" service list)

# A stand-in brew: "upgrade" succeeds unless told to fail.
cat > "$scratch/brew/bin/brew" <<SH
#!/bin/sh
echo "\$HOMEBREW_NO_AUTOREMOVE \$*" >> "$scratch/brew-calls"
[ ! -e "$scratch/offline" ]
SH
chmod +x "$scratch/brew/bin/brew"
mailpit_pid() { pgrep -f "$scratch/brew/opt/mailpit/bin/mailpit"; }
before=$(mailpit_pid)
check "a running service is updated" "$ctl" service update mailpit
check "only that package is touched" grep -qx "1 upgrade --formula mailpit" "$scratch/brew-calls"
after=$(mailpit_pid)
check "and restarted on the new version" test "$before" != "$after"
check "it answers again" nc -z 127.0.0.1 8025
touch "$scratch/offline"
check "a failed update is reported" refuses "$ctl" service update mailpit
check "and leaves the service running" test "$(mailpit_pid)" = "$after"
rm "$scratch/offline"

"$scratch/brew/opt/memcached/bin/memcached" -p 4999 & blocker=$!
check "memcached stops" "$ctl" service stop memcached
check "memcached port is closed" closed 11211
check "a copy DevBox did not start is left alone" kill -0 "$blocker"
kill "$blocker"; wait "$blocker" 2>/dev/null || true

"$scratch/listener" -p 11211 & blocker=$!
# macOS checks a new binary on its first launch, which can take over a second.
for _ in {1..100}; do closed 11211 || break; sleep 0.1; done
check "a port used by another app is refused" refuses "$ctl" service start memcached
check "the other app keeps running" kill -0 "$blocker"
check "Mailpit stops" "$ctl" service stop mailpit
check "Mailpit ports are closed" closed 8025
check "a stopped service is updated" "$ctl" service update mailpit
check "and stays stopped" closed 8025
check "Meilisearch stops" "$ctl" service stop meilisearch
check "unknown services are refused" refuses "$ctl" service add "--force"
echo "PASS local services"
