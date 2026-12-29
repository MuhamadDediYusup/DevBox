import Darwin
import Foundation

// MARK: - Runtime layout
//
// Everything DevBox owns lives under one root so the app can be uninstalled
// cleanly and so it keeps working after Herd is removed. Herd's own files are
// read as a *fallback* source (binary + CA reuse), never written to.

public enum WebRuntime {
    /// `~/Library/Application Support/DevBox`
    ///
    /// The root daemon resolves its home through `getpwuid` — launchd passes
    /// `HOME` in the plist environment but Foundation ignores it for daemons —
    /// so the install step sets `DEVBOX_HOME` to the real user's tree and the
    /// daemon's socket, settings and logs all land there.
    public static var root: URL {
        let override = ProcessInfo.processInfo.environment["DEVBOX_HOME"]
        if let override, !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let base = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support"))
        return base.appendingPathComponent("DevBox", isDirectory: true)
    }

    public static var runtimeDir: URL { root.appendingPathComponent("runtime", isDirectory: true) }
    public static var configDir: URL { root.appendingPathComponent("config", isDirectory: true) }
    public static var logDir: URL { root.appendingPathComponent("Log", isDirectory: true) }
    public static var runDir: URL { root.appendingPathComponent("run", isDirectory: true) }
    public static var sitesDir: URL { root.appendingPathComponent("Sites", isDirectory: true) }
    public static var certsDir: URL { root.appendingPathComponent("Certificates", isDirectory: true) }
    public static var caDir: URL { root.appendingPathComponent("CA", isDirectory: true) }

    public static var nginxConf: URL { configDir.appendingPathComponent("nginx.conf") }
    public static var nginxSitesDir: URL { configDir.appendingPathComponent("nginx", isDirectory: true) }
    public static var fpmDir: URL { configDir.appendingPathComponent("fpm", isDirectory: true) }
    public static var dnsmasqConf: URL { configDir.appendingPathComponent("dnsmasq.conf") }
    public static var settingsURL: URL { root.appendingPathComponent("webserver.json") }
    /// Root-owned so the daemon never binds or unlinks inside the user's tree.
    public static var daemonSocket: URL { RootRuntime.socket }
    /// Pre-hardening location; only removed on uninstall.
    public static var legacyDaemonSocket: URL { root.appendingPathComponent("devboxd.sock") }
    /// Shims (node, npm, …) that point at the selected default versions.
    public static var binDir: URL { root.appendingPathComponent("bin", isDirectory: true) }

    public static func ensureDirs() {
        for dir in [root, runtimeDir, configDir, logDir, runDir, sitesDir,
                    certsDir, caDir, nginxSitesDir, fpmDir, binDir] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    // MARK: Herd (read-only fallback)

    public static var herdHome: URL {
        URL(fileURLWithPath: UserHome.path, isDirectory: true)
            .appendingPathComponent("Library/Application Support/Herd", isDirectory: true)
    }

    public static var herdApp: URL {
        URL(fileURLWithPath: "/Applications/Herd.app")
    }

    public static var herdValetConfig: URL {
        herdHome.appendingPathComponent("config/valet/config.json")
    }

    public static var herdCertificates: URL {
        herdHome.appendingPathComponent("config/valet/Certificates", isDirectory: true)
    }

    public static var herdCA: URL {
        herdHome.appendingPathComponent("config/valet/CA", isDirectory: true)
    }
}

// MARK: - Binary discovery

/// Locates nginx, dnsmasq and PHP without spawning anything. Every lookup is a
/// `FileManager` stat, so a full discovery costs well under a millisecond.
public enum RuntimeBinaries {
    /// DevBox's own copy first, then Herd's bundled binary, then Homebrew.
    public static func nginx() -> String? {
        firstExecutable([
            WebRuntime.runtimeDir.appendingPathComponent("nginx"),
            WebRuntime.herdApp.appendingPathComponent("Contents/Resources/nginx-arm64"),
            WebRuntime.herdApp.appendingPathComponent("Contents/Resources/nginx"),
            URL(fileURLWithPath: "/opt/homebrew/bin/nginx"),
            URL(fileURLWithPath: "/usr/local/bin/nginx"),
        ])
    }

    public static func dnsmasq() -> String? {
        firstExecutable([
            WebRuntime.runtimeDir.appendingPathComponent("dnsmasq"),
            WebRuntime.herdApp.appendingPathComponent("Contents/Resources/dnsmasq-arm64"),
            WebRuntime.herdApp.appendingPathComponent("Contents/Resources/dnsmasq"),
            URL(fileURLWithPath: "/opt/homebrew/bin/dnsmasq"),
            URL(fileURLWithPath: "/usr/local/bin/dnsmasq"),
        ])
    }

    /// True when nginx/dnsmasq are DevBox's own copies, i.e. no Herd dependency.
    public static var isSelfContained: Bool {
        let fm = FileManager.default
        return fm.isExecutableFile(atPath: WebRuntime.runtimeDir.appendingPathComponent("nginx").path)
            && fm.isExecutableFile(atPath: WebRuntime.runtimeDir.appendingPathComponent("dnsmasq").path)
    }

