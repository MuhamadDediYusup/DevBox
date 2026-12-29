import Darwin
import Foundation
import DevBoxCore

// MARK: - devboxd
//
// The only privileged piece of DevBox. nginx must own :80/:443 and dnsmasq
// must own :53, and macOS refuses both to a normal user. Everything else
// (php-fpm, config generation, the UI) runs unprivileged.
//
// It is a thin supervisor: it starts/stops/reloads nginx and dnsmasq on
// request and otherwise sits idle. No polling, no timers, no database work.

let daemonLabel = "dev.muhamad.DevBox.devboxd"
let daemonPlistPath = "/Library/LaunchDaemons/\(daemonLabel).plist"
let privilegedHelperPath = "/Library/PrivilegedHelperTools/\(daemonLabel)"

// MARK: - The user DevBox serves
//
// The daemon runs as root (it must bind :80/:443/:53), but every file it
// touches — configs, logs, the socket — lives in the invoking user's
// Application Support. `sudo` reports that user in SUDO_USER; launchd then
// re-provides it through the plist environment. Without this, Foundation
// resolves `~` to /var/root and the app can never find the daemon's socket.

func targetUserName() -> String {
    let env = ProcessInfo.processInfo.environment
    if let sudo = env["SUDO_USER"], !sudo.isEmpty { return sudo }
    return env["DEVBOX_USER"] ?? NSUserName()
}

func targetHome(for user: String) -> String {
    if let pw = getpwnam(user) {
        return String(cString: pw.pointee.pw_dir)
    }
    return NSHomeDirectory()
}

func userRuntimeRoot(home: String) -> URL {
    URL(fileURLWithPath: home)
        .appendingPathComponent("Library/Application Support/DevBox", isDirectory: true)
}

func validTLDAndLoopback(tld: String, loopback: String) -> Bool {
    WebSettings.isValidDNSSettings(tld: tld, loopback: loopback)
}

func validStartSettings(tld: String, loopback: String, httpPort: Int, httpsPort: Int) -> Bool {
    WebSettings.isValidSettings(tld: tld, loopback: loopback,
                                httpPort: httpPort, httpsPort: httpsPort)
}

// MARK: - Install / uninstall

