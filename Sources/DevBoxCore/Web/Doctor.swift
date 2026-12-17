import Darwin
import Foundation

// MARK: - Environment self-check
//
// `devboxctl doctor` walks every link in the serving chain — daemon, ports,
// resolver, DNS, php-fpm, CA, config validity, site docroots — and reports one
// pass/fail row per check with the fix hint inline. One command that replaces
// guessing when something "just doesn't work".

public enum Doctor {
    public struct Check {
        public let name: String
        public let ok: Bool
        public let detail: String
        public let hint: String?
    }

    public static func siteChecks(_ site: Site, settings: WebSettings, status: WebServerStatus) -> [Check] {
        var checks: [Check] = []
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: site.docroot, isDirectory: &isDirectory)
            && isDirectory.boolValue
        checks.append(Check(name: "Document root", ok: exists,
                            detail: exists ? "project directory is present" : "project directory is missing",
                            hint: exists ? nil : "Restore the project folder or update its site link."))
        checks.append(Check(name: "nginx", ok: status.nginxRunning,
                            detail: status.nginxRunning ? "running" : "not running",
                            hint: status.nginxRunning ? nil : "Start the web server from Services."))
        if settings.dnsEnabled {
            checks.append(Check(name: "DNS service", ok: status.dnsmasqRunning,
                                detail: status.dnsmasqRunning ? "running" : "not running",
                                hint: status.dnsmasqRunning ? nil : "Start local DNS from Services."))
            checks.append(Check(name: "DNS resolver", ok: status.resolverInstalled,
                                detail: status.resolverInstalled ? "installed" : "missing",
                                hint: status.resolverInstalled ? nil : "Start local DNS to install the resolver."))
        }
        if site.framework.isNode {
            let route = settings.nodeProjects.values.first { $0.path == site.path }
            let accepting = route.map { tcpAccepting(host: "127.0.0.1", port: $0.port) } ?? false
            checks.append(Check(name: site.framework.displayName, ok: accepting,
                                detail: accepting ? "development server is running" : "development server is stopped",
                                hint: accepting ? nil : "Start the project in Sites."))
        } else if let port = settings.proxies[site.name] {
            let accepting = tcpAccepting(host: "127.0.0.1", port: port)
            checks.append(Check(name: "Proxy", ok: accepting,
                                detail: accepting ? "upstream is accepting connections" : "upstream is not listening on port \(port)",
                                hint: accepting ? nil : "Start the site's development server."))
        } else if site.framework != .staticSite {
            let version = site.phpVersion
            let available = status.phpRunning[version]
            let running = available == true
            checks.append(Check(name: version.isEmpty ? "PHP" : "PHP \(version)", ok: running,
                                detail: version.isEmpty ? "no PHP version selected" :
                                    (available == nil ? "version is not installed" : (running ? "pool is running" : "pool is stopped")),
                                hint: running ? nil : "Select an installed PHP version and start its pool in Services."))
        }
        if site.secured {
            let cert = WebRuntime.certsDir.appendingPathComponent("\(site.host).crt").path
            let present = FileManager.default.fileExists(atPath: cert)
            let trusted = present && TLSManager.isTrusted(cert)
            checks.append(Check(name: "HTTPS certificate", ok: trusted,
                                detail: !present ? "certificate is missing" : (trusted ? "trusted" : "not trusted"),
                                hint: trusted ? nil : "Reissue the certificate or trust the local CA."))
        }
        checks += schemeChecks(site)
        return checks
    }

    public static func run(_ settings: WebSettings, full: Bool) -> [Check] {
        var checks: [Check] = []
        let fm = FileManager.default

        // 1. Control daemon
        let daemon = DaemonClient.send(DaemonRequest(cmd: "ping"), timeout: 2)
        let requiresDaemon = settings.dnsEnabled || settings.httpPort < 1024 || settings.httpsPort < 1024
        let daemonReachable = daemon?.ok == true
        let daemonProtocol = daemon?.protocolVersion ?? 1
        let daemonCompatible = daemonProtocol >= 2
        checks.append(Check(
            name: "daemon",
            ok: !requiresDaemon || (daemonReachable && daemonCompatible),
            detail: !requiresDaemon
                ? "not required for direct mode"
                : (!daemonReachable
                    ? "no response on \(WebRuntime.daemonSocket.path)"
                    : (daemonCompatible ? "reachable (protocol v\(daemonProtocol))" : "outdated protocol v\(daemonProtocol); v2 required")),
            hint: !requiresDaemon || (daemonReachable && daemonCompatible)
                ? nil
                : "update the privileged helper: \(DaemonClient.installCommand())"
        ))

        // 2. nginx + dnsmasq liveness
        let state = WebServer.status(settings)
        let nginxUp = state.nginxRunning
        checks.append(Check(
            name: "nginx",
            ok: nginxUp,
            detail: nginxUp ? "running, \(settings.loopback):\(settings.httpPort)/:\(settings.httpsPort)" : "not running",
            hint: nginxUp ? nil : "run: devboxctl serve start"
        ))
        let dnsUp = state.dnsmasqRunning
        checks.append(Check(
            name: "dnsmasq",
            ok: !settings.dnsEnabled || dnsUp,
            detail: dnsUp ? "running on :53" : (settings.dnsEnabled ? "not running" : "disabled"),
            hint: !settings.dnsEnabled || dnsUp ? nil : "run: devboxctl serve start"
        ))

        // 3. Ports actually accept connections
        if nginxUp {
            let needsHTTP = state.siteCount > 0 || !settings.proxies.isEmpty
            let needsHTTPS = needsHTTP && !settings.secured.isEmpty
            let httpOpen = !needsHTTP || tcpAccepting(host: settings.loopback, port: settings.httpPort)
            let httpsOpen = !needsHTTPS || tcpAccepting(host: settings.loopback, port: settings.httpsPort)
            checks.append(Check(
                name: "ports",
                ok: httpOpen && httpsOpen,
                detail: "HTTP \(needsHTTP ? (httpOpen ? "open" : "closed") : "not configured"), HTTPS \(needsHTTPS ? (httpsOpen ? "open" : "closed") : "not configured")",
                hint: httpOpen && httpsOpen ? nil : "config mismatch — run: devboxctl serve reload"
            ))
        }

        // 4. Resolver file + DNS answer
        let resolverPath = DNSConfig.resolverPath(tld: settings.tld)
        let resolverThere = fm.fileExists(atPath: resolverPath)
        if settings.dnsEnabled {
            checks.append(Check(
                name: "resolver",
                ok: resolverThere,
                detail: resolverThere ? resolverPath : "missing",
                hint: resolverThere ? nil : "written by the daemon at next `devboxctl serve start`"
            ))
            let probeHost = "doctor-probe.\(settings.tld)"
            let resolved = DNSConfig.resolves(host: probeHost)
            checks.append(Check(
                name: "dns",
                ok: resolved,
                detail: resolved ? "*.\(settings.tld) → \(settings.loopback)" : "\(probeHost) did not resolve",
                hint: resolved ? nil : "check \(resolverPath) and that dnsmasq is running"
            ))
        }

        // 5. PHP: default version live and socket accepting
        let php = PHPManager.installed()
        let defaultVersion = PHPManager.effectiveDefault(settings, available: php)
        if let defaultVersion, let entry = php.first(where: { $0.version == defaultVersion }) {
            let alive = state.phpRunning[entry.version] == true
            checks.append(Check(
                name: "php \(entry.version)",
                ok: alive,
                detail: alive ? "listening on \(entry.socketPath)" : "socket not accepting",
                hint: alive ? nil : "run: devboxctl php restart \(entry.version)"
            ))
        } else {
            checks.append(Check(
                name: "php",
                ok: false,
                detail: "no default PHP version",
                hint: "install one: devboxctl php install 8.5"
            ))
        }
        for (site, pinned) in settings.phpPins {
            guard let entry = php.first(where: { $0.version == pinned }) else {
                checks.append(Check(
                    name: "pin \(site)",
                    ok: false,
                    detail: "PHP \(pinned) is not installed",
                    hint: "run: devboxctl php install \(pinned) — or unpin \(site)"
                ))
                continue
            }
            if state.phpRunning[entry.version] != true {
                checks.append(Check(
                    name: "php \(entry.version)",
                    ok: false,
                    detail: "pinned by \(site) but not running",
                    hint: "run: devboxctl php restart \(entry.version)"
                ))
            }
        }

        // 6. TLS: CA present; full mode re-verifies the chain per secured site.
        checks.append(Check(
            name: "ca",
            ok: TLSManager.hasCA,
            detail: TLSManager.hasCA ? TLSManager.caSource : "no CA",
            hint: TLSManager.hasCA ? nil : "run: devboxctl migrate ca"
        ))
        if full {
            for site in settings.secured {
                let host = "\(site).\(settings.tld)"
                let cert = WebRuntime.certsDir.appendingPathComponent("\(host).crt").path
                guard fm.fileExists(atPath: cert) else {
                    checks.append(Check(name: "cert \(host)", ok: false,
                                        detail: "certificate missing",
                                        hint: "run: devboxctl site secure \(site)"))
                    continue
                }
                let trusted = TLSManager.isTrusted(cert)
                let expiry = TLSManager.expiry(cert) ?? "unknown expiry"
                checks.append(Check(
                    name: "cert \(host)",
                    ok: trusted,
                    detail: trusted ? "trusted by macOS, expires \(expiry)" : "not trusted, expires \(expiry)",
                    hint: trusted ? nil : TLSManager.trustCommand()
                ))
            }
        }

        // 7. Generated config passes nginx -t
        if let nginx = RuntimeBinaries.nginx() {
            let privilegedPorts = settings.httpPort < 1024 || settings.httpsPort < 1024
            if privilegedPorts && !nginxUp {
                checks.append(Check(
                    name: "nginx config",
                    ok: false,
                    detail: "not checked: stopped nginx needs the privileged helper to test :\(settings.httpPort)/:\(settings.httpsPort)",
                    hint: daemonCompatible && daemonReachable
                        ? "start nginx through DevBox, then run doctor again"
                        : "update the privileged helper: \(DaemonClient.installCommand())"
                ))
            } else {
                let test = Command.run(nginx, ["-t", "-c", WebRuntime.nginxConf.path], timeout: 20)
                let syntaxOk = test.ok || test.output.contains("syntax is ok")
                let bindDenied = test.output.localizedCaseInsensitiveContains("permission denied")
                checks.append(Check(
                    name: "nginx config",
                    ok: syntaxOk,
                    detail: syntaxOk
                        ? (bindDenied ? "syntax ok; privileged port bind was not checked" : "nginx -t passes")
                        : test.trimmed,
                    hint: syntaxOk ? nil : "config generation is broken — check ~/Sites names and paths"
                ))
            }
        }

        // 8. Sites: docroots that vanished still pointed at by confs.
        let sites = SiteManager.all(settings)
        let missing = sites.filter { !fm.fileExists(atPath: $0.docroot) }
        checks.append(Check(
            name: "sites",
            ok: missing.isEmpty,
            detail: missing.isEmpty
                ? "\(sites.count) site(s), every docroot present"
                : "\(sites.count) site(s), \(missing.count) docroot missing: " +
                  missing.prefix(3).map(\.name).joined(separator: ", "),
            hint: missing.isEmpty ? nil : "remove or re-create those folders, then: devboxctl serve reload"
        ))

        // 8b. Scheme mismatches between the site and the Laravel project.
        for site in sites { checks += schemeChecks(site) }

        // 9. Proxies: upstream port listening?
        for (name, port) in settings.proxies.sorted(by: { $0.key < $1.key }) {
            let upstream = tcpAccepting(host: "127.0.0.1", port: port)
            checks.append(Check(
                name: "proxy \(name)",
                ok: upstream,
                detail: upstream ? "127.0.0.1:\(port) accepting" : "127.0.0.1:\(port) not listening",
                hint: upstream ? nil : "start the dev server behind it (vite, next, …)"
            ))
        }

        return checks
    }

    /// Warns when `.env` APP_URL or Vite's `public/hot` disagree with the
    /// scheme DevBox serves the site on. Read-only; small files only.
    static func schemeChecks(_ site: Site) -> [Check] {
        var out: [Check] = []
        func small(_ path: String) -> String? {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  (attrs[.size] as? Int ?? 0) < 256_000 else { return nil }
            return try? String(contentsOfFile: path, encoding: .utf8)
        }
        if let env = small(site.path + "/.env"),
           let line = env.split(whereSeparator: \.isNewline)
               .first(where: { $0.hasPrefix("APP_URL=") }) {
            let value = line.dropFirst("APP_URL=".count)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"' \t"))
            let https = value.lowercased().hasPrefix("https://")
            let http = value.lowercased().hasPrefix("http://")
            if (https && !site.secured) || (http && site.secured) {
                out.append(Check(
                    name: "app_url \(site.name)",
                    ok: false,
                    detail: "APP_URL=\(value) but the site is served over \(site.secured ? "https" : "http")",
                    hint: site.secured
                        ? "set APP_URL=https://\(site.host) in .env"
                        : "set APP_URL=http://\(site.host), or run: devboxctl site secure \(site.name)"))
            }
        }
        if site.secured, let hot = small(site.docroot + "/hot"),
           hot.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("http://") {
            out.append(Check(
                name: "vite \(site.name)",
                ok: false,
                detail: "public/hot points at \(hot.trimmingCharacters(in: .whitespacesAndNewlines)) — browsers block it as mixed content",
                hint: "run `devboxctl site vite \(site.name)` and restart `npm run dev`"))
        }
        return out
    }

    /// Instant TCP probe with a bounded wait — no subprocess, no shell.
    static func tcpAccepting(host: String, port: Int, timeoutMs: Int32 = 700) -> Bool {
        guard (1...65535).contains(port), timeoutMs >= 0 else { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        // s_addr is network byte order; INADDR_LOOPBACK is host order.
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else { return false }

        // Non-blocking connect + poll: a closed port must not hang the doctor.
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connected == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let result = poll(&descriptor, 1, timeoutMs)
        guard result > 0 else { return false }
        var error: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0 && error == 0
    }
}
