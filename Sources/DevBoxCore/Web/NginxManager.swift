import Darwin
import Foundation

// MARK: - nginx binary management
//
// Herd pins one nginx build. DevBox keeps a binary in its runtime directory and
// can switch it between whatever is available — its own copy, Herd's bundle
// while it still exists, or Homebrew — and can install/upgrade a newer one
// through Homebrew. Switching replaces the runtime binary and restarts nginx.

public struct NginxBinary: Identifiable, Hashable {
    public enum Source: String {
        case devbox, herd, brew
    }

    public let source: Source
    public let path: String
    /// "1.25.5" — parsed from `nginx -v`, or "unknown" when it won't say.
    public let version: String

    public init(source: Source, path: String, version: String) {
        self.source = source
        self.path = path
        self.version = version
    }

    public var id: String { "\(source.rawValue)-\(version)" }
    public var label: String { "\(source.rawValue) \(version)" }
}

public enum NginxManager {
    public static var runtimePath: String {
        WebRuntime.runtimeDir.appendingPathComponent("nginx").path
    }

    /// `nginx -v` → "nginx version: nginx/1.25.5". One short spawn per candidate.
    /// The answer is kept until the file changes.
    public static func version(of path: String) -> String {
        var st = stat()
        let fingerprint = stat(path, &st) == 0
            ? "\(st.st_ino)|\(st.st_size)|\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)|\(st.st_ctimespec.tv_sec)" : nil
        versionLock.lock()
        let known = versions[path]
        versionLock.unlock()
        if let fingerprint, let known, known.fingerprint == fingerprint { return known.version }

        let result = Command.run(path, ["-v"], timeout: 10)
        guard let range = result.output.range(of: #"nginx/(\d+\.\d+\.\d+)"#, options: .regularExpression) else {
            return "unknown"
        }
        let version = String(result.output[range]).replacingOccurrences(of: "nginx/", with: "")
        if let fingerprint {
            versionLock.lock()
            versions[path] = (fingerprint, version)
            versionLock.unlock()
        }
        return version
    }

    private static var versions: [String: (fingerprint: String, version: String)] = [:]
    private static let versionLock = NSLock()

    /// Every nginx binary on the machine, best candidate first.
    public static func candidates() -> [NginxBinary] {
        let fm = FileManager.default
        var found: [NginxBinary] = []
        var seen = Set<String>()

        func add(_ source: NginxBinary.Source, _ path: String) {
            guard fm.isExecutableFile(atPath: path), seen.insert(path).inserted else { return }
            found.append(NginxBinary(source: source, path: path, version: version(of: path)))
        }

        add(.devbox, runtimePath)
        add(.herd, WebRuntime.herdApp.appendingPathComponent("Contents/Resources/nginx-arm64").path)
        add(.herd, WebRuntime.herdApp.appendingPathComponent("Contents/Resources/nginx").path)
        add(.brew, "\(BrewReader.prefix)/opt/nginx/bin/nginx")

        // Versioned Cellar installs that opt/ does not point at.
        let cellar = "\(BrewReader.prefix)/Cellar/nginx"
        if let versions = try? fm.contentsOfDirectory(atPath: cellar) {
            for version in versions where !version.hasPrefix(".") {
                add(.brew, "\(cellar)/\(version)/bin/nginx")
            }
        }
        return found
    }

    public static func active() -> NginxBinary? {
        candidates().first { $0.source == .devbox }
    }

    /// Cached discovery for UI timers: `nginx -v` spawns are cheap but not free,
    /// and the 5 s poll should not pay for them every tick.
    private static var cache: (candidates: [NginxBinary], at: Date)?
    private static let cacheLock = NSLock()
    public static func candidatesCached(maxAge: TimeInterval = 10) -> [NginxBinary] {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cache, Date().timeIntervalSince(cache.at) < maxAge {
            return cache.candidates
        }
        let fresh = candidates()
        cache = (fresh, Date())
        return fresh
    }

    /// True when version `a` is newer than `b` ("1.27.4" > "1.25.5").
    public static func isNewer(_ a: String, than b: String) -> Bool {
        let left = a.split(separator: ".").map { Int($0) ?? 0 }
        let right = b.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(left.count, right.count) {
            let l = index < left.count ? left[index] : 0
            let r = index < right.count ? right[index] : 0
            if l != r { return l > r }
        }
        return false
    }

