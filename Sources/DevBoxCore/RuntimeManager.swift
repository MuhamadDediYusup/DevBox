import Foundation

/// One tool with every installed version, whoever installed it. The Runtimes
/// page and `devboxctl runtime` both work from this list.
public struct RuntimeTool: Identifiable, Equatable {
    public enum Manager: Equatable {
        case mise, node, php, composer, nginx
        case formula(String)
        case engine(EngineKind)
        /// Found on disk but owned by another version manager; shown, never changed.
        case external(String)
    }

    public struct Version: Equatable {
        /// What an action needs to find it again: a version, or a path when
        /// several builds share one version.
        public let id: String
        public let label: String
        public let path: String
        public let isDefault: Bool
        /// False for builds that belong to another app.
        public let removable: Bool

        public init(id: String, label: String, path: String, isDefault: Bool = false, removable: Bool = true) {
            self.id = id
            self.label = label
            self.path = path
            self.isDefault = isDefault
            self.removable = removable
        }
    }

    /// Name the manager knows it by: `node`, `python`, `npm:prettier`.
    public let key: String
    public let name: String
    public let manager: Manager
    public let versions: [Version]
    /// The range in mise's config, such as `latest` or `3.12`.
    public let requested: String?

    public init(key: String, name: String, manager: Manager, versions: [Version] = [], requested: String? = nil) {
        self.key = key
        self.name = name
        self.manager = manager
        self.versions = versions
        self.requested = requested
    }

    public var id: String {
        switch manager {
        case .mise: return "mise:\(key)"
        case .external(let owner): return "\(owner):\(key)"
        case .engine: return "engine:\(key)"
        case .formula: return "brew:\(key)"
        case .node: return "devbox:\(key)"
        case .php, .composer, .nginx: return key
        }
    }

    public var source: String {
        switch manager {
        case .mise: return "mise"
        case .node: return "DevBox"
        case .formula: return "Homebrew"
        case .external(let owner): return owner
        case .engine: return "Database engine"
        case .php: return "Sites and Terminal"
        case .composer: return "PHP packages"
        case .nginx: return "Web server"
        }
    }

    public var current: Version? { versions.first(where: \.isDefault) }

    /// Engines have no default: each database keeps the version it was made with.
    public var canSwitch: Bool {
        switch manager {
        case .mise, .node, .php, .nginx: return !versions.isEmpty
        case .composer, .formula, .engine, .external: return false
        }
    }

    public var canAddVersion: Bool {
        switch manager {
        case .mise, .node, .php, .engine: return true
        case .composer, .nginx, .formula, .external: return false
        }
    }

    public var canUpdate: Bool {
        switch manager {
        // An exact version is a pin: mise would report success and change nothing.
        case .mise: return requested.map { wanted in !versions.contains { $0.id == wanted } } ?? false
        case .php: return current?.removable == true
        case .composer, .nginx, .formula: return true
        case .node: return current != nil
        case .engine: return !UpdateChecker.engineFormulas(self).isEmpty
        case .external: return false
        }
    }
}

public struct AvailableVersion: Equatable {
    public let version: String
    public let note: String

    public init(_ version: String, note: String = "") {
        self.version = version
        self.note = note
    }
}

public enum RuntimeManager {
    static let names = ["node": "Node.js", "bun": "Bun", "deno": "Deno", "go": "Go", "python": "Python",
                        "ruby": "Ruby", "java": "Java", "openjdk": "Java (OpenJDK)", "pnpm": "pnpm",
                        "yarn": "Yarn", "rust": "Rust", "mise": "mise"]

    // MARK: Inventory

