import Darwin
import Foundation

// MARK: - Minimal FastCGI client
//
// Enough of the FastCGI wire protocol to read php-fpm's own status endpoint
// over the pool socket: one BEGIN_REQUEST, the PARAMS naming /status?json, an
// empty STDIN, then STDOUT records until END_REQUEST. A query costs ~1 ms —
// real telemetry (listen queue, active workers, slow requests) without
// spawning PHP or scraping logs, which Herd never exposes from the CLI.

public enum FastCGIStatus {
    public struct Metrics {
        public let pool: String
        public let processManager: String
        public let idleProcesses: Int
        public let activeProcesses: Int
        public let totalProcesses: Int
        public let maxChildrenReached: Bool
        public let listenQueue: Int
        public let listenQueueMax: Int
        public let acceptedConnections: Int
        public let slowRequests: Int

        public var listenQueueFull: Bool { listenQueueMax > 0 && listenQueue >= listenQueueMax }
    }

    private static let version: UInt8 = 1
    private static let requestId: UInt16 = 1
    private static let typeBeginRequest: UInt8 = 1
    private static let typeEndRequest: UInt8 = 2
    private static let typeParams: UInt8 = 4
    private static let typeStdin: UInt8 = 5
    private static let typeStdout: UInt8 = 6
    private static let roleResponder: UInt16 = 1

    // MARK: Wire format

    /// Record header: version, type, request id (BE16), content length (BE16),
    /// padding length, reserved.
    static func record(type: UInt8, content: Data) -> Data {
        var header = Data(capacity: 8 + content.count)
        header.append(version)
        header.append(type)
        header.append(contentsOf: bigEndian(requestId))
        header.append(contentsOf: bigEndian(UInt16(content.count)))
        header.append(0)
        header.append(0)
        header.append(content)
        return header
    }

    static func bigEndian(_ value: UInt16) -> [UInt8] {
        [UInt8(value >> 8), UInt8(value & 0xff)]
    }

    /// Name-value pair encoding: lengths below 128 are one byte, anything
    /// larger uses the 4-byte form with the high bit set.
    static func nameValue(_ name: String, _ value: String) -> Data {
        var data = Data()
        data.append(contentsOf: lengthBytes(name.utf8.count))
        data.append(contentsOf: lengthBytes(value.utf8.count))
        data.append(contentsOf: name.utf8)
        data.append(contentsOf: value.utf8)
        return data
    }

    static func lengthBytes(_ length: Int) -> [UInt8] {
        if length < 128 { return [UInt8(length)] }
        let value = UInt32(length)
        return [
            UInt8((value >> 24) & 0x7f) | 0x80, // high bit marks the 4-byte form
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8(value & 0xff),
        ]
    }

    static func beginRequestBody() -> Data {
        var body = Data()
        body.append(contentsOf: bigEndian(roleResponder))
        body.append(0) // no persistent flag: one request per query
        body.append(contentsOf: [0, 0, 0, 0, 0])
        return body
    }

    // MARK: Query

    /// Asks the pool for its status JSON. Returns nil on any transport or
    /// parse failure — callers show a message instead of a row.
    ///
    /// Two attempts: a connection that closes right before ours (liveness
    /// probes, keep-alive churn) can leave the next one unanswered for a beat,
    /// and a short retry absorbs that without turning the caller into a poller.
    public static func query(socketPath: String, timeout: TimeInterval = 3) -> Metrics? {
        let debug = ProcessInfo.processInfo.environment["DEVBOX_FCGI_DEBUG"] == "1"
        for attempt in 0..<2 {
            if attempt > 0 { usleep(150_000) }
            guard let body = request(socketPath: socketPath, path: "/status",
                                     queryString: "json", timeout: timeout, debug: debug) else {
                continue
            }
            if let metrics = parse(body) { return metrics }
        }
        return nil
    }

    /// Liveness check that is a real request: a live pool answers `pong`, a
    /// stale socket file gets no answer. Unlike a bare connect+close this
    /// leaves the pool's accept queue clean for the next client. Single
    /// attempt — a dead pool stays dead, so retries only burn time here.
    public static func ping(socketPath: String, timeout: TimeInterval = 2) -> Bool {
        guard FileManager.default.fileExists(atPath: socketPath) else { return false }
        guard let body = request(socketPath: socketPath, path: "/ping",
                                 queryString: nil, timeout: timeout, debug: false) else {
            return false
        }
        return String(decoding: body, as: UTF8.self).lowercased().contains("pong")
    }

