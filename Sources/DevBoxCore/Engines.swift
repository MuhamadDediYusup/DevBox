import Darwin
import Foundation

// MARK: - Engine model

public enum EngineKind: String, CaseIterable, Hashable {
    case redis, mysql, postgresql, mariadb

    public var binary: String {
        switch self {
        case .redis: return "redis-server"
        case .mysql: return "mysqld"
        case .mariadb: return "mariadbd"
        case .postgresql: return "postgres"
        }
    }

    /// MariaDB ships `mariadbd` but some distributions only include `mysqld`.
    public var binaryCandidates: [String] {
        switch self {
        case .mariadb: return ["mariadbd", "mysqld"]
        default: return [binary]
        }
    }

    public var defaultPort: Int {
        switch self {
        case .redis: return 6379
        case .mysql, .mariadb: return 3306
        case .postgresql: return 5432
        }
    }

    public var displayName: String {
        switch self {
        case .redis: return "Redis"
        case .mysql: return "MySQL"
        case .mariadb: return "MariaDB"
        case .postgresql: return "PostgreSQL"
        }
    }
}

public struct EngineVersion: Identifiable, Hashable {
    public let kind: EngineKind
    public let version: String

    public init(kind: EngineKind, version: String) {
        self.kind = kind
        self.version = version
    }

    public var id: String { "\(kind.rawValue)-\(version)" }

    public var binDir: URL {
        // Resolve across roots: DBngin's shared dir first, then DevBox's own downloads.
        for root in SharedRoot.roots() {
            let candidate = root.appendingPathComponent(kind.rawValue)
                .appendingPathComponent(version)
                .appendingPathComponent("bin")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        if let brew = BrewReader.read().first(where: { $0.kind == kind && $0.version == version }),
           let directory = brew.binDir { return directory }
        return SharedRoot.url.appendingPathComponent(kind.rawValue)
            .appendingPathComponent(version)
            .appendingPathComponent("bin")
    }

    public var available: Bool {
        kind.binaryCandidates.contains {
            FileManager.default.fileExists(atPath: binDir.appendingPathComponent($0).path)
        }
    }
}

public struct ServiceInstance: Identifiable {
    public let id: UUID
    public let name: String
    public let engine: EngineVersion
    public var port: Int
    public var dataDir: URL

    public init(id: UUID, name: String, engine: EngineVersion, port: Int, dataDir: URL) {
        self.id = id
        self.name = name
        self.engine = engine
        self.port = port
        self.dataDir = dataDir
    }

    public var isRunning: Bool {
        ProcessSnapshot.isAlive(kind: engine.kind, port: port, dataDir: dataDir.path,
                                binDir: engine.binDir.path)
    }

    public var engineAvailable: Bool { engine.available }
}

// MARK: - Engine discovery

public enum SharedRoot {
    public static let url = URL(fileURLWithPath: "/Users/Shared/DBngin")

    /// DevBox's own downloaded engines live here.
    public static var ownURL: URL {
        Store.root.appendingPathComponent("shared", isDirectory: true)
    }

    public static func roots() -> [URL] { [url, ownURL] }

    private static let discoverLock = NSLock()
    private static var discoverCache: (at: Date, fingerprint: String, value: [EngineVersion])?
    static let discoverTTL: TimeInterval = 3

    /// Engines in the shared roots plus Homebrew. The shared-root scan is
    /// cached briefly, keyed on the mtimes of every root and `<root>/<kind>`
    /// dir: installs land by renaming a version dir into `<kind>/`, which
    /// bumps that mtime, so new engines still show up immediately.
    public static func discover() -> [EngineVersion] {
        let dirs = roots().flatMap { root in
            [root.path] + EngineKind.allCases.map { root.appendingPathComponent($0.rawValue).path }
        }
        let fingerprint = BrewReader.mtimeFingerprint(dirs)
        let now = Date()
        var shared: [EngineVersion]?
        discoverLock.lock()
        if let cached = discoverCache, cached.fingerprint == fingerprint,
           now >= cached.at, now.timeIntervalSince(cached.at) < discoverTTL {
            shared = cached.value
        }
        discoverLock.unlock()
        if shared == nil {
            let scanned = scanSharedRoots()
            discoverLock.lock()
            discoverCache = (now, fingerprint, scanned)
            discoverLock.unlock()
            shared = scanned
        }
        var found = shared ?? []
        for db in BrewReader.read() {
            let engine = EngineVersion(kind: db.kind, version: db.version)
            if db.engineAvailable && !found.contains(engine) { found.append(engine) }
        }
        return found.sorted { $0.version.compare($1.version, options: .numeric) == .orderedDescending }
    }

