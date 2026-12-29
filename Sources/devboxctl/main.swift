import Foundation
import DevBoxCore

let args = Array(CommandLine.arguments.dropFirst())
let instances = Store.load()

func find(_ name: String) -> ServiceInstance? { instances.first { $0.name == name } }

func usage() -> Never {
    print("""
    usage:
      devboxctl list
      devboxctl inventory
      devboxctl create <name> <redis|mysql|mariadb|postgresql> [port] [version]
      devboxctl start|stop|restart <name>
      devboxctl delete <name>
      devboxctl rename <name-or-id> <new-name>   change the display name (data stays put)
      devboxctl url <name>
      devboxctl install-engine <kind>/<version>
      devboxctl engines

    web server:
      devboxctl serve status|start|stop|restart|reload
      devboxctl serve ports <http> <https>    change the listening ports
      devboxctl serve logs [target] [-f]      tail nginx|dnsmasq|php|daemon logs
      devboxctl serve install-daemon          print the one-time install command
      devboxctl site list|park|unpark|link|unlink|secure
      devboxctl site vite <site>              print a vite.config server block (https, cors, hmr)
      devboxctl site alias <site> <alias>     extra domain for an existing site
      devboxctl site unalias <alias>
      devboxctl site isolate <site> [php]     serve at <site>-<php> with that version
      devboxctl proxy list|add <name> <port>|remove <name>
      devboxctl share <site-or-proxy>         share a site or local proxy with Cloudflare Quick Tunnel
      devboxctl php list|use|pin
      devboxctl php start|stop|restart <version>
      devboxctl php status <version>          live fpm telemetry (queue, workers, slow reqs)
      devboxctl php install <version>         install a missing version (Homebrew)
      devboxctl php update <version>          upgrade an installed brew version
      devboxctl php config <version> [--edit] print or open this version's php.ini
      devboxctl composer install|update       official composer.phar (verified SHA-256)
      devboxctl composer status               which composer the shim runs
      devboxctl nginx list                    nginx builds on this machine
      devboxctl nginx use <devbox|herd|brew|version>
      devboxctl nginx update                  install/upgrade via Homebrew, adopt if newer
      devboxctl nginx config [--edit]         open the user overrides file (never rewritten)
      devboxctl service list                  everything that can be added
      devboxctl service add <id> [version]    download, configure and start it
      devboxctl service start|stop|update|remove <id>  Mailpit, Meilisearch, Memcached or a Homebrew service
      devboxctl service start-all|stop-all    web stack + every database and service
      devboxctl doctor [--full]               validate the whole serving chain
      devboxctl which <site>                  resolve a site's PHP, docroot and URL
      devboxctl node list|install <version>|use <version>|pin <site> <version>
      devboxctl runtime list                  languages, tools and engines from mise, Homebrew and DevBox
      devboxctl runtime versions <id>         versions that can be installed
      devboxctl runtime install <id> <version> [--default]
      devboxctl runtime use <id> <version> | update <id> | remove <id> <version>
      devboxctl runtime outdated              look up newer versions
      devboxctl tld [<tld>]
      devboxctl migrate status|ca|certs|php|sites|all
    """)
    exit(1)
}

if args.isEmpty || args.first == "list" {
    ProcessSnapshot.refresh()
    let engines = SharedRoot.discover()
    print("Engines:")
    if engines.isEmpty { print("  (none)") }
    engines.forEach { print("  \($0.kind.rawValue) \($0.version)") }
    print("Instances:")
    if instances.isEmpty { print("  (none)") }
    instances.forEach {
        let state = $0.isRunning ? "RUNNING" : "stopped"
        let missing = $0.engineAvailable ? "" : " [engine missing]"
        print("  [\(state)] \($0.name) (\($0.engine.kind.rawValue) \($0.engine.version)) port \($0.port)\(missing)")
    }
    exit(0)
}

if args.first == "inventory" {
    print("SOURCES: devbox (native) · dbngin (imported) · brew (homebrew)\n")
    let all = DBInventory.all()
    if all.isEmpty { print("(no databases found)"); exit(0) }
    for db in all {
        let status = db.isRunning ? "● RUNNING" : "○ stopped"
        let source = db.source.rawValue.padding(toLength: 7, withPad: " ", startingAt: 0)
        let name = db.name.padding(toLength: 20, withPad: " ", startingAt: 0)
        let kind = db.kind.rawValue.padding(toLength: 10, withPad: " ", startingAt: 0)
        let version = db.version.padding(toLength: 12, withPad: " ", startingAt: 0)
        print("\(source) | \(status) | \(name) | \(kind) v\(version) | :\(db.port)")
    }
    exit(0)
}

if args.first == "engines" {
    let discovered = SharedRoot.discover()
    discovered.forEach { print("  \($0.kind.rawValue) \($0.version)  [\($0.binDir.path)]") }
    EngineInstaller.catalog.forEach { engine in
        let have = discovered.contains(engine)
        print("  catalog: \(engine.kind.rawValue) \(engine.version)\(have ? " (installed)" : " (available)")")
    }
    exit(0)
}

// MARK: - Web server commands

