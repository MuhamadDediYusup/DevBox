import Foundation

/// Everything DevBox can add in one action. The app's Add Service sheet and
/// `devboxctl service add` both read this list and run the same install.
public struct ServiceOffer: Identifiable, Equatable {
    public enum Kind: Equatable {
        case database(EngineKind)
        case php
        case node
        case composer
        case local(LocalService)
    }

    public enum Group: String, CaseIterable {
        case databases = "Databases"
        case tools = "Mail, search and cache"
        case runtimes = "Languages and tools"
    }

    public let kind: Kind
    /// Recommended version first; empty when there is nothing to choose.
    public let versions: [String]

    public var id: String {
        switch kind {
        case .database(let engine): return engine.rawValue
        case .php: return "php"
        case .node: return "node"
        case .composer: return "composer"
        case .local(let service): return service.id
        }
    }

    public var name: String {
        switch kind {
        case .database(let engine): return engine.displayName
        case .php: return "PHP"
        case .node: return "Node.js"
        case .composer: return "Composer"
        case .local(let service): return service.name
        }
    }

    public var summary: String {
        switch kind {
        case .database(.postgresql): return "Relational database"
        case .database(.mysql): return "For Laravel, WordPress and most PHP apps"
        case .database(.mariadb): return "MySQL-compatible database"
        case .database(.redis): return "Cache, sessions and queues"
        case .php: return "PHP-FPM for your sites"
        case .node: return "Latest LTS release for the terminal and Node sites"
        case .composer: return "PHP package manager"
        case .local(let service): return service.summary
        }
    }

    public var group: Group {
        switch kind {
        case .database: return .databases
        case .local: return .tools
        case .php, .node, .composer: return .runtimes
        }
    }

    public var needsHomebrew: Bool {
        switch kind {
        case .database(.mariadb), .php, .local: return true
        case .database, .node, .composer: return false
        }
    }

    /// Databases can be added repeatedly; each one gets its own data and port.
    public var allowsMultiple: Bool {
        if case .database = kind { return true }
        return false
    }
}

public enum ServiceCatalog {
    /// Installed versions by offer id. An offer with nothing installed is absent.
    public struct State {
        public let installed: [String: [String]]
        public let homebrew: Bool

        public init(installed: [String: [String]], homebrew: Bool) {
            self.installed = installed
            self.homebrew = homebrew
        }

        public func isInstalled(_ offer: ServiceOffer, version: String?) -> Bool {
            guard !offer.allowsMultiple, let have = installed[offer.id] else { return false }
            guard let version else { return offer.kind != .node }
            return have.contains(version)
        }
    }

    public static let offers: [ServiceOffer] = [
        ServiceOffer(kind: .database(.postgresql), versions: engineVersions(.postgresql)),
        ServiceOffer(kind: .database(.mysql), versions: engineVersions(.mysql)),
        ServiceOffer(kind: .database(.mariadb), versions: []),
        ServiceOffer(kind: .database(.redis), versions: engineVersions(.redis)),
    ] + LocalServices.all.map { ServiceOffer(kind: .local($0), versions: []) } + [
        ServiceOffer(kind: .php, versions: ["8.4", "8.5", "8.3", "8.2", "8.1"]),
        ServiceOffer(kind: .node, versions: []),
        ServiceOffer(kind: .composer, versions: []),
    ]

    public static func offer(_ id: String) -> ServiceOffer? { offers.first { $0.id == id } }

    /// `9.5.0_arm64` is how the archive is named, not something to show.
    public static func displayVersion(_ version: String) -> String {
        version.split(separator: "_").first.map(String.init) ?? version
    }

    static func engineVersions(_ kind: EngineKind, appleSilicon: Bool = NodeManager.currentArch == "arm64") -> [String] {
        EngineInstaller.catalog.filter { $0.kind == kind }.map(\.version)
            .filter { appleSilicon || !$0.hasSuffix("_arm64") }
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
    }

    /// Reads the filesystem; call off the main thread.
    public static func state() -> State {
        var installed: [String: [String]] = [:]
        for db in DBInventory.all() {
            let version = displayVersion(db.version)
            if installed[db.kind.rawValue]?.contains(version) != true {
                installed[db.kind.rawValue, default: []].append(version)
            }
        }
        let php = PHPManager.installed().map(\.version)
        if !php.isEmpty { installed["php"] = php }
        let node = NodeManager.installed().map(\.version)
        if !node.isEmpty { installed["node"] = node }
        if ComposerManager.resolve() != nil { installed["composer"] = [] }
        for service in LocalServices.added() { installed[service.id] = [] }
        return State(installed: installed,
                     homebrew: FileManager.default.isExecutableFile(atPath: "\(BrewReader.prefix)/bin/brew"))
    }

