import Darwin
import Foundation

public struct ProjectConnections: Codable, Equatable {
    public var databaseID: String?
    public var redisID: String?

    public init(databaseID: String? = nil, redisID: String? = nil) {
        self.databaseID = databaseID
        self.redisID = redisID
    }
}

public struct ProjectConnectionsStore {
    private struct Entry: Codable {
        let path: String
        let connections: ProjectConnections
    }

    private let file: URL

    public init(file: URL = WebRuntime.root.appendingPathComponent("project-connections.json")) {
        self.file = file
    }

    private func entries() throws -> [String: Entry] {
        var info = stat()
        if lstat(file.path, &info) != 0 {
            if errno == ENOENT { return [:] }
            throw DevBoxError("Couldn't read project connections.")
        }
        guard info.st_mode & S_IFMT == S_IFREG,
              let data = try? Data(contentsOf: file),
              let entries = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            throw DevBoxError("Project connections are unreadable and were not changed.")
        }
        return entries
    }

    public func load(site: Site) throws -> ProjectConnections {
        let entry = try entries()[site.name]
        guard entry?.path == URL(fileURLWithPath: site.path).standardizedFileURL.path else {
            return ProjectConnections()
        }
        return entry?.connections ?? ProjectConnections()
    }

    public func save(site: Site, connections: ProjectConnections) throws {
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lockPath = file.path + ".lock"
        let lock = Darwin.open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW, mode_t(0o600))
        guard lock >= 0 else { throw DevBoxError("Couldn't lock project connections.") }
        defer { _ = flock(lock, LOCK_UN); close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw DevBoxError("Couldn't lock project connections.") }
        var all = try entries()
        all[site.name] = Entry(path: URL(fileURLWithPath: site.path).standardizedFileURL.path,
                               connections: connections)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(all).write(to: file, options: .atomic)
        guard chmod(file.path, 0o600) == 0 else {
            throw DevBoxError("Project connections were saved, but their permissions could not be restricted.")
        }
    }
}

public enum LaravelEnvironment {
    public static func siteURL(site: Site, settings: WebSettings? = nil) -> String {
        guard let settings else { return site.url }
        let port = site.secured ? settings.httpsPort : settings.httpPort
        let standard = site.secured ? 443 : 80
        return port == standard ? site.url : "\(site.url):\(port)"
    }

    public static func render(site: Site, connections: ProjectConnections,
                              inventory: [ManagedDB], settings: WebSettings? = nil) throws -> String {
        var sections = ["APP_URL=\(siteURL(site: site, settings: settings))"]
        if let id = connections.databaseID {
            guard let db = inventory.first(where: { $0.id == id && $0.kind != .redis }) else {
                throw DevBoxError("The selected database is no longer available. Choose another database.")
            }
            let driver = db.kind == .postgresql ? "pgsql" : "mysql"
            sections.append("""
            DB_CONNECTION=\(driver)
            DB_HOST=127.0.0.1
            DB_PORT=\(db.port)
            # Set DB_DATABASE, DB_USERNAME and DB_PASSWORD for your database.
            """)
        }
        if let id = connections.redisID {
            guard let redis = inventory.first(where: { $0.id == id && $0.kind == .redis }) else {
                throw DevBoxError("The selected Redis service is no longer available. Choose another service.")
            }
            sections.append("""
            REDIS_HOST=127.0.0.1
            REDIS_PORT=\(redis.port)
            # Set REDIS_PASSWORD if your Redis server requires it.
            """)
        }
        return sections.joined(separator: "\n\n")
    }
}