    /// Atomically replaces the runtime binary with `source`. The running master
    /// keeps its inode until restart, so a rename over the old file is safe.
    static func adopt(path: String) -> OperationResult {
        let fm = FileManager.default
        WebRuntime.ensureDirs()
        let staging = WebRuntime.runtimeDir.appendingPathComponent(".nginx-\(UUID().uuidString)")
        do {
            try? fm.removeItem(at: staging)
            try fm.copyItem(atPath: path, toPath: staging.path)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staging.path)
        } catch {
            try? fm.removeItem(at: staging)
            return .failure("couldn't install nginx binary: \(error.localizedDescription)")
        }
        guard rename(staging.path, runtimePath) == 0 else {
            let message = String(cString: strerror(errno))
            try? fm.removeItem(at: staging)
            return .failure("couldn't atomically replace nginx binary: \(message)")
        }
        cacheLock.lock()
        cache = nil
        cacheLock.unlock()
        return .success("runtime nginx is now \(version(of: runtimePath))")
    }

    /// Switches the runtime nginx to the given source ("devbox", "herd",
    /// "brew") or version ("1.27.4"), then restarts the running server.
    public static func use(_ identifier: String, settings: WebSettings) -> OperationResult {
        let candidates = candidates()
        if identifier == "devbox" {
            if candidates.contains(where: { $0.source == .devbox }) {
                return .success("runtime nginx is already the active binary")
            }
            return .failure("no runtime nginx binary to switch to")
        }
        let target = candidates.first {
            $0.path == identifier || $0.source.rawValue == identifier || $0.version == identifier
        }
        guard let target else {
            let have = candidates.map(\.label).joined(separator: ", ")
            return .failure("no nginx candidate '\(identifier)'. Available: \(have.isEmpty ? "(none)" : have)")
        }
        let running = WebServer.status(settings).nginxRunning
        let adopted = adopt(path: target.path)
        guard adopted.ok else { return adopted }
        if running {
            let stopped = WebServer.stopSelected(settings, nginx: true, dns: false)
            guard stopped.ok else { return stopped }
            return WebServer.startSelected(settings, nginx: true, dns: false, phpVersions: [])
        }
        return .success("runtime nginx is now \(target.label)")
    }

    /// Installs or upgrades Homebrew's nginx, then adopts it when it is newer
    /// than the running one. This is DevBox's "update nginx".
    public static func update(settings: WebSettings, progress: (String) -> Void = { _ in }) -> OperationResult {
        let brew = "\(BrewReader.prefix)/bin/brew"
        guard FileManager.default.isExecutableFile(atPath: brew) else {
            return .failure("Homebrew is required to update nginx (brew not found at \(brew))")
        }
        let installed = Command.run(brew, ["list", "--formula", "nginx"], timeout: 30)
        let action = installed.ok ? "upgrade" : "install"
        progress("brew \(action) nginx — this can take a few minutes")
        let result = RuntimeInstaller.brewRun([action, "nginx"], timeout: 900)
        guard result.ok else {
            return .failure("brew \(action) nginx failed: \(result.trimmed)")
        }

        let brewBinary = "\(BrewReader.prefix)/opt/nginx/bin/nginx"
        guard FileManager.default.isExecutableFile(atPath: brewBinary) else {
            return .failure("brew finished, but no nginx binary appeared at \(brewBinary)")
        }
        let fresh = version(of: brewBinary)
        let current = active()?.version ?? "unknown"
        guard isNewer(fresh, than: current) else {
            return .success("nginx \(current) is already current (brew has \(fresh))")
        }
        return use(brewBinary, settings: settings)
    }

    /// A stable, user-editable include inside the generated http{} block. The
    /// generated nginx.conf is rewritten on every reload — this file is not.
    public static var userConfPath: String {
        WebRuntime.configDir.appendingPathComponent("nginx/user.conf").path
    }

    @discardableResult
    public static func ensureUserConf() -> Bool {
        let path = userConfPath
        if FileManager.default.fileExists(atPath: path) {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
                && !isDirectory.boolValue
        }
        WebRuntime.ensureDirs()
        let example = """
        # DevBox nginx user overrides — included inside the http{} block.
        # This file is never rewritten, so your customisation is safe here.
        # Example — a virtual host that is only yours to configure:
        #   server {
        #       listen 127.0.0.1:80;
        #       server_name custom.test;
        #       root /somewhere;
        #       return 404;
        #   }
        """
        do {
            try example.write(toFile: path, atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }
}
