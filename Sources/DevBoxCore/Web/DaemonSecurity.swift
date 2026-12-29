import Darwin
import Foundation

// MARK: - Root-owned daemon layout
//
// devboxd runs as root. Anything it hands to nginx/dnsmasq, and every file it
// writes, lives here: root:wheel, 0755 dirs, 0644 files. The user's runtime
// tree is only ever *read* (and its config is copied + validated first).

public enum RootRuntime {
    #if DEVBOX_SOCKET_TESTS
    public static let root = WebRuntime.root.appendingPathComponent("helper", isDirectory: true)
    public static let socketDir = root.appendingPathComponent("socket", isDirectory: true)
    #else
    public static let root = URL(fileURLWithPath: "/Library/Application Support/DevBox", isDirectory: true)
    public static let socketDir = URL(fileURLWithPath: "/var/run/devboxd", isDirectory: true)
    #endif
    public static var configDir: URL { root.appendingPathComponent("root-config", isDirectory: true) }
    public static var logDir: URL { root.appendingPathComponent("log", isDirectory: true) }
    public static var runDir: URL { root.appendingPathComponent("run", isDirectory: true) }
    public static var binDir: URL { root.appendingPathComponent("bin", isDirectory: true) }

    public static var nginxConf: URL { configDir.appendingPathComponent("nginx.conf") }
    /// Kept outside `configDir` so restaging the nginx tree never touches it.
    public static var dnsmasqConf: URL { runDir.appendingPathComponent("dnsmasq.conf") }
    public static var nginxPid: URL { runDir.appendingPathComponent("nginx.pid") }
    public static var dnsmasqPid: URL { runDir.appendingPathComponent("dnsmasq.pid") }
    public static var daemonLog: URL { logDir.appendingPathComponent("devboxd.log") }
    public static var nginxErrorLog: URL { logDir.appendingPathComponent("nginx-error.log") }
    public static var dnsmasqLog: URL { logDir.appendingPathComponent("dnsmasq.log") }

    /// The production daemon binds only in the root-owned socket directory.
    public static var socket: URL { socketDir.appendingPathComponent("devboxd.sock") }

    /// Creates the root-owned directories (must run as root). Refuses to use a
    /// path that is a symlink or not owned by the current euid.
    public static func prepareDirectories() -> String? {
        for dir in [root, configDir.deletingLastPathComponent(), logDir, runDir, binDir, socketDir] {
            let path = dir.path
            if mkdir(path, 0o755) != 0 && errno != EEXIST {
                return "couldn't create \(path): \(String(cString: strerror(errno)))"
            }
            var st = stat()
            guard lstat(path, &st) == 0 else { return "couldn't stat \(path)" }
            guard (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
                return "\(path) is not a real directory (symlink?)"
            }
            guard st.st_uid == geteuid() else { return "\(path) is not owned by root" }
            _ = chmod(path, 0o755)
        }
        return nil
    }
}

// MARK: - Strict validation used by the daemon