func executablePath() -> String {
    let raw = CommandLine.arguments[0]
    let absolute = raw.hasPrefix("/")
        ? raw
        : (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(raw)
    return URL(fileURLWithPath: absolute).resolvingSymlinksInPath().standardizedFileURL.path
}

func install() -> Int32 {
    let exe = executablePath()
    let fm = FileManager.default

    guard geteuid() == 0 else {
        print("devboxd --install must run as root (use sudo)")
        return 1
    }
    let user = targetUserName()
    guard let account = getpwnam(user) else {
        print("couldn't find the install user account: \(user)")
        return 1
    }
    let home = String(cString: account.pointee.pw_dir)
    let userRoot = userRuntimeRoot(home: home)
    // Under sudo, WebRuntime.root would resolve to root's home, so the user's
    // runtime/ copies of nginx/dnsmasq were never found. Point it at the user.
    setenv("DEVBOX_HOME", userRoot.path, 1)
    let owner = "\(account.pointee.pw_uid):\(account.pointee.pw_gid)"

    // The daemon needs a writable user root for generated configs and logs.
    // Only set ownership on these two directories: recursively chowning the
    // whole tree also changes database data files and engine installations.
    _ = owner
    // lstat + lchown: never follow a symlink the user may have planted.
    for dir in [userRoot, userRoot.appendingPathComponent("Log")] {
        let path = dir.path
        var st = stat()
        if lstat(path, &st) != 0 {
            if mkdir(path, 0o755) != 0 && errno != EEXIST {
                print("couldn't create \(path): \(String(cString: strerror(errno)))")
                return 1
            }
            guard lstat(path, &st) == 0 else { print("couldn't stat \(path)"); return 1 }
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            print("refusing to use \(path): not a real directory (symlink?)")
            return 1
        }
        guard lchown(path, account.pointee.pw_uid, account.pointee.pw_gid) == 0 else {
            print("couldn't set ownership for \(path): \(String(cString: strerror(errno)))")
            return 1
        }
    }
    if let error = RootRuntime.prepareDirectories() {
        print("couldn't prepare root-owned DevBox directories: \(error)")
        return 1
    }
    // Root-owned copies of nginx/dnsmasq: the daemon only executes binaries
    // whose whole path is root-owned, and user/Homebrew copies are not.
    // Resolve sources from the target user's home explicitly (never root's).
    let executable: (String) -> Bool = { access($0, X_OK) == 0 }
    let missing = DaemonBinaryPlan.missing(home: home, isExecutable: executable)
    let alreadyInstalled = DaemonBinaryPlan.names.allSatisfy {
        executable(RootRuntime.binDir.appendingPathComponent($0).path)
    }
    if !missing.isEmpty && !alreadyInstalled {
        print(DaemonBinaryPlan.missingMessage(missing))
        return 2
    }
    // Always recopy on (re)install so an "update available" reinstall also
    // refreshes root-owned binaries whose version no longer matches.
    for name in DaemonBinaryPlan.names {
        guard let source = DaemonBinaryPlan.resolveSource(name, home: home, isExecutable: executable) else {
            continue // keep the existing root-owned copy
        }
        let dest = RootRuntime.binDir.appendingPathComponent(name).path
        let staged = "\(dest).\(getpid()).new"
        let copied = Command.run("/usr/bin/install", [
            "-o", "root", "-g", "wheel", "-m", "755", source, staged,
        ], timeout: 30)
        guard copied.ok, rename(staged, dest) == 0 else {
            _ = unlink(staged)
            print("couldn't install root-owned \(name): \(copied.trimmed)")
            return 1
        }
    }
    for name in DaemonBinaryPlan.names {
        let dest = RootRuntime.binDir.appendingPathComponent(name).path
        var st = stat()
        guard lstat(dest, &st) == 0, st.st_uid == 0, executable(dest) else {
            print("root-owned \(name) is missing at \(dest) after install. \(DaemonBinaryPlan.missingMessage([name]))")
            return 2
        }
    }

    // launchd must never execute the helper from the user's writable app
    // bundle: an app update or replaced file would otherwise become root code.
    // Stage in the protected helper directory and replace atomically so an
    // upgrade cannot leave launchd pointing at a half-written executable.
    let stagedHelper = "\(privilegedHelperPath).\(getpid()).new"
    defer { try? fm.removeItem(atPath: stagedHelper) }
    let copiedHelper = Command.run("/usr/bin/install", [
        "-o", "root", "-g", "wheel", "-m", "755", exe, stagedHelper,
    ], timeout: 30)
    guard copiedHelper.ok else {
        print("couldn't stage privileged helper: \(copiedHelper.trimmed)")
        return 1
    }
    let installedHelper = Command.run("/bin/mv", ["-f", stagedHelper, privilegedHelperPath], timeout: 10)
    guard installedHelper.ok else {
        print("couldn't install privileged helper: \(installedHelper.trimmed)")
        return 1
    }

    let logPath = RootRuntime.daemonLog.path
    let plist: [String: Any] = [
        "Label": daemonLabel,
        "ProgramArguments": [privilegedHelperPath, "--serve"],
        "EnvironmentVariables": [
            "HOME": home,
            "DEVBOX_USER": user,
            "DEVBOX_HOME": userRoot.path,
        ],
        "RunAtLoad": true,
        "KeepAlive": ["SuccessfulExit": false],
        "ProcessType": "Interactive",
        "StandardOutPath": logPath,
        "StandardErrorPath": logPath,
    ]

    do {
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: URL(fileURLWithPath: daemonPlistPath), options: .atomic)
    } catch {
        print("couldn't write \(daemonPlistPath): \(error.localizedDescription)")
        return 1
    }
    let plistOwner = Command.run("/usr/sbin/chown", ["root:wheel", daemonPlistPath], timeout: 10)
    guard plistOwner.ok else {
        print("couldn't secure launch daemon plist ownership: \(plistOwner.trimmed)")
        return 1
    }
    let plistMode = Command.run("/bin/chmod", ["644", daemonPlistPath], timeout: 10)
    guard plistMode.ok else {
        print("couldn't secure launch daemon plist permissions: \(plistMode.trimmed)")
        return 1
    }

    // A disabled label cannot be bootstrapped, so enable comes first.
    let enabled = Command.run("/bin/launchctl", ["enable", "system/\(daemonLabel)"], timeout: 10)
    guard enabled.ok else {
        print("launchctl enable failed: \(enabled.trimmed)")
        return 1
    }
    // Replace any previous instance so an upgrade picks up the new binary.
    // bootout returns before launchd has finished removing the job, and until
    // then bootstrap fails with "5: Input/output error", so retry it.
    _ = Command.run("/bin/launchctl", ["bootout", "system/\(daemonLabel)"], timeout: 20)
    var loadError = ""
    guard Backoff.wait(timeout: 15, initial: 0.2, maxInterval: 1, {
        let load = Command.run("/bin/launchctl", ["bootstrap", "system", daemonPlistPath], timeout: 30)
        loadError = load.trimmed
        return load.ok || load.output.contains("already bootstrapped")
    }) else {
        print("launchctl bootstrap failed: \(loadError)")
        return 1
    }
    let kicked = Command.run("/bin/launchctl", ["kickstart", "-k", "system/\(daemonLabel)"], timeout: 20)
    guard kicked.ok else {
        print("launchctl kickstart failed: \(kicked.trimmed)")
        return 1
    }

    // Wait for the socket so the caller knows the daemon really came up.
    let socketPath = RootRuntime.socket.path
    if Backoff.wait(timeout: 5, { fm.fileExists(atPath: socketPath) }) {
        print("devboxd installed and listening on \(socketPath)")
        return 0
    }
    print("devboxd installed, but its socket did not appear. Check \(logPath)")
    return 1
}