    /// Copies nginx + dnsmasq into DevBox's runtime dir so the app survives
    /// Herd being uninstalled. Idempotent; returns a short status line.
    @discardableResult
    public static func adoptBinaries() -> String {
        WebRuntime.ensureDirs()
        let fm = FileManager.default
        var copied: [String] = []

        let pairs: [(String, String?)] = [
            ("nginx", nginx()),
            ("dnsmasq", dnsmasq()),
        ]
        for (name, source) in pairs {
            guard let source else { continue }
            let dest = WebRuntime.runtimeDir.appendingPathComponent(name)
            if fm.isExecutableFile(atPath: dest.path) { continue }
            do {
                try fm.copyItem(atPath: source, toPath: dest.path)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dest.path)
                copied.append(name)
            } catch {
                return "couldn't copy \(name): \(error.localizedDescription)"
            }
        }
        if copied.isEmpty { return "runtime already up to date" }
        return "adopted " + copied.joined(separator: ", ")
    }

    /// Candidates for the root daemon: the root-owned copy installed by
    /// `devboxd --install` first, then every user-facing location, so the
    /// trust check can pick the first one that is actually root-owned.
    public static func daemonCandidates(_ name: String) -> [String] {
        let root = RootRuntime.binDir.appendingPathComponent(name).path
        let rest: [String] = [
            WebRuntime.runtimeDir.appendingPathComponent(name).path,
            WebRuntime.herdApp.appendingPathComponent("Contents/Resources/\(name)-arm64").path,
            WebRuntime.herdApp.appendingPathComponent("Contents/Resources/\(name)").path,
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
        ]
        return [root] + rest
    }

    static func firstExecutable(_ candidates: [URL]) -> String? {
        for url in candidates where FileManager.default.isExecutableFile(atPath: url.path) {
            return url.path
        }
        return nil
    }
}

// MARK: - Settings

/// Persisted web-server preferences. Kept separate from `instances.json` so a
/// corrupt database file can never take the web server down with it.
public struct WebSettings: Codable, Equatable {
    public var tld: String
    public var loopback: String
    public var httpPort: Int
    public var httpsPort: Int
    /// Directories whose subdirectories are served as `<name>.<tld>`.
    public var paths: [String]
    /// Sites linked individually (path outside the parked dirs).
    public var linked: [String: String]
    public var defaultPHP: String
    /// Per-site PHP pin, keyed by site name.
    public var phpPins: [String: String]
    /// Sites served over HTTPS.
    public var secured: Set<String>
    public var dnsEnabled: Bool
    /// Reverse proxies: `<name>.<tld>` → `127.0.0.1:<port>` (Vite, Next, …).
    public var proxies: [String: Int]
    /// Extra domain for an existing site: alias name → real site name.
    public var aliases: [String: String]
    /// Active Node project routes, managed by the DevBox application.
    public var nodeProjects: [String: NodeProjectRoute]

    public init(tld: String = "test",
                loopback: String = "127.0.0.1",
                httpPort: Int = 80,
                httpsPort: Int = 443,
                paths: [String] = [],
                linked: [String: String] = [:],
                defaultPHP: String = "",
                phpPins: [String: String] = [:],
                secured: Set<String> = [],
                dnsEnabled: Bool = true,
                proxies: [String: Int] = [:],
                aliases: [String: String] = [:],
                nodeProjects: [String: NodeProjectRoute] = [:]) {
        self.tld = tld
        self.loopback = loopback
        self.httpPort = httpPort
        self.httpsPort = httpsPort
        self.paths = paths
        self.linked = linked
        self.defaultPHP = defaultPHP
        self.phpPins = phpPins
        self.secured = secured
        self.dnsEnabled = dnsEnabled
        self.proxies = proxies
        self.aliases = aliases
        self.nodeProjects = nodeProjects
    }

    public static func isValidDNSSettings(tld: String, loopback: String) -> Bool {
        DaemonValidation.isValidTLD(tld) && !tld.hasSuffix("-") && loopback == "127.0.0.1"
    }

    public static func isValidSettings(tld: String, loopback: String,
                                       httpPort: Int, httpsPort: Int) -> Bool {
        isValidDNSSettings(tld: tld, loopback: loopback)
            && (1...65535).contains(httpPort) && (1...65535).contains(httpsPort)
            && httpPort != httpsPort
    }

    public func validationError() -> String? {
        Self.isValidSettings(tld: tld, loopback: loopback,
                             httpPort: httpPort, httpsPort: httpsPort)
            ? nil
            : "invalid TLD, loopback address, or service ports"
    }