public enum DaemonValidation {
    /// `^[a-z][a-z0-9-]{0,62}$`, checked by hand so a trailing newline cannot
    /// slip past a regex `$`.
    public static func isValidTLD(_ tld: String) -> Bool {
        let bytes = Array(tld.utf8)
        guard (1...63).contains(bytes.count) else { return false }
        guard let first = bytes.first, (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(first) else { return false }
        return bytes.allSatisfy {
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0)
                || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0)
                || $0 == UInt8(ascii: "-")
        }
    }

    /// Strict dotted-quad IPv4 (no leading zeros, no whitespace).
    public static func isValidIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        for part in parts {
            guard (1...3).contains(part.count), part.allSatisfy({ ("0"..."9").contains($0) }),
                  !(part.count > 1 && part.hasPrefix("0")),
                  let value = Int(part), value <= 255 else { return false }
        }
        return true
    }

    public static func isLoopbackIPv4(_ text: String) -> Bool {
        isValidIPv4(text) && text.hasPrefix("127.")
    }

    /// `<name>.<tld>` host check used centrally before writing nginx config.
    public static func isValidHost(_ host: String) -> Bool {
        guard host.utf8.count <= 253, !host.hasPrefix("."), !host.hasSuffix("."),
              !host.contains("..") else { return false }
        return host.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) && $0.isASCII || "._-".unicodeScalars.contains($0)
        }
    }

    /// dnsmasq config rendered by the daemon itself from validated values.
    public static func renderDNSMasq(tld: String, loopback: String, logPath: String) -> String? {
        guard isValidTLD(tld), isLoopbackIPv4(loopback),
              !logPath.contains("\n"), !logPath.contains("\0") else { return nil }
        return """
        # Generated by devboxd — user dnsmasq configuration is ignored.
        address=/.\(tld)/\(loopback)
        listen-address=\(loopback)
        bind-interfaces
        port=53
        no-resolv
        no-hosts
        cache-size=1000
        local-ttl=60
        user=nobody
        log-facility=\(logPath)

        """
    }
}

// MARK: - nginx version

public enum NginxVersion {
    /// Parses `nginx version: nginx/1.25.3` (or any `nginx/x.y.z`).
    public static func parse(_ output: String) -> [Int]? {
        guard let range = output.range(of: #"nginx/[0-9]+\.[0-9]+(\.[0-9]+)?"#, options: .regularExpression) else {
            return nil
        }
        let numbers = output[range].dropFirst("nginx/".count).split(separator: ".").compactMap { Int($0) }
        return numbers.count >= 2 ? numbers + Array(repeating: 0, count: max(0, 3 - numbers.count)) : nil
    }

    /// `http2 on;` exists since 1.25.1; older builds need `listen … ssl http2`.
    public static func supportsHTTP2Directive(_ version: [Int]?) -> Bool {
        guard let version else { return true }
        return version.lexicographicallyPrecedes([1, 25, 1]) == false
    }

    private static let cacheLock = NSLock()
    private static var cache: [String: [Int]] = [:]

    /// Runs `nginx -v` once per binary path.
    public static func detect(_ executable: String?) -> [Int]? {
        guard let executable else { return nil }
        cacheLock.lock()
        if let hit = cache[executable] { cacheLock.unlock(); return hit }
        cacheLock.unlock()
        let parsed = parse(Command.run(executable, ["-v"], timeout: 5).output)
        if let parsed {
            cacheLock.lock(); cache[executable] = parsed; cacheLock.unlock()
        }
        return parsed
    }
}

// MARK: - Binary trust

public enum BinaryTrust {
    /// nil when every component of the resolved path is root-owned and not
    /// writable by anyone else (group write allowed only for wheel/admin,
    /// whose members can already become root). Otherwise a reason.
    public static func untrustedReason(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return "\(path) does not exist" }
        let resolved = String(cString: real)
        free(real)
        var prefixes = ["/"]
        var current = ""
        for component in resolved.split(separator: "/") {
            current += "/" + component
            prefixes.append(current)
        }
        for prefix in prefixes {
            var st = stat()
            guard lstat(prefix, &st) == 0 else { return "couldn't stat \(prefix)" }
            if st.st_uid != 0 { return "\(prefix) is owned by uid \(st.st_uid), not root" }
            if st.st_mode & mode_t(S_IWOTH) != 0 { return "\(prefix) is world-writable" }
            if st.st_mode & mode_t(S_IWGRP) != 0 && st.st_gid != 0 && st.st_gid != 80 {
                return "\(prefix) is group-writable"
            }
        }
        var st = stat()
        guard lstat(resolved, &st) == 0, (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              st.st_mode & mode_t(S_IXUSR) != 0 else { return "\(resolved) is not an executable file" }
        return nil
    }