func uninstall() -> Int32 {
    _ = Command.run("/bin/launchctl", ["bootout", "system/\(daemonLabel)"], timeout: 30)
    try? FileManager.default.removeItem(atPath: daemonPlistPath)
    try? FileManager.default.removeItem(atPath: privilegedHelperPath)
    try? FileManager.default.removeItem(atPath: WebRuntime.daemonSocket.path)
    // Legacy socket in the user tree: unlink only if it really is a socket.
    let userSocket = userRuntimeRoot(home: targetHome(for: targetUserName()))
        .appendingPathComponent("devboxd.sock").path
    var legacy = stat()
    if lstat(userSocket, &legacy) == 0, (legacy.st_mode & S_IFMT) == S_IFSOCK { _ = unlink(userSocket) }
    print("devboxd uninstalled")
    return 0
}

// MARK: - Supervisor

final class Supervisor {
    /// Mutating commands run serially on `mutationQueue`, while `status`
    /// may run concurrently on any client thread; the cached pids are the
    /// only shared state, so they sit behind a lock (inout access through
    /// these computed properties is copy-in/copy-out, each side locked).
    private let pidLock = NSLock()
    private var storedNginxPid: pid_t?
    private var storedDnsmasqPid: pid_t?
    private var nginxPid: pid_t? {
        get { pidLock.lock(); defer { pidLock.unlock() }; return storedNginxPid }
        set { pidLock.lock(); storedNginxPid = newValue; pidLock.unlock() }
    }
    private var dnsmasqPid: pid_t? {
        get { pidLock.lock(); defer { pidLock.unlock() }; return storedDnsmasqPid }
        set { pidLock.lock(); storedDnsmasqPid = newValue; pidLock.unlock() }
    }
    /// Only root-owned, non-user-writable binaries are ever executed as root.
    /// First root-owned candidate (installed copy first), checked once per call.
    private func trusted(_ name: String) -> (path: String?, error: String?) {
        // Same user-home-aware list as --install (never /var/root under launchd).
        let candidates = [RootRuntime.binDir.appendingPathComponent(name).path]
            + DaemonBinaryPlan.sourceCandidates(name, home: UserHome.path)
        return BinaryTrust.firstTrustedCached(candidates, name: name)
    }
    private var nginxExecutable: String? { trusted("nginx").path }
    private var dnsmasqExecutable: String? { trusted("dnsmasq").path }
    private var nginxTrustError: String? { trusted("nginx").error }
    private var dnsmasqTrustError: String? { trusted("dnsmasq").error }

    func start(tld: String, loopback: String, httpPort: Int, httpsPort: Int,
               nginx: Bool = true, dns: Bool = true) -> DaemonResponse {
        var notes: [String] = []

        // dnsmasq: bind :53 and answer *.tld → loopback.
        if dns && !isRunning(&dnsmasqPid, executable: dnsmasqExecutable,
                      pidFile: RootRuntime.dnsmasqPid.path) {
            let dns = startDNS(tld: tld, loopback: loopback)
            if !dns.ok { notes.append(dns.message) }
        }

        // nginx: config was already written by the app; just validate and run.
        if nginx && !isRunning(&nginxPid, executable: nginxExecutable,
                      pidFile: RootRuntime.nginxPid.path) {
            let web = startNginx(httpPort: httpPort, httpsPort: httpsPort)
            if !web.ok { notes.append(web.message) }
        }

        let nginxUp = isRunning(&nginxPid, executable: nginxExecutable,
                                pidFile: RootRuntime.nginxPid.path)
        let dnsUp = isRunning(&dnsmasqPid, executable: dnsmasqExecutable,
                              pidFile: RootRuntime.dnsmasqPid.path)
        let ok = (!nginx || nginxUp) && (!dns || dnsUp) && notes.isEmpty
        return DaemonResponse(
            ok: ok,
            message: notes.isEmpty
                ? "nginx \(nginxUp ? "active" : "down"), dnsmasq \(dnsUp ? "active" : "down")"
                : notes.joined(separator: "; "),
            nginx: nginxUp,
            dnsmasq: dnsUp,
            nginxPid: nginxPid.map(Int.init),
            dnsmasqPid: dnsmasqPid.map(Int.init)
        )
    }