    /// Reads folders plus one short mise call. Call off the main thread.
    public static func inventory() -> [RuntimeTool] {
        var tools: [RuntimeTool] = []
        let php = PHPManager.installed()
        if !php.isEmpty {
            let current = PHPManager.effectiveDefault(WebSettings.load(), available: php)
            tools.append(RuntimeTool(key: "php", name: "PHP", manager: .php, versions: php.map {
                .init(id: $0.version, label: $0.version, path: $0.cliPath,
                      isDefault: $0.version == current, removable: $0.source != .herd)
            }))
        }
        if let composer = ComposerManager.resolve() {
            tools.append(RuntimeTool(key: "composer", name: "Composer", manager: .composer, versions: [
                .init(id: "composer", label: composer.source == .devbox ? "DevBox" : "Homebrew", path: composer.path,
                      isDefault: true, removable: composer.source == .devbox),
            ]))
        }
        tools += mise()
        let node = NodeManager.installed()
        if !node.isEmpty {
            let current = NodeManager.defaultVersion()
            tools.append(RuntimeTool(key: "node", name: "Node.js", manager: .node, versions: node.map {
                .init(id: $0.version, label: $0.version, path: $0.path, isDefault: $0.version == current)
            }))
        }
        tools += formulas() + external()

        // Homebrew links one build at two paths.
        var seen = Set<String>()
        let nginx = NginxManager.candidates().filter { seen.insert($0.label).inserted }
        if !nginx.isEmpty {
            let active = NginxManager.active()?.path
            tools.append(RuntimeTool(key: "nginx", name: "nginx", manager: .nginx, versions: nginx.map {
                .init(id: $0.path, label: "\($0.version) (\(["devbox": "DevBox", "herd": "Herd", "brew": "Homebrew"][$0.source.rawValue]!))",
                      path: $0.path, isDefault: $0.path == active, removable: false)
            }))
        }
        return tools + engines()
    }

    private static func mise() -> [RuntimeTool] {
        let found: [String: [MiseManager.Entry]]
        switch MiseManager.tools() {
        case .success(let tools): found = tools
        // A broken mise config must not look like an empty Mac.
        case .failure(let error): return [RuntimeTool(key: "mise", name: "mise", manager: .external(error.message))]
        }
        return found.sorted { displayName($0.key) < displayName($1.key) }.compactMap { key, entries in
            guard MiseManager.isTool(key) else { return nil }
            let requested = entries.first(where: \.active)?.requested_version
                ?? entries.first { $0.source != nil }?.requested_version
            let versions = entries.filter(\.installed).map {
                RuntimeTool.Version(id: $0.version, label: $0.version, path: $0.install_path ?? "", isDefault: $0.active)
            }
            return RuntimeTool(key: key, name: displayName(key), manager: .mise,
                               versions: newestFirst(versions), requested: requested)
        }
    }

    static func displayName(_ key: String) -> String {
        let parts = key.split(separator: "@", maxSplits: 1)
        guard let name = names[String(parts.first ?? "")] else { return key }
        return parts.count > 1 ? "\(name) \(parts[1])" : name
    }

    private static func newestFirst(_ versions: [RuntimeTool.Version]) -> [RuntimeTool.Version] {
        versions.sorted { $0.label.compare($1.label, options: .numeric) == .orderedDescending }
    }

    static func isLanguageFormula(_ name: String) -> Bool {
        name.range(of: #"^(node|go|ruby|python|openjdk|deno|bun|pnpm|yarn|mise)(@[0-9][0-9.]*)?$"#,
                   options: .regularExpression) != nil
    }

    private static func formulas() -> [RuntimeTool] {
        let cellar = "\(BrewReader.prefix)/Cellar"
        return ((try? FileManager.default.contentsOfDirectory(atPath: cellar)) ?? []).sorted()
            .filter { isLanguageFormula($0) && installedOnRequest($0) }
            .compactMap { formula in
                guard let version = BrewReader.latestCellarVersion(formula: formula, cellar: cellar) else { return nil }
                return RuntimeTool(key: formula, name: displayName(formula), manager: .formula(formula), versions: [
                    .init(id: version, label: version, path: "\(cellar)/\(formula)/\(version)", isDefault: true),
                ])
            }
    }

    /// Python or Node pulled in by another formula is not the user's to manage.
    private static func installedOnRequest(_ formula: String) -> Bool {
        let receipt = URL(fileURLWithPath: "\(BrewReader.prefix)/opt/\(formula)/INSTALL_RECEIPT.json")
        guard let data = try? Data(contentsOf: receipt),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        return json["installed_on_request"] as? Bool == true
    }

