import Darwin
import Foundation

// MARK: - Unified inventory model

public enum ExternalSource: String {
    case devbox, dbngin, brew
}

/// One manageable database instance, wherever it came from.
public struct ManagedDB: Identifiable, Equatable {
    public let id: String
    public let name: String
    public let kind: EngineKind
    public let version: String
    public let port: Int
    public let source: ExternalSource
    public let binDir: URL?
    public let dataDir: URL
    public let serviceName: String?
    /// Snapshot value, refreshed by `DBInventory`. Kept stored so the UI never
    /// re-runs `ps`/regex work while rendering a table or menu.
    public var running: Bool

    public init(id: String, name: String, kind: EngineKind, version: String, port: Int,
                source: ExternalSource, binDir: URL?, dataDir: URL,
                serviceName: String?, running: Bool = false) {
        self.id = id
        self.name = name
        self.kind = kind
        self.version = version
        self.port = port
        self.source = source
        self.binDir = binDir
        self.dataDir = dataDir
        self.serviceName = serviceName
        self.running = running
    }

    public var isRunning: Bool { running }

    public var engineAvailable: Bool {
        guard let binDir else { return false }
        return kind.binaryCandidates.contains {
            FileManager.default.fileExists(atPath: binDir.appendingPathComponent($0).path)
        }
    }
}

// MARK: - Liveness snapshots

/// Reads the process table straight from the kernel instead of forking `/bin/ps`:
/// ~2 ms versus ~36 ms, with no fork, no pipe and no output buffer to parse.
///
/// Only pids whose executable is a database binary are asked for their argument
/// vector (`KERN_PROCARGS2`), so the cost does not grow with the process count.
/// A database process run by a *hardened* or other-user context can hide its
/// argv; the caller then falls back to `/bin/ps` for that refresh.
enum ProcessTable {
    static let binaryNames: Set<String> = [
        "redis-server", "mysqld", "mariadbd", "postgres", "postmaster",
    ]

    /// `ps -axo command`-style lines for database processes only.
    static func databaseCommandLines() -> [String]? {
        let capacity = Int(proc_listallpids(nil, 0))
        guard capacity > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: capacity + 64)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard filled > 0 else { return nil }

        var lines: [String] = []
        var sawUnreadable = false
        var path = [CChar](repeating: 0, count: 4096)
        for index in 0..<min(Int(filled), pids.count) {
            let pid = pids[index]
            guard pid > 0 else { continue }
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
            let executable = String(cString: path)
            guard binaryNames.contains((executable as NSString).lastPathComponent) else { continue }
            if let arguments = ProcessTable.arguments(of: pid) {
                lines.append(arguments.joined(separator: " "))
            } else {
                // Hardened/zombie processes hide their argv; treat an unreadable
                // database process as "unknown" so the caller falls back to `ps`.
                sawUnreadable = true
            }
        }
        // One unreadable engine is enough to make the snapshot incomplete. A
        // caller may be checking that engine specifically, so force the slower
        // `ps` fallback even when other engines were readable.
        if sawUnreadable { return nil }
        return lines
    }

    static func arguments(of pid: pid_t) -> [String]? {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4, size <= 1 << 20 else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return nil }
        return decodeArgv(Array(buffer[0..<size]))
    }

    /// `KERN_PROCARGS2` layout: `argc`, executable path, null padding, then the
    /// `argc` null-terminated arguments.
    static func decodeArgv(_ buffer: [UInt8]) -> [String]? {
        guard buffer.count > 4 else { return nil }
        let argc = Int(buffer[0]) | Int(buffer[1]) << 8 | Int(buffer[2]) << 16 | Int(buffer[3]) << 24
        guard argc > 0 else { return nil }

        var index = 4
        while index < buffer.count, buffer[index] != 0 { index += 1 }
        while index < buffer.count, buffer[index] == 0 { index += 1 }

        var arguments: [String] = []
        while arguments.count < argc, index < buffer.count {
            let start = index
            while index < buffer.count, buffer[index] != 0 { index += 1 }
            if let text = String(bytes: buffer[start..<index], encoding: .utf8) {
                arguments.append(text)
            }
            index += 1
        }
        return arguments.isEmpty ? nil : arguments
    }
}

