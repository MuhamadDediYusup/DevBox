import Darwin
import Foundation

// MARK: - Daemon protocol

/// One-line JSON over a unix socket. The daemon runs as root (it must bind
/// :80/:443/:53), the app never does. Every request is a single line so a
/// partial read can never be mistaken for a complete message.
public struct DaemonRequest: Codable {
    public var cmd: String
    public var tld: String?
    public var loopback: String?
    public var httpPort: Int?
    public var httpsPort: Int?
    public var nginx: Bool?
    public var dns: Bool?

    public init(cmd: String, tld: String? = nil, loopback: String? = nil,
                httpPort: Int? = nil, httpsPort: Int? = nil,
                nginx: Bool? = nil, dns: Bool? = nil) {
        self.cmd = cmd
        self.tld = tld
        self.loopback = loopback
        self.httpPort = httpPort
        self.httpsPort = httpsPort
        self.nginx = nginx
        self.dns = dns
    }
}

public struct DaemonResponse: Codable {
    public var ok: Bool
    public var message: String
    public var nginx: Bool?
    public var dnsmasq: Bool?
    public var nginxPid: Int?
    public var dnsmasqPid: Int?
    public var protocolVersion: Int?

    public init(ok: Bool, message: String, nginx: Bool? = nil, dnsmasq: Bool? = nil,
                nginxPid: Int? = nil, dnsmasqPid: Int? = nil, protocolVersion: Int? = nil) {
        self.ok = ok
        self.message = message
        self.nginx = nginx
        self.dnsmasq = dnsmasq
        self.nginxPid = nginxPid
        self.dnsmasqPid = dnsmasqPid
        self.protocolVersion = protocolVersion
    }
}

// MARK: - Daemon client

public enum DaemonClient {
    /// Is the privileged daemon installed and answering?
    public static func isAvailable() -> Bool {
        send(DaemonRequest(cmd: "ping"), timeout: 2)?.ok == true
    }

    /// Sends one request and reads one response line. Returns nil on any
    /// transport failure, so callers can fall back to direct control.
    public static func send(_ request: DaemonRequest, timeout: TimeInterval = 60) -> DaemonResponse? {
        let path = WebRuntime.daemonSocket.path
        guard FileManager.default.fileExists(atPath: path) else { return nil }

        guard let deadline = SocketIO.deadline(timeout: timeout) else { return nil }
        let fd = SocketIO.connectUnix(path: path, deadline: deadline)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        guard let encoder = try? JSONEncoder().encode(request) else { return nil }
        var payload = encoder
        payload.append(0x0A)
        guard SocketIO.writeAll(payload, to: fd, deadline: deadline) else { return nil }
        var collected = Data()
        while collected.count <= 65_536 {
            guard let chunk = SocketIO.readChunk(from: fd, deadline: deadline), !chunk.isEmpty else { return nil }
            collected.append(chunk)
            guard collected.count <= 65_536 else { return nil }
            if let newline = collected.firstIndex(of: 0x0A) {
                return try? JSONDecoder().decode(DaemonResponse.self, from: Data(collected[..<newline]))
            }
        }
        return nil
    }

    /// Exact command the user has to run once. Shown in the UI, never executed
    /// by DevBox itself.
    public static func installCommand() -> String {
        let app = Bundle.main.bundlePath
        if app.hasSuffix(".app") {
            return "sudo \"\(app)/Contents/MacOS/devboxd\" --install"
        }
        return "sudo devboxd --install"
    }
}

// MARK: - Aggregate status

public struct WebServerStatus: Equatable {
    public var nginxRunning: Bool
    public var dnsmasqRunning: Bool
    public var phpRunning: [String: Bool]
    public var daemonInstalled: Bool
    public var tld: String
    public var httpPort: Int
    public var httpsPort: Int
    public var siteCount: Int
    public var resolverInstalled: Bool
    public var caSource: String
    public var daemonProtocolVersion: Int

    public var allRunning: Bool { nginxRunning && dnsmasqRunning }
    public var daemonCompatible: Bool { daemonInstalled && daemonProtocolVersion >= 2 }
}

// MARK: - Orchestration

