import Darwin
import Foundation

// MARK: - Migration from Herd
//
// Makes DevBox self-contained: its own CA, its own certificates, optionally its
// own PHP builds. Everything here only *copies out of* Herd — nothing in Herd is
// modified or deleted, so a failed migration leaves Herd exactly as it was.

public struct MigrationReport {
    public var copied: [String] = []
    public var skipped: [String] = []
    public var failed: [String] = []

    public init() {}

    public var ok: Bool { failed.isEmpty }

    public var summary: String {
        var lines: [String] = []
        if !copied.isEmpty { lines.append("copied: " + copied.joined(separator: ", ")) }
        if !skipped.isEmpty { lines.append("already present: " + skipped.joined(separator: ", ")) }
        if !failed.isEmpty { lines.append("failed: " + failed.joined(separator: ", ")) }
        return lines.isEmpty ? "nothing to migrate" : lines.joined(separator: "\n")
    }
}

public enum Migration {
    /// Copies Herd's CA into DevBox so certificates can keep being issued after
    /// Herd is gone. The CA is what macOS already trusts, so copying it means
    /// every existing certificate stays valid with no re-trusting.
    @discardableResult
    public static func adoptCA(into report: inout MigrationReport) -> Bool {
        WebRuntime.ensureDirs()
        let fm = FileManager.default

        let sourceCert = WebRuntime.herdCA.appendingPathComponent("LaravelValetCASelfSigned.pem")
        let sourceKey = WebRuntime.herdCA.appendingPathComponent("LaravelValetCASelfSigned.key")
        guard fm.fileExists(atPath: sourceCert.path),
              fm.fileExists(atPath: sourceKey.path) else {
            report.skipped.append("CA (Herd has none)")
            return false
        }

        // Keep the file names Herd uses so TLSManager's fallback logic and any
        // external tooling that expects them keep working.
        let destCert = WebRuntime.caDir.appendingPathComponent("LaravelValetCASelfSigned.pem")
        let destKey = WebRuntime.caDir.appendingPathComponent("LaravelValetCASelfSigned.key")

        var didCopy = false
        for (source, dest, mode) in [
            (sourceCert, destCert, 0o644),
            (sourceKey, destKey, 0o600),
        ] {
            if fm.fileExists(atPath: dest.path) {
                report.skipped.append(dest.lastPathComponent)
                continue
            }
            do {
                try fm.copyItem(atPath: source.path, toPath: dest.path)
                try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: dest.path)
                report.copied.append(dest.lastPathComponent)
                didCopy = true
            } catch {
                report.failed.append("\(dest.lastPathComponent): \(error.localizedDescription)")
            }
        }
        return didCopy
    }

    /// Copies Herd's per-site certificates so secured sites keep working.
    @discardableResult
    public static func adoptCertificates(into report: inout MigrationReport) -> Int {
        WebRuntime.ensureDirs()
        let fm = FileManager.default
        let source = WebRuntime.herdCertificates
        guard let entries = try? fm.contentsOfDirectory(atPath: source.path) else {
            report.skipped.append("certificates (Herd has none)")
            return 0
        }

        var count = 0
        for entry in entries where entry.hasSuffix(".crt") || entry.hasSuffix(".key") {
            let dest = WebRuntime.certsDir.appendingPathComponent(entry)
            if fm.fileExists(atPath: dest.path) {
                report.skipped.append(entry)
                continue
            }
            do {
                try fm.copyItem(atPath: source.appendingPathComponent(entry).path, toPath: dest.path)
                let mode: Int = entry.hasSuffix(".key") ? 0o600 : 0o644
                try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: dest.path)
                count += 1
            } catch {
                report.failed.append("\(entry): \(error.localizedDescription)")
            }
        }
        if count > 0 { report.copied.append("\(count) certificate file(s)") }
        return count
    }

    /// Copies Herd's PHP builds into DevBox's runtime. This is the big one
    /// (~500 MB for three versions), so it is opt-in.
    @discardableResult
    public static func adoptPHP(into report: inout MigrationReport,
                                progress: (String) -> Void = { _ in }) -> Int {
        WebRuntime.ensureDirs()
        let fm = FileManager.default
        let herdBin = WebRuntime.herdHome.appendingPathComponent("bin", isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(atPath: herdBin.path) else {
            report.skipped.append("PHP (Herd has none)")
            return 0
        }

        let phpDir = WebRuntime.runtimeDir.appendingPathComponent("php", isDirectory: true)
        try? fm.createDirectory(at: phpDir, withIntermediateDirectories: true)

        var count = 0
        for entry in entries.sorted() where entry.hasPrefix("php") {
            // php85, php85-fpm — skip the `php` symlink (repointed below) and
            // any helper scripts.
            guard entry != "php",
                  entry.dropFirst(3).allSatisfy(\.isNumber) || entry.contains("-fpm") else { continue }
            let source = herdBin.appendingPathComponent(entry)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: source.path, isDirectory: &isDir), !isDir.boolValue else { continue }

            let dest = phpDir.appendingPathComponent(entry)
            if fm.fileExists(atPath: dest.path) {
                report.skipped.append(entry)
                continue
            }
            progress("copying \(entry)…")
            do {
                try fm.copyItem(atPath: source.path, toPath: dest.path)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dest.path)
                count += 1
            } catch {
                report.failed.append("\(entry): \(error.localizedDescription)")
            }
        }
        if count > 0 { report.copied.append("\(count) PHP binary file(s)") }

        // An earlier migration copied Herd's `php` symlink as-is, leaving a
        // runtime path that leads back into Herd's bin directory. Point it at
        // DevBox's own newest build instead.
        repointPHPSymlink(into: &report)
        return count
    }

    /// The unversioned `php` command in DevBox's runtime must resolve inside
    /// DevBox, not Herd's bin directory.
    static func repointPHPSymlink(into report: inout MigrationReport) {
        let fm = FileManager.default
        let phpDir = WebRuntime.runtimeDir.appendingPathComponent("php", isDirectory: true)
        let link = phpDir.appendingPathComponent("php")

        let builds = ((try? fm.contentsOfDirectory(atPath: phpDir.path)) ?? []).filter {
            $0.hasPrefix("php") && !$0.contains("-")
                && $0.count > 3 && $0.dropFirst(3).allSatisfy(\.isNumber)
        }
        guard let newest = builds.max(by: {
            $0.compare($1, options: .numeric) == .orderedAscending
        }) else { return }

        let isSymlink = (try? fm.destinationOfSymbolicLink(atPath: link.path)) != nil
        if !isSymlink && fm.fileExists(atPath: link.path) { return } // a real file: leave it

        do {
            if fm.fileExists(atPath: link.path) { try fm.removeItem(at: link) }
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: newest)
            report.copied.append("php → \(newest)")
        } catch {
            report.failed.append("php symlink: \(error.localizedDescription)")
        }
    }

    /// Copies each Herd PHP ini into DevBox's config, rewriting Herd-specific
    /// paths so the settings survive Herd being deleted:
    /// - `cacert.pem` moves into DevBox and `curl.cainfo`/`openssl.cafile`
    ///   follow it (without this, TLS verification in PHP apps breaks once
    ///   Herd's config is gone);
    /// - lines pointing into /Applications/Herd.app (Herd Pro's dump loader
    ///   and debug extension) are commented out — PHP then behaves stock.
    /// php-fpm is started with `PHPRC` pointing at the migrated file.
    @discardableResult
    public static func adoptPHPConfigs(into report: inout MigrationReport) -> Int {
        let fm = FileManager.default
        let herdConfig = WebRuntime.herdHome.appendingPathComponent("config/php", isDirectory: true)
        guard let versions = try? fm.contentsOfDirectory(atPath: herdConfig.path) else {
            report.skipped.append("php.ini (no Herd PHP config)")
            return 0
        }

        // The CA bundle every ini references.
        let caSource = herdConfig.appendingPathComponent("cacert.pem")
        let caDest = URL(fileURLWithPath: PHPManager.phpCACertPath)
        if fm.fileExists(atPath: caSource.path) {
            if fm.fileExists(atPath: caDest.path) {
                report.skipped.append("cacert.pem")
            } else {
                do {
                    try fm.createDirectory(at: caDest.deletingLastPathComponent(),
                                           withIntermediateDirectories: true)
                    try fm.copyItem(atPath: caSource.path, toPath: caDest.path)
                    report.copied.append("cacert.pem")
                } catch {
                    report.failed.append("cacert.pem: \(error.localizedDescription)")
                }
            }
        }

        let herdCAPath = WebRuntime.herdHome.appendingPathComponent("config/php/cacert.pem").path
        var count = 0
        for entry in versions where entry.allSatisfy(\.isNumber) {
            guard entry.count >= 2, let digits = Int(entry), digits > 9 else { continue }
            let version = "\(digits / 10).\(digits % 10)"
            let destination = URL(fileURLWithPath: PHPManager.phpIniPath(version: version))
            if fm.fileExists(atPath: destination.path) {
                report.skipped.append("php.ini \(version)")
                continue
            }
            let source = herdConfig.appendingPathComponent(entry).appendingPathComponent("php.ini")
            guard let content = try? String(contentsOfFile: source.path, encoding: .utf8) else {
                report.failed.append("php.ini \(version): unreadable")
                continue
            }

            let rewritten = content.split(separator: "\n", omittingEmptySubsequences: false)
                .map { line -> String in
                    if line.contains("/Applications/Herd.app") {
                        return "; (Herd Pro reference removed by DevBox) " + line
                    }
                    return line.replacingOccurrences(of: herdCAPath, with: caDest.path)
                }
                .joined(separator: "\n")

            do {
                try fm.createDirectory(at: destination.deletingLastPathComponent(),
                                       withIntermediateDirectories: true)
                try rewritten.write(to: destination, atomically: true, encoding: .utf8)
                report.copied.append("php.ini \(version)")
                count += 1
            } catch {
                report.failed.append("php.ini \(version): \(error.localizedDescription)")
            }
        }
        return count
    }

    /// Parks the real site directories instead of Herd's symlink farm. Herd's
    /// `config/valet/Sites` holds only links into the user's own folders
    /// (usually `~/Sites`), so DevBox parks those folders directly and links
    /// the stragglers by name. Nothing is moved; Herd's files stay untouched.
    @discardableResult
    public static func adoptSites(settings: inout WebSettings) -> MigrationReport {
        var report = MigrationReport()
        let fm = FileManager.default
        let home = URL(fileURLWithPath: UserHome.path, isDirectory: true)
        let herdSites = WebRuntime.herdHome
            .appendingPathComponent("config/valet/Sites", isDirectory: true)
        guard fm.fileExists(atPath: herdSites.path) else {
            report.skipped.append("sites (no Herd symlink farm)")
            return report
        }

        // Parking the real directory serves every symlink target inside it.
        let realPark = home.appendingPathComponent("Sites", isDirectory: true)
        var parkedReal = false
        if fm.fileExists(atPath: realPark.path) {
            if !settings.paths.contains(realPark.path) {
                settings.paths.append(realPark.path)
                report.copied.append("parked \(realPark.path)")
            }
            parkedReal = true
        }

        guard let entries = try? fm.contentsOfDirectory(atPath: herdSites.path) else {
            return report
        }
        for name in entries.sorted() {
            let entry = herdSites.appendingPathComponent(name)
            guard let target = try? fm.destinationOfSymbolicLink(atPath: entry.path) else {
                // A real directory parked inside Herd's config: clone it out
                // so the project does not live under Herd's data anymore.
                try? fm.createDirectory(at: realPark, withIntermediateDirectories: true)
                parkedReal = true
                let destination = realPark.appendingPathComponent(name).path
                if fm.fileExists(atPath: destination) {
                    report.skipped.append("\(name) (already at \(destination))")
                } else {
                    do {
                        try fm.copyItem(atPath: entry.path, toPath: destination)
                        report.copied.append("\(name) cloned to \(destination)")
                    } catch {
                        report.failed.append("\(name): \(error.localizedDescription)")
                    }
                }
                continue
            }

            let resolved = (target as NSString).standardizingPath
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: resolved, isDirectory: &isDir), isDir.boolValue else {
                report.skipped.append("\(name) → \(target) (target missing)")
                continue
            }
            // Already served by the parked real directory.
            if parkedReal, (resolved as NSString).deletingLastPathComponent == realPark.path {
                continue
            }
            if settings.linked[name] == nil {
                settings.linked[name] = resolved
                report.copied.append("linked \(name) → \(resolved)")
            }
        }

        // The symlink farm and the empty ~/Herd park entries are Herd-owned;
        // DevBox no longer needs them.
        settings.paths.removeAll { path in
            let standard = (path as NSString).standardizingPath
            return standard.hasPrefix(WebRuntime.herdHome.path)
                || standard == home.appendingPathComponent("Herd").path
        }
        return report
    }

    /// Reports what still depends on Herd. Used by `devboxctl migrate status`.
    public static func dependencies() -> [String] {
        var deps: [String] = []
        let fm = FileManager.default

        if !RuntimeBinaries.isSelfContained {
            deps.append("nginx/dnsmasq are not in DevBox's runtime yet")
        }
        if !fm.fileExists(atPath: WebRuntime.caDir
            .appendingPathComponent("LaravelValetCASelfSigned.pem").path)
            && !fm.fileExists(atPath: TLSManager.caCertPath) {
            deps.append("CA is not in DevBox yet (certificates cannot be issued after Herd is removed)")
        }
        let settings = WebSettings.load()
        if settings.paths.contains(where: { $0.hasPrefix(WebRuntime.herdHome.path) }) {
            deps.append("sites are still parked inside Herd's config directory — run `devboxctl migrate sites`")
        }
        let herdCACert = WebRuntime.herdHome
            .appendingPathComponent("config/php/cacert.pem").path
        let devboxCACert = PHPManager.phpCACertPath
        if fm.fileExists(atPath: herdCACert) && !fm.fileExists(atPath: devboxCACert) {
            deps.append("PHP's CA bundle still lives in Herd's config — run `devboxctl migrate php`")
        }
        let php = PHPManager.installed()
        let herdPHP = php.filter { $0.source == .herd }
        if !herdPHP.isEmpty {
            let versions = herdPHP.map(\.version).joined(separator: ", ")
            deps.append("PHP \(versions) still runs from Herd's bin directory")
        }
        // Herd's builds read their ini from Herd's config dir (compiled-in
        // scan path); without a migrated copy, deleting Herd would silently
        // drop every setting, including TLS verification.
        for version in php where version.source == .devbox {
            let digits = version.compact
            let herdIni = WebRuntime.herdHome
                .appendingPathComponent("config/php/\(digits)/php.ini").path
            if fm.fileExists(atPath: herdIni)
                && !fm.fileExists(atPath: PHPManager.phpIniPath(version: version.version)) {
                deps.append("PHP \(version.version) reads its php.ini from Herd's config — run `devboxctl migrate php`")
            }
        }
        if deps.isEmpty { deps.append("none — DevBox is self-contained") }
        return deps
    }
}