/// One process-table snapshot per refresh; all process checks run against its
/// lines, grouped by engine so a scan with N databases does not re-search the
/// whole table N times.
public enum ProcessSnapshot {
    private struct Grouped {
        var postgres: [String] = []
        var mysql: [String] = []
        var redis: [String] = []

        func lines(for kind: EngineKind) -> [String] {
            switch kind {
            case .postgresql: return postgres
            case .mysql, .mariadb: return mysql
            case .redis: return redis
            }
        }
    }

    private static var grouped = Grouped()
    private static var valid = false
    private static var refreshedAt = Date.distantPast
    private static let lock = NSLock()

    /// Shared-snapshot window: callers polling on UI timers reuse one process
    /// table read instead of each paying for their own.
    public static let sharedWindow: TimeInterval = 2

    /// Refreshes only when the snapshot is older than `maxAge` (or invalid).
    public static func refreshIfStale(maxAge: TimeInterval = sharedWindow) {
        lock.lock()
        let fresh = valid && Date().timeIntervalSince(refreshedAt) < maxAge
        lock.unlock()
        if !fresh { refresh() }
    }

    public static func refresh() {
        var fresh = Grouped()
        var usable = true

        if let lines = ProcessTable.databaseCommandLines() {
            group(lines, into: &fresh)
        } else {
            // A database process was not readable (e.g. started by another user):
            // fall back to the slower but always-readable `ps`.
            let result = Command.run("/bin/ps", ["-axo", "command"], timeout: 10)
            usable = result.ok
            if result.ok {
                group(result.output.split(separator: "\n").map(String.init), into: &fresh)
            }
        }

        lock.lock()
        grouped = fresh
        valid = usable
        refreshedAt = Date()
        lock.unlock()
    }

    private static func group(_ lines: [String], into fresh: inout Grouped) {
        for text in lines {
            if text.contains("postgres") { fresh.postgres.append(text) }
            if text.contains("mysqld") || text.contains("mariadbd") { fresh.mysql.append(text) }
            if text.contains("redis-server") { fresh.redis.append(text) }
        }
    }

    private static func snapshot(for kind: EngineKind) -> [String] {
        lock.lock()
        let cached = valid
        let current = grouped.lines(for: kind)
        lock.unlock()
        if cached { return current }
        refresh()
        lock.lock()
        let fresh = grouped.lines(for: kind)
        lock.unlock()
        return fresh
    }

    public static func isAlive(kind: EngineKind, port: Int, dataDir: String,
                               binDir: String? = nil) -> Bool {
        snapshot(for: kind).contains {
            matches($0, kind: kind, port: port, dataDir: dataDir, binDir: binDir)
        }
    }

    public static func matches(_ line: String, kind: EngineKind, port: Int,
                               dataDir: String, binDir: String? = nil) -> Bool {
        switch kind {
        case .postgresql:
            guard containsArgument(line, "-D \(dataDir)") else { return false }
            // Homebrew's launchd job starts postgres with no `-p` at all; the
            // port then comes from postgresql.conf, which the caller already
            // resolved. Only an explicit `-p` can prove another instance.
            guard let stated = commandLineValue(of: "-p", in: line) else { return true }
            return Int(stated) == port
        case .mysql, .mariadb:
            guard line.contains("mysqld") || line.contains("mariadbd") else { return false }
            guard containsArgument(line, "--datadir=\(dataDir)") else { return false }
            // Homebrew's mysqld likewise takes its port from my.cnf and may
            // not carry `--port` on the command line.
            guard let stated = commandLineValue(of: "--port", in: line) else { return true }
            return Int(stated) == port
        case .redis:
            guard line.contains("redis-server") else { return false }
            if let binDir, !containsArgument(line, "\(binDir)/redis-server") { return false }
            return containsPort(line, port: port)
        }
    }

    /// Finds a PID only when the kernel executable path and full instance
    /// arguments agree. PID files live beside user-owned data and are not a
    /// trustworthy source for a signal target.
    static func findProcessID(kind: EngineKind, port: Int, dataDir: String,
                              binDir: String? = nil) -> pid_t? {
        let capacity = Int(proc_listallpids(nil, 0))
        guard capacity > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: capacity + 64)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard filled > 0 else { return nil }
        var path = [CChar](repeating: 0, count: 4096)

