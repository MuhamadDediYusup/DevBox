# DevBox

**Local databases, local sites and HTTPS for macOS, in one menu bar app.**

DevBox runs MySQL, MariaDB, PostgreSQL and Redis next to nginx, dnsmasq and
PHP-FPM: one window, one menu bar icon, one CLI.

![Platform](https://img.shields.io/badge/platform-macOS%2013%2B-lightgrey)
![Swift](https://img.shields.io/badge/swift-5.9-orange)
![License](https://img.shields.io/badge/license-MIT-blue)

![Sites page](docs/screenshots/sites-dark.png)

![Databases page](docs/screenshots/databases-dark.png)

![Add a service](docs/screenshots/add-service-dark.png)

![Runtimes](docs/screenshots/runtimes-dark.png)

## Features

- **One window for everything** - databases, sites and services, mirrored in the
  menu bar panel.
- **Real hostnames, real HTTPS** - every folder under a parked path answers on
  `name.test` over HTTP and HTTPS, with a certificate your Mac already trusts.
- **One click to add a service** - databases, PHP, Node.js, Composer, Mailpit,
  Meilisearch and Memcached. DevBox downloads it, configures it and starts it;
  a database also gets a free port.
- **Every version in one place** - the Runtimes page lists what mise, Homebrew,
  DevBox, nvm, fnm, asdf, pyenv and others installed. Install, switch, update and
  remove versions of Node.js, PHP, Python, Go, Bun and database engines.
- **Updates on one click** - an Update button appears next to a runtime or service
  with a newer version. DevBox looks at most once a day, only while you have the page open.
- **Adopts what is already installed** - engines and services found on the
  machine appear next to the ones DevBox creates itself.
- **Low overhead** - `posix_spawn` instead of `Process`, `libproc` instead of
  `ps`, no service polling, no timers while idle. MySQL runs without the
  performance schema and Redis with `hz 1`, so idle servers stay small.
- **No shell anywhere**, and the privileged helper authenticates its clients by
  uid.

## Requirements

- macOS 13 or newer
- Swift 5.9 or newer (Command Line Tools are enough, Xcode is not required)
- For the web stack: `brew install nginx dnsmasq`
- For public tunnels: `brew install cloudflared`

## Install

```sh
./build-app.sh
open build/DevBox.app
sudo "build/DevBox.app/Contents/MacOS/devboxd" --install
```

The app runs as your user. The helper exists because macOS refuses ports 80, 443
and 53 to a normal user; `devboxd --uninstall` removes it. Databases work without
the helper, the web stack needs it.

```sh
./scripts/make-dmg.sh   # build/DevBox.dmg, ad-hoc signed, not notarized
```

## Quick start

```sh
./build-app.sh
.build/release/devboxctl service start-all
```

1. **Sites -> Add Site... -> Park Folder** and pick your projects directory. Every
   immediate subdirectory becomes a `<name>.test` site.
2. **Services -> Add Service**, then install PHP (or `devboxctl service add php`).
3. Open `http://my-app.test`. No port, no hosts file, no per-project setup.

The default PHP version, ports and per-site pins live in **Services -> Web
Settings**.

## CLI

Shipped in the bundle; during development it is `.build/release/devboxctl`.

```sh
devboxctl list | inventory | engines | install-engine <kind>/<version>
devboxctl create <name> <redis|mysql|mariadb|postgresql> [port] [version]
devboxctl start|stop|restart <name> | url <name> | delete <name>

devboxctl serve start|stop|restart|reload|status
devboxctl serve ports <http> <https> | logs [nginx|dnsmasq|php|daemon]
devboxctl site list | park [path] | unpark <path> | link [name] [path]
devboxctl site unlink <name> | secure <name> [on|off] | alias <site> <alias>
devboxctl proxy add <name> <port>        # <name>.<tld> -> 127.0.0.1:<port>
devboxctl share <site-or-proxy>          # temporary public URL
devboxctl php list | use <v> | pin <site> <v|none> | status <v> | install <v>
devboxctl nginx list | use <build> | update | config [--edit]
devboxctl node list | install <v> | use <v> | pin <site> <v|none>
devboxctl runtime list | versions <id> | install|use|remove <id> <version> | update <id> | outdated
devboxctl service list | add <id> [version] | start|stop|remove <id>
devboxctl service start-all|stop-all | doctor [--full] | tld [<tld>]
```

Sites with a `dev` or `start` script in `package.json` (Next.js, Vite, Node) can
be started from the Sites list; DevBox passes `PORT` and a loopback host to the
script. For servers you run yourself, `proxy add` routes a hostname to a local
port.

## Public tunnels

**Public Tunnel** in the menu bar panel: pick a site or proxy, then Start, Stop or
Copy URL. One tunnel at a time; it stops when the app exits. Copy URL stays
disabled until the public link responds, with a two-minute deadline after which
the link appears with a warning. `devboxctl share <site>` does the same from the
terminal.

Quick Tunnels change URL on restart, have no uptime guarantee and do not support
SSE. Applications that redirect to their `.test` hostname need configuration to
work remotely. See
[Cloudflare Quick Tunnels](https://developers.cloudflare.com/tunnel/get-started/quick-tunnels/).

## How it works

| Process | Runs as | Job |
| --- | --- | --- |
| `DevBox.app` | you | UI, config generation, php-fpm lifecycle |
| `devboxd` | root (LaunchDaemon) | nginx on :80/:443, dnsmasq on :53 |

- The app writes configuration and talks to the helper over a unix socket. Every
  connection is checked with `getpeereid`, so only the DevBox user's uid (or
  root) is accepted, and the socket is not reachable from the network.
- nginx and dnsmasq bind loopback only; dnsmasq runs with `no-resolv`,
  `no-hosts` and loopback-only, so it is not an open resolver.
- Nothing goes through a shell: every subprocess is spawned with `posix_spawn`.
- No stored credentials. Database account changes use the admin login for that one
  operation and pipe the new password over a socketpair.
- Caveat: a server whose `pg_hba.conf` uses a password method keeps requiring
  that password, and one set to `trust` keeps accepting passwordless
  connections. DevBox does not rewrite authentication configuration.

## Data locations

- Instances: `~/Library/Application Support/DevBox/instances.json`
- Runtime, config, CA, certificates and logs:
  `~/Library/Application Support/DevBox` (override with `DEVBOX_HOME`)
- Mailpit, Meilisearch and Memcached data and logs:
  `~/Library/Application Support/DevBox/services/<id>`
- Downloaded engines: `/Users/Shared/DBngin/<kind>/<version>`

## Known limits

- PHP, Node and nginx builds are installed through Homebrew and nodejs.org;
  nothing is bundled.
- Database major versions are not migrated automatically. Create a separate
  instance and data directory instead.
- MySQL instances start with `performance_schema` off, which also overrides a
  `my.cnf` that turns it on.
- The app is ad-hoc signed, not notarized, so Gatekeeper asks for confirmation on
  first launch on another Mac.

## Development

```sh
./scripts/check.sh                      # core suite in an isolated temp runtime
./scripts/test-tray-ui.sh               # AppKit layout and interaction checks
./scripts/test-database-accounts-ui.sh
./scripts/test-palette.sh
./scripts/test-tunnel-nginx.sh
./scripts/test-tunnel-readiness.sh
./scripts/test-database-accounts.sh     # real servers on ephemeral ports
./scripts/test-screenshots.sh           # regenerate the images above
```

None of these stop a running service. The optional tests use temporary
configuration, fresh data directories and ephemeral ports.

## Contributing

Bug reports and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md)
for the build and test loop.

## License

[MIT](LICENSE) (c) 2026