    /// Downloads, configures and starts one offer. Blocking.
    public static func install(_ offer: ServiceOffer, version requested: String? = nil,
                               progress: @escaping (String) -> Void = { _ in }) -> OperationResult {
        if let requested, !offer.versions.contains(requested) {
            return .failure(offer.versions.isEmpty
                ? "\(offer.name) has no selectable versions"
                : "\(offer.name) \(requested) is not available. Choose \(offer.versions.joined(separator: ", ")).")
        }
        let version = requested ?? offer.versions.first
        switch offer.kind {
        case .database(let kind):
            return addDatabase(kind, version: version, progress: progress)
        case .php:
            guard let version else { return .failure("Choose a PHP version") }
            progress("Installing PHP \(version) with Homebrew…")
            let result = PHPInstaller.install(version)
            guard result.ok else { return result }
            guard let php = PHPManager.installed().first(where: { $0.version == version }) else {
                return .failure("PHP \(version) was not found after installation")
            }
            let started = PHPManager.start(php)
            return started.ok ? .success("PHP \(version) is ready") : started
        case .node:
            return installNode(progress: progress)
        case .composer:
            progress("Downloading Composer…")
            return ComposerManager.ensureInstalled()
        case .local(let service):
            return LocalServices.install(service, progress: progress)
        }
    }

    private static func installNode(progress: @escaping (String) -> Void) -> OperationResult {
        progress("Finding the latest Node.js LTS…")
        guard let version = NodeManager.latestLTS() else {
            return .failure("Couldn't read the Node.js release list. Check your connection and try again.")
        }
        progress("Downloading Node.js \(version)…")
        let installed = NodeManager.install(version)
        guard installed.ok else { return installed }
        guard NodeManager.defaultVersion() == nil else {
            return .success("Node.js \(version) is installed. Your current default is unchanged.")
        }
        let used = NodeManager.use(version)
        return used.ok ? .success("Node.js \(version) is ready") : used
    }

    private static func addDatabase(_ kind: EngineKind, version: String?,
                                    progress: @escaping (String) -> Void) -> OperationResult {
        func local() -> EngineVersion? {
            SharedRoot.discover().first { $0.kind == kind && (version == nil || $0.version == version) }
        }
        var engine = local()
        if engine == nil {
            if let version {
                let result = EngineInstaller.install(EngineVersion(kind: kind, version: version), progress: progress)
                guard result == "ok" else { return .failure(result) }
            } else {
                progress("Installing \(kind.displayName) with Homebrew…")
                let result = RuntimeInstaller.brewInstall(kind.rawValue)
                guard result.ok else { return result }
            }
            engine = local()
        }
        guard let engine else { return .failure("\(kind.displayName) was downloaded but its program was not found") }

        let (name, freePort) = suggestion(for: kind, inventory: DBInventory.all(forceFresh: true))
        guard let port = freePort else {
            return .failure("No free port was found near \(kind.defaultPort)")
        }
        progress("Starting \(name) on port \(port)…")
        do {
            let instance = try ServiceManager.createInstance(name: name, engine: engine, port: port)
            guard Store.save([instance]) else { return .failure("Couldn't write instances.json") }
            let started = ServiceManager.start(instance)
            guard started.ok else { return .failure("\(name) was added but did not start. \(started.message)") }
            return .success("\(name) is running on port \(port)")
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    /// An unused name and a port nothing listens on, for a new database.
    public static func suggestion(for kind: EngineKind, inventory: [ManagedDB]) -> (name: String, port: Int?) {
        let stored = Store.loadStored()
        let web = WebSettings.load()
        let reserved = Set(inventory.map(\.port)).union(stored.map(\.port))
            .union(web.proxies.values).union(web.nodeProjects.values.map(\.port))
            .union([web.httpPort, web.httpsPort])
        return (availableName(kind.rawValue, taken: Set(inventory.map(\.name)).union(stored.map(\.name))),
                availablePort(from: kind.defaultPort, reserved: reserved))
    }

    static func availableName(_ base: String, taken: Set<String>) -> String {
        let used = Set(taken.map { $0.lowercased() })
        guard used.contains(base) else { return base }
        return (2...).lazy.map { "\(base)-\($0)" }.first { !used.contains($0) }!
    }

    static func availablePort(from start: Int, reserved: Set<Int>,
                              inUse: (Int) -> Bool = { Doctor.tcpAccepting(host: "127.0.0.1", port: $0) }) -> Int? {
        (start..<min(start + 200, 65_536)).first { !reserved.contains($0) && !inUse($0) }
    }
}