        for index in 0..<min(Int(filled), pids.count) {
            let pid = pids[index]
            guard pid > 1, proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
            let executablePath = String(cString: path)
            let executableName = (executablePath as NSString).lastPathComponent
            guard kind.binaryCandidates.contains(executableName) else { continue }
            if let binDir {
                let actualDirectory = URL(fileURLWithPath: executablePath)
                    .deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
                let expectedDirectory = URL(fileURLWithPath: binDir, isDirectory: true)
                    .resolvingSymlinksInPath().standardizedFileURL.path
                guard actualDirectory == expectedDirectory else { continue }
            }
            guard let arguments = ProcessTable.arguments(of: pid) else { continue }
            let line = arguments.joined(separator: " ")
            if matches(line, kind: kind, port: port, dataDir: dataDir, binDir: binDir) {
                return pid
            }
        }
        return nil
    }

    static func containsArgument(_ line: String, _ argument: String) -> Bool {
        guard !argument.isEmpty else { return false }
        var searchStart = line.startIndex
        while let range = line.range(of: argument, range: searchStart..<line.endIndex) {
            let startsArgument = range.lowerBound == line.startIndex
                || line[line.index(before: range.lowerBound)].isWhitespace
            let endsArgument = range.upperBound == line.endIndex
                || line[range.upperBound].isWhitespace
            if startsArgument && endsArgument { return true }
            searchStart = range.upperBound
        }
        return false
    }

    /// Value of a flag in a joined command line: `-p 5432` or `--port=3306`.
    static func commandLineValue(of flag: String, in line: String) -> String? {
        var searchStart = line.startIndex
        while let range = line.range(of: flag, range: searchStart..<line.endIndex) {
            let startsArgument = range.lowerBound == line.startIndex
                || line[line.index(before: range.lowerBound)].isWhitespace
            if startsArgument {
                let after = line[range.upperBound...]
                if after.hasPrefix("=") {
                    let value = String(after.dropFirst().prefix { !$0.isWhitespace })
                    if !value.isEmpty { return value }
                } else if let first = after.first, first == " " || first == "\t",
                          let next = after.firstIndex(where: { !$0.isWhitespace }) {
                    let value = String(line[next..<after.endIndex].prefix { !$0.isWhitespace })
                    if !value.isEmpty { return value }
                }
            }
            searchStart = range.upperBound
        }
        return nil
    }

    /// Matches `:6379` but not `:63790` or `:16379`.
    public static func containsPort(_ line: String, port: Int) -> Bool {
        let token = ":\(port)"
        var searchStart = line.startIndex
        while let range = line.range(of: token, range: searchStart..<line.endIndex) {
            if range.upperBound == line.endIndex { return true }
            let next = line[range.upperBound]
            if next == " " || next == "\t" { return true }
            searchStart = range.upperBound
        }
        return false
    }

    // MARK: php-fpm / nginx / dnsmasq masters

    /// Command lines for the web-server processes DevBox manages. Kept separate
    /// from the database snapshot so a database refresh never pays for it.
    private static var webLines: [String] = []
    private static var webValid = false
    private static let webLock = NSLock()

    /// One libproc pass over php-fpm, nginx and dnsmasq masters.
    public static func refreshPhp() {
        var lines: [String] = []
        let capacity = Int(proc_listallpids(nil, 0))
        if capacity > 0 {
            var pids = [pid_t](repeating: 0, count: capacity + 64)
            let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
            var path = [CChar](repeating: 0, count: 4096)
            let wanted: Set<String> = ["php-fpm", "nginx", "dnsmasq", "nginx-arm64", "dnsmasq-arm64"]
            for index in 0..<min(Int(filled), pids.count) {
                let pid = pids[index]
                guard pid > 0 else { continue }
                guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
                let executable = String(cString: path)
                guard wanted.contains((executable as NSString).lastPathComponent) else { continue }
                if let arguments = ProcessTable.arguments(of: pid) {
                    lines.append(arguments.joined(separator: " "))
                }
            }
        }
        webLock.lock()
        webLines = lines
        webValid = true
        webLock.unlock()
    }

    /// pid of the php-fpm master whose `--fpm-config` matches, if any.
    ///
    /// php-fpm rewrites its own process title to
    /// `php-fpm: master process (/path/to/conf)`, so the config path is in argv[1]
    /// rather than after a `--fpm-config` flag. The executable is `php85-fpm`,
    /// not `php-fpm`, so matching is on the argv path and a `php` name prefix.
    public static func phpMasterPid(configPath: String) -> pid_t? {
        let capacity = Int(proc_listallpids(nil, 0))
        guard capacity > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: capacity + 64)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        var path = [CChar](repeating: 0, count: 4096)

        for index in 0..<min(Int(filled), pids.count) {
            let pid = pids[index]
            guard pid > 0 else { continue }
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
            let name = (String(cString: path) as NSString).lastPathComponent
            guard name.hasPrefix("php"), name.contains("fpm") else { continue }
            guard let arguments = ProcessTable.arguments(of: pid) else { continue }
            if arguments.contains(where: { $0.contains(configPath) }) { return pid }
        }
        return nil
    }

    static func findPid(matching needle: String, executable: String) -> pid_t? {
        let capacity = Int(proc_listallpids(nil, 0))
        guard capacity > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: capacity + 64)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        var path = [CChar](repeating: 0, count: 4096)
        for index in 0..<min(Int(filled), pids.count) {
            let pid = pids[index]
            guard pid > 0 else { continue }
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
            let name = (String(cString: path) as NSString).lastPathComponent
            guard name == executable || name.hasPrefix(executable + "-") else { continue }
            guard let arguments = ProcessTable.arguments(of: pid) else { continue }
            if containsPathArgument(arguments, path: needle) { return pid }
        }
        return nil
    }

    public static func processArguments(of pid: pid_t) -> [String]? {
        ProcessTable.arguments(of: pid)
    }

    public static func containsPathArgument(_ arguments: [String], path: String) -> Bool {
        guard !path.isEmpty else { return false }
        if arguments.contains(path) { return true }
        let command = arguments.joined(separator: " ")
        var searchStart = command.startIndex
        while let range = command.range(of: path, range: searchStart..<command.endIndex) {
            let beginsAtBoundary = range.lowerBound == command.startIndex
                || command[command.index(before: range.lowerBound)].isWhitespace
                || command[command.index(before: range.lowerBound)] == "\""
            let endsAtBoundary = range.upperBound == command.endIndex
                || command[range.upperBound].isWhitespace
                || command[range.upperBound] == "\""
            if beginsAtBoundary && endsAtBoundary { return true }
            searchStart = range.upperBound
        }
        return false
    }

    /// Is a process with this executable path running? Matches both a plain
    /// name (`nginx`) and Herd's suffixed builds (`nginx-arm64`).
    public static func isRunning(executableSuffix: String) -> Bool {
        runningExecutables([executableSuffix]).contains(executableSuffix)
    }

    /// Check several names in a single process-table pass.
    public static func runningExecutables(_ executableNames: Set<String>) -> Set<String> {
        guard !executableNames.isEmpty else { return [] }
        let capacity = Int(proc_listallpids(nil, 0))
        guard capacity > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: capacity + 64)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        var path = [CChar](repeating: 0, count: 4096)
        var found: Set<String> = []
        for index in 0..<min(Int(filled), pids.count) {
            let pid = pids[index]
            guard pid > 0 else { continue }
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
            let name = (String(cString: path) as NSString).lastPathComponent
            for executable in executableNames where name == executable || name.hasPrefix(executable + "-") {
                found.insert(executable)
            }
            if found.count == executableNames.count { break }
        }
        return found
    }
}

