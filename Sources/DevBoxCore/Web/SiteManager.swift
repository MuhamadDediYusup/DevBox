import Foundation

// MARK: - Site model

public enum SiteFramework: String {
    case laravel, wordpress, statamic, symfony, plain, staticSite, node, next, vite

    public var displayName: String {
        switch self {
        case .laravel: return "Laravel"
        case .wordpress: return "WordPress"
        case .statamic: return "Statamic"
        case .symfony: return "Symfony"
        case .plain: return "PHP"
        case .staticSite: return "Static"
        case .node: return "Node.js"
        case .next: return "Next.js"
        case .vite: return "Vite"
        }
    }

    public var isNode: Bool { self == .node || self == .next || self == .vite }

    /// Front controller relative to the docroot, or nil for static sites.
    public var frontController: String? {
        switch self {
        case .staticSite, .node, .next, .vite: return nil
        default: return "index.php"
        }
    }
}

public struct Site: Identifiable, Hashable {
    public let name: String
    public let path: String
    public let docroot: String
    public let framework: SiteFramework
    public let phpVersion: String
    public let secured: Bool
    public let tld: String

    public var id: String { name }
    public var url: String { "\(secured ? "https" : "http")://\(name).\(tld)" }
    public var host: String { "\(name).\(tld)" }

    public init(name: String, path: String, docroot: String, framework: SiteFramework,
                phpVersion: String, secured: Bool, tld: String) {
        self.name = name
        self.path = path
        self.docroot = docroot
        self.framework = framework
        self.phpVersion = phpVersion
        self.secured = secured
        self.tld = tld
    }
}

// MARK: - Discovery

public enum SiteManager {
    /// Every served site, sorted by name. Pure filesystem work: a `stat` per
    /// candidate directory plus a handful of marker-file checks.
    public static func all(_ settings: WebSettings) -> [Site] {
        var found: [String: Site] = [:]

        for dir in settings.paths {
            for entry in subdirectories(of: dir) {
                // nginx cannot serve names outside the safe shape (a space in
                // server_name would fail `nginx -t` and take every site down),
                // so unparkable directory names are skipped at discovery.
                guard isServeableName(entry.name) else { continue }
                guard found[entry.name] == nil else { continue }
                found[entry.name] = makeSite(name: entry.name, path: entry.path, settings: settings)
            }
        }

        // Linked sites win over a parked directory of the same name.
        for (name, path) in settings.linked where isServeableName(name) {
            found[name] = makeSite(name: name, path: path, settings: settings)
        }

        // Aliases: an extra domain for an existing site (`isolate`, custom
        // names). The alias shares the target's docroot and framework; its PHP
        // pin is looked up under the alias's own name, so isolating is just
        // pinning the alias. A dangling alias (target gone) is skipped.
        for (alias, target) in settings.aliases where isServeableName(alias) {
            guard let site = found[target], found[alias] == nil else { continue }
            found[alias] = makeSite(name: alias, path: site.path, settings: settings)
        }

        return found.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    public static func makeSite(name: String, path: String, settings: WebSettings) -> Site {
        let docroot = docroot(for: path)
        return Site(
            name: name,
            path: path,
            docroot: docroot,
            framework: framework(at: path, docroot: docroot),
            phpVersion: settings.phpPins[name] ?? settings.defaultPHP,
            secured: settings.secured.contains(name),
            tld: settings.tld
        )
    }

    /// `public/` when it exists (Laravel, Symfony, most modern PHP), else the
    /// site root. Matches what Valet's BasicWithPublic driver does.
    public static func docroot(for path: String) -> String {
        let fm = FileManager.default
        let publicDir = (path as NSString).appendingPathComponent("public")
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: publicDir, isDirectory: &isDir), isDir.boolValue {
            return publicDir
        }
        return path
    }

    public static func framework(at path: String, docroot: String) -> SiteFramework {
        let fm = FileManager.default
        func has(_ relative: String) -> Bool {
            fm.fileExists(atPath: (path as NSString).appendingPathComponent(relative))
        }
        func hasInDocroot(_ relative: String) -> Bool {
            fm.fileExists(atPath: (docroot as NSString).appendingPathComponent(relative))
        }

        if has("artisan") && hasInDocroot("index.php") { return .laravel }
        if has("wp-config.php") || has("wp-config-sample.php") { return .wordpress }
        if has("statamic") || has("please") { return .statamic }
        if has("bin/console") && has("symfony.lock") { return .symfony }

        // Any .php file in the docroot means it needs a PHP handler.
        if let entries = try? fm.contentsOfDirectory(atPath: docroot),
           entries.contains(where: { $0.hasSuffix(".php") }) {
            return .plain
        }
        if let node = NodeProject.detect(at: path) { return node.framework }
        return .staticSite
    }

