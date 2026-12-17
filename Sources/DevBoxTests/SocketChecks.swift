import Darwin
import Foundation
@testable import DevBoxCore

func runSocketChecks(_ check: (Bool, String) -> Void) {
    let root = URL(fileURLWithPath: "/tmp/devbox-sockets-\(UUID().uuidString.prefix(8))")
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    func probe(_ name: String, server: @escaping (Int32, TimeInterval) -> Void,
               client: (String) -> Void) {
        let path = root.appendingPathComponent(name + ".sock").path
        guard var address = SocketIO.unixAddress(path: path) else { check(false, "socket address \(name)"); return }
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { check(false, "create socket \(name)"); return }
        defer { close(listener); unlink(path) }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(listener, 4) == 0 else { check(false, "bind socket \(name)"); return }
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { done.signal() }
            let deadline = SocketIO.deadline(timeout: 4)!
            guard SocketIO.wait(listener, event: Int16(POLLIN), deadline: deadline) else { return }
            let peer = accept(listener, nil, nil)
            guard peer >= 0 else { return }
            defer { close(peer) }
            var noSigPipe: Int32 = 1
            _ = setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(peer, F_SETFL, fcntl(peer, F_GETFL, 0) | O_NONBLOCK)
            server(peer, deadline)
        }
        client(path)
        check(done.wait(timeout: .now() + 5) == .success, "socket fixture completes: \(name)")
    }

    let pong = FastCGIStatus.record(type: 6, content: Data("Content-Type: text/plain\r\n\r\npong".utf8))
        + FastCGIStatus.record(type: 3, content: Data())
        + FastCGIStatus.record(type: 2, content: Data(repeating: 0, count: 8))
    probe("dév-服务", server: { peer, deadline in
        _ = SocketIO.readChunk(from: peer, deadline: deadline)
        for byte in pong {
            _ = SocketIO.writeAll(Data([byte]), to: peer, deadline: deadline)
        }
    }, client: { path in
        check(FastCGIStatus.ping(socketPath: path, timeout: 0.5), "UTF-8 socket accepts a fragmented FastCGI response without crashing")
    })
    probe("accepté", server: { _, _ in }, client: { path in
        check(PHPManager.socketAccepting(path), "PHP socket probe supports Unicode paths")
    })
    probe("fractional-timeout", server: { peer, deadline in
        _ = SocketIO.readChunk(from: peer, deadline: deadline)
        usleep(250_000)
    }, client: { path in
        let start = ProcessInfo.processInfo.systemUptime
        check(FastCGIStatus.request(socketPath: path, path: "/ping", queryString: nil,
                                   timeout: 0.05, debug: false) == nil, "unresponsive FastCGI returns failure")
        check(ProcessInfo.processInfo.systemUptime - start < 0.20, "fractional timeout is enforced instead of becoming unlimited")
    })
    probe("trickle-timeout", server: { peer, deadline in
        _ = SocketIO.readChunk(from: peer, deadline: deadline)
        for byte in pong {
            if !SocketIO.writeAll(Data([byte]), to: peer, deadline: deadline) { break }
            usleep(25_000)
        }
    }, client: { path in
        let start = ProcessInfo.processInfo.systemUptime
        check(FastCGIStatus.request(socketPath: path, path: "/ping", queryString: nil,
                                   timeout: 0.1, debug: false) == nil, "trickling peer cannot keep FastCGI alive indefinitely")
        check(ProcessInfo.processInfo.systemUptime - start < 0.3, "FastCGI deadline bounds the whole response")
    })
    probe("disconnect", server: { peer, _ in
        _ = shutdown(peer, SHUT_RDWR)
    }, client: { path in
        check(!FastCGIStatus.ping(socketPath: path, timeout: 0.2), "disconnected peer cannot kill the caller with SIGPIPE")
    })
    probe("oversized", server: { peer, deadline in
        _ = SocketIO.readChunk(from: peer, deadline: deadline)
        let frame = FastCGIStatus.record(type: 6, content: Data(repeating: 65, count: 60_000))
        for _ in 0..<20 {
            if !SocketIO.writeAll(frame, to: peer, deadline: deadline) { break }
        }
    }, client: { path in
        check(FastCGIStatus.request(socketPath: path, path: "/status", queryString: "json",
                                   timeout: 0.5, debug: false) == nil, "oversized FastCGI output is rejected before retaining an unbounded response")
    })
    probe("wrong-request", server: { peer, deadline in
        _ = SocketIO.readChunk(from: peer, deadline: deadline)
        var response = pong
        response[3] = 2
        _ = SocketIO.writeAll(response, to: peer, deadline: deadline)
    }, client: { path in
        check(!FastCGIStatus.ping(socketPath: path, timeout: 0.2), "FastCGI rejects a response for another request id")
    })
    let end = FastCGIStatus.record(type: 2, content: Data(repeating: 0, count: 8))
    check(!FastCGIStatus.endRequestSeen(in: Data(end.prefix(8))), "FastCGI requires the END_REQUEST body")
    check(FastCGIStatus.endRequestSeen(in: end), "complete FastCGI END_REQUEST recognized")
    check(FastCGIStatus.int(Double.infinity) == 0, "infinite metrics cannot overflow Int")
    check(FastCGIStatus.int(Double.greatestFiniteMagnitude) == 0, "out-of-range metrics cannot overflow Int")
    check(SocketIO.unixAddress(path: "/tmp/a\0b") == nil, "embedded NUL cannot alias another socket path")
    check(SocketIO.unixAddress(path: String(repeating: "a", count: 200)) == nil, "overlong Unix socket path fails safely")
    check(SocketIO.deadline(timeout: .nan) == nil, "NaN timeout fails safely")
    check(!Doctor.tcpAccepting(host: "127.0.0.1", port: -1), "negative port cannot trap the health checker")
    check(!Doctor.tcpAccepting(host: "127.0.0.1", port: 65536), "oversized port cannot trap the health checker")
    let directSettings = WebSettings(httpPort: 18080, httpsPort: 18443, dnsEnabled: false)
    let health = Doctor.run(directSettings, full: false)
    check(health.first { $0.name == "dnsmasq" }?.ok == true, "health check respects disabled DNS")
    check(!health.contains { $0.name == "resolver" || $0.name == "dns" }, "disabled DNS does not perform resolver or network checks")
    check(health.first { $0.name == "daemon" }?.ok == true, "direct mode does not require a privileged helper")

    let line = root.appendingPathComponent("huge-line.log")
    let content = Data(repeating: 65, count: 2_097_152)
    try! content.write(to: line)
    let tail = LogTail.tail(path: line.path, lines: 10)
    check(tail?.utf8.count == LogTail.maxTailBytes, "newline-free log tail memory stays bounded to 1 MiB")

    let processLog = root.appendingPathComponent("daemon.log")
    try! Data("previous start\n".utf8).write(to: processLog)
    let spawned = Command.spawnDetached("/usr/bin/printf", ["new start\n"], logURL: processLog)
    check(spawned.ok, "detached child starts with append-only logging")
    let deadline = ProcessInfo.processInfo.systemUptime + 2
    var logText = ""
    repeat {
        logText = (try? String(contentsOf: processLog)) ?? ""
        if logText.contains("new start") { break }
        usleep(10_000)
    } while ProcessInfo.processInfo.systemUptime < deadline
    check(logText == "previous start\nnew start\n", "restarting a detached service preserves previous log entries")
}
