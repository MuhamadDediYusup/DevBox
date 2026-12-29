import Darwin
import Foundation

// MARK: - Node.js version management
//
// Herd's Node tab, reimplemented lighter: official nodejs.org builds unpacked
// under DevBox's runtime directory, one global default exposed through symlinks
// in DevBox's bin directory, and per-site selection through `.node-version`
// files — the convention nvm, fnm and volta already read. No shims on PATH
// beyond the bin directory the user adds once.

public struct NodeVersion: Identifiable, Hashable {
    /// "22.20.0"
    public let version: String
    /// Directory containing this build (`…/runtime/node/22.20.0`).
    public let path: String

    public init(version: String, path: String) {
        self.version = version
        self.path = path
    }

    public var id: String { version }
    public var binDir: String { (path as NSString).appendingPathComponent("bin") }
}

public enum NodeManager {
    /// The tools a node build ships; every one that exists gets a symlink.
    static let tools = ["node", "npm", "npx", "corepack", "yarn", "pnpm"]

    public static var nodeRoot: URL {
        WebRuntime.runtimeDir.appendingPathComponent("node", isDirectory: true)
    }

    /// `export PATH="…/DevBox/bin:$PATH"` — the one-time shell setup.
    public static var pathExport: String {
        "export PATH=\"\(WebRuntime.binDir.path):$PATH\""
    }

    /// True when DevBox's bin dir is already on this process's PATH.
    public static var pathInstalled: Bool {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        return path.split(separator: ":").contains { $0 == WebRuntime.binDir.path }
    }

    // MARK: Discovery

