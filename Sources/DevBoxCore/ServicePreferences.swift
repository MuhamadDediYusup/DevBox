import Foundation

/// Explicit opt-in service selection. Empty defaults never start a database.
public struct ServicePreferences: Codable, Equatable {
    public var startOnOpen = false
    public var nginx = false
    public var dns = false
    public var phpVersions: Set<String> = []
    public var databaseIDs: Set<String> = []
    public var brewPHPVersions: Set<String> = []
    public var localServiceIDs: Set<String> = []

    public init() {}

    /// A key missing from an older services.json keeps its default, so adding a
    /// preference never discards the selections already saved.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        startOnOpen = try values.decodeIfPresent(Bool.self, forKey: .startOnOpen) ?? false
        nginx = try values.decodeIfPresent(Bool.self, forKey: .nginx) ?? false
        dns = try values.decodeIfPresent(Bool.self, forKey: .dns) ?? false
        phpVersions = try values.decodeIfPresent(Set<String>.self, forKey: .phpVersions) ?? []
        databaseIDs = try values.decodeIfPresent(Set<String>.self, forKey: .databaseIDs) ?? []
        brewPHPVersions = try values.decodeIfPresent(Set<String>.self, forKey: .brewPHPVersions) ?? []
        localServiceIDs = try values.decodeIfPresent(Set<String>.self, forKey: .localServiceIDs) ?? []
    }
    private static var url: URL { Store.root.appendingPathComponent("services.json") }

    public static func load() -> ServicePreferences {
        guard let data = try? Data(contentsOf: url),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return value
    }

    public func save() -> OperationResult {
        do {
            try FileManager.default.createDirectory(at: Store.root, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: Self.url.path) {
                _ = try JSONDecoder().decode(Self.self, from: Data(contentsOf: Self.url))
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(self).write(to: Self.url, options: .atomic)
            return .success("Service preferences saved")
        } catch {
            return .failure("Couldn't save service preferences: \(error.localizedDescription)")
        }
    }
}

/// Serializes UI mutations so quit can drain work before stopping services.
public enum ServiceOperations {
    private static let queue = DispatchQueue(label: "devbox.operations", qos: .userInitiated)
    private static let lock = NSLock()
    private static var closing = false
    public static var isClosing: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closing
    }

    @discardableResult
    public static func enqueue(_ work: @escaping () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closing else { return false }
        queue.async(execute: work)
        return true
    }

    public static func shutdown(_ work: @escaping () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard !closing else { return }
        closing = true
        queue.async(execute: work)
    }

    public static func resume() {
        lock.lock()
        closing = false
        lock.unlock()
    }
}