    static func subdirectories(of dir: String) -> [(name: String, path: String)] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { return [] }
        var result: [(String, String)] = []
        for entry in entries where !entry.hasPrefix(".") {
            let full = (dir as NSString).appendingPathComponent(entry)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue else { continue }
            result.append((entry, full))
        }
        return result
    }

    // MARK: Mutations

    public static func park(_ path: String, settings: inout WebSettings) -> OperationResult {
        var normalized = path
        while normalized.count > 1 && normalized.hasSuffix("/") { normalized.removeLast() }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: normalized, isDirectory: &isDir), isDir.boolValue else {
            return .failure("Not a directory: \(normalized)")
        }
        guard !settings.paths.contains(normalized) else {
            return .success("\(normalized) is already parked")
        }
        settings.paths.append(normalized)
        return .success("Parked \(normalized)")
    }

    public static func unpark(_ path: String, settings: inout WebSettings) -> OperationResult {
        var normalized = path
        while normalized.count > 1 && normalized.hasSuffix("/") { normalized.removeLast() }
        guard let index = settings.paths.firstIndex(of: normalized) else {
            return .failure("\(normalized) is not parked")
        }
        settings.paths.remove(at: index)
        return .success("Unparked \(normalized)")
    }

    public static func link(name: String, path: String, settings: inout WebSettings) -> OperationResult {
        guard name.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9._-]*$"#, options: .regularExpression) != nil else {
            return .failure("Invalid site name: \(name)")
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            return .failure("Not a directory: \(path)")
        }
        settings.linked[name] = path
        return .success("Linked \(name).\(settings.tld) → \(path)")
    }

    public static func unlink(name: String, settings: inout WebSettings) -> OperationResult {
        guard settings.linked.removeValue(forKey: name) != nil else {
            return .failure("\(name) is not linked")
        }
        settings.secured.remove(name)
        settings.phpPins.removeValue(forKey: name)
        // Aliases without a target are dead config; drop them with the site.
        for (alias, target) in settings.aliases where target == name {
            settings.aliases.removeValue(forKey: alias)
            settings.secured.remove(alias)
            settings.phpPins.removeValue(forKey: alias)
        }
        return .success("Unlinked \(name)")
    }

    public static func secure(name: String, on: Bool, settings: inout WebSettings) -> OperationResult {
        if on {
            let exists = all(settings).contains { $0.name == name } || settings.proxies[name] != nil
            guard exists else {
                return .failure("No site or proxy named \(name)")
            }
            settings.secured.insert(name)
            return .success("Secured \(name).\(settings.tld)")
        }
        settings.secured.remove(name)
        return .success("Unsecured \(name).\(settings.tld)")
    }

    public static func pin(name: String, php: String?, settings: inout WebSettings) -> OperationResult {
        // A pin for a name that serves nothing is orphan config; reject it so
        // typos don't silently accumulate in webserver.json.
        let known = all(settings).contains { $0.name == name } || settings.proxies[name] != nil
        guard known else {
            return .failure("No site or proxy named \(name)")
        }
        if let php, !php.isEmpty {
            settings.phpPins[name] = php
            return .success("\(name) now uses PHP \(php)")
        }
        settings.phpPins.removeValue(forKey: name)
        return .success("\(name) now uses the default PHP version")
    }

    // MARK: Aliases (isolate / extra domains)

    /// Adds an alias domain that serves an existing site. The alias can carry
    /// its own PHP pin and HTTPS state, like a separate site.
    public static func alias(site: String, name: String, settings: inout WebSettings) -> OperationResult {
        guard name.range(of: namePattern, options: .regularExpression) != nil else {
            return .failure("Invalid alias name: \(name)")
        }
        guard name != site else { return .failure("Alias and site name are identical") }
        let existing = all(settings).map(\.name)
        guard existing.contains(site) else {
            return .failure("No site named \(site)")
        }
        if existing.contains(name) {
            return .failure("\(name) is already a site")
        }
        guard settings.proxies[name] == nil else {
            return .failure("\(name) is already a proxy")
        }
        settings.aliases[name] = site
        return .success("\(name).\(settings.tld) now serves \(site)")
    }

    public static func unalias(name: String, settings: inout WebSettings) -> OperationResult {
        guard settings.aliases.removeValue(forKey: name) != nil else {
            return .failure("\(name) is not an alias")
        }
        settings.secured.remove(name)
        settings.phpPins.removeValue(forKey: name)
        return .success("Removed alias \(name)")
    }

    /// Herd's `isolate`: serve a site under `<name>-<php>` with that PHP
    /// version, so it can be tested beside the main domain. Re-running it for
    /// the same site and version just re-pins the existing alias.
    public static func isolate(site: String, php: String, settings: inout WebSettings) -> OperationResult {
        let name = "\(site)-\(php.replacingOccurrences(of: ".", with: ""))"
        if settings.aliases[name] == site {
            settings.phpPins[name] = php
            return .success("\(site) isolated at \(name).\(settings.tld) on PHP \(php)")
        }
        let created = alias(site: site, name: name, settings: &settings)
        guard created.ok else { return created }
        settings.phpPins[name] = php
        return .success("\(site) isolated at \(name).\(settings.tld) on PHP \(php)")
    }

    static let namePattern = #"^[a-zA-Z0-9][a-zA-Z0-9._-]*$"#

    /// True when a directory name can become an nginx server_name.
    public static func isServeableName(_ name: String) -> Bool {
        name.range(of: namePattern, options: .regularExpression) != nil
    }
}

// MARK: - Proxies

/// Reverse proxies: `<name>.<tld>` forwards to a local dev server (Vite,
/// Next.js, any `localhost:<port>` app that nginx should front).
public enum ProxyManager {
    public static func add(name: String, port: Int, settings: inout WebSettings) -> OperationResult {
        guard name.range(of: SiteManager.namePattern, options: .regularExpression) != nil else {
            return .failure("Invalid proxy name: \(name)")
        }
        guard (1...65535).contains(port) else {
            return .failure("Port must be between 1 and 65535")
        }
        let sites = SiteManager.all(settings).map(\.name)
        guard !sites.contains(name) else {
            return .failure("\(name) is already a site")
        }
        guard settings.proxies[name] == nil else {
            return .failure("\(name) is already a proxy")
        }
        settings.proxies[name] = port
        return .success("\(name).\(settings.tld) → 127.0.0.1:\(port)")
    }

    public static func remove(name: String, settings: inout WebSettings) -> OperationResult {
        guard settings.proxies.removeValue(forKey: name) != nil else {
            return .failure("\(name) is not a proxy")
        }
        settings.secured.remove(name)
        return .success("Removed proxy \(name)")
    }
}