    public static func installed() -> [NodeVersion] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: nodeRoot.path) else { return [] }
        var result: [NodeVersion] = []
        for entry in entries.sorted() {
            guard isVersion(entry) else { continue }
            let bin = nodeRoot.appendingPathComponent(entry)
                .appendingPathComponent("bin", isDirectory: true)
            guard fm.isExecutableFile(atPath: bin.appendingPathComponent("node").path) else { continue }
            result.append(NodeVersion(version: entry, path: nodeRoot.appendingPathComponent(entry).path))
        }
        // Highest first, numeric, so "9" never sorts above "22".
        return result.sorted {
            $0.version.compare($1.version, options: .numeric) == .orderedDescending
        }
    }

    /// The version the bin shims currently point at, if any.
    public static func defaultVersion() -> String? {
        let link = WebRuntime.binDir.appendingPathComponent("node")
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) else {
            return nil
        }
        // …/runtime/node/<version>/bin/node
        let parts = (target as NSString).pathComponents
        guard let index = parts.firstIndex(of: "node"), index + 1 < parts.count else { return nil }
        return parts[index + 1]
    }

    // MARK: Install

    public static func isVersion(_ value: String) -> Bool {
        value.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil
    }

    public static func downloadURL(version: String, architecture: String = currentArch) -> String {
        "https://nodejs.org/dist/v\(version)/node-v\(version)-darwin-\(architecture).tar.gz"
    }

    public static var currentArch: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x64"
        #endif
    }

    /// Every release nodejs.org publishes, newest first; empty when it can't be read.
    static func fetchReleases() -> [AvailableVersion] {
        let response = Command.run("/usr/bin/curl", [
            "--fail", "--silent", "--location", "--proto", "=https", "--proto-redir", "=https",
            "--max-time", "30", "--max-filesize", "4194304", "https://nodejs.org/dist/index.json",
        ], timeout: 35)
        return response.ok ? parseReleases(Data(response.output.utf8)) : []
    }

    /// Injectable so tests never use the network.
    static var releases: () -> [AvailableVersion] = fetchReleases

    /// Staying inside a major version is the only update that needs no decision.
    static func newest(inMajorOf version: String) -> String? {
        let major = UpdateChecker.major(version)
        return releases().first { UpdateChecker.major($0.version) == major }?.version
    }

    static func latestLTS() -> String? { releases().first { !$0.note.isEmpty }?.version }

    /// `lts` is `false` or a codename, so releases are read field by field.
    static func parseReleases(_ data: Data) -> [AvailableVersion] {
        guard let releases = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [] }
        return releases.compactMap { release in
            guard let tag = release["version"] as? String else { return nil }
            let version = String(tag.drop(while: { $0 == "v" }))
            guard isVersion(version) else { return nil }
            return AvailableVersion(version, note: (release["lts"] as? String).map { "LTS \($0)" } ?? "")
        }
    }

    /// Downloads and unpacks an official nodejs.org build. Idempotent: an
    /// already-installed version is reported, not re-downloaded.
    public static func install(_ version: String, progress: (String) -> Void = { _ in }) -> OperationResult {
        guard isVersion(version) else {
            return .failure("Use a full version like 22.20.0 (see https://nodejs.org/dist)")
        }
        if installed().contains(where: { $0.version == version }) {
            return .success("Node \(version) is already installed")
        }
        do {
            try FileManager.default.createDirectory(at: nodeRoot, withIntermediateDirectories: true)
        } catch {
            return .failure("couldn't create Node runtime directory: \(error.localizedDescription)")
        }

        let url = downloadURL(version: version)
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("devbox-node-\(version)-\(UUID().uuidString)",
                                    isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        } catch {
            return .failure("couldn't create temporary install directory: \(error.localizedDescription)")
        }
        defer { try? FileManager.default.removeItem(at: work) }

        let archive = work.appendingPathComponent("node.tar.gz")
        progress("downloading \(url)")
        let download = Command.run("/usr/bin/curl", [
            "--fail", "--show-error", "--location", "--proto", "=https", "--proto-redir", "=https",
            "--retry", "2", "--max-time", "600", "--max-filesize", "268435456",
            "--output", archive.path, url,
        ], timeout: 600)
        guard download.ok else {
            return .failure("download failed: \(download.trimmed.isEmpty ? url : download.trimmed)")
        }

        guard let archiveSize = (try? FileManager.default.attributesOfItem(atPath: archive.path)[.size]) as? NSNumber,
              archiveSize.int64Value > 0, archiveSize.int64Value <= 268_435_456 else {
            return .failure("downloaded Node archive is empty or exceeds 256 MiB")
        }

        let checksumFile = work.appendingPathComponent("SHASUMS256.txt")
        let checksumURL = "https://nodejs.org/dist/v\(version)/SHASUMS256.txt"
        let checksumDownload = Command.run("/usr/bin/curl", [
            "--fail", "--silent", "--show-error", "--location", "--proto", "=https", "--proto-redir", "=https",
            "--max-time", "30", "--max-filesize", "2097152", "--output", checksumFile.path, checksumURL,
        ], timeout: 35)
        guard checksumDownload.ok,
              let checksumText = try? String(contentsOf: checksumFile, encoding: .utf8) else {
            return .failure("couldn't fetch Node release checksums: \(checksumDownload.trimmed)")
        }
        let archiveName = "node-v\(version)-darwin-\(currentArch).tar.gz"
        let expectedHash = checksumText.split(separator: "\n").compactMap { line -> String? in
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 2, String(fields[fields.count - 1]) == archiveName else { return nil }
            return String(fields[0])
        }.first
        let actualHash = Command.run("/usr/bin/shasum", ["-a", "256", archive.path], timeout: 30)
            .trimmed.split(whereSeparator: \.isWhitespace).first.map(String.init)
        guard let expectedHash, !expectedHash.isEmpty,
              let actualHash, expectedHash.caseInsensitiveCompare(actualHash) == .orderedSame else {
            return .failure("Node archive checksum does not match the official release manifest")
        }

        progress("unpacking node \(version)")
        let untar = Command.run("/usr/bin/tar", [
            "-xzf", archive.path, "-C", work.path,
        ], timeout: 120)
        guard untar.ok else {
            return .failure("unpack failed: \(untar.trimmed)")
        }

        let extracted = work.appendingPathComponent("node-v\(version)-darwin-\(currentArch)")
        let destination = nodeRoot.appendingPathComponent(version)
        guard FileManager.default.isExecutableFile(
            atPath: extracted.appendingPathComponent("bin/node").path) else {
            return .failure("archive did not contain bin/node for \(version)")
        }
        let installLockPath = nodeRoot.appendingPathComponent(".install-\(version).lock").path
        let installLock = Darwin.open(installLockPath, O_CREAT | O_RDWR | O_NOFOLLOW, mode_t(0o600))
        guard installLock >= 0 else {
            return .failure("couldn't lock Node install: \(String(cString: strerror(errno)))")
        }
        defer { _ = flock(installLock, LOCK_UN); close(installLock) }
        guard flock(installLock, LOCK_EX) == 0 else {
            return .failure("couldn't lock Node install: \(String(cString: strerror(errno)))")
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            return FileManager.default.isExecutableFile(atPath: destination.appendingPathComponent("bin/node").path)
                ? .success("Node \(version) was installed by another process")
                : .failure("Node target exists but is incomplete at \(destination.path)")
        }
        do {
            try FileManager.default.moveItem(at: extracted, to: destination)
        } catch {
            return .failure("couldn't move build into place: \(error.localizedDescription)")
        }
        return .success("Installed Node \(version) — run `devboxctl node use \(version)`")
    }

    // MARK: Default selection

    /// Points DevBox's bin shims at one build. The symlinks are the whole
    /// "database": no state file to drift out of sync.
    @discardableResult
    public static func use(_ version: String) -> OperationResult {
        guard let build = installed().first(where: { $0.version == version }) else {
            let have = installed().map(\.version).joined(separator: ", ")
            return .failure("Node \(version) is not installed. Installed: \(have.isEmpty ? "(none)" : have)")
        }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: WebRuntime.binDir, withIntermediateDirectories: true)
        } catch {
            return .failure("couldn't create DevBox bin directory: \(error.localizedDescription)")
        }

        let lockPath = WebRuntime.binDir.appendingPathComponent("node-use.lock").path
        let lockFD = Darwin.open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW, mode_t(0o600))
        guard lockFD >= 0 else {
            return .failure("couldn't lock Node link update: \(String(cString: strerror(errno)))")
        }
        defer { _ = flock(lockFD, LOCK_UN); close(lockFD) }
        guard flock(lockFD, LOCK_EX) == 0 else {
            return .failure("couldn't lock Node link update: \(String(cString: strerror(errno)))")
        }

        let nodeRootPath = nodeRoot.standardizedFileURL.resolvingSymlinksInPath().path
        var previous: [String: String] = [:]
        var staged: [String: URL] = [:]
        for tool in tools {
            let link = WebRuntime.binDir.appendingPathComponent(tool)
            var metadata = stat()
            if lstat(link.path, &metadata) == 0 {
                guard metadata.st_mode & S_IFMT == S_IFLNK,
                      let destination = try? fm.destinationOfSymbolicLink(atPath: link.path),
                      isWithinNodeRoot(destination, link: link, rootPath: nodeRootPath) else {
                    // Links staged for earlier tools would otherwise be left behind.
                    staged.values.forEach { try? fm.removeItem(at: $0) }
                    return .failure("refusing to replace existing non-DevBox tool at \(link.path)")
                }
                previous[tool] = destination
            } else if errno != ENOENT {
                let failure = String(cString: strerror(errno))
                staged.values.forEach { try? fm.removeItem(at: $0) }
                return .failure("couldn't inspect \(link.path): \(failure)")
            }

            let target = URL(fileURLWithPath: build.binDir).appendingPathComponent(tool).path
            guard fm.fileExists(atPath: target) else { continue }
            let temporary = WebRuntime.binDir.appendingPathComponent(".\(tool).\(UUID().uuidString)")
            do {
                try fm.createSymbolicLink(atPath: temporary.path, withDestinationPath: target)
                staged[tool] = temporary
            } catch {
                staged.values.forEach { try? fm.removeItem(at: $0) }
                return .failure("couldn't stage \(tool) link: \(error.localizedDescription)")
            }
        }

        var changed: [String] = []
        for tool in tools {
            let link = WebRuntime.binDir.appendingPathComponent(tool)
            if let temporary = staged[tool] {
                guard rename(temporary.path, link.path) == 0 else {
                    let failure = String(cString: strerror(errno))
                    restore(previous: previous, changed: changed)
                    staged.values.forEach { try? fm.removeItem(at: $0) }
                    return .failure("couldn't switch \(tool) link: \(failure)")
                }
                changed.append(tool)
            } else if previous[tool] != nil {
                if unlink(link.path) != 0 {
                    let failure = String(cString: strerror(errno))
                    restore(previous: previous, changed: changed)
                    return .failure("couldn't remove unavailable \(tool) link: \(failure)")
                }
                changed.append(tool)
            }
        }
        return .success("Default Node is now \(version)\nAdd to your shell profile once: \(pathExport)")
    }

    /// DevBox's own builds first, then mise's, for projects that pin a version.
    public static func usable() -> [NodeVersion] {
        let own = installed()
        return own + MiseManager.nodeBuilds().filter { build in !own.contains { $0.version == build.version } }
    }

    /// Moves a DevBox build to the Trash, with the terminal links that point at it.
    static func uninstall(_ version: String) -> OperationResult {
        guard let build = installed().first(where: { $0.version == version }) else {
            return .failure("Node \(version) is not installed")
        }
        let wasDefault = defaultVersion() == version
        let result = RuntimeManager.trash(build.path, name: "Node.js \(version)")
        guard result.ok, wasDefault else { return result }
        let target = nodeRoot.appendingPathComponent(version).path + "/"
        for tool in tools {
            let link = WebRuntime.binDir.appendingPathComponent(tool).path
            if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: link),
               destination.hasPrefix(target) { unlink(link) }
        }
        return result
    }

    private static func isWithinNodeRoot(_ destination: String, link: URL, rootPath: String) -> Bool {
        let targetURL = destination.hasPrefix("/")
            ? URL(fileURLWithPath: destination)
            : link.deletingLastPathComponent().appendingPathComponent(destination)
        let targetPath = targetURL.standardizedFileURL.resolvingSymlinksInPath().path
        return targetPath.hasPrefix(rootPath + "/")
    }

    /// Restores the previous DevBox links if an update fails partway through.
    private static func restore(previous: [String: String], changed: [String]) {
        let fm = FileManager.default
        for tool in changed.reversed() {
            let link = WebRuntime.binDir.appendingPathComponent(tool)
            if let destination = previous[tool] {
                let rollback = WebRuntime.binDir.appendingPathComponent(".\(tool).rollback.\(UUID().uuidString)")
                do {
                    try fm.createSymbolicLink(atPath: rollback.path, withDestinationPath: destination)
                    guard rename(rollback.path, link.path) == 0 else {
                        try? fm.removeItem(at: rollback)
                        continue
                    }
                } catch {
                    try? fm.removeItem(at: rollback)
                }
            } else {
                _ = unlink(link.path)
            }
        }
    }

    // MARK: Per-site selection

    /// Writes (or clears) a site's `.node-version`. Tools like fnm, nvm and
    /// volta read it automatically, so a pinned site picks its version in any
    /// new shell without DevBox running.
    public static func pin(sitePath: String, version: String?) -> OperationResult {
        let file = (sitePath as NSString).appendingPathComponent(".node-version")
        guard let version, !version.isEmpty else {
            if FileManager.default.fileExists(atPath: file) {
                try? FileManager.default.removeItem(atPath: file)
                return .success("Removed .node-version from \(sitePath)")
            }
            return .success("\(sitePath) has no .node-version")
        }
        guard isVersion(version) else {
            return .failure("Use a full version like 22.20.0")
        }
        do {
            try "\(version)\n".write(toFile: file, atomically: true, encoding: .utf8)
            return .success("\(sitePath) pins Node \(version) via .node-version")
        } catch {
            return .failure("couldn't write \(file): \(error.localizedDescription)")
        }
    }
}