    static func scanSharedRoots() -> [EngineVersion] {
        var found: [EngineVersion] = []
        for root in roots() {
            for kind in EngineKind.allCases {
                let dir = root.appendingPathComponent(kind.rawValue)
                guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { continue }
                for entry in entries where !entry.hasPrefix(".") {
                    let binDir = dir.appendingPathComponent(entry).appendingPathComponent("bin")
                    let exists = kind.binaryCandidates.contains {
                        FileManager.default.fileExists(atPath: binDir.appendingPathComponent($0).path)
                    }
                    if exists {
                        let engine = EngineVersion(kind: kind, version: entry)
                        if !found.contains(engine) { found.append(engine) }
                    }
                }
            }
        }
        return found
    }
}

// MARK: - Engine installs

/// Installs engines from files.dbngin.com (the same plain zips DBngin downloads).
public enum EngineInstaller {
    // files.dbngin.com has no index; these are probed and verified. Extend when needed.
    public static let catalog: [EngineVersion] = [
        EngineVersion(kind: .redis, version: "7.0.0"),
        EngineVersion(kind: .mysql, version: "5.7.23"),
        EngineVersion(kind: .mysql, version: "8.4.2"),
        EngineVersion(kind: .mysql, version: "9.5.0_arm64"),
        EngineVersion(kind: .postgresql, version: "16.2"),
        EngineVersion(kind: .postgresql, version: "16.4"),
        EngineVersion(kind: .postgresql, version: "17.0"),
    ]

    public static func installed() -> Set<String> {
        Set(SharedRoot.discover().map(\.id))
    }

