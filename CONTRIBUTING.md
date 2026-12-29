# Contributing to DevBox

Thanks for taking the time to help. This is a small, dependency-free Swift project,
so a fix usually touches one or two files.

## Ground rules

- DevBox has no package dependencies and builds with the Command Line Tools only.
  Prefer a little local code over a new dependency.
- The UI is AppKit written in code (no storyboards, no SwiftUI macros), because the
  Command Line Tools lack the SwiftUI macro plugin.
- A change that touches services must never start, stop or reconfigure the
  contributor's real databases, sites or privileged helper. Use the isolated scripts
  under `scripts/` — they run against temporary `DEVBOX_HOME` roots.
- Every subprocess goes through `posix_spawn` with an argument vector. Do not
  introduce shell string interpolation.

## Build and test

```sh
swift build
./scripts/check.sh          # core test suite, isolated temp runtime
./build-app.sh              # release bundle at build/DevBox.app
```

Optional checks, each isolated from your real setup:

```sh
./scripts/test-tray-ui.sh               # AppKit menu bar panel
./scripts/test-database-accounts-ui.sh  # account sheet and database row menu
./scripts/test-palette.sh               # colour resolution and rasterization
./scripts/test-screenshots.sh           # regenerates docs/screenshots/*.png
./scripts/test-tunnel-nginx.sh          # needs nginx
./scripts/test-tunnel-readiness.sh
./scripts/test-database-accounts.sh     # needs real PostgreSQL/MySQL binaries
python3 scripts/test-daemon.py          # daemon socket protocol
python3 scripts/test-node-install.py
./scripts/test-local-services.sh        # part of check.sh; skipped if a port is busy
```

Run `./scripts/check.sh` before opening a pull request. If you changed anything users
can see, run the matching UI script and say what you observed.

## Screenshots

`docs/screenshots/` is generated, not hand-edited:

```sh
./scripts/test-screenshots.sh
```

The script renders the real window, pages, account sheet and menu bar panel with
in-memory fixtures, asserts each capture contains content, and writes the PNGs the
README references. It never reads your databases or sites. If you change the layout,
regenerate the images and include them in the same commit. Keep fixture data neutral
— no real usernames, hostnames or project names.

## Adding a service

Anything that is one Homebrew formula and one loopback process is a single entry in
`LocalServices.all` (`Sources/DevBoxCore/LocalServices.swift`). The Add Service sheet,
Services page, menu bar panel, startup settings and `devboxctl service` all read that
list. Bind to `127.0.0.1` and pass the `marker` path as its own argument: DevBox uses it
to recognise the process it started. Other kinds of installs go in
`ServiceCatalog.swift`.

## Adding a runtime

`RuntimeManager.inventory()` builds the Runtimes page and `devboxctl runtime`. A tool
that mise can install only needs its key in `RuntimeManager.offers()` and a display name
in `names`. Change another version manager only through its own command, never by editing
its files, and keep `inventory()` free of network calls: it runs each time the page opens.

## Announcing updates

`UpdateChecker.check()` is the only code that looks for new versions online. It stores its
answers in `updates.json`; pages compare those with what is installed and must not start a
check of their own. Do not schedule it: `UpdateMonitor` asks at most once a day, when a page
that shows updates opens. A new source needs a `Question` with an address and a parser.
An engine is only offered an update that keeps its data readable (`isUpdatableEngine`).

## Code conventions

- Match the surrounding file: naming, comment density, and the existing helper types
  in `DesignSystem.swift`.
- Comments explain *why* a constraint exists (a platform quirk, a measured
  workaround), not what the next line does.
- New behaviour needs a check in the same change: `scripts/check.sh` for core logic,
  an AppKit script under `scripts/` for UI.
- Keep the release build free of `@testable import`; it belongs to the test target
  only.
- Public API in `DevBoxCore` stays small. UI code should not duplicate discovery,
  liveness or validation logic that core already owns.

## Reporting a bug

Include:

- macOS version and the DevBox commit you run (`git rev-parse --short HEAD`),
- what you expected and what happened,
- `devboxctl doctor --full` output for anything web-serving related,
- `devboxctl serve logs nginx` (and `php`) around the failure, if applicable.

Strip credentials, project paths and anything else private before pasting.

## Security

Do not file a public issue for a privilege or authentication problem — the helper
runs as root. Report it privately to the maintainer listed on the repository profile,
with a description and, if you have one, a minimal reproduction. Known boundary:
user-writable daemon binaries mean a process running as the DevBox user can
potentially reach root; that redesign is open work, not a surprise finding.

## Pull requests

1. One logical change per pull request, with a short description of the cause.
2. `./scripts/check.sh` green, plus the relevant optional script.
3. No unrelated reformatting inside a behaviour change.
4. If the change is user-visible, add a line where users look for it: the README
   section it belongs to, or the CLI help text.
