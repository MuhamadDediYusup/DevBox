import Darwin
import Foundation

/// A single-process helper service (mail catcher, search, cache) installed from
/// Homebrew and run by DevBox on loopback. A new service is one entry in `all`.
public struct LocalService: Identifiable, Equatable {
    public let id: String
    public let name: String
    public let summary: String
    public let symbol: String
    /// The Homebrew formula, which also names the binary.
    public let formula: String
    public let ports: [Int]
    /// How the ports are named to the user.
    public let endpoint: String
    /// Laravel `.env` lines that point a project at this service.
    public let environment: String
    public let webPort: Int?
    /// A path every launch passes as its own argument. It identifies the
    /// process DevBox started, so a copy run by someone else is never stopped.
    let marker: String
    let arguments: (_ marker: String, _ dataDir: String) -> [String]

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    public var dataDir: URL { LocalServices.root.appendingPathComponent(id, isDirectory: true) }
    public var logURL: URL { dataDir.appendingPathComponent("service.log") }
    public var webURL: URL? { webPort.flatMap { URL(string: "http://127.0.0.1:\($0)") } }
    var markerPath: String { dataDir.appendingPathComponent(marker).path }
    var binary: String { "\(BrewReader.prefix)/opt/\(formula)/bin/\(formula)" }
}

public enum LocalServices {
    public struct Status: Equatable {
        public let service: LocalService
        public let running: Bool

        public init(service: LocalService, running: Bool) {
            self.service = service
            self.running = running
        }
    }

    public static let all: [LocalService] = [
        LocalService(id: "mailpit", name: "Mailpit", summary: "Catches outgoing email and shows it in the browser",
                     symbol: "envelope", formula: "mailpit", ports: [8025, 1025],
                     endpoint: "Web 8025 · SMTP 1025",
                     environment: "MAIL_MAILER=smtp\nMAIL_HOST=127.0.0.1\nMAIL_PORT=1025", webPort: 8025,
                     marker: "mailpit.db") { marker, _ in
            ["--listen", "127.0.0.1:8025", "--smtp", "127.0.0.1:1025", "--database", marker,
             "--max", "500", "--disable-version-check"]
        },
        LocalService(id: "meilisearch", name: "Meilisearch", summary: "Full-text search, works with Laravel Scout",
                     symbol: "text.magnifyingglass", formula: "meilisearch", ports: [7700], endpoint: "Port 7700",
                     environment: "SCOUT_DRIVER=meilisearch\nMEILISEARCH_HOST=http://127.0.0.1:7700", webPort: 7700,
                     marker: "data.ms") { marker, dataDir in
            ["--http-addr", "127.0.0.1:7700", "--db-path", marker, "--env", "development", "--no-analytics",
             "--dump-dir", "\(dataDir)/dumps", "--snapshot-dir", "\(dataDir)/snapshots",
             "--max-indexing-memory", "512MiB", "--max-indexing-threads", "2"]
        },
        LocalService(id: "memcached", name: "Memcached", summary: "In-memory cache, limited to 64 MB",
                     symbol: "memorychip", formula: "memcached", ports: [11211], endpoint: "Port 11211",
                     environment: "CACHE_STORE=memcached\nMEMCACHED_HOST=127.0.0.1", webPort: nil,
                     marker: "memcached.pid") { marker, _ in
            ["-l", "127.0.0.1", "-p", "11211", "-m", "64", "-P", marker]
        },
    ]

    static var root: URL { Store.root.appendingPathComponent("services", isDirectory: true) }

    public static func find(_ id: String) -> LocalService? { all.first { $0.id == id } }

    /// Only services added through DevBox. A formula the user installed for
    /// something else stays out of the list and out of start-all.
    public static func added() -> [LocalService] {
        all.filter { FileManager.default.fileExists(atPath: $0.dataDir.path) }
    }

    public static func statuses() -> [Status] {
        added().map { Status(service: $0, running: isRunning($0)) }
    }

    public static func isRunning(_ service: LocalService) -> Bool { pid(service) != nil }

    private static func pid(_ service: LocalService) -> pid_t? {
        ProcessSnapshot.findPid(matching: service.markerPath, executable: service.formula)
    }