/// One `launchctl list` per refresh. Homebrew services are `homebrew.mxcl.<formula>`
/// and DBngin uses `com.tinyapp.DBngin.*`; checking the label is ~7 ms versus
/// ~630 ms for `brew services list`.
public enum LaunchdSnapshot {
    private static var labels: Set<String> = []
    private static var runningLabels: Set<String> = []
    private static var valid = false
    private static let lock = NSLock()

    public static func refresh() {
        let result = Command.run("/bin/launchctl", ["list"], timeout: 10)
        let parsed = result.ok ? parseBoth(result.output) : (Set<String>(), Set<String>())
        lock.lock()
        labels = parsed.0
        runningLabels = parsed.1
        valid = result.ok
        lock.unlock()
    }

    private static func ensureFresh() {
        lock.lock()
        let cached = valid
        lock.unlock()
        if !cached { refresh() }
    }

    private static func parseBoth(_ output: String) -> (Set<String>, Set<String>) {
        var all = Set<String>()
        var running = Set<String>()
        for line in output.split(separator: "\n").dropFirst() {
            let fields = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            guard let label = fields.last else { continue }
            let name = String(label)
            all.insert(name)
            // A loaded-but-crashed job shows `-` instead of a PID.
            if fields.count >= 3, fields[0] != "-" { running.insert(name) }
        }
        return (all, running)
    }