    /// First trusted executable among `candidates`, or a refusal message.
    public static func firstTrusted(_ candidates: [String], name: String) -> (path: String?, error: String?) {
        var reasons: [String] = []
        for candidate in candidates where access(candidate, X_OK) == 0 {
            if let reason = untrustedReason(candidate) {
                reasons.append(reason)
            } else {
                return (candidate, nil)
            }
        }
        if reasons.isEmpty { return (nil, "\(name) binary not found") }
        return (nil, "refusing to run \(name) as root from a non-root-owned location (\(reasons.joined(separator: "; "))). Run `sudo devboxd --install` to install a root-owned copy.")
    }

    private static let cacheLock = NSLock()
    private static var cache: [String: (at: Date, result: (path: String?, error: String?))] = [:]

    /// `firstTrusted` memoised for `maxAge` seconds so one daemon request that
    /// asks for the path and the error several times walks the lstat chain once.
    /// The cached path is still re-validated by the caller's exec/pid checks.
    public static func firstTrustedCached(_ candidates: [String], name: String,
                                          maxAge: TimeInterval = 2) -> (path: String?, error: String?) {
        let key = name + "\u{0}" + candidates.joined(separator: "\u{0}")
        let now = Date()
        cacheLock.lock()
        if let hit = cache[key], now.timeIntervalSince(hit.at) < maxAge, now >= hit.at {
            cacheLock.unlock()
            return hit.result
        }
        cacheLock.unlock()
        let result = firstTrusted(candidates, name: name)
        cacheLock.lock()
        if cache.count > 16 { cache.removeAll() }
        cache[key] = (now, result)
        cacheLock.unlock()
        return result
    }
}

// MARK: - Root log rotation

public enum LogRotation {
    /// Copy-truncate rotation for logs held open by long-lived writers
    /// (launchd's stdout fd for devboxd, nginx, dnsmasq). When `path` is a
    /// regular file larger than `maxBytes`, its last `maxBytes` are written to
    /// `path.1` (replacing it) and `path` is truncated in place. Symlinks and
    /// non-regular files are refused so a root caller never follows a link.
    /// Returns true when a rotation happened. Missing files are a no-op.
    @discardableResult
    public static func rotateIfNeeded(_ path: String, maxBytes: Int = 5 * 1024 * 1024) -> Bool {
        guard maxBytes > 0 else { return false }
        let fd = open(path, O_RDWR | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              st.st_size > off_t(maxBytes) else { return false }

        let backup = path + ".1"
        _ = unlink(backup) // never write through a pre-existing link
        let out = open(backup, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o644))
        if out >= 0 {
            defer { close(out) }
            var offset = st.st_size - off_t(maxBytes)
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while offset < st.st_size {
                let want = min(buffer.count, Int(st.st_size - offset))
                let got = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, want, offset) }
                guard got > 0 else { break }
                let wrote = buffer.withUnsafeBytes { write(out, $0.baseAddress, got) }
                guard wrote == got else { break }
                offset += off_t(got)
            }
        }
        return ftruncate(fd, 0) == 0
    }

    /// Daemon-owned logs under `RootRuntime.logDir`.
    public static func rotateRootLogs(maxBytes: Int = 5 * 1024 * 1024) {
        for url in [RootRuntime.daemonLog, RootRuntime.nginxErrorLog, RootRuntime.dnsmasqLog] {
            rotateIfNeeded(url.path, maxBytes: maxBytes)
        }
    }

    /// True when `source` was modified after `installed` (both must exist).
    public static func isNewer(_ source: String, than installed: String) -> Bool {
        var a = stat(), b = stat()
        guard stat(source, &a) == 0, stat(installed, &b) == 0 else { return false }
        return a.st_mtimespec.tv_sec > b.st_mtimespec.tv_sec
    }
}

// MARK: - Pending mutation cap

public final class PendingGate {
    private let lock = NSLock()
    private var pending = 0
    public let limit: Int
    public init(limit: Int) { self.limit = limit }

