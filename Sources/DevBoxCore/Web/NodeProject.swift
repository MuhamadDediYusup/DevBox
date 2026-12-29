import Darwin
import Foundation

public struct NodeProjectRoute: Codable, Equatable {
    public let path: String
    public let port: Int
    public let instance: String

    public init(path: String, port: Int, instance: String) {
        self.path = path
        self.port = port
        self.instance = instance
    }
}

public struct NodeProject {
    public let framework: SiteFramework
    public let script: String?
    public let command: String
    public let packageManager: String

    public static func detect(at path: String) -> NodeProject? {
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let manifest = root.appendingPathComponent("package.json")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: manifest.path),
              let size = attributes[.size] as? NSNumber, size.intValue <= 1_048_576,
              let data = try? Data(contentsOf: manifest),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let scripts = json["scripts"] as? [String: String] ?? [:]
        let dependencies = (json["dependencies"] as? [String: Any] ?? [:])
            .merging(json["devDependencies"] as? [String: Any] ?? [:]) { first, _ in first }
        let framework: SiteFramework
        if dependencies["next"] != nil { framework = .next }
        else if dependencies["vite"] != nil { framework = .vite }
        else if scripts["dev"] != nil || scripts["start"] != nil
                    || FileManager.default.fileExists(atPath: root.appendingPathComponent("server.js").path) {
            framework = .node
        } else { return nil }

        let script: String?
        if let dev = scripts["dev"], !dev.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            script = "dev"
        } else if let start = scripts["start"], !start.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            script = "start"
        } else if FileManager.default.fileExists(atPath: root.appendingPathComponent("server.js").path) {
            script = "start"
        } else {
            script = nil
        }
        let declared = (json["packageManager"] as? String)?.split(separator: "@").first.map(String.init)
        let manager: String
        if let declared, ["npm", "pnpm", "yarn", "bun"].contains(declared) {
            manager = declared
        } else if FileManager.default.fileExists(atPath: root.appendingPathComponent("pnpm-lock.yaml").path) {
            manager = "pnpm"
        } else if FileManager.default.fileExists(atPath: root.appendingPathComponent("yarn.lock").path) {
            manager = "yarn"
        } else if FileManager.default.fileExists(atPath: root.appendingPathComponent("bun.lock").path)
                    || FileManager.default.fileExists(atPath: root.appendingPathComponent("bun.lockb").path) {
            manager = "bun"
        } else {
            manager = "npm"
        }
        return NodeProject(framework: framework, script: script,
                           command: script.flatMap { scripts[$0] } ?? "", packageManager: manager)
    }

    public func arguments(port: Int) -> [String]? {
        guard let script else { return nil }
        var arguments = ["run", script]
        let command = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextCommand = command.range(of: #"^(?:\./node_modules/\.bin/)?next\s+(?:dev|start)(?:\s|$)"#,
                                        options: .regularExpression) != nil
        let viteCommand = command.range(of: #"^(?:\./node_modules/\.bin/)?vite(?:\s|$)"#,
                                        options: .regularExpression) != nil
        var forwarded: [String] = []
        if framework == .next && nextCommand {
            forwarded = ["--hostname", "127.0.0.1", "--port", String(port)]
        } else if framework == .vite && viteCommand {
            forwarded = ["--host", "127.0.0.1", "--port", String(port), "--strictPort"]
        }
        if !forwarded.isEmpty {
            if packageManager == "npm" { arguments.append("--") }
            arguments += forwarded
        }
        return arguments
    }
}

public final class NodeProjectRunner {
    public static let shared = NodeProjectRunner()
    public static let didChange = Notification.Name("DevBoxNodeProjectDidChange")

    private struct Running {
        let pid: pid_t
        let route: NodeProjectRoute
        let source: DispatchSourceProcess
    }

    private let lock = NSLock()
    private let exits = DispatchQueue(label: "devbox.node-exits")
    private var running: [String: Running] = [:]

    private init() {}