    private static func external() -> [RuntimeTool] {
        let home = UserHome.path
        var places = [
            ("nvm", "node", "\(home)/.nvm/versions/node"),
            ("fnm", "node", "\(home)/Library/Application Support/fnm/node-versions"),
            ("fnm", "node", "\(home)/.local/share/fnm/node-versions"),
            ("Volta", "node", "\(home)/.volta/tools/image/node"),
            ("pyenv", "python", "\(home)/.pyenv/versions"),
            ("rbenv", "ruby", "\(home)/.rbenv/versions"),
            ("rustup", "rust", "\(home)/.rustup/toolchains"),
        ]
        let asdf = "\(home)/.asdf/installs"
        places += ((try? FileManager.default.contentsOfDirectory(atPath: asdf)) ?? []).sorted()
            .filter { !$0.hasPrefix(".") }.map { ("asdf", $0, "\(asdf)/\($0)") }
        return places.compactMap { owner, key, path in
            let versions = ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [])
                .filter { !$0.hasPrefix(".") }
                .map { RuntimeTool.Version(id: $0, label: $0.hasPrefix("v") ? String($0.dropFirst()) : $0,
                                           path: "\(path)/\($0)", removable: false) }
            return versions.isEmpty ? nil
                : RuntimeTool(key: key, name: displayName(key), manager: .external(owner), versions: newestFirst(versions))
        }
    }

    private static func engines() -> [RuntimeTool] {
        let shared = SharedRoot.scanSharedRoots()
        let brew = BrewReader.read().filter(\.engineAvailable)
        return EngineKind.allCases.compactMap { kind in
            let downloaded = shared.filter { $0.kind == kind }.map {
                RuntimeTool.Version(id: $0.version, label: ServiceCatalog.displayVersion($0.version),
                                    path: $0.binDir.deletingLastPathComponent().path)
            }
            let formulas = brew.filter { $0.kind == kind }.compactMap { db in
                db.serviceName.map {
                    RuntimeTool.Version(id: "brew:\($0)", label: "\(db.version) (Homebrew)",
                                        path: "\(BrewReader.prefix)/opt/\($0)")
                }
            }
            let versions = newestFirst(downloaded + formulas)
            return versions.isEmpty ? nil
                : RuntimeTool(key: kind.rawValue, name: kind.displayName, manager: .engine(kind), versions: versions)
        }
    }

    // MARK: Adding

    /// What the Add Runtime sheet offers. Node.js goes through mise when the
    /// Mac already uses it, so there is one Node.js to keep track of.
    public static func offers() -> [RuntimeTool] {
        let node = RuntimeTool(key: "node", name: "Node.js", manager: MiseManager.binary() == nil ? .node : .mise)
        return [node, RuntimeTool(key: "php", name: "PHP", manager: .php)]
            + ["bun", "deno", "go", "python", "ruby", "java"].map {
                RuntimeTool(key: $0, name: displayName($0), manager: .mise)
            }
            + EngineKind.allCases.map { RuntimeTool(key: $0.rawValue, name: $0.displayName, manager: .engine($0)) }
    }

    /// Uses the network; call off the main thread.
    public static func available(_ tool: RuntimeTool) -> Result<[AvailableVersion], DevBoxError> {
        switch tool.manager {
        case .mise where tool.key == "node", .node:
            let releases = NodeManager.releases()
            if !releases.isEmpty { return .success(releases) }
            guard tool.manager == .mise else {
                return .failure(DevBoxError("The version list could not be loaded. Type a version to continue."))
            }
            return MiseManager.available(tool.key).map { $0.map { AvailableVersion($0) } }
        case .mise:
            guard MiseManager.binary() != nil else {
                return .success([AvailableVersion("latest", note: "Also installs mise with Homebrew")])
            }
            return MiseManager.available(tool.key).map { $0.map { AvailableVersion($0) } }
        case .php:
            let versions = ServiceCatalog.offer("php")?.versions ?? []
            return .success(versions.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
                .map { AvailableVersion($0) })
        case .engine(let kind):
            let downloads = (ServiceCatalog.offer(kind.rawValue)?.versions ?? []).map {
                AvailableVersion($0, note: "Download")
            }
            let formulas = RuntimeInstaller.availablePackages().packages
                .filter { BrewReader.isKnownFormula($0) && BrewReader.kindFor($0) == kind }
                .reversed().map { AvailableVersion("brew:\($0)", note: "Homebrew") }
            return .success(downloads + formulas)
        case .composer, .nginx, .formula, .external:
            return .failure(DevBoxError("\(tool.name) has no selectable versions"))
        }
    }

    public static func install(_ tool: RuntimeTool, version: String, makeDefault: Bool,
                               progress: @escaping (String) -> Void = { _ in }) -> OperationResult {
        switch tool.manager {
        case .mise:
            var note = ""
            if MiseManager.binary() == nil {
                progress("Installing mise with Homebrew…")
                let mise = RuntimeInstaller.brewInstall("mise")
                guard mise.ok else { return mise }
                note = "\nTo use it in Terminal, add this line to ~/.zshrc:\neval \"$(\(BrewReader.prefix)/bin/mise activate zsh)\""
            }
            progress("Installing \(tool.name) \(version)…")
            let result = MiseManager.install(tool.key, version: version, makeDefault: makeDefault)
            return result.ok ? .success("\(tool.name) \(version) is installed\(note)") : result
        case .node:
            progress("Downloading Node.js \(version)…")
            let installed = NodeManager.install(version)
            guard installed.ok else { return installed }
            guard makeDefault else { return .success("Node.js \(version) is installed") }
            let used = NodeManager.use(version)
            return used.ok ? .success("Node.js \(version) is now the default") : used
        case .php:
            progress("Installing PHP \(version) with Homebrew…")
            let installed = PHPInstaller.install(version)
            guard installed.ok, makeDefault, let normalized = PHPInstaller.normalize(version) else { return installed }
            return usePHP(normalized)
        case .engine(let kind):
            if version.hasPrefix("brew:") {
                let formula = String(version.dropFirst(5))
                guard BrewReader.isKnownFormula(formula), BrewReader.kindFor(formula) == kind,
                      RuntimeInstaller.isAllowedPackage(formula) else { return .failure("Unsupported package") }
                progress("Installing \(formula) with Homebrew…")
                return RuntimeInstaller.brewInstall(formula)
            }
            let result = EngineInstaller.install(EngineVersion(kind: kind, version: version), progress: progress)
            return result == "ok"
                ? .success("\(tool.name) \(ServiceCatalog.displayVersion(version)) is ready for new databases")
                : .failure(result)
        case .composer, .nginx, .formula, .external:
            return .failure("\(tool.name) has no selectable versions")
        }
    }

    // MARK: Changing

    public static func use(_ tool: RuntimeTool, version: String) -> OperationResult {
        switch tool.manager {
        case .mise: return MiseManager.use(tool.key, version: version)
        case .node:
            let result = NodeManager.use(version)
            return result.ok ? .success("Node.js \(version) is now the default") : result
        case .php: return usePHP(version)
        case .nginx: return NginxManager.use(version, settings: WebSettings.load())
        case .composer, .formula, .engine, .external: return .failure("\(tool.name) has no default to change")
        }
    }

    private static func usePHP(_ version: String) -> OperationResult {
        let cli = PHPManager.useCLI(version: version)
        guard cli.ok else { return cli }
        let settings = WebSettings.load()
        if WebServer.status(settings).nginxRunning {
            if let started = PHPManager.installed().first(where: { $0.version == version }).map({ PHPManager.start($0) }),
               !started.ok { return started }
            let reloaded = WebServer.reload(settings)
            guard reloaded.ok else { return reloaded }
        }
        return .success("PHP \(version) is now the default")
    }

    public static func update(_ tool: RuntimeTool) -> OperationResult {
        guard !tool.versions.isEmpty else { return .failure("\(tool.name) is not installed") }
        switch tool.manager {
        case .mise: return MiseManager.update(tool.key)
        case .php:
            guard let version = tool.current?.id else { return .failure("Choose a default PHP version first") }
            return PHPInstaller.update(version)
        case .composer:
            return ComposerManager.resolve()?.source == .homebrew
                ? RuntimeInstaller.brewUpgrade("composer") : ComposerManager.update()
        case .nginx: return NginxManager.update(settings: WebSettings.load())
        case .formula(let formula): return RuntimeInstaller.brewUpgrade(formula)
        case .node:
            guard let current = tool.current?.id else { return .failure("Choose a default Node.js version first") }
            guard let newest = NodeManager.newest(inMajorOf: current) else {
                return .failure("The version list could not be loaded. Check your connection and try again.")
            }
            guard UpdateChecker.isNewer(newest, than: current) else { return .success("Node.js \(current) is up to date") }
            // The old version stays, because projects can be pinned to it.
            return install(tool, version: newest, makeDefault: true)
        case .engine(let kind): return updateEngine(tool, kind)
        case .external: return .failure("Install the version you want instead")
        }
    }

    /// Never under a running server: its files would be replaced while it writes.
    private static func updateEngine(_ tool: RuntimeTool, _ kind: EngineKind) -> OperationResult {
        let formulas = UpdateChecker.engineFormulas(tool)
        let outdated = formulas.filter { UpdateChecker.update(forFormula: $0) != nil }
        var updated: [String] = []
        for formula in outdated.isEmpty ? formulas : outdated {
            guard let version = tool.versions.first(where: { $0.id == "brew:\(formula)" }) else { continue }
            if let error = Store.lastLoadError { return .failure("The database list could not be read: \(error)") }
            let running = engineUsers(kind, version: version).filter(\.isRunning).map(\.name).sorted()
            guard running.isEmpty else { return .failure("Stop \(running.joined(separator: ", ")) first, then update again.") }
            let result = RuntimeInstaller.brewUpgrade(formula)
            guard result.ok else { return result }
            updated.append(formula)
        }
        return updated.isEmpty ? .failure("\(tool.name) has nothing to update") : .success("\(updated.joined(separator: ", ")) is up to date")
    }

    // MARK: Removing

    /// Why a version has to stay, or nil when it can go. Checked again right
    /// before removal, because the list on screen can be out of date.
    public static func removalBlocker(_ tool: RuntimeTool, version id: String) -> String? {
        guard let version = tool.versions.first(where: { $0.id == id }) else { return "\(tool.name) \(id) is not installed" }
        guard version.removable else {
            if case .external(let owner) = tool.manager { return "\(tool.name) \(version.label) is managed by \(owner)" }
            return "\(tool.name) \(version.label) belongs to another app"
        }
        if version.isDefault, tool.versions.count > 1 {
            return "\(tool.name) \(version.label) is the default. Choose another default first."
        }
        switch tool.manager {
        case .php:
            let sites = WebSettings.load().phpPins.filter { $0.value == id }.keys.sorted()
            return sites.isEmpty ? nil : "PHP \(id) is used by \(sites.joined(separator: ", "))"
        case .engine(let kind):
            return engineBlocker(kind, version: version)
        case .mise, .node, .composer, .nginx, .formula, .external:
            return nil
        }
    }

    private static func engineBlocker(_ kind: EngineKind, version: RuntimeTool.Version) -> String? {
        if let error = Store.lastLoadError { return "The database list could not be read: \(error)" }
        // A Homebrew engine always lists its own service, which goes with it.
        let users = engineUsers(kind, version: version).filter { $0.source != .brew || $0.isRunning }.map(\.name).sorted()
        return users.isEmpty ? nil : "\(kind.displayName) \(version.label) is used by \(users.joined(separator: ", "))"
    }

    private static func engineUsers(_ kind: EngineKind, version: RuntimeTool.Version) -> [ManagedDB] {
        let formula = version.id.hasPrefix("brew:") ? String(version.id.dropFirst(5)) : nil
        return DBInventory.all(forceFresh: true).filter { db in
            guard db.kind == kind else { return false }
            if db.source == .brew { return db.serviceName == formula }
            return db.binDir.map { isInside($0, version.path) } ?? false
        }
    }

    private static func isInside(_ url: URL, _ directory: String) -> Bool {
        let child = url.resolvingSymlinksInPath().path
        let parent = URL(fileURLWithPath: directory).resolvingSymlinksInPath().path
        return child == parent || child.hasPrefix(parent + "/")
    }

    public static func remove(_ stale: RuntimeTool, version id: String) -> OperationResult {
        guard let tool = inventory().first(where: { $0.id == stale.id }),
              let version = tool.versions.first(where: { $0.id == id }) else {
            return .failure("\(stale.name) \(id) is no longer installed")
        }
        if let blocker = removalBlocker(tool, version: id) { return .failure(blocker) }
        switch tool.manager {
        case .mise:
            return version.isDefault ? MiseManager.removeCompletely(tool.key, version: id)
                : MiseManager.uninstall(tool.key, version: id)
        case .node: return NodeManager.uninstall(id)
        case .php: return PHPInstaller.uninstall(id)
        case .composer:
            let result = trash(ComposerManager.pharPath.path, name: "Composer")
            guard result.ok else { return result }
            let synced = PHPManager.syncCLILinks()
            return synced.ok ? result : synced
        case .formula(let formula): return RuntimeInstaller.brewUninstall(formula)
        case .engine:
            return id.hasPrefix("brew:") ? RuntimeInstaller.brewUninstall(String(id.dropFirst(5)))
                : trash(version.path, name: "\(tool.name) \(version.label)")
        case .nginx, .external: return .failure("\(tool.name) can’t be removed here")
        }
    }

    static func trash(_ path: String, name: String) -> OperationResult {
        do {
            try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
            return .success("\(name) was moved to the Trash")
        } catch {
            return .failure("Couldn't move \(name) to the Trash: \(error.localizedDescription)")
        }
    }
}