    /// Downloads and unzips into /Users/Shared/DBngin. Blocking; run off the main thread.
    @discardableResult
    public static func install(_ engine: EngineVersion,
                               progress: @escaping (String) -> Void = { _ in }) -> String {
        guard catalog.contains(engine) else { return "engine version is not in the verified catalog" }
        let kindSlug = engine.kind.rawValue
        let urlStr = "https://files.dbngin.com/binaries/\(kindSlug)/\(engine.version).zip"
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("devbox-engine-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: tmp) }

        progress("Downloading \(kindSlug) \(engine.version)…")
        let download = Command.run(
            "/usr/bin/curl",
            ["--silent", "--show-error", "--fail", "--location",
             "--proto", "=https", "--proto-redir", "=https",
             "--max-filesize", "536870912", "--max-time", "600",
             "--retry", "2", "--output", tmp.path, urlStr],
            timeout: 620
        )
        guard download.ok else {
            return "download failed: \(download.trimmed.prefix(160))"
        }
        guard let archiveSize = (try? FileManager.default.attributesOfItem(atPath: tmp.path)[.size]) as? NSNumber,
              archiveSize.intValue > 0, archiveSize.int64Value <= 536_870_912 else {
            return "downloaded engine archive is empty or exceeds 512 MiB"
        }

        progress("Extracting…")
        // The zips' dylibs bake absolute paths to /Users/Shared/DBngin/<kind>/<ver>/lib,
        // so extracting there makes them work unmodified (and DBngin reuses them).
        let dest = SharedRoot.url.appendingPathComponent(kindSlug, isDirectory: true)
        let final = dest.appendingPathComponent(engine.version)
        if FileManager.default.fileExists(atPath: final.path) {
            let existingBin = final.appendingPathComponent("bin", isDirectory: true)
            let complete = engine.kind.binaryCandidates.contains {
                FileManager.default.isExecutableFile(atPath: existingBin.appendingPathComponent($0).path)
            }
            if complete {
                progress("\(kindSlug) \(engine.version) is already installed")
                return "ok"
            }
            return "target exists but is incomplete; move \(final.path) aside before retrying"
        }
        let staging = dest.appendingPathComponent(".staging-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            return "can't create \(dest.path): \(error.localizedDescription)"
        }
        defer { try? FileManager.default.removeItem(at: staging) }

        let unzip = Command.run("/usr/bin/ditto", ["-x", "-k", tmp.path, staging.path], timeout: 300)
        guard unzip.ok else {
            return "extract failed: \(unzip.trimmed.prefix(200))"
        }
        let extracted = staging.appendingPathComponent(engine.version)
        let bin = extracted.appendingPathComponent("bin")
        let binaries = engine.kind.binaryCandidates.map { bin.appendingPathComponent($0).path }
        guard binaries.contains(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return "unexpected zip layout (no \(bin.path))"
        }

        let lockPath = dest.appendingPathComponent(".install-\(engine.version).lock").path
        let lockFD = Darwin.open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW, mode_t(0o600))
        guard lockFD >= 0 else {
            return "couldn't lock engine install: \(String(cString: strerror(errno)))"
        }
        defer { _ = flock(lockFD, LOCK_UN); close(lockFD) }
        guard flock(lockFD, LOCK_EX) == 0 else {
            return "couldn't lock engine install: \(String(cString: strerror(errno)))"
        }
        if FileManager.default.fileExists(atPath: final.path) {
            let complete = engine.kind.binaryCandidates.contains {
                FileManager.default.isExecutableFile(atPath: final.appendingPathComponent("bin/\($0)").path)
            }
            if complete { return "ok" }
            return "target exists but is incomplete; move \(final.path) aside before retrying"
        }

        do {
            try FileManager.default.moveItem(at: extracted, to: final)
        } catch {
            return "install failed: \(error.localizedDescription)"
        }
        progress("Installed \(kindSlug) \(engine.version)")
        return "ok"
    }
}

// MARK: - Engine lifecycle

/// Start/stop primitives shared by DevBox-native and DBngin fallback instances.
enum EngineProcess {
    static func bindArguments(for kind: EngineKind) -> [String] {
        switch kind {
        case .mysql, .mariadb:
            return ["--bind-address=127.0.0.1"]
        case .redis, .postgresql:
            return []
        }
    }

    /// MySQL X uses a process-global default socket (`/tmp/mysqlx.sock`) and
    /// port (33060). Multiple local MySQL instances then log bind errors even
    /// though the classic protocol is healthy. DevBox exposes the classic
    /// MySQL protocol only, so keep the optional listener disabled.
    ///
    /// The performance schema alone holds about 240 MB in an idle MySQL 9.5.
    /// Redis wakes 10 times a second by default; once is enough for local work
    /// and only delays the cleanup of expired keys nobody reads.
    static func optionalArguments(for kind: EngineKind) -> [String] {
        switch kind {
        case .mysql: return ["--mysqlx=OFF", "--performance-schema=OFF"]
        case .redis: return ["--hz", "1"]
        case .mariadb, .postgresql: return []
        }
    }

    static func start(kind: EngineKind, binDir: URL, dataDir: URL, port: Int, name: String) -> OperationResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: binDir.path) else {
            return .failure("Engine binaries are missing at \(binDir.path)")
        }
        do {
            try fm.createDirectory(at: dataDir, withIntermediateDirectories: true)
        } catch {
            return .failure("Can't create \(dataDir.path): \(error.localizedDescription)")
        }

        let basedir = binDir.deletingLastPathComponent()
        for log in ["redis.log", "mysqld.log", "postgres.log"] {
            LogRotation.rotateIfNeeded(dataDir.appendingPathComponent(log).path)
        }

