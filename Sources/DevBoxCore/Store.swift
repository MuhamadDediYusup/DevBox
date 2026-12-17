import Darwin
import Foundation

// MARK: - Persistence

struct StoredInstance: Codable {
    let id: String
    let name: String
    let engine: String
    let port: Int
    let dataDir: String
}

public enum Store {
    public static var root: URL {
        if let override = ProcessInfo.processInfo.environment["DEVBOX_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let base = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support"))
        return base.appendingPathComponent("DevBox", isDirectory: true)
    }

    public static func instancesURL() -> URL {
        root.appendingPathComponent("instances.json")
    }

    private static var lockURL: URL {
        root.appendingPathComponent("instances.lock")
    }

    private enum StoreError: LocalizedError {
        case lock(String)
        case corrupt(String)
        case validation(String)
        case write(String)

        var errorDescription: String? {
            switch self {
            case .lock(let message): return "couldn't lock instances.json: \(message)"
            case .corrupt(let message): return "instances.json is unreadable and was preserved: \(message)"
            case .validation(let message): return message
            case .write(let message): return "couldn't write instances.json: \(message)"
            }
        }
    }

    /// Reads a complete atomic snapshot. A corrupt or unreadable file is never
    /// interpreted as an empty registry by a writer, because that would erase
    /// every existing record on the next create/delete operation.
    private static func readStored() throws -> [StoredInstance] {
        let url = instancesURL()
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw StoreError.corrupt(error.localizedDescription)
        }
        do {
            return try JSONDecoder().decode([StoredInstance].self, from: data)
        } catch {
            throw StoreError.corrupt(error.localizedDescription)
        }
    }

    private static let loadErrorLock = NSLock()
    private static var storedLoadError: String?

    /// Why the last `load()` fell back to an empty list (corrupt or unreadable
    /// instances file), or nil when it succeeded. Lets the app show a banner.
    public static var lastLoadError: String? {
        loadErrorLock.lock(); defer { loadErrorLock.unlock() }
        return storedLoadError
    }

    static func loadStored() -> [StoredInstance] {
        do {
            let stored = try readStored()
            loadErrorLock.lock(); storedLoadError = nil; loadErrorLock.unlock()
            return stored
        } catch {
            fputs("DevBox: \(error.localizedDescription)\n", stderr)
            loadErrorLock.lock(); storedLoadError = error.localizedDescription; loadErrorLock.unlock()
            return []
        }
    }

    /// Resolves stored records to live instances. Records whose engine is no longer
    /// installed stay visible (with `engineAvailable == false`) instead of vanishing.
    public static func load() -> [ServiceInstance] {
        let engines = SharedRoot.discover()
        return loadStored().compactMap { stored in
            guard let engine = resolveEngine(id: stored.engine, installed: engines) else { return nil }
            guard let id = UUID(uuidString: stored.id) else {
                fputs("DevBox: skipping instance \(stored.name) with invalid id \(stored.id)\n", stderr)
                return nil
            }
            return ServiceInstance(
                id: id,
                name: stored.name,
                engine: engine,
                port: stored.port,
                dataDir: URL(fileURLWithPath: stored.dataDir)
            )
        }
    }

    public static func resolveEngine(id: String, installed: [EngineVersion]) -> EngineVersion? {
        if let match = installed.first(where: { $0.id == id }) { return match }
        // Rebuild an EngineVersion from "<kind>-<version>" so missing engines remain visible.
        guard let dash = id.firstIndex(of: "-") else { return nil }
        let kindRaw = String(id[..<dash])
        let version = String(id[id.index(after: dash)...])
        guard let kind = EngineKind(rawValue: kindRaw), !version.isEmpty else { return nil }
        return EngineVersion(kind: kind, version: version)
    }

    /// Merges by id so records whose engine is temporarily missing are not dropped.
    /// The advisory lock covers the full read/modify/write transaction across the
    /// app and CLI processes, preventing concurrent saves from losing each other.
    @discardableResult
    public static func save(_ instances: [ServiceInstance]) -> Bool {
        do {
            try withExclusiveLock {
                var stored = try readStored()
                for inst in instances {
                    let record = StoredInstance(
                        id: inst.id.uuidString,
                        name: inst.name,
                        engine: inst.engine.id,
                        port: inst.port,
                        dataDir: inst.dataDir.path
                    )
                    let otherRecords = stored.filter { $0.id != record.id }
                    if let error = InstanceValidation.validate(
                        name: record.name,
                        port: record.port,
                        existingNames: Set(otherRecords.map(\.name)),
                        existingPorts: Set(otherRecords.map(\.port))
                    ) {
                        throw StoreError.validation(error)
                    }
                    if let index = stored.firstIndex(where: { $0.id == record.id }) {
                        stored[index] = record
                    } else {
                        stored.append(record)
                    }
                }
                try writeUnlocked(stored)
            }
            return true
        } catch {
            fputs("DevBox: could not save instances.json: \(error.localizedDescription)\n", stderr)
            return false
        }
    }

    public static let maxNameLength = 64

    package static func changePort(id: UUID, from oldPort: Int, to port: Int) -> OperationResult {
        guard (1024...65535).contains(port) else { return .failure("Choose a port from 1024 to 65535.") }
        let web = WebSettings.load()
        guard ![web.httpPort, web.httpsPort].contains(port), !web.proxies.values.contains(port),
              !Doctor.tcpAccepting(host: web.loopback, port: port) else {
            return .failure("Port \(port) is already in use.")
        }
        do {
            return try withExclusiveLock {
                var stored = try readStored()
                guard let index = stored.firstIndex(where: { $0.id == id.uuidString }),
                      stored[index].port == oldPort,
                      let engine = resolveEngine(id: stored[index].engine, installed: []) else {
                    return .failure("The instance changed. Refresh the list and try again.")
                }
                let old = stored[index]
                guard !stored.contains(where: { $0.id != old.id && $0.port == port }) else {
                    return .failure("Another instance uses port \(port).")
                }
                ProcessSnapshot.refresh()
                guard !ProcessSnapshot.isAlive(kind: engine.kind, port: oldPort, dataDir: old.dataDir,
                                               binDir: engine.binDir.path) else {
                    return .failure("Stop \(old.name) before changing its port.")
                }
                stored[index] = StoredInstance(id: old.id, name: old.name, engine: old.engine,
                                               port: port, dataDir: old.dataDir)
                try writeUnlocked(stored)
                return .success("\(old.name) will use port \(port) on its next start.")
            }
        } catch { return .failure("Couldn't change port: \(error.localizedDescription)") }
    }

    /// Validates a new display name for an existing instance. `reservedNames`
    /// covers names owned by other sources (DBngin, Homebrew) so lookups by
    /// name stay unambiguous. Comparison is case-insensitive.
    public static func renameError(_ newName: String, currentID: String,
                                   stored: [String: String],
                                   reservedNames: Set<String> = []) -> String? {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Name is required" }
        if trimmed.count > maxNameLength { return "Name must be at most \(maxNameLength) characters" }
        if trimmed.range(of: InstanceValidation.namePattern, options: .regularExpression) == nil {
            return "Name must start with a letter or digit and use only letters, digits, - or _"
        }
        let lower = trimmed.lowercased()
        let others = stored.filter { $0.key != currentID }.map { $0.value.lowercased() }
        if others.contains(lower) || reservedNames.contains(where: { $0.lowercased() == lower }) {
            return "Name \"\(trimmed)\" is already used"
        }
        return nil
    }

    /// Changes only the display name. The id, data dir, port and engine stay
    /// as they are, so running processes and on-disk paths are unaffected.
    public static func rename(id: UUID, to newName: String,
                              reservedNames: Set<String> = []) -> OperationResult {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            return try withExclusiveLock {
                var stored = try readStored()
                guard let index = stored.firstIndex(where: { $0.id == id.uuidString }) else {
                    return .failure("Instance no longer exists")
                }
                let old = stored[index]
                if old.name == trimmed { return .success("Name unchanged") }
                let names = Dictionary(stored.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
                if let error = renameError(trimmed, currentID: old.id, stored: names,
                                           reservedNames: reservedNames.subtracting([old.name])) {
                    return .failure(error)
                }
                stored[index] = StoredInstance(id: old.id, name: trimmed, engine: old.engine,
                                               port: old.port, dataDir: old.dataDir)
                try writeUnlocked(stored)
                return .success("Renamed \(old.name) to \(trimmed)")
            }
        } catch {
            return .failure("Couldn't rename: \(error.localizedDescription)")
        }
    }

    @discardableResult
    public static func remove(id: UUID) -> Bool {
        do {
            try removeTransaction(id: id) {}
            return true
        } catch {
            fputs("DevBox: could not remove instance from instances.json: \(error.localizedDescription)\n", stderr)
            return false
        }
    }

    /// Runs a filesystem stage while holding the same lock as record removal.
    /// Callers can roll their stage back if the registry commit throws.
    static func removeTransaction(id: UUID, stage: () throws -> Void) throws {
        try withExclusiveLock {
            let stored = try readStored()
            try stage()
            try writeUnlocked(stored.filter { $0.id != id.uuidString })
        }
    }

    private static func withExclusiveLock<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let descriptor = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else {
            throw StoreError.lock(String(cString: strerror(errno)))
        }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else {
            throw StoreError.lock(String(cString: strerror(errno)))
        }
        defer { _ = flock(descriptor, LOCK_UN) }
        return try body()
    }

    private static func writeUnlocked(_ stored: [StoredInstance]) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(stored)
        let destination = instancesURL().path
        let temporary = root.appendingPathComponent(".instances-\(UUID().uuidString).tmp").path
        var descriptor = Darwin.open(temporary, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        guard descriptor >= 0 else {
            throw StoreError.write(String(cString: strerror(errno)))
        }
        defer {
            if descriptor >= 0 { close(descriptor) }
            _ = unlink(temporary)
        }

        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) throws in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, base.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else {
                    throw StoreError.write(String(cString: strerror(errno)))
                }
                offset += count
            }
        }
        guard fsync(descriptor) == 0 else {
            throw StoreError.write("flush failed: \(String(cString: strerror(errno)))")
        }
        let closed = close(descriptor)
        descriptor = -1
        guard closed == 0 else {
            throw StoreError.write("close failed: \(String(cString: strerror(errno)))")
        }
        guard Darwin.rename(temporary, destination) == 0 else {
            throw StoreError.write("atomic replace failed: \(String(cString: strerror(errno)))")
        }
    }
}