    /// False when `limit` mutations are already queued or running.
    public func enter() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard pending < limit else { return false }
        pending += 1
        return true
    }

    public func leave() {
        lock.lock(); pending = max(0, pending - 1); lock.unlock()
    }
}

// MARK: - nginx config staging

public struct NginxStagingContext {
    public var userConfigDir: String
    public var rootConfigDir: String
    public var rootLogDir: String
    public var rootRunDir: String
    public var runAsUser: String
    /// Specific user files that may be included (mapped into the root copy).
    public var extraIncludes: [String: String]
    /// User-writable dirs outside the config tree that an include may name.
    /// Their files are copied and validated like the rest, never loaded in place.
    public var allowedIncludeDirs: [String]
    public var http2Directive: Bool

    public init(userConfigDir: String, rootConfigDir: String, rootLogDir: String, rootRunDir: String,
                runAsUser: String, extraIncludes: [String: String] = [:],
                allowedIncludeDirs: [String] = ["/opt/homebrew/etc/nginx", "/usr/local/etc/nginx"],
                http2Directive: Bool = true) {
        self.userConfigDir = userConfigDir
        self.rootConfigDir = rootConfigDir
        self.rootLogDir = rootLogDir
        self.rootRunDir = rootRunDir
        self.runAsUser = runAsUser
        self.extraIncludes = extraIncludes
        self.allowedIncludeDirs = allowedIncludeDirs
        self.http2Directive = http2Directive
    }
}

public enum NginxConfigSanitizer {
    struct Token { var raw: String; var quoted: Bool }
    enum Item { case statement([Token]), open([Token]), close }

    static func fail(_ message: String) -> Result<String, DevBoxError> { .failure(DevBoxError(message)) }

    static func tokenize(_ text: String) -> Result<[Item], DevBoxError> {
        var items: [Item] = []
        var current: [Token] = []
        var token = ""
        var inToken = false
        var quoted = false
        var depth = 0
        let chars = Array(text)
        var i = 0
        func flush() {
            if inToken { current.append(Token(raw: token, quoted: quoted)) }
            token = ""; inToken = false; quoted = false
        }
        while i < chars.count {
            let c = chars[i]
            if (c == "\"" || c == "'") && !inToken {
                inToken = true; quoted = true; token.append(c); i += 1
                var closed = false
                while i < chars.count {
                    let d = chars[i]; token.append(d); i += 1
                    if d == "\\", i < chars.count { token.append(chars[i]); i += 1; continue }
                    if d == c { closed = true; break }
                }
                guard closed else { return .failure(DevBoxError("unterminated quote")) }
                flush(); continue
            }
            if c == "#" && !inToken {
                while i < chars.count && !chars[i].isNewline { i += 1 }
                continue
            }
            if c.isWhitespace { flush(); i += 1; continue }
            if c == ";" {
                flush()
                guard !current.isEmpty else { return .failure(DevBoxError("empty statement")) }
                items.append(.statement(current)); current = []; i += 1; continue
            }
            if c == "{" {
                flush()
                guard !current.isEmpty else { return .failure(DevBoxError("block without a directive")) }
                items.append(.open(current)); current = []; depth += 1; i += 1; continue
            }
            if c == "}" {
                flush()
                guard current.isEmpty, depth > 0 else { return .failure(DevBoxError("unbalanced }")) }
                items.append(.close); depth -= 1; i += 1; continue
            }
            token.append(c); inToken = true; i += 1
        }
        flush()
        guard current.isEmpty, depth == 0 else { return .failure(DevBoxError("unterminated statement or block")) }
        return .success(items)
    }

    static func value(_ token: Token) -> String {
        guard token.quoted, token.raw.count >= 2 else { return token.raw }
        var out = ""
        var escaping = false
        for c in token.raw.dropFirst().dropLast() {
            if escaping { out.append(c); escaping = false } else if c == "\\" { escaping = true } else { out.append(c) }
        }
        return out
    }