    /// One FastCGI request/response cycle over the pool socket, returning the
    /// body that follows the CGI-style header block (or nil on failure).
    static func request(socketPath: String, path: String, queryString: String?,
                        timeout: TimeInterval, debug: Bool) -> Data? {
        guard let deadline = SocketIO.deadline(timeout: timeout) else { return nil }
        let fd = SocketIO.connectUnix(path: socketPath, deadline: deadline)
        guard fd >= 0 else {
            if debug {
                let code = errno
                let text = "connect to \(socketPath) failed: errno=\(code) (\(String(cString: strerror(code))))\n"
                try? FileHandle.standardError.write(contentsOf: Data(text.utf8))
            }
            return nil
        }
        defer { close(fd) }

        var payload = Data()
        payload.append(record(type: typeBeginRequest, content: beginRequestBody()))

        var params = Data()
        params.append(nameValue("SCRIPT_NAME", path))
        if let queryString {
            params.append(nameValue("QUERY_STRING", queryString))
        }
        params.append(nameValue("REQUEST_METHOD", "GET"))
        params.append(nameValue("REQUEST_URI", path))
        // Without SCRIPT_FILENAME the pool treats the request as a missing PHP
        // script and answers 404 before the status handler ever runs.
        params.append(nameValue("SCRIPT_FILENAME", ""))
        payload.append(record(type: typeParams, content: params))
        payload.append(record(type: typeParams, content: Data())) // end of params
        payload.append(record(type: typeStdin, content: Data())) // empty body

        if debug {
            let hex = payload.map { String(format: "%02x", $0) }.joined()
            try? FileHandle.standardError.write(contentsOf: Data("wire (\(payload.count) bytes): \(hex)\n".utf8))
        }

        guard SocketIO.writeAll(payload, to: fd, deadline: deadline) else { return nil }

        var raw = Data()
        var offset = 0
        var complete = false
        while !complete {
            guard let chunk = SocketIO.readChunk(from: fd, deadline: deadline), !chunk.isEmpty else { return nil }
            guard raw.count + chunk.count <= 1_048_576 else { return nil }
            raw.append(chunk)
            // Visit each complete record once, including fragmented headers.
            while offset + 8 <= raw.count {
                guard raw[offset] == version,
                      Int(raw[offset + 2]) << 8 | Int(raw[offset + 3]) == Int(requestId) else { return nil }
                let length = Int(raw[offset + 4]) << 8 | Int(raw[offset + 5])
                let end = offset + 8 + length + Int(raw[offset + 6])
                guard end <= raw.count else { break }
                if raw[offset + 1] == typeEndRequest {
                    guard length >= 8, raw[offset + 8..<offset + 12].allSatisfy({ $0 == 0 }),
                          raw[offset + 12] == 0 else { return nil }
                    complete = true
                    break
                }
                offset = end
            }
        }

        // STDOUT carries CGI-style headers ("Content-Type: …\r\n\r\n") before the
        // payload; everything after the first blank line is the body.
        var body = stdoutContent(in: raw)
        if debug {
            let text = "received \(body.count) bytes: \(String(decoding: body.prefix(300), as: UTF8.self))\n"
            try? FileHandle.standardError.write(contentsOf: Data(text.utf8))
        }
        if let headerEnd = body.range(of: Data("\r\n\r\n".utf8)) {
            body = body.suffix(from: headerEnd.upperBound)
        }
        return body
    }

    /// True once the buffer holds an END_REQUEST record (8-byte aligned stream).
    static func endRequestSeen(in raw: Data) -> Bool {
        var offset = 0
        while offset + 8 <= raw.count {
            let type = raw[offset + 1]
            let contentLength = Int(raw[offset + 4]) << 8 | Int(raw[offset + 5])
            let paddingLength = Int(raw[offset + 6])
            let end = offset + 8 + contentLength + paddingLength
            guard end <= raw.count else { return false }
            if type == typeEndRequest { return contentLength >= 8 }
            offset = end
        }
        return false
    }

    /// Concatenated STDOUT payload from a captured FastCGI byte stream.
    static func stdoutContent(in raw: Data) -> Data {
        var body = Data()
        var offset = 0
        while offset + 8 <= raw.count {
            let type = raw[offset + 1]
            let contentLength = Int(raw[offset + 4]) << 8 | Int(raw[offset + 5])
            let paddingLength = Int(raw[offset + 6])
            let start = offset + 8
            let end = min(start + contentLength, raw.count)
            if type == typeStdout {
                body.append(contentsOf: raw[start..<end])
            }
            if type == typeEndRequest { break }
            offset = start + contentLength + paddingLength
        }
        return body
    }

    /// Last errno captured by `connectUnixSocket` — surfaced when debugging.
    private static let errorLock = NSLock()
    private static var connectError: Int32 = 0
    public static var lastConnectErrno: Int32 {
        errorLock.lock()
        defer { errorLock.unlock() }
        return connectError
    }

    static func connectUnixSocket(path: String) -> Int32 {
        guard let deadline = SocketIO.deadline(timeout: 0.2) else { return -1 }
        let fd = SocketIO.connectUnix(path: path, deadline: deadline)
        let code = fd < 0 ? errno : 0
        errorLock.lock()
        connectError = code
        errorLock.unlock()
        return fd
    }

    // MARK: Parsing

    static func parse(_ body: Data) -> Metrics? {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return nil
        }
        return Metrics(
            pool: json["pool"] as? String ?? "-",
            processManager: json["process manager"] as? String ?? "-",
            idleProcesses: int(json["idle processes"]),
            activeProcesses: int(json["active processes"]),
            totalProcesses: int(json["total processes"]),
            maxChildrenReached: int(json["max children reached"]) > 0,
            listenQueue: int(json["listen queue"]),
            listenQueueMax: int(json["listen queue len"]),
            acceptedConnections: int(json["accepted conn"]),
            slowRequests: int(json["slow requests"])
        )
    }

    /// fpm mixes Int, Double and string values in the status JSON.
    static func int(_ value: Any?) -> Int {
        if let value = value as? Int { return value }
        if let value = value as? Double { return Int(exactly: value.rounded(.towardZero)) ?? 0 }
        if let value = value as? String, let parsed = Int(value) { return parsed }
        return 0
    }
}
