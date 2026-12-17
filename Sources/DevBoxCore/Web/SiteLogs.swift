import Darwin
import Foundation

public struct SiteLogSource: Equatable {
    public let title: String
    public let path: String
    public let shared: Bool
}

public enum SiteLogContent: Equatable {
    case content(String), missing, empty, unreadable
}

public enum SiteLogs {
    public static func sources(site: Site) -> [SiteLogSource] {
        let logs = URL(fileURLWithPath: site.path, isDirectory: true)
            .appendingPathComponent("storage/logs", isDirectory: true)
        if site.framework.isNode {
            return [SiteLogSource(title: "Node.js", path: WebRuntime.logDir
                .appendingPathComponent("node-\(site.name).log").path, shared: false)]
        }
        var sources = [SiteLogSource(title: "Laravel", path: logs.appendingPathComponent("laravel.log").path,
                                     shared: false)]
        let daily = (try? FileManager.default.contentsOfDirectory(atPath: logs.path)) ?? []
        for name in daily.filter({
            $0.range(of: #"^laravel-\d{4}-\d{2}-\d{2}\.log$"#, options: .regularExpression) != nil
        }).sorted(by: >).prefix(90) {
            sources.append(SiteLogSource(title: name, path: logs.appendingPathComponent(name).path, shared: false))
        }
        sources.append(SiteLogSource(title: "nginx (helper)", path: RootRuntime.nginxErrorLog.path, shared: true))
        sources.append(SiteLogSource(title: "nginx (direct)",
                                     path: WebRuntime.logDir.appendingPathComponent("nginx-error.log").path,
                                     shared: true))
        if site.phpVersion.range(of: #"^\d+\.\d+$"#, options: .regularExpression) != nil {
            sources.append(SiteLogSource(title: "PHP \(site.phpVersion)",
                path: WebRuntime.logDir.appendingPathComponent("php-fpm-\(site.phpVersion).log").path, shared: true))
        }
        return sources
    }

    public static func read(path: String, matching: String = "") -> SiteLogContent {
        let fd = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { return errno == ENOENT ? .missing : .unreadable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return .unreadable }
        guard info.st_size > 0 else { return .empty }
        let length = min(Int64(1_048_576), info.st_size)
        do {
            try handle.seek(toOffset: UInt64(info.st_size - length))
            var data = Data()
            while data.count < Int(length) {
                let chunk = try handle.read(upToCount: min(65_536, Int(length) - data.count)) ?? Data()
                if chunk.isEmpty { break }
                data.append(chunk)
            }
            var lines = String(decoding: data, as: UTF8.self)
                .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if lines.last?.isEmpty == true { lines.removeLast() }
            if info.st_size > length, lines.count > 1 { lines.removeFirst() }
            if lines.count > 500 { lines = Array(lines.suffix(500)) }
            if !matching.isEmpty { lines = lines.filter { $0.localizedCaseInsensitiveContains(matching) } }
            return .content(lines.joined(separator: "\n"))
        } catch {
            return .unreadable
        }
    }
}