        switch kind {
        case .redis:
            let binary = binDir.appendingPathComponent("redis-server")
            guard fm.fileExists(atPath: binary.path) else { return .failure("Missing redis-server") }
            let log = dataDir.appendingPathComponent("redis.log")
            let result = Command.run(binary.path, [
                "--port", "\(port)",
                "--bind", "127.0.0.1", "::1",
                "--dir", dataDir.path,
                "--daemonize", "yes",
                // Keep existing RDB snapshots readable, and persist changes
                // periodically as well as on an orderly shutdown.
                "--save", "60", "1",
                "--logfile", log.path,
            ] + optionalArguments(for: kind), timeout: 20)
            return result.ok
                ? .success("Started \(name)")
                : startFailure(name, result)

        case .mysql, .mariadb:
            let binary = firstExisting(kind.binaryCandidates.map { binDir.appendingPathComponent($0) })
                ?? binDir.appendingPathComponent(kind.binary)
            guard fm.fileExists(atPath: binary.path) else {
                return .failure("Missing \(binary.lastPathComponent)")
            }

            let initialized = fm.fileExists(atPath: dataDir.appendingPathComponent("mysql").path)
                || fm.fileExists(atPath: dataDir.appendingPathComponent("ibdata1").path)
            if !initialized {
                let initResult: CommandResult
                if kind == .mariadb {
                    guard let installer = firstExisting(["mariadb-install-db", "mysql_install_db"]
                        .map({ binDir.appendingPathComponent($0) })) else {
                        return .failure("""
                        Can't initialize \(name): this MariaDB build has no mariadb-install-db. \
                        Create the instance from DBngin, or initialize the data dir manually.
                        """)
                    }
                    initResult = Command.run(installer.path, [
                        "--datadir=\(dataDir.path)",
                        "--basedir=\(basedir.path)",
                        "--auth-root-authentication-method=normal",
                    ], timeout: 180)
                } else {
                    initResult = Command.run(binary.path, [
                        "--initialize-insecure",
                        "--datadir=\(dataDir.path)",
                        "--basedir=\(basedir.path)",
                    ], timeout: 180)
                }
                guard initResult.ok else {
                    return .failure("Couldn't initialize \(name): \(initResult.trimmed)")
                }
            }

            let socket = "/tmp/devbox-\(kind.rawValue)-\(port).sock"
            let pidFile = dataDir.appendingPathComponent("mysqld.pid")
            let log = dataDir.appendingPathComponent("mysqld.log")
            var arguments = [
                "--datadir=\(dataDir.path)",
                "--port=\(port)",
                "--socket=\(socket)",
                "--pid-file=\(pidFile.path)",
                "--log-error=\(log.path)",
                "--basedir=\(basedir.path)",
            ]
            arguments += bindArguments(for: kind)
            arguments += optionalArguments(for: kind)

            if kind == .mysql {
                arguments.append("--daemonize")
                let result = Command.run(binary.path, arguments, timeout: 120)
                return result.ok
                    ? .success("Started \(name)")
                    : startFailure(name, result)
            }

            // MariaDB has no --daemonize; spawn it detached and confirm it is alive.
            let spawned = Command.spawnDetached(binary.path, arguments, logURL: log)
            guard spawned.ok else {
                return startFailure(name, spawned)
            }
            if Backoff.wait(timeout: 2, maxInterval: 0.1, {
                ProcessSnapshot.refresh()
                return ProcessSnapshot.isAlive(kind: kind, port: port, dataDir: dataDir.path)
            }) {
                return .success("Started \(name)")
            }
            let logText = LogTail.tail(path: log.path, lines: 20) ?? ""
            let tail = String(logText.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300))
            return .failure("Couldn't start \(name): \(tail)")