public enum WebServer {
    package static func configure(expected: WebSettings, http: Int, https: Int, defaultPHP: String,
                                  apply: (WebSettings) -> OperationResult = WebServer.reload) -> OperationResult {
        let previous = WebSettings.load()
        guard previous.httpPort == expected.httpPort, previous.httpsPort == expected.httpsPort,
              previous.defaultPHP == expected.defaultPHP else {
            return .failure("Web settings changed. Reopen the editor and try again.")
        }
        var updated = previous
        updated.httpPort = http
        updated.httpsPort = https
        updated.defaultPHP = defaultPHP
        if let error = updated.validationError() { return .failure(error) }
        guard updated != previous else { return .success("Settings unchanged") }
        let reserved = Set(Store.loadStored().map(\.port))
            .union(updated.proxies.values).union(updated.nodeProjects.values.map(\.port)).union([53])
        for port in [http, https] where ![previous.httpPort, previous.httpsPort].contains(port) {
            if reserved.contains(port) || Doctor.tcpAccepting(host: updated.loopback, port: port) {
                return .failure("Port \(port) is in use or reserved by another service.")
            }
        }
        let phpChanged = updated.defaultPHP != previous.defaultPHP
        if phpChanged && !PHPManager.installed().contains(where: { $0.version == defaultPHP }) {
            return .failure("PHP \(defaultPHP) is no longer installed.")
        }
        guard updated.save(replacing: previous) else { return .failure("Couldn't save web settings.") }
        var result = apply(updated)
        if result.ok && phpChanged { result = PHPManager.syncCLILinks(settings: updated) }
        if result.ok { return .success("Web settings saved · HTTP \(http) · HTTPS \(https)") }

        // A failed config test leaves nginx serving its previous configuration.
        // Restore the generated files as well so the next start stays consistent.
        guard previous.save(replacing: updated), apply(previous).ok else {
            return .failure("\(result.message) Could not fully restore the previous configuration.")
        }
        return .failure("\(result.message) Previous settings restored.")
    }

    /// The dashboard can check PHP masters without dispatching FastCGI work.
    public static func status(_ settings: WebSettings, phpVersions: [PHPVersion]? = nil,
                              siteCount: Int? = nil, probePHP: Bool = true) -> WebServerStatus {
        let php = phpVersions ?? PHPManager.installed()
        var phpState: [String: Bool] = [:]
        for version in php {
            // No socket file means no pool: skip the FastCGI round trip.
            guard FileManager.default.fileExists(atPath: version.socketPath) else {
                phpState[version.version] = false
                continue
            }
            phpState[version.version] = probePHP
                ? PHPManager.isRunning(version, timeout: 0.15)
                : PHPManager.masterPid(version) != nil
        }
        let daemon = DaemonClient.send(DaemonRequest(cmd: "status"), timeout: 2)
        let reportedProtocol: Int
        if let protocolVersion = daemon?.protocolVersion {
            reportedProtocol = protocolVersion
        } else if daemon?.ok == true {
            // Legacy helpers omit protocolVersion from status. Only ping after
            // a successful status reply; a timed-out peer must not double the
            // total health-check deadline with a second request.
            reportedProtocol = DaemonClient.send(DaemonRequest(cmd: "ping"), timeout: 2)?.protocolVersion ?? 1
        } else {
            reportedProtocol = 1
        }
        return WebServerStatus(
            nginxRunning: daemon?.nginx == true || ProcessSnapshot.findPid(matching: WebRuntime.nginxConf.path, executable: "nginx") != nil,
            dnsmasqRunning: daemon?.dnsmasq == true,
            phpRunning: phpState,
            daemonInstalled: daemon?.ok == true,
            tld: settings.tld,
            httpPort: settings.httpPort,
            httpsPort: settings.httpsPort,
            siteCount: siteCount ?? SiteManager.all(settings).count,
            resolverInstalled: DNSConfig.resolverInstalled(tld: settings.tld),
            caSource: TLSManager.caSource,
            daemonProtocolVersion: reportedProtocol
        )
    }

    /// Writes every config file from the current model. Safe to call any time.
    @discardableResult
    public static func writeConfigs(_ settings: WebSettings) -> OperationResult {
        let sites = SiteManager.all(settings)
        let php = PHPManager.installed()
        return NginxConfig.write(settings, sites: sites, phpVersions: php)
    }

    // MARK: Start / stop

    /// Rotates oversized managed logs once per start, before any process
    /// spawns, so idle dev machines never accumulate gigabytes. `x.log` above
    /// 5 MB becomes `x.1.log` (the previous one is replaced). The daemon's own
    /// `devboxd.log` is excluded: launchd holds its file descriptor and follows
    /// the rename, which would only confuse readers.
    static func rotateLogs() {
        let fm = FileManager.default
        var candidates = [
            WebRuntime.logDir.appendingPathComponent("nginx-error.log"),
            WebRuntime.logDir.appendingPathComponent("nginx.log"),
            WebRuntime.logDir.appendingPathComponent("dnsmasq.log"),
        ]
        for version in PHPManager.installed() {
            candidates.append(URL(fileURLWithPath: version.logPath))
        }
        for url in candidates {
            guard let attributes = try? fm.attributesOfItem(atPath: url.path),
                  let size = attributes[.size] as? Int, size > 5_000_000 else { continue }
            let rotated = url.deletingPathExtension().appendingPathExtension("1.log")
            try? fm.removeItem(at: rotated)
            try? fm.moveItem(at: url, to: rotated)
        }
    }