    static func quoted(_ path: String) -> Token { Token(raw: NginxConfig.escape(path), quoted: true) }

    static func isInside(_ path: String, _ dir: String) -> Bool {
        !path.split(separator: "/").contains("..") && path.hasPrefix(dir.hasSuffix("/") ? dir : dir + "/")
    }

    static func safeLogName(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        let ok = !name.isEmpty && name.hasSuffix(".log") && !name.hasPrefix(".")
            && name.unicodeScalars.allSatisfy { ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || "._-".unicodeScalars.contains($0) }
        return ok ? name : "nginx-error.log"
    }

    static let externalDirName = "external"

    /// Validates and rewrites one config file for the root-owned copy.
    public static func sanitize(_ text: String, isMain: Bool,
                                context: NginxStagingContext) -> Result<String, DevBoxError> {
        var externalIncludes: [String] = []
        return sanitize(text, isMain: isMain, context: context, externalIncludes: &externalIncludes)
    }

    /// Appends every include pattern that `stage` must still copy to `externalIncludes`.
    static func sanitize(_ text: String, isMain: Bool, context: NginxStagingContext,
                         externalIncludes: inout [String]) -> Result<String, DevBoxError> {
        let items: [Item]
        switch tokenize(text) {
        case .success(let parsed): items = parsed
        case .failure(let error): return .failure(error)
        }

        var out = ""
        var depth = 0
        if isMain {
            out += "user \(context.runAsUser) staff;\n"
            out += "pid \(NginxConfig.escape(context.rootRunDir + "/nginx.pid"));\n"
        }
        func emit(_ tokens: [Token], suffix: String) {
            out += String(repeating: "    ", count: depth) + tokens.map(\.raw).joined(separator: " ") + suffix + "\n"
        }

        for item in items {
            switch item {
            case .close:
                depth -= 1
                out += String(repeating: "    ", count: depth) + "}\n"
            case .open(let tokens), .statement(let tokens):
                var tokens = tokens
                let isBlock: Bool
                if case .open = item { isBlock = true } else { isBlock = false }
                let name = tokens[0].quoted ? "" : tokens[0].raw.lowercased()
                if name.isEmpty { return fail("quoted directive names are not allowed") }

                if name == "load_module" || name.hasPrefix("perl") || name.contains("lua")
                    || name.hasPrefix("js_") || name == "env" || name == "working_directory"
                    || name == "lock_file" || name == "daemon" || name == "master_process"
                    || name == "ssl_engine" || name.hasSuffix("_key_log") {
                    return fail("directive `\(name)` is not allowed")
                }
                if name == "user" {
                    if isMain { continue } // replaced by the daemon's own line
                    return fail("directive `user` is not allowed outside nginx.conf")
                }
                if name == "pid" { continue }

                // `engine:<name>:<id>` makes OpenSSL load a shared library as root.
                if name.hasSuffix("certificate_key"),
                   tokens.dropFirst().contains(where: { value($0).lowercased().hasPrefix("engine:") }) {
                    return fail("engine keys are not allowed in `\(name)`")
                }

                if name == "include" {
                    guard tokens.count == 2 else { return fail("include takes one path") }
                    let raw = value(tokens[1])
                    let path = raw.hasPrefix("/") ? raw : context.userConfigDir + "/" + raw
                    if let mapped = context.extraIncludes[path] {
                        tokens[1] = quoted(mapped)
                    } else if isInside(path, context.userConfigDir) {
                        tokens[1] = quoted(context.rootConfigDir + path.dropFirst(context.userConfigDir.count))
                    } else if isInside(path, context.rootConfigDir) {
                        tokens[1] = quoted(path)
                    } else if context.allowedIncludeDirs.contains(where: { isInside(path, $0) }) {
                        externalIncludes.append(path)
                        tokens[1] = quoted(context.rootConfigDir + "/" + externalDirName + path)
                    } else {
                        return fail("include outside the DevBox config tree: \(path)")
                    }
                }

                if (name == "error_log" || name == "access_log"), tokens.count >= 2 {
                    let target = value(tokens[1])
                    if !(target == "off" || target == "stderr" || target.hasPrefix("syslog:") || target.hasPrefix("memory:")) {
                        tokens[1] = quoted(context.rootLogDir + "/" + safeLogName(target))
                    }
                }

                if name.hasSuffix("_temp_path"), tokens.count >= 2 {
                    let base = String(name.dropLast("_path".count))
                    tokens[1] = quoted(context.rootRunDir + "/" + base)
                }

                // The master creates cache dirs and chowns them to the worker
                // user, so a free path would hand over any directory.
                if name.hasSuffix("_cache_path"), tokens.count >= 2 {
                    let id = SHA256Lite.hex(Data(value(tokens[1]).utf8)).prefix(12)
                    tokens[1] = quoted(context.rootRunDir + "/" + name.dropLast("_path".count) + "-" + id)
                }

                if !context.http2Directive {
                    if name == "http2" { continue }
                    if name == "listen", tokens.contains(where: { $0.raw == "ssl" }),
                       !tokens.contains(where: { $0.raw == "http2" }) {
                        tokens.append(Token(raw: "http2", quoted: false))
                    }
                }

                if isBlock {
                    emit(tokens, suffix: " {")
                    depth += 1
                } else {
                    emit(tokens, suffix: ";")
                }
            }
        }
        return .success(out)
    }

