import CryptoKit
import Foundation

/// Knows which installed tools and services have a newer version.
///
/// Looking online is one short curl for the formulas on this Mac plus one mise
/// call per tool that follows a range. The answers are stored, so showing them
/// costs no process and no network, and an update disappears from the list as
/// soon as the new version is installed.
public enum UpdateChecker {
    struct Cache: Codable, Equatable {
        var checkedAt: Date
        var latest: [String: String]
    }

    static let interval: TimeInterval = 24 * 3600
    /// After a failed check, such as without a connection.
    static let retryInterval: TimeInterval = 3600

    private static let lock = NSLock()
    private static var memory: Cache?
    private static var lastAttempt = Date.distantPast
    private static var composerHash: (fingerprint: String, value: String)?

    static var file: URL { Store.root.appendingPathComponent("updates.json") }

    /// Injectable so tests never use the network. One result per URL, nil when it failed.
    static var fetch: ([String]) -> [String?] = curlFetch

    // MARK: Stored answers

    private static func cache() -> Cache? {
        lock.lock()
        defer { lock.unlock() }
        if memory == nil {
            memory = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Cache.self, from: $0) }
        }
        return memory
    }

    static func forget() {
        lock.lock()
        memory = nil
        lastAttempt = .distantPast
        lock.unlock()
    }

    public static var lastChecked: Date? { cache()?.checkedAt }

    /// `abs` keeps a clock that was set back from blocking checks forever.
    public static var isDue: Bool {
        let checked = lastChecked ?? .distantPast
        lock.lock()
        let attempted = lastAttempt
        lock.unlock()
        return abs(checked.timeIntervalSinceNow) >= interval && abs(attempted.timeIntervalSinceNow) >= retryInterval
    }

    // MARK: Versions

    /// Homebrew folder names: a dotted version with an optional `_revision`.
    static func isNewer(_ candidate: String, than installed: String) -> Bool {
        func parts(_ text: String) -> (version: String, revision: Int)? {
            guard text.range(of: #"^[0-9]+(\.[0-9]+)*(_[0-9]+)?$"#, options: .regularExpression) != nil else { return nil }
            let split = text.split(separator: "_")
            return (String(split[0]), split.count > 1 ? Int(split[1]) ?? 0 : 0)
        }
        // Anything else has no reliable order, so it is never announced as an update.
        guard let new = parts(candidate), let old = parts(installed) else { return false }
        if NginxManager.isNewer(new.version, than: old.version) { return true }
        return !NginxManager.isNewer(old.version, than: new.version) && new.revision > old.revision
    }

    /// The version Homebrew has linked, from the `opt` symlink.
    static func installedVersion(of formula: String) -> String? {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: "\(BrewReader.prefix)/opt/\(formula)"))
            .map { ($0 as NSString).lastPathComponent }
    }

    /// Engines whose next version still reads the same data. An unversioned
    /// `mysql` or `postgresql` can jump to a new major version and is left out.
    static func isUpdatableEngine(_ formula: String) -> Bool {
        BrewReader.isKnownFormula(formula) && (formula.contains("@") || BrewReader.kindFor(formula) == .redis)
    }

    public static func update(forFormula formula: String) -> String? {
        guard let latest = cache()?.latest["brew:\(formula)"], let installed = installedVersion(of: formula),
              isNewer(latest, than: installed) else { return nil }
        return latest
    }

    /// DevBox runs its own copy of nginx, so Homebrew's folder does not say what is in use.
    static func update(forNginx installed: String) -> String? {
        guard let latest = cache()?.latest["brew:nginx"]?.split(separator: "_").first.map(String.init),
              isNewer(latest, than: installed) else { return nil }
        return latest
    }

    static func phpFormula(_ php: PHPVersion) -> String? {
        guard php.source == .brew else { return nil }
        // …/opt/<formula>/sbin/php-fpm
        let formula = URL(fileURLWithPath: php.fpmPath).deletingLastPathComponent()
            .deletingLastPathComponent().lastPathComponent
        return formula == "php" || formula.hasPrefix("php@") ? formula : nil
    }

    /// The newer version of a tool on the Runtimes page, or nil.
    public static func update(for tool: RuntimeTool) -> String? {
        guard tool.canUpdate, let latest = cache()?.latest else { return nil }
        switch tool.manager {
        case .mise:
            guard let newest = latest["mise:\(tool.key)@\(tool.requested ?? "")"], let current = tool.current?.id,
                  !tool.versions.contains(where: { $0.id == newest }), isNewer(newest, than: current) else { return nil }
            return newest
        case .node:
            guard let current = tool.current?.id, let newest = latest["node:\(major(current))"],
                  isNewer(newest, than: current) else { return nil }
            return newest
        case .php:
            guard let current = tool.current,
                  let php = PHPManager.installed().first(where: { $0.version == current.id }) else { return nil }
            return phpFormula(php).flatMap(update(forFormula:))
        case .composer:
            if ComposerManager.resolve()?.source == .homebrew { return update(forFormula: "composer") }
            guard let newest = latest["composer.phar"], let installed = composerPharHash(), newest != installed else { return nil }
            return "latest"
        case .nginx: return tool.current.flatMap { update(forNginx: String($0.label.prefix { $0 != " " })) }
        case .formula(let formula): return update(forFormula: formula)
        case .engine: return engineFormulas(tool).lazy.compactMap(update(forFormula:)).first
        case .external: return nil
        }
    }

    public static func updates(for tools: [RuntimeTool]) -> [String: String] {
        guard cache() != nil else { return [:] }
        return Dictionary(tools.compactMap { tool in update(for: tool).map { (tool.id, $0) } }) { first, _ in first }
    }

    /// Updates for the Services page, by the row they belong to.
    public static func updates(nginx: String, php: [PHPVersion], local: [LocalServices.Status],
                               brew: [BrewService]) -> [String: String] {
        guard cache() != nil else { return [:] }
        var found: [String: String] = [:]
        found["nginx"] = update(forNginx: nginx)
        for version in php { found["php:\(version.version)"] = phpFormula(version).flatMap(update(forFormula:)) }
        for status in local { found["local:\(status.service.id)"] = update(forFormula: status.service.formula) }
        for service in brew { found["brew:\(service.formula)"] = update(forFormula: service.formula) }
        return found
    }

    static func engineFormulas(_ tool: RuntimeTool) -> [String] {
        tool.versions.compactMap { $0.id.hasPrefix("brew:") ? String($0.id.dropFirst(5)) : nil }.filter(isUpdatableEngine)
    }

    static func major(_ version: String) -> String { String(version.prefix { $0 != "." }) }

    private static func composerPharHash() -> String? {
        let path = ComposerManager.pharPath.path
        let fingerprint = BrewReader.mtimeFingerprint([path])
        lock.lock()
        let known = composerHash
        lock.unlock()
        if let known, known.fingerprint == fingerprint { return known.value }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        let value = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        lock.lock()
        composerHash = (fingerprint, value)
        lock.unlock()
        return value
    }

    // MARK: Looking online

    private struct Question {
        let key: String
        let url: String
        let read: (String) -> String?
    }

    static func parseFormula(_ text: String) -> String? {
        guard let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let version = (json["versions"] as? [String: Any])?["stable"] as? String else { return nil }
        let revision = json["revision"] as? Int ?? 0
        return revision > 0 ? "\(version)_\(revision)" : version
    }

    /// The PHP tap has no JSON; its formula names the source archive.
    static func parsePHPFormula(_ text: String) -> String? {
        func capture(_ pattern: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .anchorsMatchLines),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[range])
        }
        guard let version = capture(#"^  url ".*/php-([0-9]+\.[0-9]+\.[0-9]+)\.tar"#) else { return nil }
        return capture(#"^  revision ([0-9]+)"#).map { "\(version)_\($0)" } ?? version
    }

    private static func question(forFormula formula: String) -> Question? {
        guard formula.range(of: #"^[A-Za-z0-9][A-Za-z0-9@._+-]*$"#, options: .regularExpression) != nil else { return nil }
        let key = "brew:\(formula)"
        let receipt = URL(fileURLWithPath: "\(BrewReader.prefix)/opt/\(formula)/INSTALL_RECEIPT.json")
        let tap = (try? Data(contentsOf: receipt))
            .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
            .flatMap { ($0["source"] as? [String: Any])?["tap"] as? String }
        switch tap {
        case "homebrew/core"?:
            return Question(key: key, url: "https://formulae.brew.sh/api/formula/\(formula).json", read: parseFormula)
        case "shivammathur/php"?:
            return Question(key: key, url: "https://raw.githubusercontent.com/shivammathur/homebrew-php/HEAD/Formula/\(formula).rb",
                            read: parsePHPFormula)
        // Homebrew not having nginx yet does not matter: updating installs it.
        case nil where formula == "nginx":
            return Question(key: key, url: "https://formulae.brew.sh/api/formula/nginx.json", read: parseFormula)
        default: return nil
        }
    }

    private static func questions(_ tools: [RuntimeTool]) -> [Question] {
        var formulas = Set(BrewServices.formulas())
        formulas.formUnion(LocalServices.added().map(\.formula))
        formulas.formUnion(PHPManager.installed().compactMap(phpFormula))
        var others: [Question] = []
        for tool in tools {
            switch tool.manager {
            case .formula(let formula): formulas.insert(formula)
            case .nginx: formulas.insert("nginx")
            case .engine: formulas.formUnion(engineFormulas(tool))
            case .composer:
                if ComposerManager.resolve()?.source == .homebrew { formulas.insert("composer") } else {
                    others.append(Question(key: "composer.phar", url: ComposerManager.shaURLRemote.absoluteString) {
                        $0.split(whereSeparator: \.isWhitespace).first.map { $0.lowercased() }.flatMap { $0.count == 64 ? $0 : nil }
                    })
                }
            case .mise, .node, .php, .external: break
            }
        }
        return formulas.sorted().compactMap(question(forFormula:)) + others
    }

    /// Asks for the newest versions and stores them. Blocks on the network; call
    /// it off the main thread.
    public static func check() -> OperationResult {
        lock.lock()
        lastAttempt = Date()
        lock.unlock()
        let tools = RuntimeManager.inventory()
        let questions = questions(tools)
        var latest: [String: String] = [:]
        for (question, answer) in zip(questions, questions.isEmpty ? [] : fetch(questions.map(\.url))) {
            latest[question.key] = answer.flatMap(question.read)
        }
        var asked = questions.count
        for tool in tools where tool.canUpdate {
            switch tool.manager {
            case .mise:
                guard let requested = tool.requested else { continue }
                asked += 1
                latest["mise:\(tool.key)@\(requested)"] = MiseManager.latest(tool.key, matching: requested)
            case .node:
                guard let current = tool.current?.id else { continue }
                asked += 1
                latest["node:\(major(current))"] = NodeManager.newest(inMajorOf: current)
            default: continue
            }
        }
        guard asked > 0 else { return .success("Nothing to check") }
        guard !latest.isEmpty else { return .failure("New versions could not be looked up. Check your connection and try again.") }

        // One unreachable source keeps its last known answer.
        let merged = (cache()?.latest ?? [:]).merging(latest) { _, new in new }
        let fresh = Cache(checkedAt: Date(), latest: merged)
        lock.lock()
        memory = fresh
        lock.unlock()
        do {
            try FileManager.default.createDirectory(at: Store.root, withIntermediateDirectories: true)
            try JSONEncoder().encode(fresh).write(to: file, options: .atomic)
        } catch {
            return .failure("The result could not be saved: \(error.localizedDescription)")
        }
        return .success("Checked for updates")
    }

    /// One curl for all addresses, so the connection is reused.
    static func curlFetch(_ urls: [String]) -> [String?] {
        let marker = "devbox-\(UUID().uuidString)"
        let response = Command.run("/usr/bin/curl", [
            "--fail", "--silent", "--location", "--compressed", "--proto", "=https", "--proto-redir", "=https",
            "--connect-timeout", "8", "--max-time", "15", "--max-filesize", "1048576",
            "--write-out", "\n\(marker) %{http_code}\n",
        ] + urls, timeout: 60)
        return split(response.output, marker: marker, count: urls.count)
    }

    static func split(_ output: String, marker: String, count: Int) -> [String?] {
        var answers: [String?] = []
        var body: [Substring] = []
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix(marker) {
                answers.append(line.hasSuffix(" 200") ? body.joined(separator: "\n") : nil)
                body = []
            } else {
                body.append(line)
            }
        }
        return Array((answers + Array(repeating: nil, count: count)).prefix(count))
    }
}