    public static func start(_ settings: WebSettings) -> OperationResult {
        startSelected(settings, nginx: true, dns: settings.dnsEnabled,
                      phpVersions: neededPHPVersions(settings: settings, available: PHPManager.installed()))
    }

    public static func startSelected(_ settings: WebSettings, nginx: Bool, dns: Bool,
                                     phpVersions: Set<String>) -> OperationResult {
        if let error = settings.validationError() { return .failure(error) }
        WebRuntime.ensureDirs()
        rotateLogs()
        _ = RuntimeBinaries.adoptBinaries()
        if nginx {
            let configs = writeConfigs(settings)
            guard configs.ok else { return configs }
        }
        guard !dns || DNSConfig.write(settings) else {
            return .failure("couldn't write dnsmasq configuration at \(WebRuntime.dnsmasqConf.path)")
        }

        // PHP-FPM runs as the user, so it never needs the daemon.
        var phpErrors: [String] = []
        let php = PHPManager.installed()
        for missing in phpVersions.subtracting(Set(php.map(\.version))) {
            phpErrors.append("PHP \(missing) is not installed")
        }
        for version in php where phpVersions.contains(version.version) {
            let result = PHPManager.start(version)
            if !result.ok { phpErrors.append(result.message) }
        }

        if !nginx && !dns {
            return OperationResult(ok: phpErrors.isEmpty,
                                   message: phpErrors.isEmpty ? "Selected PHP pools started" : phpErrors.joined(separator: "; "))
        }
        if nginx != dns, let helper = DaemonClient.send(DaemonRequest(cmd: "ping"), timeout: 2),
           (helper.protocolVersion ?? 1) < 2 {
            return .failure("Update the installed web helper to control services individually: \(DaemonClient.installCommand())")
        }

        // nginx + dnsmasq need root for :80/:443/:53.
        let daemon = DaemonClient.send(DaemonRequest(
            cmd: "start",
            tld: settings.tld,
            loopback: settings.loopback,
            httpPort: settings.httpPort,
            httpsPort: settings.httpsPort,
            nginx: nginx, dns: dns
        ))

        if let daemon {
            guard daemon.ok else { return .failure(daemon.message) }
            if !phpErrors.isEmpty {
                return .failure("Web server up, but PHP failed: " + phpErrors.joined(separator: "; "))
            }
            return .success(daemon.message)
        }

        // No daemon: only possible when the ports are unprivileged. DNS still
        // needs root for :53, but that must not block plain HTTP on :8080.
        if dns || (nginx && (settings.httpPort < 1024 || settings.httpsPort < 1024)) {
            return .failure("""
            nginx needs root to bind port \(settings.httpPort)/\(settings.httpsPort). \
            Install the DevBox web server daemon once: \(DaemonClient.installCommand())
            """)
        }
        let direct = startDirect(settings)
        if !phpErrors.isEmpty { return .failure(phpErrors.joined(separator: "; ")) }
        return direct
    }

    /// Fallback for unprivileged ports: spawn nginx as the current user.
    static func startDirect(_ settings: WebSettings) -> OperationResult {
        guard let nginx = RuntimeBinaries.nginx() else {
            return .failure("nginx binary not found")
        }
        let result = Command.run(nginx, ["-c", WebRuntime.nginxConf.path, "-t"], timeout: 20)
        guard result.ok else {
            return .failure("nginx config test failed: \(result.trimmed)")
        }
        let spawned = Command.spawnDetached(nginx, [
            "-c", WebRuntime.nginxConf.path, "-g", "daemon off;",
        ], logURL: WebRuntime.logDir.appendingPathComponent("nginx.log"))
        guard spawned.ok else { return .failure(spawned.trimmed) }
        for _ in 0..<40 {
            if ProcessSnapshot.findPid(matching: WebRuntime.nginxConf.path, executable: "nginx") != nil {
                return .success("Started nginx on \(settings.loopback):\(settings.httpPort)")
            }
            usleep(100_000)
        }
        return .failure("nginx exited during startup; check nginx.log")
    }

    public static func stop(_ settings: WebSettings) -> OperationResult {
        stopSelected(settings, nginx: true, dns: true, php: true)
    }

