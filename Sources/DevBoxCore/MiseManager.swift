import Foundation

/// Drives an existing `mise` install. DevBox never edits mise's files itself:
/// every change goes through the mise command, so its config stays the one
/// source of truth for the terminal and for projects.
public enum MiseManager {
    /// Injectable so tests never reach the real mise.
    static var candidates: () -> [String] = {
        ["\(BrewReader.prefix)/bin/mise", "\(UserHome.path)/.local/bin/mise", "/usr/local/bin/mise"]
    }

    public static func binary() -> String? {
        candidates().first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    struct Entry: Decodable, Equatable {
        struct Source: Decodable, Equatable { let path: String? }
        let version: String
        let requested_version: String?
        let install_path: String?
        let source: Source?
        let installed: Bool
        let active: Bool
    }

    /// Tool and version end up as one `tool@version` argument, so neither may
    /// look like an option or carry a second separator.
    static func isTool(_ name: String) -> Bool {
        name.range(of: #"^[A-Za-z0-9][A-Za-z0-9:@/._-]*$"#, options: .regularExpression) != nil
    }

    static func isVersion(_ value: String) -> Bool {
        value.count <= 80
            && value.range(of: #"^[A-Za-z0-9][A-Za-z0-9._+-]*$"#, options: .regularExpression) != nil
    }

    /// Offline mode skips mise's network lookups: listing, switching and removing
    /// installed versions then take about 40 ms even without a connection.
    private static func run(_ arguments: [String], offline: Bool, timeout: TimeInterval) -> CommandResult {
        guard let mise = binary() else { return CommandResult(exitCode: -1, output: "mise is not installed") }
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        // Apps launched from Finder have no Homebrew on PATH, which mise needs for some builds.
        var command = ["PATH=\(BrewReader.prefix)/bin:\(path)"]
        if offline { command.append("MISE_OFFLINE=1") }
        // Home as the working directory: only global settings apply, never a project's.
        return Command.run("/usr/bin/env", command + [mise, "-C", UserHome.path] + arguments, timeout: timeout)
    }

    static func parse(_ output: String) -> [String: [Entry]]? {
        // Warnings share the stream and always come before the document.
        guard let start = output.range(of: #"(?m)^\{"#, options: .regularExpression)?.lowerBound else { return nil }
        return try? JSONDecoder().decode([String: [Entry]].self, from: Data(output[start...].utf8))
    }

    static func tools() -> Result<[String: [Entry]], DevBoxError> {
        guard binary() != nil else { return .success([:]) }
        let response = run(["ls", "--json", "-q"], offline: true, timeout: 10)
        if response.ok, let tools = parse(response.output) { return .success(tools) }
        let reason = finish(response, success: "mise returned an unreadable list").message
        return .failure(DevBoxError(reason.split(whereSeparator: \.isNewline).first.map(String.init) ?? reason))
    }

    /// Newest first. mise mixes in alternative builds (`temurin-21`, `pypy3.10`),
    /// which stay at the end so plain releases are what you see first.
    static func order(_ output: String) -> [String] {
        let all = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter(isVersion)
        func isRelease(_ version: String) -> Bool { version.allSatisfy { $0.isNumber || $0 == "." } }
        return Array(all.filter(isRelease).reversed()) + Array(all.filter { !isRelease($0) }.reversed())
    }

    static func available(_ tool: String) -> Result<[String], DevBoxError> {
        guard isTool(tool) else { return .failure(DevBoxError("Unsupported tool name")) }
        let response = run(["ls-remote", "-q", tool], offline: false, timeout: 40)
        let versions = response.ok ? order(response.output) : []
        return versions.isEmpty
            ? .failure(DevBoxError("The version list could not be loaded. Type a version to continue."))
            : .success(versions)
    }

    /// The newest release inside a range from mise's config, such as `3.12`.
    static func latest(_ tool: String, matching requested: String) -> String? {
        guard isTool(tool), isVersion(requested) else { return nil }
        let response = run(["latest", "-q", requested == "latest" ? tool : "\(tool)@\(requested)"], offline: false, timeout: 25)
        guard response.ok, let line = response.trimmed.split(whereSeparator: \.isNewline).last.map(String.init),
              isVersion(line) else { return nil }
        return line
    }

    static func install(_ tool: String, version: String, makeDefault: Bool) -> OperationResult {
        guard isTool(tool), isVersion(version) else { return .failure("Enter a version such as 22.20.0") }
        let response = run(["install", "-y", "-q", "\(tool)@\(version)"], offline: false, timeout: 1800)
        let installed = postinstallFailure(tool, response)
            ?? finish(response, success: "\(RuntimeManager.displayName(tool)) \(version) is installed")
        // A single online `use` would go on to look up every other configured tool,
        // which can take minutes after this one is ready.
        return installed.ok && makeDefault ? use(tool, version: version) : installed
    }

    /// For a version that is already installed.
    static func use(_ tool: String, version: String) -> OperationResult {
        guard isTool(tool), isVersion(version) else { return .failure("Choose an installed version") }
        return finish(run(["use", "-g", "-y", "-q", "\(tool)@\(version)"], offline: true, timeout: 60),
                      success: "\(RuntimeManager.displayName(tool)) \(version) is now the default")
    }

    static func update(_ tool: String) -> OperationResult {
        guard isTool(tool) else { return .failure("Unsupported tool name") }
        let response = run(["upgrade", "-y", "-q", tool], offline: false, timeout: 1800)
        return postinstallFailure(tool, response)
            ?? finish(response, success: "\(RuntimeManager.displayName(tool)) is up to date")
    }

    static func uninstall(_ tool: String, version: String) -> OperationResult {
        guard isTool(tool), isVersion(version) else { return .failure("Choose an installed version") }
        return finish(run(["uninstall", "-y", "-q", "\(tool)@\(version)"], offline: true, timeout: 120),
                      success: "Removed \(RuntimeManager.displayName(tool)) \(version)")
    }

    /// Takes the tool out of the global config first; otherwise mise would list
    /// it as missing and offer to install it again.
    static func removeCompletely(_ tool: String, version: String) -> OperationResult {
        guard isTool(tool), isVersion(version) else { return .failure("Choose an installed version") }
        let unused = finish(run(["unuse", "-g", "-y", "-q", "--no-prune", tool], offline: true, timeout: 60), success: "")
        return unused.ok ? uninstall(tool, version: version) : unused
    }

    /// mise only says "sh failed" when a tool's `postinstall` command fails, and
    /// keeps the version it had already unpacked.
    private static func postinstallFailure(_ tool: String, _ response: CommandResult) -> OperationResult? {
        guard !response.ok, response.output.contains("ERROR sh failed") else { return nil }
        let hint = tool == "node"
            ? " Node.js 25 and later no longer include corepack, so \"corepack enable\" fails there. Use Node.js 24, or remove that command."
            : ""
        return .failure("\(RuntimeManager.displayName(tool)) was downloaded, but its postinstall command in your mise config failed.\(hint)")
    }

    private static func finish(_ response: CommandResult, success: String) -> OperationResult {
        guard !response.ok else { return .success(success) }
        let lines = response.trimmed.split(whereSeparator: \.isNewline)
            .filter { !$0.contains("MISE_VERBOSE") && !$0.contains("ERROR Version:") }
        return .failure("mise: \(lines.joined(separator: "\n").suffix(600))")
    }

    // MARK: Node builds for DevBox projects

    static var installsRoot: String { "\(UserHome.path)/.local/share/mise/installs" }

    /// Read from disk, without starting mise. Aliases such as `22` or `latest`
    /// are symlinks to the full version and are skipped by the version check.
    static func nodeBuilds(root: String = installsRoot) -> [NodeVersion] {
        let base = "\(root)/node"
        return ((try? FileManager.default.contentsOfDirectory(atPath: base)) ?? [])
            .filter { NodeManager.isVersion($0) && FileManager.default.isExecutableFile(atPath: "\(base)/\($0)/bin/node") }
            .map { NodeVersion(version: $0, path: "\(base)/\($0)") }
    }
}