    public static func parse(_ output: String) -> Set<String> {
        parseBoth(output).0
    }

    /// Labels with a real PID; a loaded-but-crashed job shows `-` instead.
    public static func parseRunning(_ output: String) -> Set<String> {
        parseBoth(output).1
    }

    public static func isLoaded(_ label: String) -> Bool {
        ensureFresh()
        lock.lock()
        defer { lock.unlock() }
        return labels.contains(label)
    }

    public static func isRunning(_ label: String) -> Bool {
        ensureFresh()
        lock.lock()
        defer { lock.unlock() }
        return runningLabels.contains(label)
    }

    /// Homebrew services used `homebrew.mxcl.<formula>` for years; newer
    /// versions also register `sh.brew.<formula>`.
    public static func brewLabels(for formula: String) -> [String] {
        ["homebrew.mxcl.\(formula)", "sh.brew.\(formula)"]
    }
}

// MARK: - DBngin

public enum DBnginReader {
    static var plistURL: URL {
        if let path = ProcessInfo.processInfo.environment["DEVBOX_DBNGIN_PLIST"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        let base = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support"))
        return base.appendingPathComponent("com.tinyapp.DBngin/Data/DBEngines.plist")
    }

    public static func read() -> [ManagedDB] {
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListDecoder().decode([DBnginEngine].self, from: data) else { return [] }
        return plist.compactMap { engine in
            guard let kind = engineKind(fromType: engine.type) else { return nil }
            // `Binaries` points at <version root>; normalize to the directory holding binaries.
            let binDir = URL(fileURLWithPath: engine.binaries).appendingPathComponent("bin")
            return ManagedDB(
                id: "dbngin-\(engine.id)",
                name: engine.name,
                kind: kind,
                version: engine.version,
                port: Int(engine.port).flatMap { (1...65535).contains($0) ? $0 : nil } ?? kind.defaultPort,
                source: .dbngin,
                binDir: binDir,
                dataDir: URL(fileURLWithPath: engine.dbPath),
                // launchd label DBngin registers per engine.
                serviceName: "com.tinyapp.DBngin.\(launchdSlug(type: engine.type))-\(engine.id)"
            )
        }
    }

    /// DBngin's launchd labels use "redis-server" for Redis, "mysqld" for MySQL,
    /// "postgresql" for PostgreSQL.
    static func launchdSlug(type: String) -> String {
        switch type.lowercased() {
        case "redis": return "redis-server"
        case "mysql": return "mysqld"
        case "postgresql": return "postgresql"
        case "mariadb": return "mariadbd"
        default: return type.lowercased()
        }
    }

    static func engineKind(fromType type: String) -> EngineKind? {
        switch type.lowercased() {
        case "redis": return .redis
        case "mysql": return .mysql
        case "mariadb": return .mariadb
        case "postgresql", "postgres": return .postgresql
        default: return nil
        }
    }

    /// Start/stop through DBngin's own launchd services. Its jobs use keepalive=true,
    /// so killing the process directly gets respawned instantly.
    ///
    /// Some DBngin jobs declare `UserName = _mysql`; launchd then refuses to run
    /// them when the data dir lives under a private home folder. `bootstrap`
    /// still succeeds, so the process is verified and, if it never comes up, the
    /// job is booted out and the engine is started directly as the current user.
    public static func start(_ db: ManagedDB) -> OperationResult {
        let uid = getuid()
        ProcessSnapshot.refresh()
        if ProcessSnapshot.isAlive(
            kind: db.kind, port: db.port, dataDir: db.dataDir.path
        ) {
            return .success("\(db.name) is already running")
        }

        if let label = db.serviceName {
            let enginePlist = db.dataDir.appendingPathComponent("\(label).plist")
            if FileManager.default.fileExists(atPath: enginePlist.path) {
                // DBngin's MySQL jobs run as `_mysql`; launchd cannot start them
                // when the data dir sits under a private home folder. Run those
                // directly as the current user, exactly like DBngin itself does.
                let declaredUser = plistUser(enginePlist)
                let runsAsCurrentUser = declaredUser == nil || declaredUser == NSUserName()
                if runsAsCurrentUser {
                    let result = Command.run(
                        "/bin/launchctl",
                        ["bootstrap", "gui/\(uid)", enginePlist.path],
                        timeout: 30
                    )
                    let alreadyLoaded = result.output.contains("already bootstrapped")
                        || result.output.contains("service already loaded")
                    if result.ok || alreadyLoaded {
                        if alreadyLoaded {
                            // Job is loaded but the process may have exited; kick it back to life.
                            _ = Command.run(
                                "/bin/launchctl",
                                ["kickstart", "gui/\(uid)/\(label)"],
                                timeout: 10
                            )
                        }
                        if waitUntilLive(db, timeout: 4) {
                            return .success("Started \(db.name)")
                        }
                        // launchd accepted the job but the engine never came up.
                        _ = Command.run(
                            "/bin/launchctl",
                            ["bootout", "gui/\(uid)/\(label)"],
                            timeout: 10
                        )
                    }
                } else {
                    // Remove a stale job from an earlier attempt so it cannot
                    // respawn the process behind our back.
                    _ = Command.run(
                        "/bin/launchctl",
                        ["bootout", "gui/\(uid)/\(label)"],
                        timeout: 10
                    )
                }
            }
        }

        guard let binDir = db.binDir else { return .failure("No binaries for \(db.name)") }
        let started = EngineProcess.start(
            kind: db.kind,
            binDir: binDir,
            dataDir: db.dataDir,
            port: db.port,
            name: db.name
        )
        guard started.ok else { return started }
        if waitUntilLive(db, timeout: 5) { return started }
        return .failure("Couldn't start \(db.name): the engine exited during startup")
    }

    private static func plistUser(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data, format: nil
              ) as? [String: Any] else { return nil }
        return plist["UserName"] as? String
    }