    /// Reads a regular file without following a symlink at the final component,
    /// or at any component when `noSymlinks` is set.
    static func safeRead(_ path: String, noSymlinks: Bool = false) -> Result<String, DevBoxError> {
        let fd = open(path, O_RDONLY | (noSymlinks ? O_NOFOLLOW_ANY : O_NOFOLLOW) | O_NONBLOCK)
        guard fd >= 0 else {
            return .failure(DevBoxError("couldn't open \(path): \(String(cString: strerror(errno)))"))
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            return .failure(DevBoxError("\(path) is not a regular file"))
        }
        guard st.st_size <= 4_000_000 else { return .failure(DevBoxError("\(path) is too large")) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { return .failure(DevBoxError("couldn't read \(path)")) }
            if count == 0 { break }
            data.append(contentsOf: buffer[0..<count])
        }
        guard let text = String(data: data, encoding: .utf8) else {
            return .failure(DevBoxError("\(path) is not UTF-8"))
        }
        return .success(text)
    }

    /// Matches of an include pattern; a path without wildcards is returned as is
    /// so a missing file is still reported.
    static func expand(_ pattern: String) -> [String] {
        var matches = glob_t()
        defer { globfree(&matches) }
        guard glob(pattern, GLOB_NOMAGIC, nil, &matches) == 0 else { return [] }
        return (0..<Int(matches.gl_pathc)).compactMap { index in
            matches.gl_pathv[index].map { String(cString: $0) }
        }
    }