    private func changed() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didChange, object: self)
        }
    }

    public func isRunning(_ site: Site) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running.values.contains { $0.route.path == site.path }
    }

    public func discardUnmanagedRoutes() -> OperationResult {
        lock.lock()
        let managed = running.mapValues(\.route)
        lock.unlock()
        let previous = WebSettings.load()
        var settings = previous
        let routes = settings.nodeProjects.filter { managed[$0.key] == $0.value }
        guard routes.count != settings.nodeProjects.count else { return .success("Node routes are current") }
        settings.nodeProjects = routes
        guard settings.save(replacing: previous) else { return .failure("Couldn't remove routes left by a previous DevBox session.") }
        let reload = WebServer.reload(settings)
        guard reload.ok else {
            return .failure("Couldn't reload nginx after removing old Node routes. Stop the web server and try again: \(reload.message)")
        }
        return .success("Removed old Node routes")
    }

    public func start(_ site: Site) -> OperationResult {
        guard site.framework.isNode, let project = NodeProject.detect(at: site.path) else {
            return .failure("This project no longer has a runnable Node.js configuration.")
        }
        if isRunning(site) { return .success("\(site.name) is already running") }
        guard project.script != nil else {
            return .failure("Add a dev or start script to this project's package.json.")
        }
        var settings = WebSettings.load()
        guard SiteManager.all(settings).contains(where: { $0.name == site.name && $0.path == site.path }) else {
            return .failure("This project is no longer parked or linked.")
        }
        if let stale = settings.nodeProjects[site.name],
           Doctor.tcpAccepting(host: "127.0.0.1", port: stale.port) {
            return .failure("Port \(stale.port) is already in use. Stop the previous project process first.")
        }

        let paths = executablePaths(for: site.path)
        guard let executable = paths.map({ ($0 as NSString).appendingPathComponent(project.packageManager) })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return .failure("\(project.packageManager) was not found. Install Node.js and the project's package manager.")
        }
        let reserved = Set(settings.proxies.values)
            .union(settings.nodeProjects.values.map(\.port))
            .union([settings.httpPort, settings.httpsPort, 53])
            .union(Store.loadStored().map(\.port))
        guard let port = freePort(excluding: reserved), let arguments = project.arguments(port: port) else {
            return .failure("Couldn't reserve a local port for \(site.name).")
        }
        let route = NodeProjectRoute(path: site.path, port: port, instance: UUID().uuidString)
        WebRuntime.ensureDirs()
        let log = WebRuntime.logDir.appendingPathComponent("node-\(site.name).log")
        LogRotation.rotateIfNeeded(log.path)
        let result = spawn(executable: executable, arguments: arguments, directory: site.path,
                           port: port, paths: paths, log: log)
        guard case .success(let pid) = result else {
            if case .failure(let error) = result { return .failure(error.localizedDescription) }
            return .failure("Couldn't start \(site.name).")
        }

        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: exits)
        lock.lock()
        running[site.name] = Running(pid: pid, route: route, source: source)
        lock.unlock()
        source.setEventHandler { [weak self] in self?.exited(name: site.name, pid: pid, route: route) }
        source.resume()
        changed()

        let deadline = Date().addingTimeInterval(30)
        var listening = false
        while Date() < deadline {
            guard isRunning(site) else {
                return .failure("\(site.name) exited before it was ready. Check \(log.path).")
            }
            if Doctor.tcpAccepting(host: "127.0.0.1", port: port) {
                guard Self.ownsListener(port: port, processGroup: pid) else {
                    terminate(name: site.name, pid: pid)
                    return .failure("Port \(port) is in use by another process or its owner could not be verified.")
                }
                listening = true
                break
            }
            usleep(100_000)
        }
        guard listening, isRunning(site) else {
            terminate(name: site.name, pid: pid)
            return .failure("\(site.name) did not listen on port \(port). Check \(log.path).")
        }
        settings = WebSettings.load()
        guard SiteManager.all(settings).contains(where: { $0.name == site.name && $0.path == site.path }) else {
            terminate(name: site.name, pid: pid)
            return .failure("The project was removed while it was starting.")
        }
        let previous = settings
        settings.nodeProjects[site.name] = route
        guard settings.save(replacing: previous) else {
            terminate(name: site.name, pid: pid)
            return .failure("Couldn't save the Node.js route.")
        }
        let reload = WebServer.reload(settings)
        guard reload.ok else {
            if previous.save(replacing: settings) { _ = WebServer.reload(previous) }
            terminate(name: site.name, pid: pid)
            return .failure("Couldn't apply the Node.js route: \(reload.message)")
        }
        guard waitForRoute(site: site, route: route, settings: settings), isRunning(site) else {
            if previous.save(replacing: settings) { _ = WebServer.reload(previous) }
            terminate(name: site.name, pid: pid)
            return .failure("The project exited or the web server did not apply its route.")
        }
        changed()
        return .success("Started \(site.name) on port \(port)")
    }

    private func waitForRoute(site: Site, route: NodeProjectRoute, settings: WebSettings) -> Bool {
        guard Doctor.tcpAccepting(host: settings.loopback, port: settings.httpPort) else { return true }
        let deadline = Date().addingTimeInterval(5)
        let url = "http://\(settings.loopback):\(settings.httpPort)/__devbox_route_\(route.instance)"
        while Date() < deadline {
            let probe = Command.run("/usr/bin/curl", ["--noproxy", "*", "--silent", "--output", "/dev/null",
                                    "--max-time", "0.5", "--write-out", "%{http_code}",
                                    "-H", "Host: \(site.host)", url], timeout: 1)
            if probe.ok && probe.trimmed == "204" { return true }
            usleep(100_000)
        }
        return false
    }

    public func stop(_ name: String) -> OperationResult {
        lock.lock()
        let item = running[name]
        lock.unlock()
        guard let item else { return .success("\(name) is not running in DevBox") }
        let removed = removeRoute(name: name, route: item.route)
        guard removed.ok else { return removed }
        return terminate(name: name, pid: item.pid)
    }

    public func stop(_ site: Site) -> OperationResult {
        lock.lock()
        let name = running.first(where: { $0.value.route.path == site.path })?.key
        lock.unlock()
        guard let name else { return .success("\(site.name) is not running in DevBox") }
        return stop(name)
    }

    public func stopAll() -> OperationResult {
        lock.lock()
        let names = Array(running.keys)
        lock.unlock()
        let results = names.map(stop)
        return OperationResult(ok: results.allSatisfy(\.ok),
                               message: results.map(\.message).joined(separator: "\n"))
    }

    private func exited(name: String, pid: pid_t, route: NodeProjectRoute) {
        _ = Darwin.kill(-pid, SIGTERM)
        var status: Int32 = 0
        _ = waitpid(pid, &status, 0)
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline && Darwin.kill(-pid, 0) == 0 { usleep(100_000) }
        if Darwin.kill(-pid, 0) == 0 { _ = Darwin.kill(-pid, SIGKILL) }
        lock.lock()
        if running[name]?.pid == pid { running.removeValue(forKey: name) }
        lock.unlock()
        changed()
        ServiceOperations.enqueue { [weak self] in
            guard let self else { return }
            _ = self.removeRoute(name: name, route: route)
        }
    }

    private func removeRoute(name: String, route: NodeProjectRoute) -> OperationResult {
        var settings = WebSettings.load()
        guard settings.nodeProjects[name] == route else { return .success("Node route already removed") }
        let previous = settings
        settings.nodeProjects.removeValue(forKey: name)
        guard settings.save(replacing: previous) else { return .failure("Couldn't remove the Node.js route for \(name).") }
        let result = WebServer.reload(settings)
        if !result.ok {
            if previous.save(replacing: settings) { _ = WebServer.reload(previous) }
            return .failure("Couldn't remove the Node.js route: \(result.message)")
        }
        return .success("Removed Node.js route")
    }

    @discardableResult
    private func terminate(name: String, pid: pid_t) -> OperationResult {
        _ = Darwin.kill(-pid, SIGTERM)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline && Darwin.kill(-pid, 0) == 0 { usleep(100_000) }
        if Darwin.kill(-pid, 0) == 0 { _ = Darwin.kill(-pid, SIGKILL) }
        let finalDeadline = Date().addingTimeInterval(2)
        while Date() < finalDeadline && Darwin.kill(-pid, 0) == 0 { usleep(100_000) }
        if Darwin.kill(-pid, 0) == 0 { return .failure("Couldn't stop \(name).") }
        return .success("Stopped \(name)")
    }

    static func ownsListener(port: Int, processGroup: pid_t) -> Bool {
        let result = Command.run("/usr/sbin/lsof",
                                 ["-nP", "-a", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"],
                                 timeout: 2)
        guard result.ok else { return false }
        return result.output.split(whereSeparator: \.isNewline)
            .compactMap { pid_t($0) }
            .contains { getpgid($0) == processGroup }
    }

    private func executablePaths(for projectPath: String) -> [String] {
        var paths: [String] = []
        let pin = try? String(contentsOfFile: (projectPath as NSString).appendingPathComponent(".node-version"),
                              encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let versions = NodeManager.installed()
        if let pin, let version = versions.first(where: { $0.version == pin }) { paths.append(version.binDir) }
        if let selected = NodeManager.defaultVersion(),
           let version = versions.first(where: { $0.version == selected }) { paths.append(version.binDir) }
        paths.append(WebRuntime.binDir.path)
        paths += (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let home = UserHome.path
        paths += ["\(home)/.local/share/mise/shims", "\(home)/.local/share/mise/installs/node/latest/bin",
                  "\(home)/.volta/bin", "\(home)/.nvm/current/bin", "\(home)/.local/bin"]
        let nvmRoot = "\(home)/.nvm/versions/node"
        if let pin {
            paths.append("\(nvmRoot)/v\(pin.trimmingCharacters(in: CharacterSet(charactersIn: "v")))/bin")
        }
        let nvmVersions = (try? FileManager.default.contentsOfDirectory(atPath: nvmRoot)) ?? []
        paths += nvmVersions.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            .map { "\(nvmRoot)/\($0)/bin" }
        paths += ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        var seen = Set<String>()
        return paths.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private func freePort(excluding reserved: Set<Int>) -> Int? {
        for _ in 0..<20 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr = in_addr(s_addr: in_addr_t(0x0100007f))
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let read = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
            }
            close(fd)
            guard bound == 0, read == 0 else { continue }
            let port = Int(UInt16(bigEndian: addr.sin_port))
            if !reserved.contains(port) { return port }
        }
        return nil
    }

    private func spawn(executable: String, arguments: [String], directory: String, port: Int,
                       paths: [String], log: URL) -> Result<pid_t, DevBoxError> {
        let fd = Darwin.open(log.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { return .failure(DevBoxError("Couldn't open the project log.")) }
        defer { close(fd) }
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            return .failure(DevBoxError("Couldn't prepare the project process."))
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        if #available(macOS 26.0, *) {
            _ = posix_spawn_file_actions_addchdir(&actions, directory)
        } else {
            _ = posix_spawn_file_actions_addchdir_np(&actions, directory)
        }
        _ = posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        _ = posix_spawn_file_actions_adddup2(&actions, fd, 1)
        _ = posix_spawn_file_actions_adddup2(&actions, fd, 2)
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else {
            return .failure(DevBoxError("Couldn't prepare the project process."))
        }
        defer { posix_spawnattr_destroy(&attributes) }
        var defaults = sigset_t()
        sigfillset(&defaults)
        sigdelset(&defaults, SIGKILL)
        sigdelset(&defaults, SIGSTOP)
        _ = posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        _ = posix_spawnattr_setsigmask(&attributes, &mask)
        _ = posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
                                                       | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        _ = posix_spawnattr_setpgroup(&attributes, 0)
        var argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) }
        argv.append(nil)
        defer { argv.forEach { free($0) } }
        var environment = Command.childEnvironment(with: [
            "PATH": paths.joined(separator: ":"), "PORT": String(port),
            "HOST": "127.0.0.1", "HOSTNAME": "127.0.0.1", "BROWSER": "none",
        ])
        defer { environment.forEach { free($0) } }
        var pid: pid_t = 0
        let status = environment.withUnsafeMutableBufferPointer {
            posix_spawn(&pid, executable, &actions, &attributes, &argv, $0.baseAddress)
        }
        guard status == 0 else {
            return .failure(DevBoxError("Couldn't start \(executable): \(String(cString: strerror(status)))"))
        }
        return .success(pid)
    }
}