    static func install(_ service: LocalService, progress: (String) -> Void) -> OperationResult {
        if !FileManager.default.isExecutableFile(atPath: service.binary) {
            progress("Installing \(service.name) with Homebrew…")
            let installed = RuntimeInstaller.brewInstall(service.formula)
            guard installed.ok else { return installed }
            guard FileManager.default.isExecutableFile(atPath: service.binary) else {
                return .failure("Homebrew finished, but \(service.binary) was not found")
            }
        }
        do {
            try FileManager.default.createDirectory(at: service.dataDir, withIntermediateDirectories: true)
        } catch {
            return .failure("Couldn't create \(service.dataDir.path): \(error.localizedDescription)")
        }
        progress("Starting \(service.name)…")
        return start(service)
    }

    public static func start(_ service: LocalService) -> OperationResult {
        if isRunning(service) { return .success("\(service.name) is already running") }
        guard FileManager.default.isExecutableFile(atPath: service.binary) else {
            return .failure("\(service.name) is not installed. Add it again from Services.")
        }
        if let busy = service.ports.first(where: { Doctor.tcpAccepting(host: "127.0.0.1", port: $0) }) {
            return .failure("Port \(busy) is used by another app. Stop that app, then start \(service.name) again.")
        }
        do {
            try FileManager.default.createDirectory(at: service.dataDir, withIntermediateDirectories: true)
        } catch {
            return .failure("Couldn't create \(service.dataDir.path): \(error.localizedDescription)")
        }
        LogRotation.rotateIfNeeded(service.logURL.path)
        let spawned = Command.spawnDetached(service.binary,
                                            service.arguments(service.markerPath, service.dataDir.path),
                                            logURL: service.logURL)
        guard spawned.ok else { return .failure("Couldn't start \(service.name): \(spawned.trimmed)") }
        let ready = Backoff.wait(timeout: 15, maxInterval: 0.2) {
            service.ports.allSatisfy { Doctor.tcpAccepting(host: "127.0.0.1", port: $0) }
        }
        guard ready, isRunning(service) else {
            _ = stop(service)
            let tail = LogTail.tail(path: service.logURL.path, lines: 5)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .failure("\(service.name) did not start. \(tail.suffix(300))")
        }
        return .success("\(service.name) is running (\(service.endpoint))")
    }

    public static func stop(_ service: LocalService) -> OperationResult {
        for step in StopPlan.steps(gentle: SIGTERM, timeout: 10) {
            guard let pid = pid(service) else { return .success("Stopped \(service.name)") }
            guard kill(pid, step.signal) == 0 || errno == ESRCH else {
                return .failure("Couldn't stop \(service.name): \(String(cString: strerror(errno)))")
            }
            if Backoff.wait(timeout: step.wait, maxInterval: 0.2, { !isRunning(service) }) {
                return .success("Stopped \(service.name)")
            }
        }
        return .failure("\(service.name) is still running")
    }

    /// Upgrades while the service keeps running, so a failed download changes
    /// nothing, then restarts it only if it was running.
    public static func update(_ service: LocalService) -> OperationResult {
        let upgraded = RuntimeInstaller.brewUpgrade(service.formula)
        guard upgraded.ok, isRunning(service) else { return upgraded }
        let stopped = stop(service)
        guard stopped.ok else { return .failure("\(service.name) was updated but could not restart: \(stopped.message)") }
        let started = start(service)
        return started.ok ? .success("\(service.name) was updated and restarted")
            : .failure("\(service.name) was updated but could not restart: \(started.message)")
    }

    /// Stops the service and moves its data to the Trash. The Homebrew package
    /// stays, because other software may use it.
    public static func remove(_ service: LocalService) -> OperationResult {
        guard FileManager.default.fileExists(atPath: service.dataDir.path) else {
            return .failure("\(service.name) has not been added")
        }
        let stopped = stop(service)
        guard stopped.ok else { return stopped }
        do {
            try FileManager.default.trashItem(at: service.dataDir, resultingItemURL: nil)
        } catch {
            return .failure("Couldn't move \(service.name) data to the Trash: \(error.localizedDescription)")
        }
        return .success("Removed \(service.name). Its data is in the Trash.")
    }
}