    public static func stop(_ db: ManagedDB) -> OperationResult {
        let uid = getuid()
        if let label = db.serviceName {
            // Direct-started MySQL fallbacks have no launchd job, so only pay
            // the bootout/wait cost when the job actually exists.
            let loaded = Command.run(
                "/bin/launchctl",
                ["print", "gui/\(uid)/\(label)"],
                timeout: 5
            ).ok
            if loaded {
                _ = Command.run(
                    "/bin/launchctl",
                    ["bootout", "gui/\(uid)/\(label)"],
                    timeout: 30
                )
                // bootout is asynchronous and may report a failure even when the
                // job was removed; the end state is what matters.
                var stillLoaded = true
                if Backoff.wait(timeout: 3, initial: 0.05, maxInterval: 0.15, {
                    ProcessSnapshot.refresh()
                    let alive = ProcessSnapshot.isAlive(
                        kind: db.kind, port: db.port, dataDir: db.dataDir.path
                    )
                    stillLoaded = Command.run(
                        "/bin/launchctl",
                        ["print", "gui/\(uid)/\(label)"],
                        timeout: 5
                    ).ok
                    return !alive && !stillLoaded
                }) {
                    return .success("Stopped \(db.name)")
                }
                if stillLoaded {
                    return .failure("Couldn't stop \(db.name): launchd job is still loaded")
                }
            }
            // A fallback-started process may still be running.
            guard let binDir = db.binDir else { return .failure("No binaries for \(db.name)") }
            let stopped = EngineProcess.stop(
                kind: db.kind,
                binDir: binDir,
                dataDir: db.dataDir,
                port: db.port,
                name: db.name
            )
            guard stopped.ok else { return stopped }
            return waitUntilDead(db, timeout: 10)
                ? .success("Stopped \(db.name)")
                : .failure("\(db.name) is still running after stop")
        }

        guard let binDir = db.binDir else { return .failure("No binaries for \(db.name)") }
        let stopped = EngineProcess.stop(
            kind: db.kind,
            binDir: binDir,
            dataDir: db.dataDir,
            port: db.port,
            name: db.name
        )
        guard stopped.ok else { return stopped }
        return waitUntilDead(db, timeout: 10)
            ? .success("Stopped \(db.name)")
            : .failure("\(db.name) is still running after stop")
    }

