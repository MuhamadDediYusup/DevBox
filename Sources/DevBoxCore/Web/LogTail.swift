import Darwin
import Foundation

// MARK: - Log reading
//
// `tail`-style access to DevBox's own logs (nginx, dnsmasq, php-fpm) without
// spawning `/usr/bin/tail`. Reading backwards in fixed chunks keeps the cost
// proportional to the requested line count, not the log size.

public enum LogTail {
    static let maxTailBytes = 1_048_576
    /// Last `lines` lines of a file, or nil when the file cannot be read.
    public static func tail(path: String, lines: Int) -> String? {
        guard lines > 0 else { return nil }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attributes[.size] as? Int, size > 0,
              let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }

        let chunkSize = 8192
        var chunks: [Data] = []
        var captured = 0
        var position = size
        var newlines = 0
        while position > 0 && newlines <= lines && captured < maxTailBytes {
            let length = min(chunkSize, position, maxTailBytes - captured)
            position -= length
            do {
                try handle.seek(toOffset: UInt64(position))
                guard let chunk = try handle.read(upToCount: length), !chunk.isEmpty else { break }
                chunks.append(chunk)
                captured += chunk.count
                newlines += chunk.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
            } catch { return nil }
        }

        var collected = Data(capacity: captured)
        for chunk in chunks.reversed() { collected.append(chunk) }

        var parts = String(decoding: collected, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        if parts.last?.isEmpty == true { parts.removeLast() }
        if parts.count > lines { parts = Array(parts.suffix(lines)) }
        return parts.joined(separator: "\n")
    }

    /// Print the tail, then keep printing appended output until the process is
    /// interrupted — `tail -f` semantics for `devboxctl serve logs --follow`.
    public static func follow(path: String, lines: Int) -> Never {
        if let head = tail(path: path, lines: lines) {
            print(head)
        }
        guard var handle = FileHandle(forReadingAtPath: path) else {
            exit(1)
        }
        do {
            try handle.seekToEnd()
            while true {
                let data = try handle.read(upToCount: 65_536) ?? Data()
                if !data.isEmpty {
                    print(String(decoding: data, as: UTF8.self), terminator: "")
                    fflush(stdout)
                    continue
                }
                usleep(500_000)
                // Logs are rotated by rename (user logs) or copy-truncate
                // (root logs); without this the follower stalls forever.
                switch followAction(handle: handle, path: path) {
                case .keep: break
                case .rewind: try handle.seek(toOffset: 0)
                case .reopen:
                    if let fresh = FileHandle(forReadingAtPath: path) {
                        try? handle.close()
                        handle = fresh
                    }
                }
            }
        } catch {
            fputs("DevBox: couldn't follow log: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    public enum FollowAction: Equatable { case keep, rewind, reopen }

    /// What a follower at EOF must do: reopen when `path` now names another
    /// file (rename rotation), rewind when the open file shrank below the
    /// read offset (truncation), otherwise keep waiting.
    public static func followAction(handle: FileHandle, path: String) -> FollowAction {
        var open = stat(), named = stat()
        guard fstat(handle.fileDescriptor, &open) == 0 else { return .keep }
        if stat(path, &named) == 0,
           named.st_ino != open.st_ino || named.st_dev != open.st_dev {
            return .reopen
        }
        let offset = (try? handle.offset()) ?? 0
        return UInt64(max(0, open.st_size)) < offset ? .rewind : .keep
    }
}