    func stop(nginx: Bool = true, dns: Bool = true) -> DaemonResponse {
        var notes: [String] = []
        var ok = true
        if nginx, let pid = managedPID(cached: nginxPid,
                                pidFile: RootRuntime.nginxPid.path,
                                executable: nginxExecutable) {
            let failure = terminate(pid, gentle: SIGQUIT, executable: nginxExecutable, timeout: 5)
            if failure == nil {
                notes.append("stopped nginx")
                removePidFile(RootRuntime.nginxPid.path)
            } else {
                notes.append("couldn't stop nginx: \(failure!)")
                ok = false
            }
            nginxPid = nil
        }
        if dns, let pid = managedPID(cached: dnsmasqPid,
                                pidFile: RootRuntime.dnsmasqPid.path,
                                executable: dnsmasqExecutable) {
            let failure = terminate(pid, gentle: SIGTERM, executable: dnsmasqExecutable, timeout: 3)
            if failure == nil {
                notes.append("stopped dnsmasq")
                removePidFile(RootRuntime.dnsmasqPid.path)
            } else {
                notes.append("couldn't stop dnsmasq: \(failure!)")
                ok = false
            }
            dnsmasqPid = nil
        }
        return DaemonResponse(ok: ok,
                              message: notes.isEmpty ? "nothing was running" : notes.joined(separator: ", "),
                              nginx: isRunning(&nginxPid, executable: nginxExecutable,
                                               pidFile: RootRuntime.nginxPid.path),
                              dnsmasq: isRunning(&dnsmasqPid, executable: dnsmasqExecutable,
                                                 pidFile: RootRuntime.dnsmasqPid.path))
    }

    func reload() -> DaemonResponse {
        guard let pid = managedPID(cached: nginxPid,
                                   pidFile: RootRuntime.nginxPid.path,
                                   executable: nginxExecutable) else {
            return DaemonResponse(ok: false, message: "nginx is not running")
        }
        let test = testConfig()
        guard test.ok else { return DaemonResponse(ok: false, message: test.message) }
        let failure = signalVerified(pid, SIGHUP, executable: nginxExecutable)
        return DaemonResponse(ok: failure == nil,
                              message: failure ?? "reloaded nginx",
                              nginx: true,
                              dnsmasq: isRunning(&dnsmasqPid, executable: dnsmasqExecutable,
                                                pidFile: RootRuntime.dnsmasqPid.path))
    }

    func status() -> DaemonResponse {
        // Read-only: never writes the pid cache back (mutations own it).
        let nginxPidNow = managedPID(cached: nginxPid, pidFile: RootRuntime.nginxPid.path,
                                     executable: nginxExecutable)
        let dnsPidNow = managedPID(cached: dnsmasqPid, pidFile: RootRuntime.dnsmasqPid.path,
                                   executable: dnsmasqExecutable)
        let nginxUp = nginxPidNow != nil
        let dnsUp = dnsPidNow != nil
        return DaemonResponse(
            ok: true,
            message: "nginx \(nginxUp ? "active" : "down"), dnsmasq \(dnsUp ? "active" : "down")",
            nginx: nginxUp,
            dnsmasq: dnsUp,
            nginxPid: nginxPidNow.map(Int.init),
            dnsmasqPid: dnsPidNow.map(Int.init),
            protocolVersion: 2
        )
    }

    // MARK: Pieces