    /// Polls `ps` until the engine process is visible (or the timeout expires).
    private static func waitUntilLive(_ db: ManagedDB, timeout: TimeInterval) -> Bool {
        Backoff.wait(timeout: timeout, initial: 0.05, maxInterval: 0.2) {
            ProcessSnapshot.refresh()
            return ProcessSnapshot.isAlive(
                kind: db.kind, port: db.port, dataDir: db.dataDir.path, binDir: db.binDir?.path
            )
        }
    }

    private static func waitUntilDead(_ db: ManagedDB, timeout: TimeInterval) -> Bool {
        Backoff.wait(timeout: timeout, initial: 0.05, maxInterval: 0.2) {
            ProcessSnapshot.refresh()
            return !ProcessSnapshot.isAlive(
                kind: db.kind, port: db.port, dataDir: db.dataDir.path
            )
        }
    }
}

private struct DBnginEngine: Codable {
    let id: String
    let name: String
    let type: String
    let version: String
    let port: String
    let binaries: String
    let dbPath: String

    enum CodingKeys: String, CodingKey {
        case id = "ID", name = "Name", type = "Type", version = "Version"
        case port = "Port", binaries = "Binaries", dbPath = "DBPath"
    }
}

// MARK: - Homebrew

public enum BrewReader {
    /// Resolved once; supports both Apple Silicon and Intel prefixes.
    static let prefix: String = {
        if let env = ProcessInfo.processInfo.environment["HOMEBREW_PREFIX"], !env.isEmpty {
            return env
        }
        // Derive from the brew binary instead of spawning `brew --prefix`.
        for candidate in ["/opt/homebrew", "/usr/local"] {
            if FileManager.default.isExecutableFile(atPath: "\(candidate)/bin/brew") {
                return candidate
            }
        }
        return FileManager.default.fileExists(atPath: "/opt/homebrew")
            ? "/opt/homebrew"
            : "/usr/local"
    }()

    private static let readLock = NSLock()
    private static var readCache: (at: Date, fingerprint: String, value: [ManagedDB])?
    /// `EngineVersion.binDir` and discovery hit `read()` repeatedly (every
    /// poll of a start/stop wait), and each call lists the Cellar and parses
    /// config files. Brew installs change on human timescales, so a short TTL
    /// is safe; `invalidateCache()` covers installs DevBox performs itself.
    static let readTTL: TimeInterval = 3

    public static func read() -> [ManagedDB] {
        let now = Date()
        // Any install/upgrade/uninstall adds or removes a Cellar entry or
        // relinks `opt/`, which bumps one of these mtimes and drops the cache.
        let fingerprint = mtimeFingerprint(["\(prefix)/Cellar", "\(prefix)/opt"])
        readLock.lock()
        if let cached = readCache, cached.fingerprint == fingerprint,
           now >= cached.at, now.timeIntervalSince(cached.at) < readTTL {
            readLock.unlock()
            return cached.value
        }
        readLock.unlock()
        let value = readUncached()
        readLock.lock()
        readCache = (now, fingerprint, value)
        readLock.unlock()
        return value
    }

    static func mtimeFingerprint(_ paths: [String]) -> String {
        paths.map { path -> String in
            var st = stat()
            guard stat(path, &st) == 0 else { return "-" }
            return "\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)"
        }.joined(separator: "|")
    }

    public static func invalidateCache() {
        readLock.lock(); readCache = nil; readLock.unlock()
    }