        case .postgresql:
            let initdb = binDir.appendingPathComponent("initdb")
            let pgCtl = binDir.appendingPathComponent("pg_ctl")
            guard fm.fileExists(atPath: initdb.path), fm.fileExists(atPath: pgCtl.path) else {
                return .failure("PostgreSQL binaries are incomplete at \(binDir.path)")
            }
            if !fm.fileExists(atPath: dataDir.appendingPathComponent("PG_VERSION").path) {
                let initResult = Command.run(initdb.path, ["-D", dataDir.path], timeout: 180)
                guard initResult.ok else {
                    return .failure("Couldn't initialize \(name): \(initResult.trimmed)")
                }
            }
            let log = dataDir.appendingPathComponent("postgres.log")
            let result = Command.run(pgCtl.path, [
                "-D", dataDir.path,
                "-l", log.path,
                "-o", "-p \(port) -h 127.0.0.1,::1 -k /tmp",
                "-w", "start",
            ], timeout: 120)
            return result.ok
                ? .success("Started \(name)")
                : startFailure(name, result)
        }
    }

    private static func startFailure(_ name: String, _ result: CommandResult) -> OperationResult {
        if result.output.contains("Bad CPU type") {
            return .failure("""
            Can't start \(name): this engine build is Intel-only and Rosetta 2 is not installed. \
            Install it with: softwareupdate --install-rosetta
            """)
        }
        return .failure("Couldn't start \(name): \(result.trimmed)")
    }

    static func stop(kind: EngineKind, binDir: URL, dataDir: URL, port: Int, name: String) -> OperationResult {
        ProcessSnapshot.refresh()
        guard ProcessSnapshot.isAlive(kind: kind, port: port, dataDir: dataDir.path,
                                      binDir: binDir.path) else {
            return .success("\(name) is already stopped")
        }

        switch kind {
        case .redis:
            let cli = binDir.appendingPathComponent("redis-cli")
            guard FileManager.default.fileExists(atPath: cli.path) else {
                return .failure("Missing redis-cli")
            }
            let identity = Command.run(cli.path, [
                "-h", "127.0.0.1", "-p", "\(port)", "--raw", "CONFIG", "GET", "dir",
            ], timeout: 10)
            guard identity.ok,
                  let reportedDir = identity.output.split(separator: "\n").last.map(String.init),
                  canonicalPath(reportedDir) == canonicalPath(dataDir.path) else {
                return .failure("Couldn't verify that Redis on port \(port) uses \(dataDir.path); left it running")
            }
            let result = Command.run(cli.path, ["-h", "127.0.0.1", "-p", "\(port)", "shutdown", "save"], timeout: 15)
            if result.ok || result.output.contains("Could not connect")
                || result.output.contains("Connection refused") {
                return .success("Stopped \(name)")
            }
            return .failure("Couldn't stop \(name): \(result.trimmed)")

        case .mysql, .mariadb:
            guard let pid = ProcessSnapshot.findProcessID(
                kind: kind, port: port, dataDir: dataDir.path, binDir: binDir.path
            ) else {
                return .failure("Couldn't safely identify the running process for \(name)")
            }
            guard kill(pid, SIGTERM) == 0 else {
                return .failure("Couldn't stop \(name): \(String(cString: strerror(errno)))")
            }
            return .success("Stopping \(name)…")

        case .postgresql:
            guard let pid = ProcessSnapshot.findProcessID(
                kind: kind, port: port, dataDir: dataDir.path, binDir: binDir.path
            ) else {
                return .failure("Couldn't safely identify the running process for \(name)")
            }
            // SIGINT is PostgreSQL's fast-shutdown signal. This avoids trusting
            // a user-editable postmaster.pid through `pg_ctl stop`.
            guard kill(pid, SIGINT) == 0 else {
                return .failure("Couldn't stop \(name): \(String(cString: strerror(errno)))")
            }
            return .success("Stopping \(name)…")
        }
    }

    static func firstExisting(_ candidates: [URL]) -> URL? {
        candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }
}

// MARK: - DevBox-native instances

public enum ServiceManager {
    public static func createInstance(name: String, engine: EngineVersion, port: Int) throws -> ServiceInstance {
        let existing = Store.load()
        if let error = InstanceValidation.validate(
            name: name,
            port: port,
            existingNames: Set(existing.map { $0.name }),
            existingPorts: Set(existing.map { $0.port })
        ) {
            throw DevBoxError(error)
        }

        let safeName = name.replacingOccurrences(of: "/", with: "_")
        let dataDir = Store.root
            .appendingPathComponent("Engines/\(engine.kind.rawValue)-\(engine.version)/\(safeName)")
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        return ServiceInstance(id: UUID(), name: name, engine: engine, port: port, dataDir: dataDir)
    }

