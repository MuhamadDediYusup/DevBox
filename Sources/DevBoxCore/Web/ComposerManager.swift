import CryptoKit
import Darwin
import Foundation

// MARK: - Composer (Herd-style, works out of the box)
//
// The `composer` shim prefers a user-installed composer (Homebrew etc.) and
// falls back to DevBox's own composer.phar under runtime/composer/. Install and
// update download the official phar plus its published SHA-256, verify, then
// atomically rename into place: a failed or mismatched download never touches
// the existing file.

public enum ComposerManager {
    public enum Source: String { case devbox, homebrew, none }

    public struct Status {
        public let installed: Bool
        public let source: Source
        public let path: String?
        public let version: String?
    }

    public static let pharURLRemote = URL(string: "https://getcomposer.org/download/latest-stable/composer.phar")!
    public static let shaURLRemote = URL(string: "https://getcomposer.org/download/latest-stable/composer.phar.sha256")!

    /// Downloads `url` into `dest`; returns an error message on failure. Injectable for tests.
    public typealias Fetcher = (_ url: URL, _ dest: URL) -> String?

    public static var fetcher: Fetcher = curlFetch

    /// External composer locations, in preference order. Injectable for tests.
    public static var externalCandidates: () -> [String] = {
        ["\(BrewReader.prefix)/bin/composer", "/opt/homebrew/bin/composer", "/usr/local/bin/composer"]
    }

    public static var dir: URL { WebRuntime.runtimeDir.appendingPathComponent("composer", isDirectory: true) }
    public static var pharPath: URL { dir.appendingPathComponent("composer.phar") }

    static func curlFetch(_ url: URL, _ dest: URL) -> String? {
        let r = Command.run("/usr/bin/curl", ["-fsSL", "--proto", "=https", "--connect-timeout", "15",
                                              "--max-time", "180", "-o", dest.path, url.absoluteString],
                            timeout: 200)
        return r.ok ? nil : "download of \(url.absoluteString) failed: \(r.trimmed)"
    }

    /// The composer the shim should wrap: user-installed first, else DevBox's phar.
    public static func resolve() -> (path: String, source: Source)? {
        let fm = FileManager.default
        for path in externalCandidates() where fm.fileExists(atPath: path) {
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            if resolved.hasPrefix(WebRuntime.binDir.path + "/") { continue } // never wrap our own shim
            return (resolved, .homebrew)
        }
        if fm.fileExists(atPath: pharPath.path) { return (pharPath.path, .devbox) }
        return nil
    }

    public static func status(runVersion: Bool = true) -> Status {
        guard let found = resolve() else { return Status(installed: false, source: .none, path: nil, version: nil) }
        var version: String?
        if runVersion, let php = defaultPHP() {
            let r = Command.run(php, [found.path, "--version", "--no-ansi"], timeout: 20)
            if r.ok { version = r.trimmed.split(separator: "\n").first.map(String.init) }
        }
        return Status(installed: true, source: found.source, path: found.path, version: version)
    }

    static func defaultPHP() -> String? {
        let available = PHPManager.installed()
        let settings = WebSettings.load()
        guard let def = PHPManager.effectiveDefault(settings, available: available) else { return available.first?.cliPath }
        return available.first { $0.version == def }?.cliPath
    }

    /// No-op when any composer is already available; otherwise installs the phar
    /// and refreshes terminal shims. Safe for the setup flow to call.
    @discardableResult
    public static func ensureInstalled() -> OperationResult {
        if let found = resolve() { return .success("Composer available (\(found.source.rawValue)): \(found.path)") }
        let r = install()
        guard r.ok else { return r }
        let sync = PHPManager.syncCLILinks()
        return sync.ok ? r : .failure("\(r.message), but terminal shim failed: \(sync.message)")
    }

    /// Downloads, verifies and atomically installs the latest stable phar.
    @discardableResult
    public static func install() -> OperationResult {
        let fm = FileManager.default
        do { try fm.createDirectory(at: dir, withIntermediateDirectories: true) } catch {
            return .failure("couldn't create \(dir.path): \(error.localizedDescription)")
        }
        let tag = UUID().uuidString
        let tmpPhar = dir.appendingPathComponent(".composer.phar.\(tag).tmp")
        let tmpSha = dir.appendingPathComponent(".composer.sha256.\(tag).tmp")
        defer { try? fm.removeItem(at: tmpPhar); try? fm.removeItem(at: tmpSha) }

        if let e = fetcher(shaURLRemote, tmpSha) { return .failure("Composer checksum: \(e)") }
        if let e = fetcher(pharURLRemote, tmpPhar) { return .failure("Composer: \(e)") }
        guard let shaText = try? String(contentsOf: tmpSha, encoding: .utf8),
              let expected = shaText.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).first
                .map({ $0.lowercased() }), expected.count == 64 else {
            return .failure("Composer checksum file is malformed")
        }
        guard let data = try? Data(contentsOf: tmpPhar), !data.isEmpty else {
            return .failure("Composer download is empty")
        }
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard actual == expected else {
            return .failure("Composer checksum mismatch (expected \(expected), got \(actual)); existing file left untouched")
        }
        chmod(tmpPhar.path, 0o755)
        guard rename(tmpPhar.path, pharPath.path) == 0 else {
            return .failure("couldn't install composer.phar: \(String(cString: strerror(errno)))")
        }
        return .success("Composer installed at \(pharPath.path)")
    }

    /// Same as install: always fetches latest-stable and swaps atomically.
    @discardableResult
    public static func update() -> OperationResult {
        let r = install()
        return r.ok ? .success(r.message.replacingOccurrences(of: "installed", with: "updated")) : r
    }
}
