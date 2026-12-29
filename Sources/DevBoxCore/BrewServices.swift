import Foundation

/// Homebrew services DevBox has no page of its own for, such as cloudflared.
/// Discovery only stats files; status comes from the shared launchd snapshot.
public struct BrewService: Equatable, Identifiable {
    public let formula: String
    public let running: Bool
    public let startsAtLogin: Bool
    public var id: String { formula }

    public init(formula: String, running: Bool, startsAtLogin: Bool) {
        self.formula = formula
        self.running = running
        self.startsAtLogin = startsAtLogin
    }
}

public enum BrewServices {
    static var agentsDir = "\(NSHomeDirectory())/Library/LaunchAgents"

    private static let lock = NSLock()
    private static var cache: (fingerprint: String, formulas: [String])?

    /// Formulas that ship a service definition, minus the ones other parts of
    /// DevBox already manage. Rescanned only when Homebrew's folders change.
    static func formulas() -> [String] {
        let prefix = BrewReader.prefix
        let fingerprint = BrewReader.mtimeFingerprint(["\(prefix)/Cellar", "\(prefix)/opt"])
        lock.lock()
        defer { lock.unlock() }
        if let cache, cache.fingerprint == fingerprint { return cache.formulas }
        let found = ((try? FileManager.default.contentsOfDirectory(atPath: "\(prefix)/Cellar")) ?? [])
            .filter { formula in
                !isManagedElsewhere(formula) && LaunchdSnapshot.brewLabels(for: formula).contains {
                    FileManager.default.fileExists(atPath: "\(prefix)/opt/\(formula)/\($0).plist")
                }
            }.sorted()
        cache = (fingerprint, found)
        return found
    }

    static func isManagedElsewhere(_ formula: String) -> Bool {
        BrewReader.isKnownFormula(formula) || ["nginx", "dnsmasq", "php"].contains(formula) || formula.hasPrefix("php@")
    }

    public static func statuses() -> [BrewService] {
        let added = Set(LocalServices.added().map(\.formula))
        let formulas = formulas().filter { !added.contains($0) }
        guard !formulas.isEmpty else { return [] }
        LaunchdSnapshot.refresh()
        return formulas.map {
            BrewService(formula: $0, running: isRunning($0), startsAtLogin: startsAtLogin($0))
        }
    }

    private static func isRunning(_ formula: String) -> Bool {
        LaunchdSnapshot.brewLabels(for: formula).contains { LaunchdSnapshot.isRunning($0) }
    }

    static func startsAtLogin(_ formula: String) -> Bool {
        LaunchdSnapshot.brewLabels(for: formula).contains {
            FileManager.default.fileExists(atPath: "\(agentsDir)/\($0).plist")
        }
    }

    /// Starting or stopping leaves the login setting as it was: `run` and `kill`
    /// are Homebrew's counterparts of `start` and `stop` that do not touch it.
    public static func set(_ formula: String, running: Bool) -> OperationResult {
        let login = startsAtLogin(formula)
        return perform(running ? (login ? "start" : "run") : (login ? "kill" : "stop"), formula, expectRunning: running)
    }

    public static func setStartsAtLogin(_ formula: String, _ enabled: Bool) -> OperationResult {
        LaunchdSnapshot.refresh()
        let wasRunning = isRunning(formula)
        if enabled { return perform("start", formula, expectRunning: true) }
        let stopped = perform("stop", formula, expectRunning: false)
        guard stopped.ok, wasRunning else { return stopped }
        return perform("run", formula, expectRunning: true)
    }

    public static func update(_ formula: String) -> OperationResult {
        guard formulas().contains(formula) else { return .failure("\(formula) is not a Homebrew service") }
        let upgraded = RuntimeInstaller.brewUpgrade(formula)
        LaunchdSnapshot.refresh()
        guard upgraded.ok, isRunning(formula) else { return upgraded }
        let stopped = set(formula, running: false)
        guard stopped.ok else { return .failure("\(formula) was updated but could not restart: \(stopped.message)") }
        let started = set(formula, running: true)
        return started.ok ? .success("\(formula) was updated and restarted")
            : .failure("\(formula) was updated but could not restart: \(started.message)")
    }

    public static func uninstall(_ formula: String) -> OperationResult {
        guard formulas().contains(formula) else { return .failure("\(formula) is not a Homebrew service") }
        LaunchdSnapshot.refresh()
        if isRunning(formula) || startsAtLogin(formula) {
            let stopped = perform("stop", formula, expectRunning: false)
            guard stopped.ok else { return stopped }
        }
        return RuntimeInstaller.brewUninstall(formula)
    }

    private static func perform(_ action: String, _ formula: String, expectRunning: Bool) -> OperationResult {
        guard formulas().contains(formula) else { return .failure("\(formula) is not a Homebrew service") }
        let response = Command.run("\(BrewReader.prefix)/bin/brew", ["services", action, formula], timeout: 180)
        guard response.ok else { return .failure("brew services \(action) \(formula) failed: \(response.trimmed.suffix(600))") }
        // brew returns before launchd has settled.
        let settled = Backoff.wait(timeout: 6, maxInterval: 0.2) {
            LaunchdSnapshot.refresh()
            return isRunning(formula) == expectRunning
        }
        guard settled else {
            return .failure(expectRunning
                ? "\(formula) was started but is not running. It may need to be configured first."
                : "\(formula) is still running")
        }
        return .success("\(formula) is \(expectRunning ? "running" : "stopped")")
    }
}