    public static func start(_ inst: ServiceInstance) -> OperationResult {
        guard inst.engineAvailable else {
            return .failure("Engine \(inst.engine.kind.displayName) \(inst.engine.version) is missing. Reinstall it first.")
        }
        // Starting a second daemon on the same datadir cannot succeed: InnoDB
        // waits for the file lock, then exits. Adopt the process that is already
        // serving the instance instead of reporting a misleading start failure.
        ProcessSnapshot.refresh()
        if inst.isRunning {
            return .success("\(inst.name) is already running")
        }
        let started = EngineProcess.start(
            kind: inst.engine.kind,
            binDir: inst.engine.binDir,
            dataDir: inst.dataDir,
            port: inst.port,
            name: inst.name
        )
        guard started.ok else { return started }
        return waitFor(inst, alive: true, timeout: 5)
            ? started
            : .failure("Couldn't start \(inst.name): the engine exited during startup")
    }

    public static func stop(_ inst: ServiceInstance) -> OperationResult {
        let stopped = EngineProcess.stop(
            kind: inst.engine.kind,
            binDir: inst.engine.binDir,
            dataDir: inst.dataDir,
            port: inst.port,
            name: inst.name
        )
        guard stopped.ok else { return stopped }
        let stopTimeout: TimeInterval = inst.engine.kind == .postgresql ? 60 : 15
        return waitFor(inst, alive: false, timeout: stopTimeout)
            ? .success("Stopped \(inst.name)")
            : .failure("\(inst.name) is still running after stop")
    }

    private static func waitFor(_ inst: ServiceInstance, alive expected: Bool,
                                timeout: TimeInterval) -> Bool {
        Backoff.wait(timeout: timeout, initial: 0.05, maxInterval: 0.2) {
            ProcessSnapshot.refresh()
            return ProcessSnapshot.isAlive(
                kind: inst.engine.kind,
                port: inst.port,
                dataDir: inst.dataDir.path,
                binDir: inst.engine.binDir.path
            ) == expected
        }
    }

    /// Removes the instance record and its data dir (DevBox-native instances only).
    public static func deleteInstance(_ inst: ServiceInstance) throws {
        ProcessSnapshot.refresh()
        guard !inst.isRunning else {
            throw DevBoxError("Stop \(inst.name) before deleting it")
        }
        let rootURL = Store.root.appendingPathComponent("Engines", isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        let dataURL = inst.dataDir.standardizedFileURL
        let resolvedDataURL = dataURL.resolvingSymlinksInPath().standardizedFileURL
        let root = rootURL.path
        let dataPath = resolvedDataURL.path
        guard dataURL.path == resolvedDataURL.path else {
            throw DevBoxError("Refusing to delete data through a symbolic link")
        }
        guard dataPath.hasPrefix(root + "/") else {
            throw DevBoxError("Refusing to delete data outside DevBox's engine directory")
        }

        let tombstone = inst.dataDir.deletingLastPathComponent()
            .appendingPathComponent(".deleting-\(inst.id.uuidString)", isDirectory: true)
        let fm = FileManager.default
        let hasData = fm.fileExists(atPath: inst.dataDir.path)
        var dataStaged = false
        var stagingError: Error?
        do {
            try Store.removeTransaction(id: inst.id) {
                guard hasData else { return }
                do {
                    try fm.moveItem(at: inst.dataDir, to: tombstone)
                    dataStaged = true
                } catch {
                    stagingError = error
                    throw error
                }
            }
        } catch {
            if dataStaged {
                do {
                    try fm.moveItem(at: tombstone, to: inst.dataDir)
                } catch {
                    throw DevBoxError("Couldn't commit instance removal or restore \(inst.name)'s data; it remains at \(tombstone.path): \(error.localizedDescription)")
                }
            }
            if let stagingError {
                throw DevBoxError("Couldn't stage \(inst.name)'s data for deletion: \(stagingError.localizedDescription)")
            }
            throw DevBoxError(hasData
                ? "Couldn't update instances.json; \(inst.name)'s data remains in place and its record is unchanged"
                : "Couldn't update instances.json; the instance record is unchanged")
        }

        if hasData {
            do {
                try fm.removeItem(at: tombstone)
            } catch {
                throw DevBoxError("Removed \(inst.name) from DevBox, but data remains at \(tombstone.path): \(error.localizedDescription)")
            }
        }
    }
}
