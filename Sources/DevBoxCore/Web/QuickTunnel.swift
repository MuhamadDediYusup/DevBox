import Foundation

public enum QuickTunnel {
    public struct Target: Equatable, Identifiable {
        public let name: String
        public let host: String
        public let secured: Bool
        public let proxyPort: Int?

        public var id: String { proxyPort == nil ? "site:\(name)" : "proxy:\(name)" }
        public var title: String { proxyPort.map { "\(name) (proxy :\($0))" } ?? name }

        public init(site: Site) {
            name = site.name
            host = site.host
            secured = site.secured
            proxyPort = nil
        }

        public init(proxyName: String, port: Int, settings: WebSettings) {
            name = proxyName
            host = "\(proxyName).\(settings.tld)"
            secured = settings.secured.contains(proxyName)
            proxyPort = port
        }
    }

    public static func targets(sites: [Site], settings: WebSettings) -> [Target] {
        let siteNames = Set(sites.map(\.name))
        let proxies = settings.proxies.compactMap { name, port -> Target? in
            guard !siteNames.contains(name), SiteManager.isServeableName(name),
                  (1...65535).contains(port) else { return nil }
            return Target(proxyName: name, port: port, settings: settings)
        }
        return (sites.map(Target.init(site:)) + proxies).sorted {
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    public static func publicURL(in output: String) -> String? {
        let pattern = #"https://[a-z0-9-]+\.trycloudflare\.com(?![a-zA-Z0-9.-])"#
        guard let range = output.range(of: pattern, options: .regularExpression) else { return nil }
        return String(output[range])
    }

    public static func isPublicResponseReady(statusCode: Int?) -> Bool {
        guard let statusCode, (200...599).contains(statusCode) else { return false }
        return ![502, 503, 504, 530].contains(statusCode)
    }

    public static func arguments(site: Site, settings: WebSettings, caCertificate: String? = nil) -> [String] {
        arguments(target: Target(site: site), settings: settings, caCertificate: caCertificate)
    }

    public static func arguments(target: Target, settings: WebSettings,
                                 caCertificate: String? = nil) -> [String] {
        let scheme = target.secured ? "https" : "http"
        let port = target.secured ? settings.httpsPort : settings.httpPort
        var arguments = [
            "tunnel", "--url", "\(scheme)://\(settings.loopback):\(port)",
            "--http-host-header", target.host,
        ]
        if target.secured {
            arguments += ["--origin-server-name", target.host]
            if let ca = caCertificate ?? TLSManager.ownCACert ?? TLSManager.herdCACert {
                arguments += ["--origin-ca-pool", ca]
            }
        }
        return arguments
    }

    public static func latestError(in output: String) -> String? {
        let withoutANSI = output.replacingOccurrences(
            of: #"\u{001B}\[[0-?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
        let lines = withoutANSI.split(whereSeparator: \.isNewline).map(String.init)
        guard let line = lines.reversed().first(where: {
            $0.range(of: #"\b(?:ERR|ERROR)\b"#, options: [.caseInsensitive, .regularExpression]) != nil
        }) else { return nil }
        let words = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
        let withoutTimestamp = words.count > 1
            && ["ERR", "ERROR"].contains(words[1].uppercased())
            ? String(line.dropFirst(words[0].count + 1))
            : line
        let redacted = withoutTimestamp.replacingOccurrences(
            of: #"https://[a-z0-9-]+\.trycloudflare\.com"#,
            with: "<temporary public URL>", options: .regularExpression)
        let compact = redacted.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return compact.isEmpty ? nil : String(compact.prefix(220))
    }

    public static func failureSummary(exitCode: Int32, output: String) -> String {
        if output.range(of: #"status\s+429\b"#,
                        options: [.caseInsensitive, .regularExpression]) != nil {
            return "Cloudflare refused the Quick Tunnel (HTTP 429 Too Many Requests). Wait before retrying; Quick Tunnels can be rate-limited."
        }
        if let detail = latestError(in: output) {
            return "Tunnel stopped (exit \(exitCode)): \(detail)"
        }
        let withoutANSI = output.replacingOccurrences(
            of: #"\u{001B}\[[0-?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
        guard let detail = withoutANSI.split(whereSeparator: \.isNewline).last else {
            return "Tunnel stopped (exit \(exitCode)). No error detail from cloudflared was captured."
        }
        let compact = detail.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let summary = String(compact.prefix(220))
        return "Tunnel stopped (exit \(exitCode)): \(summary)"
    }
}