    /// Copies + validates the user's nginx tree into the root-owned config dir.
    private func stageConfig(nginx: String) -> OperationResult {
        if let error = RootRuntime.prepareDirectories() { return .failure(error) }
        let runAs = ProcessInfo.processInfo.environment["DEVBOX_USER"] ?? ""
        guard !runAs.isEmpty, getpwnam(runAs) != nil,
              runAs.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }) else {
            return .failure("DEVBOX_USER is missing or invalid; reinstall with `sudo devboxd --install`")
        }
        let context = NginxStagingContext(
            userConfigDir: WebRuntime.configDir.path,
            rootConfigDir: RootRuntime.configDir.path,
            rootLogDir: RootRuntime.logDir.path,
            rootRunDir: RootRuntime.runDir.path,
            runAsUser: runAs,
            http2Directive: NginxVersion.supportsHTTP2Directive(NginxVersion.detect(nginx)))
        if let error = NginxConfigSanitizer.stage(context: context) {
            return .failure("rejected nginx config: \(error)")
        }
        return .success("staged")
    }

    private func testConfig() -> OperationResult {
        guard let nginx = nginxExecutable else {
            return .failure(nginxTrustError ?? "nginx binary not found")
        }
        let staged = stageConfig(nginx: nginx)
        guard staged.ok else { return staged }
        LogRotation.rotateRootLogs() // start/reload both validate first
        let result = Command.run(nginx, ["-t", "-p", RootRuntime.configDir.path + "/",
                                         "-c", RootRuntime.nginxConf.path], timeout: 20)
        if result.ok { return .success("config ok") }
        // "bind() failed" only means the port is taken by a running master,
        // which is expected during a reload — the syntax is still valid.
        if result.output.contains("syntax is ok") { return .success("config ok") }
        return .failure(result.trimmed)
    }

    private func startNginx(httpPort: Int, httpsPort: Int) -> OperationResult {
        guard let nginx = nginxExecutable else {
            return .failure(nginxTrustError ?? "nginx binary not found")
        }
        guard FileManager.default.fileExists(atPath: WebRuntime.nginxConf.path) else {
            return .failure("no nginx.conf at \(WebRuntime.nginxConf.path)")
        }
        let test = testConfig() // stages + validates the root-owned copy
        guard test.ok else { return test }

        // nginx daemonizes itself; the pid file is the readiness signal.
        let result = Command.run(nginx, ["-p", RootRuntime.configDir.path + "/",
                                         "-c", RootRuntime.nginxConf.path], timeout: 30)
        guard result.ok else { return .failure("nginx failed: \(result.trimmed)") }

        let nginxPidFile = RootRuntime.nginxPid.path
        var startedPid: pid_t?
        if Backoff.wait(timeout: 5, maxInterval: 0.1, {
            startedPid = readPid(nginxPidFile, executable: nginx)
            return startedPid != nil
        }), let pid = startedPid {
            nginxPid = pid
            return .success("started nginx on :\(httpPort)/:\(httpsPort)")
        }
        return .failure("nginx started but wrote no pid file")
    }

    private func startDNS(tld: String, loopback: String) -> OperationResult {
        guard let dnsmasq = dnsmasqExecutable else {
            return .failure(dnsmasqTrustError ?? "dnsmasq binary not found")
        }
        // The daemon renders dnsmasq's config itself from strictly validated
        // values into a root-owned path; any user-written dnsmasq.conf is ignored.
        var settings = WebSettings.load()
        settings.tld = tld
        settings.loopback = loopback
        if let error = RootRuntime.prepareDirectories() { return .failure(error) }
        guard validTLDAndLoopback(tld: tld, loopback: loopback),
              DaemonValidation.isValidTLD(tld), DaemonValidation.isLoopbackIPv4(loopback),
              let rendered = DaemonValidation.renderDNSMasq(tld: tld, loopback: loopback,
                                                            logPath: RootRuntime.dnsmasqLog.path) else {
            return .failure("invalid DNS settings (TLD must match ^[a-z][a-z0-9-]{0,62}$, loopback must be 127.x.x.x)")
        }
        let confPath = RootRuntime.dnsmasqConf.path
        _ = unlink(confPath) // never write through a pre-existing symlink
        guard FileManager.default.createFile(atPath: confPath, contents: Data(rendered.utf8),
                                             attributes: [.posixPermissions: 0o644]) else {
            return .failure("couldn't write \(confPath)")
        }

        // /etc/resolver/<tld> is what makes macOS ask us for *.tld.
        let resolver = DNSConfig.resolverPath(tld: tld)
        let contents = DNSConfig.resolverContents(settings)
        try? FileManager.default.createDirectory(atPath: "/etc/resolver",
                                                 withIntermediateDirectories: true)
        if (try? contents.write(toFile: resolver, atomically: true, encoding: .utf8)) == nil {
            return .failure("couldn't write \(resolver)")
        }

        let pidFile = RootRuntime.dnsmasqPid.path
        let result = Command.run(dnsmasq, [
            "--conf-file=\(confPath)",
            "--pid-file=\(pidFile)",
            "--user=nobody",
        ], timeout: 20)
        guard result.ok else { return .failure("dnsmasq failed: \(result.trimmed)") }

        var dnsPid: pid_t?
        if Backoff.wait(timeout: 3, maxInterval: 0.1, {
            dnsPid = readPid(pidFile, executable: dnsmasq)
            return dnsPid != nil
        }), let pid = dnsPid {
            dnsmasqPid = pid
            return .success("started dnsmasq for .\(tld)")
        }
        return .failure("dnsmasq started but wrote no pid file")
    }

    private func isRunning(_ cached: inout pid_t?, executable: String?, pidFile: String) -> Bool {
        guard let executable else { cached = nil; return false }
        if let pid = cached, processMatches(pid, executable: executable) { return true }
        cached = readPid(pidFile, executable: executable)
        return cached != nil
    }

    private func managedPID(cached: pid_t?, pidFile: String, executable: String?) -> pid_t? {
        guard let executable else { return nil }
        if let cached, processMatches(cached, executable: executable) { return cached }
        return readPid(pidFile, executable: executable)
    }

    private func readPid(_ path: String, executable: String) -> pid_t? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pid = pid_t(trimmed), processMatches(pid, executable: executable) else { return nil }
        return pid
    }

    /// PID files live in the user's writable runtime directory. Verify the
    /// kernel executable path before sending any signal to a PID from that file.
    private func processMatches(_ pid: pid_t, executable: String?) -> Bool {
        guard let executable, pid > 0, kill(pid, 0) == 0 else { return false }
        var actual = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &actual, UInt32(actual.count)) > 0 else { return false }
        let actualPath = URL(fileURLWithPath: String(cString: actual))
            .resolvingSymlinksInPath().standardizedFileURL.path
        let expectedPath = URL(fileURLWithPath: executable)
            .resolvingSymlinksInPath().standardizedFileURL.path
        guard actualPath == expectedPath,
              let arguments = ProcessSnapshot.processArguments(of: pid) else { return false }
        if (URL(fileURLWithPath: executable).lastPathComponent).hasPrefix("nginx") {
            return ProcessSnapshot.containsPathArgument(arguments, path: RootRuntime.nginxConf.path)
        }
        let dnsConfigArgument = "--conf-file=\(RootRuntime.dnsmasqConf.path)"
        return arguments.contains(dnsConfigArgument)
            || ProcessSnapshot.containsPathArgument(arguments, path: RootRuntime.dnsmasqConf.path)
    }

    /// Re-verifies `pid` immediately before signalling it with kill(2). The
    /// old path spawned /bin/kill (~35 ms) after verification, widening the
    /// window in which the pid could exit and be reused by an unrelated
    /// process that root would then signal. Returns nil on success.
    private func signalVerified(_ pid: pid_t, _ signal: Int32, executable: String?) -> String? {
        guard processMatches(pid, executable: executable) else {
            return "process \(pid) is no longer the managed binary"
        }
        return kill(pid, signal) == 0 ? nil : String(cString: strerror(errno))
    }

    private func waitForExit(_ pid: pid_t, executable: String?, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        let remaining = max(0, deadline.timeIntervalSinceNow)
        return Backoff.wait(timeout: remaining, initial: 0.01, maxInterval: 0.05) {
            !processMatches(pid, executable: executable)
        }
    }

    /// Gentle signal, then SIGKILL after `timeout`; every signal is re-verified
    /// against the managed binary. "Already gone" counts as success.
    private func terminate(_ pid: pid_t, gentle: Int32, executable: String?,
                           timeout: TimeInterval) -> String? {
        var lastError: String?
        for step in StopPlan.steps(gentle: gentle, timeout: timeout) {
            guard processMatches(pid, executable: executable) else { return nil }
            if let error = signalVerified(pid, step.signal, executable: executable) {
                if !processMatches(pid, executable: executable) { return nil }
                lastError = error
            }
            if waitForExit(pid, executable: executable, timeout: step.wait) { return nil }
        }
        return lastError ?? "process \(pid) is still running after SIGKILL"
    }

    private func removePidFile(_ path: String) {
        // unlink never follows a final symlink; ENOENT is fine.
        _ = unlink(path)
    }
}