    /// Keys added later must stay optional when decoding so a settings file
    /// written by an older build still loads.
    private enum CodingKeys: String, CodingKey {
        case tld, loopback, httpPort, httpsPort, paths, linked
        case defaultPHP, phpPins, secured, dnsEnabled, proxies, aliases, nodeProjects
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tld = try container.decodeIfPresent(String.self, forKey: .tld)?.lowercased() ?? "test"
        loopback = try container.decodeIfPresent(String.self, forKey: .loopback) ?? "127.0.0.1"
        httpPort = try container.decodeIfPresent(Int.self, forKey: .httpPort) ?? 80
        httpsPort = try container.decodeIfPresent(Int.self, forKey: .httpsPort) ?? 443
        paths = try container.decodeIfPresent([String].self, forKey: .paths) ?? []
        linked = try container.decodeIfPresent([String: String].self, forKey: .linked) ?? [:]
        defaultPHP = try container.decodeIfPresent(String.self, forKey: .defaultPHP) ?? ""
        phpPins = try container.decodeIfPresent([String: String].self, forKey: .phpPins) ?? [:]
        secured = try container.decodeIfPresent(Set<String>.self, forKey: .secured) ?? []
        dnsEnabled = try container.decodeIfPresent(Bool.self, forKey: .dnsEnabled) ?? true
        proxies = try container.decodeIfPresent([String: Int].self, forKey: .proxies) ?? [:]
        aliases = try container.decodeIfPresent([String: String].self, forKey: .aliases) ?? [:]
        nodeProjects = try container.decodeIfPresent([String: NodeProjectRoute].self, forKey: .nodeProjects) ?? [:]
    }

    public static func load() -> WebSettings {
        guard let data = try? Data(contentsOf: WebRuntime.settingsURL),
              var settings = try? JSONDecoder().decode(WebSettings.self, from: data) else {
            var fresh = WebSettings.discovered()
            fresh.defaultPHP = PHPManager.installed().first?.version ?? ""
            return fresh
        }
        // A settings file written before any PHP was installed has no default;
        // fill it in rather than serving every site with an empty version.
        if settings.defaultPHP.isEmpty {
            settings.defaultPHP = PHPManager.installed().first?.version ?? ""
        }
        return settings
    }

    /// Pass the value these edits started from as `expected`: when another
    /// process saved in the meantime nothing is written, so its change survives.
    @discardableResult
    public func save(replacing expected: WebSettings? = nil) -> Bool {
        do {
            try FileManager.default.createDirectory(at: WebRuntime.root, withIntermediateDirectories: true)
        } catch {
            fputs("DevBox: couldn't prepare web settings directory: \(error.localizedDescription)\n", stderr)
            return false
        }
        let lockPath = WebRuntime.root.appendingPathComponent("webserver.lock").path
        let lock = Darwin.open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW, mode_t(0o600))
        guard lock >= 0 else {
            fputs("DevBox: couldn't lock webserver.json: \(String(cString: strerror(errno)))\n", stderr)
            return false
        }
        defer { _ = flock(lock, LOCK_UN); close(lock) }
        guard flock(lock, LOCK_EX) == 0 else {
            fputs("DevBox: couldn't lock webserver.json: \(String(cString: strerror(errno)))\n", stderr)
            return false
        }

        do {
            WebRuntime.ensureDirs()
            if FileManager.default.fileExists(atPath: WebRuntime.settingsURL.path) {
                let existing = try Data(contentsOf: WebRuntime.settingsURL)
                guard (try? JSONDecoder().decode(WebSettings.self, from: existing)) != nil else {
                    fputs("DevBox: webserver.json is unreadable; preserved it instead of overwriting\n", stderr)
                    return false
                }
            }
            if let expected, Self.load() != expected {
                fputs("DevBox: web settings were changed by another process; try again\n", stderr)
                return false
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(self).write(to: WebRuntime.settingsURL, options: .atomic)
            return true
        } catch {
            fputs("DevBox: could not save webserver.json: \(error.localizedDescription)\n", stderr)
            return false
        }
    }

    /// First run: adopt Herd's parked paths and TLD so nothing has to be
    /// reconfigured by hand. Only reads Herd's config, never writes it.
    public static func discovered() -> WebSettings {
        var settings = WebSettings()
        let fm = FileManager.default

        if let data = try? Data(contentsOf: WebRuntime.herdValetConfig),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let tld = json["tld"] as? String, !tld.isEmpty { settings.tld = tld.lowercased() }
            if let loopback = json["loopback"] as? String, !loopback.isEmpty {
                settings.loopback = loopback
            }
            if let paths = json["paths"] as? [String] {
                // Herd lists each path twice (with and without a trailing slash).
                var seen = Set<String>()
                settings.paths = paths.compactMap { raw in
                    var path = raw
                    while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
                    guard !path.isEmpty, seen.insert(path).inserted else { return nil }
                    return path
                }
            }
        }

        if settings.paths.isEmpty {
            let home = UserHome.path
            for candidate in ["\(home)/Sites", "\(home)/Herd"] where fm.fileExists(atPath: candidate) {
                settings.paths.append(candidate)
            }
        }
        return settings
    }
}