    static func readUncached() -> [ManagedDB] {
        let cellar = "\(prefix)/Cellar"
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: cellar) else { return [] }
        var result: [ManagedDB] = []
        for formula in entries where isKnownFormula(formula) {
            guard let version = latestCellarVersion(formula: formula, cellar: cellar) else { continue }
            let kind = kindFor(formula)
            let dataDir = dataDirFor(formula, kind: kind, version: version)
            let port = portFor(formula: formula, kind: kind, dataDir: dataDir)
            result.append(ManagedDB(
                id: "brew-\(formula)",
                name: "\(formula) (brew)",
                kind: kind,
                version: version,
                port: port,
                source: .brew,
                binDir: URL(fileURLWithPath: "\(prefix)/opt/\(formula)/bin"),
                dataDir: URL(fileURLWithPath: dataDir),
                serviceName: formula
            ))
        }
        return result
    }

    static func isKnownFormula(_ name: String) -> Bool {
        ["redis", "mysql", "mariadb", "postgresql"].contains {
            name == $0 || name.hasPrefix($0 + "@")
        }
    }

    static func latestCellarVersion(formula: String, cellar: String) -> String? {
        let dir = cellar + "/" + formula
        guard let versions = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return nil }
        return versions.filter { !$0.hasPrefix(".") }.sorted {
            $0.compare($1, options: .numeric) == .orderedAscending
        }.last
    }

    static func kindFor(_ formula: String) -> EngineKind {
        if formula.hasPrefix("postgres") { return .postgresql }
        if formula.hasPrefix("mariadb") { return .mariadb }
        if formula.hasPrefix("mysql") { return .mysql }
        return .redis
    }

    static func dataDirFor(_ formula: String, kind: EngineKind, version: String) -> String {
        switch kind {
        case .redis:
            return "\(prefix)/var/db/redis"
        case .mysql:
            // Versioned formulae (mysql@8.0) share Homebrew's `var/mysql`.
            let versioned = "\(prefix)/var/\(formula)"
            let shared = "\(prefix)/var/mysql"
            return FileManager.default.fileExists(atPath: versioned) ? versioned : shared
        case .mariadb:
            return "\(prefix)/var/mysql"
        case .postgresql:
            let suffix = formula.contains("@")
                ? String(formula.split(separator: "@").last ?? "")
                : (version.split(separator: ".").first.map(String.init) ?? String(version.prefix(2)))
            return "\(prefix)/var/postgresql@\(suffix)"
        }
    }

    static func portFor(formula: String, kind: EngineKind, dataDir: String) -> Int {
        let port: Int?
        switch kind {
        case .redis:
            port = readPort(from: "\(prefix)/etc/redis.conf", pattern: #"^\s*port\s+(\d+)"#)
        case .mysql, .mariadb:
            port = readPort(from: "\(prefix)/etc/my.cnf", pattern: #"^\s*port\s*=\s*(\d+)"#)
                ?? readPort(from: "\(prefix)/etc/\(formula).cnf", pattern: #"^\s*port\s*=\s*(\d+)"#)
        case .postgresql:
            port = readPort(from: "\(dataDir)/postgresql.conf", pattern: #"^\s*port\s*=\s*(\d+)"#)
        }
        return port ?? kind.defaultPort
    }

    static func readPort(from path: String, pattern: String) -> Int? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8),
              let regex = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let valueRange = Range(match.range(at: 1), in: text),
              let port = Int(text[valueRange]), (1...65535).contains(port) else { return nil }
        // Out-of-range values (typos, `port 0`) fall back to the default
        // instead of producing argv like `--port=999999` later.
        return port
    }

    public static func toggle(_ db: ManagedDB, on: Bool) -> OperationResult {
        guard let formula = db.serviceName else {
            return .failure("No Homebrew formula for \(db.name)")
        }
        let action = on ? "start" : "stop"
        let result = Command.run("\(prefix)/bin/brew", ["services", action, formula], timeout: 180)
        guard result.ok else {
            return .failure("brew services \(action) failed: \(result.trimmed)")
        }

        // `brew services` returns before launchd settles, and even after the job
        // shows a pid the child may still be between fork and exec. Wait for both
        // the launchd job and the real process so the UI never shows "stopped"
        // right after a successful start.
        let labels = LaunchdSnapshot.brewLabels(for: formula)
        var launchdAgrees = false
        var settled = false
        Backoff.wait(timeout: 6, maxInterval: 0.1) {
            LaunchdSnapshot.refresh()
            let labelRunning = labels.contains { LaunchdSnapshot.isRunning($0) }
            ProcessSnapshot.refresh()
            let processRunning = db.binDir.map {
                ProcessSnapshot.isAlive(
                    kind: db.kind, port: db.port, dataDir: db.dataDir.path, binDir: $0.path
                )
            } ?? false

            if labelRunning == on {
                launchdAgrees = true
                if processRunning == on { settled = true }
            }
            return settled
        }
        if settled || launchdAgrees {
            return .success("\(on ? "Started" : "Stopped") \(formula)")
        }
        return .failure("""
        brew services \(action) \(formula) returned success, but the service did not \
        \(on ? "start" : "stop"). Check: brew services info \(formula)
        """)
    }
}