// MARK: - Socket server

/// Effective peer uid, or nil when the kernel cannot provide credentials.
func peerUid(_ fd: Int32) -> uid_t? {
    var uid: uid_t = 0
    var gid: gid_t = 0
    guard getpeereid(fd, &uid, &gid) == 0 else { return nil }
    return uid
}

func serve() -> Never {
    // Boot stays minimal: no recursive chowns or repairs here. A wedged boot
    // is invisible (launchd restarts silently), so anything that needs root
    // privileges beyond bind() belongs in `--install`, which runs while the
    // user is watching.
    // Root never creates directories in the user's tree (they would end up
    // root-owned there); everything it writes lives in RootRuntime.
    if let error = RootRuntime.prepareDirectories() {
        fputs("devboxd: \(error)\n", stderr)
        exit(1)
    }
    // Root logs are never rotated by anyone else; cap them at boot.
    LogRotation.rotateRootLogs()
    for name in ["nginx", "dnsmasq"] {
        let installed = RootRuntime.binDir.appendingPathComponent(name).path
        if let source = DaemonBinaryPlan.resolveSource(name, home: UserHome.path,
                                                       isExecutable: { access($0, X_OK) == 0 }),
           LogRotation.isNewer(source, than: installed) {
            fputs("devboxd: \(source) is newer than \(installed); re-run `sudo devboxd --install` to update\n", stderr)
        }
    }
    let path = RootRuntime.socket.path

    // A stale socket from a crashed daemon would block bind(). Only unlink a
    // real socket (lstat: never follow a symlink planted in the user dir).
    var staleInfo = stat()
    if lstat(path, &staleInfo) == 0 {
        guard (staleInfo.st_mode & S_IFMT) == S_IFSOCK else {
            fputs("devboxd: refusing to replace non-socket at \(path)\n", stderr)
            exit(1)
        }
        _ = unlink(path)
    }

    let server = socket(AF_UNIX, SOCK_STREAM, 0)
    guard server >= 0 else {
        fputs("devboxd: socket() failed\n", stderr)
        exit(1)
    }
    _ = fcntl(server, F_SETFD, FD_CLOEXEC)

    guard var address = SocketIO.unixAddress(path: path) else {
        fputs("devboxd: invalid or overlong socket path\n", stderr)
        exit(1)
    }

    let size = socklen_t(MemoryLayout<sockaddr_un>.size)
    // The app runs as the user; bind() under umask 0 creates the socket as
    // 0666 directly, so there is no path-based chmod to race with a symlink.
    let previousMask = umask(0)
    let bound = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, size) }
    }
    let bindErrno = errno
    umask(previousMask)
    guard bound == 0 else {
        fputs("devboxd: bind failed: \(String(cString: strerror(bindErrno)))\n", stderr)
        exit(1)
    }
    guard listen(server, 16) == 0 else {
        fputs("devboxd: listen failed\n", stderr)
        exit(1)
    }
    print("devboxd listening on \(path)")
    fflush(stdout) // launchd redirects stdout to a file: keep it unbuffered

    let supervisor = Supervisor()

    // Only the DevBox user (or root itself) may talk to this daemon: a world-
    // writable socket plus a root daemon that spawns binaries from a
    // user-writable runtime directory would otherwise be a local privilege
    // escalation path on shared machines. Fail closed when the credential is
    // unreadable.
    let allowedUid: uid_t? = ProcessInfo.processInfo.environment["DEVBOX_USER"]
        .flatMap { user in getpwnam(user) }
        .map { $0.pointee.pw_uid }

    // Each client is handled off the accept thread so a slow start/stop/reload
    // never delays `ping`/`status`; mutating commands are still serialized.
    let clientQueue = DispatchQueue(label: "devboxd.clients", attributes: .concurrent)
    let mutationQueue = DispatchQueue(label: "devboxd.mutations")

    // Size-cap the root logs every ~10 min. Runs on the mutation queue so it
    // never races the rotation done by start/reload; generous leeway lets the
    // kernel coalesce wakeups.
    let rotationTimer = DispatchSource.makeTimerSource(queue: mutationQueue)
    rotationTimer.schedule(deadline: .now() + 600, repeating: 600, leeway: .seconds(60))
    rotationTimer.setEventHandler { LogRotation.rotateRootLogs() }
    rotationTimer.resume()
    defer { rotationTimer.cancel() } // serve() never returns; keeps the source alive

    while true {
        let client = accept(server, nil, nil)
        guard client >= 0 else {
            if errno != EINTR {
                fputs("devboxd: accept failed: \(String(cString: strerror(errno)))\n", stderr)
                usleep(100_000)
            }
            continue
        }
        _ = fcntl(client, F_SETFD, FD_CLOEXEC)

        let peer = peerUid(client)
        guard let peer, peer == 0 || peer == allowedUid else {
            close(client)
            continue
        }

        clientQueue.async {
            handleClient(client, supervisor: supervisor, mutationQueue: mutationQueue)
        }
    }
}