if args.first == "share" {
    guard args.count == 2 else { usage() }
    let settings = WebSettings.load()
    let targets = QuickTunnel.targets(sites: SiteManager.all(settings), settings: settings)
    guard let target = targets.first(where: { $0.name == args[1] }) else {
        fputs("Site or proxy not found. Run devboxctl site list or devboxctl proxy list.\n", stderr)
        exit(1)
    }
    print("Sharing \(target.host). Anyone with the URL can access this service. Press Ctrl-C to stop.")
    fflush(stdout)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["cloudflared"] + QuickTunnel.arguments(target: target, settings: settings)
    do {
        try process.run()
        process.waitUntilExit()
        exit(process.terminationStatus)
    } catch {
        fputs("Could not start cloudflared: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

func printServeStatus() {
    let settings = WebSettings.load()
    let status = WebServer.status(settings)
    print("DevBox web server — tld .\(status.tld), \(status.siteCount) site(s)")
    print("  nginx      \(status.nginxRunning ? "active" : "stopped")  :\(status.httpPort) / :\(status.httpsPort)")
    print("  dnsmasq    \(status.dnsmasqRunning ? "active" : "stopped")  resolver \(status.resolverInstalled ? "installed" : "missing")")
    print("  daemon     \(status.daemonInstalled ? "installed" : "not installed")")
    print("  CA         \(status.caSource)")
    let php = PHPManager.installed()
    if php.isEmpty {
        print("  php        (none installed)")
    } else {
        let defaultVersion = PHPManager.effectiveDefault(settings, available: php) ?? "-"
        for version in php {
            let running = status.phpRunning[version.version] == true
            let mark = version.version == defaultVersion ? " (default)" : ""
            print("  php \(version.version)   \(running ? "active" : "stopped")  [\(version.source.rawValue)]\(mark)")
        }
    }
}

func printSites() {
    let settings = WebSettings.load()
    let sites = SiteManager.all(settings)
    if sites.isEmpty { print("(no sites)"); return }
    let nameWidth = max(4, sites.map(\.name.count).max() ?? 4)
    for site in sites {
        let name = site.name.padding(toLength: nameWidth, withPad: " ", startingAt: 0)
        let secure = site.secured ? "https" : "http "
        let php = site.phpVersion.isEmpty ? "-" : site.phpVersion
        print("\(name)  \(secure)  php \(php)  \(site.framework.displayName)  \(site.path)")
    }
}

func saveSettings(_ settings: WebSettings, replacing original: WebSettings, _ message: String) {
    guard settings.save(replacing: original) else { print("could not save settings"); exit(1) }
    print(message)
    // Pins, links and parked paths feed the terminal `php` wrapper's map.
    let cli = PHPManager.syncCLILinks(settings: settings)
    if !cli.ok { print("(php cli: \(cli.message))") }
    let reload = WebServer.reload(settings)
    if !reload.ok { print("(reload: \(reload.message))") }
}

/// Resolves a `serve logs` target name to a log file path.
func logPath(for target: String) -> String? {
    let logDir = WebRuntime.logDir.path
    switch target.lowercased() {
    // nginx/dnsmasq/devboxd run as root and log to the root-owned dir (0644).
    case "nginx", "web": return RootRuntime.nginxErrorLog.path
    case "dnsmasq", "dns": return RootRuntime.dnsmasqLog.path
    case "daemon", "devboxd": return RootRuntime.daemonLog.path
    case "php", "php-fpm", "fpm":
        // No explicit version: the newest one with a log wins.
        let logs = (try? FileManager.default.contentsOfDirectory(atPath: logDir)) ?? []
        let fpm = logs.filter { $0.hasPrefix("php-fpm-") && $0.hasSuffix(".log") }.sorted().last
        return fpm.map { "\(logDir)/\($0)" }
    default:
        // "php85", "php-8.5", "8.5" → the matching php-fpm log.
        let digits = target.filter(\.isNumber)
        guard digits.count >= 2 else { return nil }
        let path = "\(logDir)/php-fpm-\(digits.prefix(1)).\(digits.dropFirst()).log"
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }
}

if args.first == "serve" {
    let settings = WebSettings.load()
    let action = args.count > 1 ? args[1] : "status"
    switch action {
    case "status":
        printServeStatus()
        exit(0)
    case "install-daemon":
        print(DaemonClient.installCommand())
        exit(0)
    case "start":
        let result = WebServer.start(settings)
        print(result.message)
        exit(result.ok ? 0 : 1)
    case "stop":
        let result = WebServer.stop(settings)
        print(result.message)
        exit(result.ok ? 0 : 1)
    case "restart":
        let result = WebServer.restart(settings)
        print(result.message)
        exit(result.ok ? 0 : 1)
    case "reload":
        let result = WebServer.reload(settings)
        print(result.message)
        exit(result.ok ? 0 : 1)
    case "ports":
        guard args.count > 3,
              let http = Int(args[2]), let https = Int(args[3]),
              (1...65535).contains(http), (1...65535).contains(https) else {
            print("usage: devboxctl serve ports <http> <https>")
            exit(1)
        }
        var updated = settings
        updated.httpPort = http
        updated.httpsPort = https
        if let error = updated.validationError() { print(error); exit(1) }
        guard updated.save(replacing: settings) else { print("could not save settings"); exit(1) }
        print("ports are now \(http)/\(https)")
        let reload = WebServer.reload(updated)
        if !reload.ok { print("(reload: \(reload.message))") }
        exit(0)
    case "logs":
        var rest = Array(args.dropFirst(2))
        var target = "nginx"
        if let first = rest.first, !first.hasPrefix("-") {
            target = first
            rest.removeFirst()
        }
        let follow = rest.contains("-f") || rest.contains("--follow")
        var lines = 50
        if let index = rest.firstIndex(of: "--lines"), index + 1 < rest.count {
            lines = Int(rest[index + 1]) ?? 50
        }
        guard let path = logPath(for: target) else {
            print("unknown log target: \(target) (nginx | dnsmasq | php | daemon)")
            exit(1)
        }
        guard FileManager.default.fileExists(atPath: path) else {
            print("no log at \(path) yet")
            exit(1)
        }
        if follow {
            LogTail.follow(path: path, lines: lines)
        }
        print(LogTail.tail(path: path, lines: lines) ?? "")
        exit(0)
    default:
        usage()
    }
}

if args.first == "site" {
    let original = WebSettings.load()
    var settings = original
    let action = args.count > 1 ? args[1] : "list"
    switch action {
    case "list":
        printSites()
        exit(0)
    case "park":
        let path = args.count > 2 ? args[2] : FileManager.default.currentDirectoryPath
        let result = SiteManager.park(path, settings: &settings)
        guard result.ok else { print(result.message); exit(1) }
        saveSettings(settings, replacing: original, result.message)
        exit(0)
    case "unpark":
        guard args.count > 2 else { usage() }
        let result = SiteManager.unpark(args[2], settings: &settings)
        guard result.ok else { print(result.message); exit(1) }
        saveSettings(settings, replacing: original, result.message)
        exit(0)
    case "link":
        let cwd = FileManager.default.currentDirectoryPath
        let path = args.count > 3 ? args[3] : cwd
        let name = args.count > 2 ? args[2] : (path as NSString).lastPathComponent
        let result = SiteManager.link(name: name, path: path, settings: &settings)
        guard result.ok else { print(result.message); exit(1) }
        saveSettings(settings, replacing: original, result.message)
        exit(0)
    case "unlink":
        guard args.count > 2 else { usage() }
        let result = SiteManager.unlink(name: args[2], settings: &settings)
        guard result.ok else { print(result.message); exit(1) }
        saveSettings(settings, replacing: original, result.message)
        exit(0)
    case "secure":
        guard args.count > 2 else { usage() }
        let name = args[2]
        let on = args.count > 3 ? args[3] != "off" : true
        let result = SiteManager.secure(name: name, on: on, settings: &settings)
        guard result.ok else { print(result.message); exit(1) }
        let host = "\(name).\(settings.tld)"
        if on {
            let issued = TLSManager.issue(for: host)
            if !issued.ok { print(issued.message); exit(1) }
            let vite = ViteSupport.publish(host: host, tld: settings.tld)
            print("(vite: \(vite.message))")
        } else {
            ViteSupport.unpublish(host: host)
        }
        saveSettings(settings, replacing: original, result.message)
        exit(0)
    case "vite":
        guard args.count > 2 else { usage() }
        let name = args[2]
        let host = "\(name).\(settings.tld)"
        let secured = settings.secured.contains(name)
        if secured { _ = ViteSupport.publish(host: host, tld: settings.tld) }
        print(ViteSupport.snippet(host: host, secured: secured))
        exit(0)
    case "alias":
        guard args.count > 3 else { usage() }
        let result = SiteManager.alias(site: args[2], name: args[3], settings: &settings)
        guard result.ok else { print(result.message); exit(1) }
        saveSettings(settings, replacing: original, result.message)
        exit(0)
    case "unalias":
        guard args.count > 2 else { usage() }
        let result = SiteManager.unalias(name: args[2], settings: &settings)
        guard result.ok else { print(result.message); exit(1) }
        saveSettings(settings, replacing: original, result.message)
        exit(0)
    case "isolate":
        guard args.count > 2 else { usage() }
        let site = args[2]
        let php = PHPManager.installed()
        let version = args.count > 3
            ? (PHPInstaller.normalize(args[3]) ?? args[3])
            : (php.first(where: { $0.version != SiteManager.all(settings)
                .first(where: { $0.name == site })?.phpVersion })?.version ?? "")
        guard !version.isEmpty else {
            print("no PHP version available to isolate with — install one first")
            exit(1)
        }
        guard php.contains(where: { $0.version == version }) else {
            print("PHP \(version) is not installed — install it with: devboxctl php install \(version)")
            exit(1)
        }
        let result = SiteManager.isolate(site: site, php: version, settings: &settings)
        guard result.ok else { print(result.message); exit(1) }
        saveSettings(settings, replacing: original, result.message)
        exit(0)
    default:
        usage()
    }
}

if args.first == "shell" {
    let action = args.count > 1 ? args[1] : "status"
    switch action {
    case "install":
        let result = ShellSetup.ensurePath()
        print(result.message)
        if result.ok { print(PHPManager.syncCLILinks().message) }
        exit(result.ok ? 0 : 1)
    case "remove":
        let result = ShellSetup.remove()
        print(result.message)
        exit(result.ok ? 0 : 1)
    case "status":
        for file in ShellSetup.status() {
            let state = file.installed ? "installed" : (file.exists ? "missing" : "no file")
            print("  \(file.path)  \(state)")
        }
        print(NodeManager.pathInstalled ? "PATH active in this shell" : "PATH not active in this shell (open a new terminal)")
        exit(0)
    default:
        usage()
    }
}

if args.first == "php" {
    let original = WebSettings.load()
    var settings = original
    let action = args.count > 1 ? args[1] : "list"
    let php = PHPManager.installed()
    switch action {
    case "list":
        if php.isEmpty { print("(no PHP installed)") }
        let defaultVersion = PHPManager.effectiveDefault(settings, available: php)
        for version in php {
            let mark = version.version == defaultVersion ? " (default)" : ""
            let running = PHPManager.isRunning(version) ? "active" : "stopped"
            print("  \(version.version)  \(running)  [\(version.source.rawValue)]\(mark)")
            print("      \(version.fpmPath)")
        }
        exit(0)
    case "use":
        guard args.count > 2 else { usage() }
        guard php.contains(where: { $0.version == args[2] }) else {
            print("PHP \(args[2]) is not installed")
            exit(1)
        }
        let result = PHPManager.useCLI(version: args[2])
        print(result.message)
        exit(result.ok ? 0 : 1)
    case "link", "sync":
        let result = PHPManager.syncCLILinks()
        print(result.message)
        exit(result.ok ? 0 : 1)
    case "pin":
        guard args.count > 3 else { usage() }
        let version = args[3] == "none" ? nil : args[3]
        let result = SiteManager.pin(name: args[2], php: version, settings: &settings)
        guard result.ok else { print(result.message); exit(1) }
        saveSettings(settings, replacing: original, result.message)
        exit(0)
    case "start", "stop", "restart":
        guard args.count > 2 else { usage() }
        guard let target = PHPInstaller.normalize(args[2]),
              let version = php.first(where: { $0.version == target }) else {
            print("PHP \(args[2]) is not installed")
            exit(1)
        }
        var result: OperationResult
        if action == "start" {
            result = PHPManager.start(version)
        } else if action == "stop" {
            result = PHPManager.stop(version)
        } else {
            let stopped = PHPManager.stop(version)
            guard stopped.ok else { print(stopped.message); exit(1) }
            result = PHPManager.start(version)
        }
        print(result.message)
        exit(result.ok ? 0 : 1)
    case "install":
        guard args.count > 2 else { usage() }
        let result = PHPInstaller.install(args[2]) { print($0) }
        print(result.message)
        exit(result.ok ? 0 : 1)
    case "update":
        guard args.count > 2 else { usage() }
        let result = PHPInstaller.update(args[2]) { print($0) }
        print(result.message)
        exit(result.ok ? 0 : 1)
    case "config":
        guard args.count > 2 else { usage() }
        guard let target = PHPInstaller.normalize(args[2]),
              let version = php.first(where: { $0.version == target }) else {
            print("PHP \(args[2]) is not installed")
            exit(1)
        }
        guard let ini = version.iniPath else {
            print("PHP \(version.version) has no php.ini (source: \(version.source.rawValue))")
            exit(1)
        }
        print(ini)
        if args.contains("--edit") || args.contains("-e") {
            _ = Command.run("/usr/bin/open", ["-t", ini], timeout: 30)
        }
        exit(0)
    case "status":
        guard args.count > 2 else { usage() }
        guard let target = PHPInstaller.normalize(args[2]),
              let version = php.first(where: { $0.version == target }) else {
            print("PHP \(args[2]) is not installed")
            exit(1)
        }
        guard PHPManager.isRunning(version) else {
            print("PHP \(version.version) is not running")
            exit(1)
        }
        // DEVBOX_FCGI_SOCKET lets the probe run against a captured test socket.
        let socketPath = ProcessInfo.processInfo.environment["DEVBOX_FCGI_SOCKET"]
            ?? version.socketPath
        guard let metrics = FastCGIStatus.query(socketPath: socketPath) else {
            print("could not read fpm status from \(socketPath)")
            exit(1)
        }
        print("php \(version.version) — pool \(metrics.pool) (\(metrics.processManager))")
        print("  workers    \(metrics.activeProcesses) active / \(metrics.idleProcesses) idle / \(metrics.totalProcesses) total")
        print("  queue      \(metrics.listenQueue)/\(metrics.listenQueueMax)\(metrics.listenQueueFull ? "  ⚠︎ FULL" : "")")
        print("  requests   \(metrics.acceptedConnections) accepted, \(metrics.slowRequests) slow (>5s)")
        if metrics.maxChildrenReached {
            print("  ⚠︎ max_children was reached — raise pm.max_children in the pool config")
        }
        exit(0)
    default:
        usage()
    }
}

if args.first == "tld" {
    let original = WebSettings.load()
    var settings = original
    guard args.count > 1 else { print(settings.tld); exit(0) }
    let tld = args[1].trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
    settings.tld = tld
    guard settings.validationError() == nil else {
        print("invalid tld: \(args[1])")
        exit(1)
    }
    saveSettings(settings, replacing: original, "tld is now .\(tld)")
    print("note: \(DNSConfig.resolverPath(tld: tld)) must point at \(settings.loopback)")
    exit(0)
}

if args.first == "proxy" {
    let original = WebSettings.load()
    var settings = original
    let action = args.count > 1 ? args[1] : "list"
    switch action {
    case "list":
        if settings.proxies.isEmpty { print("(no proxies)") }
        for (name, port) in settings.proxies.sorted(by: { $0.key < $1.key }) {
            let secure = settings.secured.contains(name) ? "https" : "http "
            print("\(secure)  \(name).\(settings.tld)  →  127.0.0.1:\(port)")
        }
        exit(0)
    case "add":
        guard args.count > 3, let port = Int(args[3]) else { usage() }
        let result = ProxyManager.add(name: args[2], port: port, settings: &settings)
        guard result.ok else { print(result.message); exit(1) }
        saveSettings(settings, replacing: original, result.message)
        exit(0)
    case "remove", "rm":
        guard args.count > 2 else { usage() }
        let result = ProxyManager.remove(name: args[2], settings: &settings)
        guard result.ok else { print(result.message); exit(1) }
        saveSettings(settings, replacing: original, result.message)
        exit(0)
    default:
        usage()
    }
}

if args.first == "which" {
    guard args.count > 1 else { usage() }
    let settings = WebSettings.load()
    let name = args[1]
    if let site = SiteManager.all(settings).first(where: { $0.name == name }) {
        let php = PHPManager.installed().first { $0.version == site.phpVersion }
        print("site      \(site.name).\(settings.tld)")
        print("url       \(LaravelEnvironment.siteURL(site: site, settings: settings))")
        print("docroot   \(site.docroot)")
        print("type      \(site.framework.displayName)")
        print("path      \(site.path)")
        print("php       \(site.phpVersion.isEmpty ? "-" : site.phpVersion)  (\(php?.source.rawValue ?? "?"))")
        if let php { print("socket    \(php.socketPath)") }
        exit(0)
    }
    if let port = settings.proxies[name] {
        print("proxy     \(name).\(settings.tld)")
        print("upstream  127.0.0.1:\(port)")
        exit(0)
    }
    print("no site or proxy named \(name)")
    exit(1)
}

if args.first == "node" {
    let action = args.count > 1 ? args[1] : "list"
    switch action {
    case "list":
        let versions = NodeManager.installed()
        let active = NodeManager.defaultVersion()
        if versions.isEmpty { print("(no Node versions installed by DevBox)") }
        for version in versions {
            let mark = version.version == active ? " (default)" : ""
            print("  \(version.version)\(mark)  \(version.binDir)")
        }
        if let active { print("\nshims point at \(active)") }
        print("\none-time shell setup: \(NodeManager.pathExport)")
        if !NodeManager.pathInstalled {
            print("(DevBox's bin dir is not on this shell's PATH yet)")
        }
        exit(0)
    case "install":
        guard args.count > 2 else { usage() }
        let result = NodeManager.install(args[2]) { print($0) }
        print(result.message)
        exit(result.ok ? 0 : 1)
    case "use":
        guard args.count > 2 else { usage() }
        let result = NodeManager.use(args[2])
        print(result.message)
        exit(result.ok ? 0 : 1)
    case "pin":
        guard args.count > 3 else { usage() }
        let settings = WebSettings.load()
        let name = args[2]
        var sitePath = args[2]
        if let site = SiteManager.all(settings).first(where: { $0.name == name }) {
            sitePath = site.path
        } else if !FileManager.default.fileExists(atPath: sitePath) {
            print("no site named \(name) and no directory at \(sitePath)")
            exit(1)
        }
        let version = args[3] == "none" ? nil : args[3]
        let result = NodeManager.pin(sitePath: sitePath, version: version)
        print(result.message)
        exit(result.ok ? 0 : 1)
    default:
        usage()
    }
}

if args.first == "runtime" {
    let action = args.count > 1 ? args[1] : "list"
    let tools = RuntimeManager.inventory()
    if action == "list" {
        for tool in tools {
            let versions = tool.versions.map { $0.isDefault && tool.canSwitch ? "\($0.label)*" : $0.label }
            print("  \(tool.id.padding(toLength: 18, withPad: " ", startingAt: 0)) \(tool.name) (\(tool.source)): "
                + (versions.isEmpty ? "not installed" : versions.joined(separator: ", ")))
        }
        print("\n* default")
        exit(0)
    }
    if action == "outdated" {
        let checked = UpdateChecker.check()
        guard checked.ok else { print(checked.message); exit(1) }
        let runtimes = UpdateChecker.updates(for: tools)
        for tool in tools { if let version = runtimes[tool.id] { print("  \(tool.id): \(version)") } }
        let services = UpdateChecker.updates(nginx: "", php: [], local: LocalServices.statuses(), brew: BrewServices.statuses())
        for (id, version) in services.sorted(by: { $0.key < $1.key }) { print("  service \(id): \(version)") }
        if runtimes.isEmpty && services.isEmpty { print("Everything is up to date") }
        exit(0)
    }
    guard args.count > 2 else { usage() }
    let wanted = args[2]
    // `node` is enough unless two managers have one; then the first listed wins, as in Terminal.
    let known = tools + RuntimeManager.offers()
    guard let tool = known.first(where: { $0.id == wanted }) ?? known.first(where: { $0.key == wanted }) else {
        print("unknown runtime \(wanted); see devboxctl runtime list")
        exit(1)
    }
    /// Accepts the label as well, because ids of nginx builds are paths.
    func versionID(_ text: String) -> String { tool.versions.first { $0.id == text || $0.label == text }?.id ?? text }
    let result: OperationResult
    switch action {
    case "versions":
        switch RuntimeManager.available(tool) {
        case .success(let versions):
            versions.prefix(60).forEach { print("  \($0.version)\($0.note.isEmpty ? "" : "  \($0.note)")") }
            if versions.count > 60 { print("  … and \(versions.count - 60) older versions") }
            exit(0)
        case .failure(let error): result = .failure(error.message)
        }
    case "install":
        guard args.count > 3 else { usage() }
        result = RuntimeManager.install(tool, version: args[3], makeDefault: args.contains("--default")) { print($0) }
    case "use":
        guard args.count > 3 else { usage() }
        result = RuntimeManager.use(tool, version: versionID(args[3]))
    case "update": result = RuntimeManager.update(tool)
    case "remove":
        guard args.count > 3 else { usage() }
        result = RuntimeManager.remove(tool, version: versionID(args[3]))
    default: usage()
    }
    print(result.message)
    exit(result.ok ? 0 : 1)
}

if args.first == "doctor" {
    let settings = WebSettings.load()
    let full = args.contains("--full")
    let checks = Doctor.run(settings, full: full)
    let failed = checks.filter { !$0.ok }
    for check in checks {
        let mark = check.ok ? "✓" : "✗"
        print("\(mark) \(check.name.padding(toLength: 16, withPad: " ", startingAt: 0)) \(check.detail)")
        if let hint = check.hint, !check.ok {
            print("   ↳ \(hint)")
        }
    }
    print()
    if failed.isEmpty {
        print("PASS — \(checks.count) checks")
    } else {
        print("FAIL — \(failed.count)/\(checks.count) checks failed")
    }
    exit(failed.isEmpty ? 0 : 1)
}

if args.first == "nginx" {
    let settings = WebSettings.load()
    let action = args.count > 1 ? args[1] : "list"
    switch action {
    case "list":
        let active = NginxManager.active()?.version ?? "-"
        for candidate in NginxManager.candidates() {
            let mark = candidate.source == .devbox && candidate.version == active ? " (active)" : ""
            print("  \(candidate.label)\(mark)  \(candidate.path)")
        }
        if NginxManager.candidates().count <= 1 {
            print("\n  no alternatives found — `devboxctl nginx update` installs one via Homebrew")
        }
        exit(0)
    case "use":
        guard args.count > 2 else { usage() }
        let result = NginxManager.use(args[2], settings: settings)
        print(result.message)
        exit(result.ok ? 0 : 1)
    case "update":
        let result = NginxManager.update(settings: settings) { print($0) }
        print(result.message)
        exit(result.ok ? 0 : 1)
    case "config":
        NginxManager.ensureUserConf()
        print(NginxManager.userConfPath)
        if args.contains("--edit") || args.contains("-e") {
            _ = Command.run("/usr/bin/open", ["-t", NginxManager.userConfPath], timeout: 30)
        }
        exit(0)
    default:
        usage()
    }
}

if args.first == "service" {
    let action = args.count > 1 ? args[1] : ""
    let result: OperationResult
    switch action {
    case "start-all": result = ServiceOrchestrator.startAll()
    case "stop-all": result = ServiceOrchestrator.stopAll()
    case "list":
        let state = ServiceCatalog.state()
        for offer in ServiceCatalog.offers {
            let status = state.installed[offer.id].map { have in
                "  [installed\(have.isEmpty ? "" : ": " + have.joined(separator: ", "))]"
            } ?? ""
            let versions = offer.versions.isEmpty ? "" : "  (\(offer.versions.joined(separator: ", ")))"
            print("  \(offer.id.padding(toLength: 12, withPad: " ", startingAt: 0)) \(offer.summary)\(versions)\(status)")
        }
        exit(0)
    case "add":
        guard args.count > 2, let offer = ServiceCatalog.offer(args[2]) else {
            print("usage: devboxctl service add <\(ServiceCatalog.offers.map(\.id).joined(separator: "|"))> [version]")
            exit(1)
        }
        result = ServiceCatalog.install(offer, version: args.count > 3 ? args[3] : nil) { print($0) }
    case "start", "stop", "update", "remove":
        if args.count > 2, let service = BrewServices.statuses().first(where: { $0.formula == args[2] }) {
            result = action == "remove" ? BrewServices.uninstall(service.formula)
                : action == "update" ? BrewServices.update(service.formula)
                : BrewServices.set(service.formula, running: action == "start")
            break
        }
        guard args.count > 2, let service = LocalServices.added().first(where: { $0.id == args[2] }) else {
            let added = LocalServices.added().map(\.id).joined(separator: ", ")
            print("choose an added service: \(added.isEmpty ? "(none yet, see devboxctl service list)" : added)")
            exit(1)
        }
        result = action == "start" ? LocalServices.start(service)
            : action == "stop" ? LocalServices.stop(service)
            : action == "update" ? LocalServices.update(service) : LocalServices.remove(service)
    default: usage()
    }
    print(result.message)
    exit(result.ok ? 0 : 1)
}

if args.first == "migrate" {
    let action = args.count > 1 ? args[1] : "status"
    switch action {
    case "status":
        print("DevBox dependencies on Herd:")
        for line in Migration.dependencies() { print("  · \(line)") }
        print("\nCA in use: \(TLSManager.caSource)")
        let php = PHPManager.installed()
        if !php.isEmpty {
            print("PHP:")
            for version in php {
                print("  \(version.version)  [\(version.source.rawValue)]  \(version.fpmPath)")
            }
        }
        exit(0)
    case "ca":
        var report = MigrationReport()
        Migration.adoptCA(into: &report)
        print(report.summary)
        print("CA in use now: \(TLSManager.caSource)")
        exit(report.ok ? 0 : 1)
    case "certs":
        var report = MigrationReport()
        let count = Migration.adoptCertificates(into: &report)
        print(report.summary)
        print("\(count) certificate file(s) copied into \(WebRuntime.certsDir.path)")
        exit(report.ok ? 0 : 1)
    case "php":
        var report = MigrationReport()
        let count = Migration.adoptPHP(into: &report) { print($0) }
        Migration.adoptPHPConfigs(into: &report)
        print(report.summary)
        print("\(count) PHP binary file(s) in \(WebRuntime.runtimeDir.path)/php")
        exit(report.ok ? 0 : 1)
    case "sites":
        let original = WebSettings.load()
        var settings = original
        let report = Migration.adoptSites(settings: &settings)
        print(report.summary)
        guard report.ok else { exit(1) }
        guard settings.save(replacing: original) else { print("could not save settings"); exit(1) }
        let cliSync = PHPManager.syncCLILinks(settings: settings)
        if !cliSync.ok { print("(php cli: \(cliSync.message))") }
        print("\nParked paths now:")
        settings.paths.forEach { print("  \($0)") }
        if !settings.linked.isEmpty {
            print("Linked sites now:")
            settings.linked.sorted { $0.key < $1.key }.forEach { print("  \($0.key) → \($0.value)") }
        }
        let configResult = WebServer.writeConfigs(settings)
        if !configResult.ok { print(configResult.message); exit(1) }
        exit(0)
    case "all":
        var report = MigrationReport()
        print("Copying CA…")
        Migration.adoptCA(into: &report)
        print("Copying certificates…")
        Migration.adoptCertificates(into: &report)
        print("Copying PHP builds and configs (this takes a moment)…")
        Migration.adoptPHP(into: &report) { print("  \($0)") }
        Migration.adoptPHPConfigs(into: &report)
        let original = WebSettings.load()
        var settings = original
        print("Adopting sites out of Herd's config…")
        let siteReport = Migration.adoptSites(settings: &settings)
        for line in siteReport.copied { print("  ✓ \(line)") }
        for line in siteReport.skipped { print("  ○ \(line)") }
        for line in siteReport.failed { print("  ✗ \(line)") }
        guard siteReport.ok else { exit(1) }
        guard settings.save(replacing: original) else { print("could not save settings"); exit(1) }
        let cliSync = PHPManager.syncCLILinks(settings: settings)
        if !cliSync.ok { print("(php cli: \(cliSync.message))") }
        let configResult = WebServer.writeConfigs(settings)
        if !configResult.ok { print(configResult.message); exit(1) }
        print("\n" + report.summary)
        print("\nRemaining dependencies:")
        for line in Migration.dependencies() { print("  · \(line)") }
        exit(report.ok ? 0 : 1)
    default:
        usage()
    }
}

if args.first == "composer" {
    switch args.count > 1 ? args[1] : "status" {
    case "install", "update":
        let result = args[1] == "install" ? ComposerManager.install() : ComposerManager.update()
        print(result.message)
        guard result.ok else { exit(1) }
        let sync = PHPManager.syncCLILinks()
        print(sync.message)
        exit(sync.ok ? 0 : 1)
    case "status":
        let s = ComposerManager.status()
        print("installed: \(s.installed ? "yes" : "no")")
        print("source:    \(s.source.rawValue)")
        print("path:      \(s.path ?? "-")")
        print("version:   \(s.version ?? "-")")
        exit(0)
    default:
        usage()
    }
}

guard args.count >= 2 else { usage() }

switch (args[0], args[1]) {
case ("create", let name):
    guard args.count >= 3, let kind = EngineKind(rawValue: args[2]) else {
        print("usage: devboxctl create <name> <redis|mysql|mariadb|postgresql> [port] [version]")
        exit(1)
    }
    let versionArg = args.count > 4 ? args[4] : nil
    guard let engine = SharedRoot.discover().first(where: {
        $0.kind == kind && (versionArg == nil || $0.version == versionArg)
    }) else {
        let suffix = versionArg.map { " \($0)" } ?? ""
        print("no engine binary for \(kind.rawValue)\(suffix)")
        print("install one with: devboxctl install-engine <kind>/<version>")
        exit(1)
    }
    let port = args.count > 3 ? Int(args[3]) ?? engine.kind.defaultPort : engine.kind.defaultPort
    let inventory = DBInventory.all()
    if let error = InstanceValidation.validate(
        name: name,
        port: port,
        existingNames: Set(instances.map { $0.name }).union(inventory.map { $0.name }),
        existingPorts: Set(instances.map { $0.port }).union(inventory.map { $0.port })
    ) {
        print("error: \(error)")
        exit(1)
    }
    do {
        let inst = try ServiceManager.createInstance(name: name, engine: engine, port: port)
        guard Store.save([inst]) else {
            print("created \(name), but couldn't write instances.json")
            exit(1)
        }
        print("created \(name) (\(engine.kind.rawValue) \(engine.version)) port \(port)")
    } catch {
        print("create failed: \(error.localizedDescription)")
        exit(1)
    }

case ("stop", let name):
    if let inst = find(name) {
        let result = ServiceManager.stop(inst)
        print(result.message)
        exit(result.ok ? 0 : 1)
    } else if let db = DBInventory.all().first(where: { $0.name == name }) {
        let result = DBInventory.toggle(db, on: false)
        print(result.message)
        exit(result.ok ? 0 : 1)
    } else {
        print("no instance \(name)")
        exit(1)
    }

case ("start", let name):
    if let inst = find(name) {
        let result = ServiceManager.start(inst)
        print(result.message)
        exit(result.ok ? 0 : 1)
    } else if let db = DBInventory.all().first(where: { $0.name == name }) {
        let result = DBInventory.toggle(db, on: true)
        print(result.message)
        exit(result.ok ? 0 : 1)
    } else {
        print("no instance \(name)")
        exit(1)
    }

case ("restart", let name):
    guard let db = DBInventory.all().first(where: { $0.name == name }) else {
        print("no DB \(name)")
        exit(1)
    }
    let result = DBInventory.restart(db)
    print(result.message)
    exit(result.ok ? 0 : 1)

case ("rename", let target):
    guard args.count >= 3 else {
        print("usage: devboxctl rename <name-or-id> <new-name>")
        exit(1)
    }
    guard let inst = find(target) ?? instances.first(where: {
        $0.id.uuidString.lowercased() == target.lowercased()
    }) else {
        if DBInventory.all().contains(where: { $0.name == target }) {
            print("\(target) is managed by DBngin/Homebrew; only DevBox instances can be renamed")
        } else {
            print("no instance \(target)")
        }
        exit(1)
    }
    let reserved = Set(DBInventory.all().filter { $0.source != .devbox }.map(\.name))
    let result = Store.rename(id: inst.id, to: args[2], reservedNames: reserved)
    print(result.message)
    exit(result.ok ? 0 : 1)

case ("delete", let name):
    guard let inst = find(name) else { print("no instance \(name)"); exit(1) }
    do {
        try ServiceManager.deleteInstance(inst)
        print("deleted \(name)")
    } catch {
        print("delete failed: \(error.localizedDescription)")
        exit(1)
    }

case ("url", let name):
    if let db = DBInventory.all().first(where: { $0.name == name }) {
        print(DBInventory.connectionString(db))
    } else {
        print("no DB \(name)")
        exit(1)
    }

case ("install-engine", let spec):
    let parts = spec.split(separator: "/").map(String.init)
    guard parts.count == 2,
          let kind = EngineKind(rawValue: parts[0]),
          let target = EngineInstaller.catalog.first(where: { $0.kind == kind && $0.version == parts[1] }) else {
        print("catalog:")
        EngineInstaller.catalog.forEach { print("  \($0.kind.rawValue)/\($0.version)") }
        print("usage: devboxctl install-engine <kind>/<version>")
        exit(1)
    }
    let result = EngineInstaller.install(target) { print($0) }
    print(result == "ok" ? "installed \(parts[0]) \(parts[1])" : "FAILED: \(result)")
    exit(result == "ok" ? 0 : 1)

case ("engines", _):
    let discovered = SharedRoot.discover()
    discovered.forEach { print("  \($0.kind.rawValue) \($0.version)  [\($0.binDir.path)]") }
    EngineInstaller.catalog.forEach { engine in
        let have = discovered.contains(engine)
        print("  catalog: \(engine.kind.rawValue) \(engine.version)\(have ? " (installed)" : " (available)")")
    }

default:
    usage()
}