    public static func stopSelected(_ settings: WebSettings, nginx: Bool, dns: Bool,
                                    php: Bool = false) -> OperationResult {
        if nginx != dns, let helper = DaemonClient.send(DaemonRequest(cmd: "ping"), timeout: 2),
           (helper.protocolVersion ?? 1) < 2 {
            return .failure("Update the installed web helper to control services individually: \(DaemonClient.installCommand())")
        }
        let daemon = DaemonClient.send(DaemonRequest(cmd: "stop", nginx: nginx, dns: dns))
        var messages: [String] = []
        var ok = true
        if let daemon {
            messages.append(daemon.message)
            if !daemon.ok { ok = false }
        } else if nginx && RuntimeBinaries.nginx() != nil {
            // Signal the PID only after verifying its executable and config
            // argument; `nginx -s` would trust a user-editable pid file.
            if let pid = ProcessSnapshot.findPid(matching: WebRuntime.nginxConf.path, executable: "nginx") {
                // kill(2) directly instead of spawning /bin/kill.
                let sent = Darwin.kill(pid, SIGQUIT) == 0
                messages.append(sent ? "Stopped nginx" : "Couldn't stop nginx: \(String(cString: strerror(errno)))")
                if !sent { ok = false }
            }
        }

        if dns && daemon == nil,
           ProcessSnapshot.findPid(matching: WebRuntime.dnsmasqConf.path, executable: "dnsmasq") != nil {
            ok = false
            messages.append("Couldn't stop dnsmasq: privileged helper is unavailable")
        }
        for version in PHPManager.installed() where php && (PHPManager.masterPid(version) != nil || PHPManager.isRunning(version)) {
            let result = PHPManager.stop(version)
            messages.append(result.message)
            if !result.ok { ok = false }
        }
        if nginx {
            for _ in 0..<100 {
                if ProcessSnapshot.findPid(matching: WebRuntime.nginxConf.path, executable: "nginx") == nil { break }
                usleep(100_000)
            }
            if ProcessSnapshot.findPid(matching: WebRuntime.nginxConf.path, executable: "nginx") != nil {
                ok = false
                messages.append("nginx is still shutting down")
            }
        }
        return OperationResult(ok: ok,
                               message: messages.isEmpty ? "Web server stopped" : messages.joined(separator: "; "))
    }

    public static func restart(_ settings: WebSettings) -> OperationResult {
        let stopped = stop(settings)
        guard stopped.ok else { return .failure("Couldn't restart web stack: \(stopped.message)") }
        for _ in 0..<40 {
            usleep(150_000)
            if ProcessSnapshot.findPid(matching: WebRuntime.nginxConf.path, executable: "nginx") == nil { break }
        }
        guard ProcessSnapshot.findPid(matching: WebRuntime.nginxConf.path, executable: "nginx") == nil else {
            return .failure("Couldn't restart web stack: nginx is still running after stop")
        }
        return start(settings)
    }

    /// Picks up config changes without dropping connections.
    public static func reload(_ settings: WebSettings) -> OperationResult {
        let configs = writeConfigs(settings)
        guard configs.ok else { return configs }
        guard DNSConfig.write(settings) else {
            return .failure("couldn't write dnsmasq configuration at \(WebRuntime.dnsmasqConf.path)")
        }

        guard status(settings).nginxRunning else {
            return .success("Configuration saved; nginx is stopped")
        }
        let installed = PHPManager.installed()
        let needed = neededPHPVersions(settings: settings, available: installed)
        for missing in needed.subtracting(Set(installed.map(\.version))) {
            return .failure("Selected PHP \(missing) is not installed")
        }
        for php in installed where needed.contains(php.version) {
            let started = PHPManager.start(php)
            guard started.ok else { return started }
        }

        let daemon = DaemonClient.send(DaemonRequest(cmd: "reload"))
        if let daemon {
            guard daemon.ok else { return .failure(daemon.message) }
            return .success(daemon.message)
        }

        guard RuntimeBinaries.nginx() != nil else {
            return .failure("nginx binary not found")
        }
        guard let pid = ProcessSnapshot.findPid(
            matching: WebRuntime.nginxConf.path,
            executable: "nginx"
        ) else {
            return .failure("nginx is not running")
        }
        return Darwin.kill(pid, SIGHUP) == 0
            ? .success("Reloaded nginx")
            : .failure("couldn't signal nginx: \(String(cString: strerror(errno)))")
    }

    /// Which PHP versions must be running: the default plus every pinned one.
    static func neededPHPVersions(settings: WebSettings, available: [PHPVersion]) -> Set<String> {
        var needed = Set(settings.phpPins.values)
        if let fallback = PHPManager.effectiveDefault(settings, available: available) {
            needed.insert(fallback)
        }
        return needed
    }
}