/// At most 4 mutations queued or running; further ones get "busy".
let pendingMutations = PendingGate(limit: 4)

func handleClient(_ client: Int32, supervisor: Supervisor, mutationQueue: DispatchQueue) {
        defer { close(client) }
        // Stream reads can be fragmented. Bound the complete line and its
        // total read time so an idle client cannot hold a worker for long.
        var noSigPipe: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var buffer = [UInt8](repeating: 0, count: 4096)
        var payload = Data()
        let deadline = Date().addingTimeInterval(0.5)
        while payload.count < buffer.count && !payload.contains(0x0a) {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            var descriptor = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Int32(remaining * 1000))
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { break }
            let count = read(client, &buffer, buffer.count - payload.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            payload.append(contentsOf: buffer[0..<count])
        }
        guard let newline = payload.firstIndex(of: 0x0a),
              let request = try? JSONDecoder().decode(DaemonRequest.self, from: payload.prefix(upTo: newline)) else {
            return
        }

        let response: DaemonResponse
        switch request.cmd {
        case "ping":
            response = DaemonResponse(ok: true, message: "pong", protocolVersion: 2)
        case "status":
            response = supervisor.status()
        default:
            if pendingMutations.enter() {
                defer { pendingMutations.leave() }
                response = mutationQueue.sync { mutatingResponse(request, supervisor: supervisor) }
            } else {
                response = DaemonResponse(ok: false, message: "busy: too many pending requests, try again")
            }
        }

        if var data = try? JSONEncoder().encode(response) {
            data.append(0x0A)
            writeAll(client, data)
        }
}

