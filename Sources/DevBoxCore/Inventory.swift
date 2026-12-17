import Darwin
import Foundation

// MARK: - Unified inventory across sources

public enum DBInventory {
    /// Serializes every scan; the static snapshot/cache below is only touched here
    /// (or from the single-threaded CLI).
    public static let scanQueue = DispatchQueue(label: "devbox.scan", qos: .utility)

    private static var cached: [ManagedDB] = []
    private static let cacheLock = NSRecursiveLock()
    private static var lastFullScan = Date.distantPast
    /// `brew`/DBngin discovery is cheap now, but a 15 s TTL still avoids pointless
    /// filesystem work while keeping the 5 s UI timer responsive.
    private static let fullScanTTL: TimeInterval = 15

    /// Full scan: sources + one `ps` + one `launchctl list`, then liveness for each row.
    public static func scanAll() -> [ManagedDB] {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        ProcessSnapshot.refreshIfStale()

        var list: [ManagedDB] = []
        list += BrewReader.read()
        list += DBnginReader.read()
        list += Store.load().map { inst in
            ManagedDB(
                id: "devbox-\(inst.id)",
                name: inst.name,
                kind: inst.engine.kind,
                version: inst.engine.version,
                port: inst.port,
                source: .devbox,
                binDir: inst.engine.binDir,
                dataDir: inst.dataDir,
                serviceName: nil
            )
        }
        for index in list.indices {
            list[index].running = isLive(list[index])
        }
        cached = list
        lastFullScan = Date()
        return list
    }

    static func isLive(_ db: ManagedDB) -> Bool {
        ProcessSnapshot.isAlive(
            kind: db.kind,
            port: db.port,
            dataDir: db.dataDir.path,
            binDir: db.binDir?.path
        )
    }

    /// Cheap refresh used while an operation settles: one `ps` snapshot.
    public static func lightRefresh() -> [ManagedDB] {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if lastFullScan == .distantPast { return scanAll() }
        if cached.isEmpty { return [] }
        ProcessSnapshot.refreshIfStale()
        for index in cached.indices {
            cached[index].running = isLive(cached[index])
        }
        return cached
    }

    public static func all(forceFresh: Bool = false) -> [ManagedDB] {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if !forceFresh, Date().timeIntervalSince(lastFullScan) < fullScanTTL {
            return lightRefresh()
        }
        return scanAll()
    }

    /// Async scan on the serial queue; completion on the main thread.
    public static func asyncReload(forceFresh: Bool = false,
                                   _ completion: @escaping ([ManagedDB]) -> Void) {
        // Counted from enqueue, so a queued-but-not-started scan also makes
        // refreshBlocking() answer from cache instead of waiting behind it.
        stateLock.lock(); pendingScans += 1; stateLock.unlock()
        scanQueue.async {
            let result = all(forceFresh: forceFresh)
            stateLock.lock()
            pendingScans -= 1
            published = result
            stateLock.unlock()
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// Guards `pendingScans`/`published`; never held across a scan, so the
    /// main thread can always read it without blocking.
    private static let stateLock = NSLock()
    private static var pendingScans = 0
    private static var published: [ManagedDB] = []

    /// Whether a scan is queued or running on `scanQueue`.
    public static var isScanInFlight: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return pendingScans > 0
    }

    /// Blocking liveness refresh (~30 ms `ps`) for a menu that must render
    /// accurate state immediately. Never call this on a timer. If a scan is
    /// already in flight, returns the last published data instead of waiting.
    public static func refreshBlocking() -> [ManagedDB] {
        dispatchPrecondition(condition: .notOnQueue(scanQueue))
        stateLock.lock()
        if pendingScans > 0 {
            let snapshot = published
            stateLock.unlock()
            return snapshot
        }
        pendingScans += 1
        stateLock.unlock()
        let result = scanQueue.sync { lightRefresh() }
        stateLock.lock()
        pendingScans -= 1
        published = result
        stateLock.unlock()
        return result
    }

    public static func toggle(_ db: ManagedDB, on: Bool) -> OperationResult {
        switch db.source {
        case .brew:
            return BrewReader.toggle(db, on: on)
        case .dbngin:
            return on ? DBnginReader.start(db) : DBnginReader.stop(db)
        case .devbox:
            guard let inst = Store.load().first(where: { "devbox-\($0.id)" == db.id }) else {
                return .failure("\(db.name) no longer exists")
            }
            return on ? ServiceManager.start(inst) : ServiceManager.stop(inst)
        }
    }

    /// stop → wait for exit → start, using fresh snapshots instead of stale cache.
    public static func restart(_ db: ManagedDB) -> OperationResult {
        let stopped = toggle(db, on: false)
        guard stopped.ok else { return stopped }
        var stoppedCompletely = false
        for _ in 0..<40 {
            usleep(250_000)
            if !isLiveNow(db) {
                stoppedCompletely = true
                break
            }
        }
        guard stoppedCompletely else {
            return .failure("Couldn't restart \(db.name): the old process is still running")
        }
        return toggle(db, on: true)
    }

    static func isLiveNow(_ db: ManagedDB) -> Bool {
        ProcessSnapshot.refresh()
        return ProcessSnapshot.isAlive(
            kind: db.kind,
            port: db.port,
            dataDir: db.dataDir.path,
            binDir: db.binDir?.path
        )
    }

    // MARK: Client helpers

    /// Client connection string for copy/paste (local dev instances are passwordless).
    public static func connectionString(_ db: ManagedDB) -> String {
        switch db.kind {
        case .redis:
            return "redis://127.0.0.1:\(db.port)"
        case .mysql, .mariadb:
            return "mysql://root@127.0.0.1:\(db.port)"
        case .postgresql:
            return "postgres://\(NSUserName())@127.0.0.1:\(db.port)/postgres"
        }
    }

    /// CLI client launch command, preferring the instance's own binaries so it works
    /// even when Homebrew/DBngin bins are not on PATH.
    public static func clientCommand(_ db: ManagedDB) -> String {
        func tool(_ name: String) -> String {
            guard let binDir = db.binDir else { return name }
            let candidate = binDir.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: candidate.path) else { return name }
            return shellQuote(candidate.path)
        }
        switch db.kind {
        case .redis:
            return "\(tool("redis-cli")) -p \(db.port)"
        case .mysql, .mariadb:
            return "\(tool("mysql")) -h 127.0.0.1 -P \(db.port) -u root"
        case .postgresql:
            return "\(tool("psql")) -h 127.0.0.1 -p \(db.port) postgres"
        }
    }

    public static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