    static func kind(_ path: String) -> mode_t? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return st.st_mode & mode_t(S_IFMT)
    }

    /// Copies the user's nginx tree (`nginx.conf`, `fastcgi_params`,
    /// `mime.types`, `nginx/**.conf`) into `context.rootConfigDir`, validating
    /// every file and rejecting symlinks. The previous copy is replaced only
    /// after the whole new tree validated. Returns an error message or nil.
    public static func stage(context: NginxStagingContext) -> String? {
        let fm = FileManager.default
        let source = context.userConfigDir
        let dest = context.rootConfigDir
        guard kind(source) == mode_t(S_IFDIR) else { return "\(source) is not a real directory" }
        let staging = dest + ".staging"
        try? fm.removeItem(atPath: staging)
        guard mkdir(staging, 0o755) == 0 else { return "couldn't create \(staging)" }
        _ = chmod(staging, 0o755)
        var succeeded = false
        defer { if !succeeded { try? fm.removeItem(atPath: staging) } }

        var externalIncludes: [String] = []

        func copy(_ src: String, to rel: String, isMain: Bool, noSymlinks: Bool = false) -> String? {
            switch safeRead(src, noSymlinks: noSymlinks) {
            case .failure(let error): return error.message
            case .success(let text):
                switch sanitize(text, isMain: isMain, context: context,
                                externalIncludes: &externalIncludes) {
                case .failure(let error): return "\(src): \(error.message)"
                case .success(let clean):
                    let target = staging + "/" + rel
                    guard fm.createFile(atPath: target, contents: Data(clean.utf8),
                                        attributes: [.posixPermissions: 0o644]) else {
                        return "couldn't write \(target)"
                    }
                    _ = chmod(target, 0o644)
                    return nil
                }
            }
        }

        func walk(_ rel: String, depth: Int) -> String? {
            guard depth < 4 else { return "config tree is nested too deeply" }
            let dir = source + "/" + rel
            guard kind(dir) == mode_t(S_IFDIR) else { return "\(dir) is not a real directory" }
            guard mkdir(staging + "/" + rel, 0o755) == 0 else { return "couldn't create staging dir" }
            _ = chmod(staging + "/" + rel, 0o755)
            let entries = ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).sorted()
            for entry in entries where !entry.hasPrefix(".") {
                let path = dir + "/" + entry
                switch kind(path) {
                case mode_t(S_IFDIR):
                    if let error = walk(rel + "/" + entry, depth: depth + 1) { return error }
                case mode_t(S_IFREG):
                    guard entry.hasSuffix(".conf") else { continue }
                    if let error = copy(path, to: rel + "/" + entry, isMain: false) { return error }
                case mode_t(S_IFLNK):
                    return "refusing symlink in config tree: \(path)"
                default:
                    continue
                }
            }
            return nil
        }

        /// Copied files may include more external files, so the list can grow.
        func copyExternal() -> String? {
            var copied = Set<String>()
            var next = 0
            while next < externalIncludes.count {
                let pattern = externalIncludes[next]
                next += 1
                for path in expand(pattern) where !copied.contains(path) {
                    guard context.allowedIncludeDirs.contains(where: { isInside(path, $0) }) else {
                        return "include outside the DevBox config tree: \(path)"
                    }
                    guard copied.count < 256 else { return "too many external includes" }
                    copied.insert(path)
                    let rel = externalDirName + path
                    do {
                        try fm.createDirectory(atPath: ((staging + "/" + rel) as NSString).deletingLastPathComponent,
                                               withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o755])
                    } catch { return "couldn't create staging dir: \(error.localizedDescription)" }
                    if let error = copy(path, to: rel, isMain: false, noSymlinks: true) { return error }
                }
            }
            return nil
        }

        let main = source + "/nginx.conf"
        guard kind(main) == mode_t(S_IFREG) else { return "no regular nginx.conf at \(main)" }
        if let error = copy(main, to: "nginx.conf", isMain: true) { return error }
        for optional in ["fastcgi_params", "mime.types"] {
            let path = source + "/" + optional
            switch kind(path) {
            case nil: continue
            case mode_t(S_IFREG)?:
                if let error = copy(path, to: optional, isMain: false) { return error }
            default:
                return "refusing non-regular file \(path)"
            }
        }
        if kind(source + "/nginx") != nil, let error = walk("nginx", depth: 0) { return error }
        for (src, mapped) in context.extraIncludes where isInside(mapped, dest) {
            let rel = String(mapped.dropFirst(dest.count + 1))
            guard !rel.contains("/"), kind(staging + "/" + rel) == nil else { continue }
            if let error = copy(src, to: rel, isMain: false) { return error }
        }

        if let error = copyExternal() { return error }

        try? fm.removeItem(atPath: dest)
        guard rename(staging, dest) == 0 else {
            return "couldn't install staged config: \(String(cString: strerror(errno)))"
        }
        succeeded = true
        return nil
    }
}