/// Writes every byte unless the peer goes away; retries short writes and EINTR.
func writeAll(_ fd: Int32, _ data: Data) {
    data.withUnsafeBytes { raw in
        guard var base = raw.baseAddress else { return }
        var remaining = raw.count
        while remaining > 0 {
            let written = write(fd, base, remaining)
            if written < 0 {
                if errno == EINTR { continue }
                return
            }
            if written == 0 { return }
            remaining -= written
            base = base.advanced(by: written)
        }
    }
}

/// start/stop/reload — always called on the serial mutation queue.
func mutatingResponse(_ request: DaemonRequest, supervisor: Supervisor) -> DaemonResponse {
        let response: DaemonResponse
        switch request.cmd {
        case "start":
            let settings = WebSettings.load()
            let tld = request.tld ?? settings.tld
            let loopback = request.loopback ?? settings.loopback
            let httpPort = request.httpPort ?? settings.httpPort
            let httpsPort = request.httpsPort ?? settings.httpsPort
            if validStartSettings(tld: tld, loopback: loopback,
                                  httpPort: httpPort, httpsPort: httpsPort) {
                response = supervisor.start(tld: tld, loopback: loopback,
                                            httpPort: httpPort, httpsPort: httpsPort,
                                            nginx: request.nginx ?? true, dns: request.dns ?? settings.dnsEnabled)
            } else {
                response = DaemonResponse(ok: false, message: "invalid TLD, loopback address, or service ports")
            }
        case "stop":
            response = supervisor.stop(nginx: request.nginx ?? true, dns: request.dns ?? true)
        case "reload":
            response = supervisor.reload()
        default:
            response = DaemonResponse(ok: false, message: "unknown command: \(request.cmd)")
        }
        return response
}

// MARK: - Entry

let arguments = Array(CommandLine.arguments.dropFirst())

#if DEVBOX_SOCKET_TESTS
guard geteuid() != 0, arguments == ["--serve"],
      let testHome = ProcessInfo.processInfo.environment["DEVBOX_HOME"], !testHome.isEmpty else {
    fputs("Socket test helper requires an unprivileged user and an isolated DEVBOX_HOME.\n", stderr)
    exit(1)
}
#endif

if arguments.contains("--install") {
    exit(install())
}
if arguments.contains("--uninstall") {
    exit(uninstall())
}
if arguments.contains("--serve") {
    serve()
}
if arguments.contains("--status") {
    let response = DaemonClient.send(DaemonRequest(cmd: "status"))
    print(response?.message ?? "devboxd is not running")
    exit(response?.ok == true ? 0 : 1)
}

print("""
usage: devboxd --install     install and start the privileged web server daemon (needs sudo)
       devboxd --uninstall   stop and remove the daemon (needs sudo)
       devboxd --serve       run in the foreground (launchd uses this)
       devboxd --status      ask a running daemon for its state
""")
exit(0)
