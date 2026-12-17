import Darwin
import Foundation

/// Shared Unix socket transport. Every operation uses the same absolute,
/// monotonic deadline; a peer sending occasional bytes cannot reset the timeout.
public enum SocketIO {
    public static func unixAddress(path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, !bytes.contains(0),
              bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: bytes.count + 1) { destination in
                for (index, byte) in bytes.enumerated() { destination[index] = CChar(bitPattern: byte) }
                destination[bytes.count] = 0
            }
        }
        return address
    }

    static func deadline(timeout: TimeInterval) -> TimeInterval? {
        guard timeout.isFinite, timeout > 0 else { return nil }
        return ProcessInfo.processInfo.systemUptime + min(timeout, 3600)
    }

    static func connectUnix(path: String, deadline: TimeInterval) -> Int32 {
        guard var address = unixAddress(path: path) else { errno = EINVAL; return -1 }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            let code = errno
            close(fd)
            errno = code
            return -1
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result == 0 { return fd }
        if errno == EINPROGRESS, wait(fd, event: Int16(POLLOUT), deadline: deadline) {
            var code: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            if getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &length) == 0, code == 0 { return fd }
            close(fd)
            errno = code == 0 ? ECONNREFUSED : code
            return -1
        }
        let code = errno
        close(fd)
        errno = code
        return -1
    }

    static func wait(_ fd: Int32, event: Int16, deadline: TimeInterval) -> Bool {
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { errno = ETIMEDOUT; return false }
            var descriptor = pollfd(fd: fd, events: event, revents: 0)
            let milliseconds = Int32(min(ceil(remaining * 1000), Double(Int32.max)))
            let result = poll(&descriptor, 1, milliseconds)
            if result < 0 && errno == EINTR { continue }
            if result == 0 { errno = ETIMEDOUT; return false }
            guard result > 0, descriptor.revents & Int16(POLLNVAL) == 0 else { return false }
            return descriptor.revents & (event | Int16(POLLERR | POLLHUP)) != 0
        }
    }

    static func writeAll(_ data: Data, to fd: Int32, deadline: TimeInterval) -> Bool {
        data.withUnsafeBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return true }
            var offset = 0
            while offset < buffer.count {
                guard wait(fd, event: Int16(POLLOUT), deadline: deadline) else { return false }
                let count = Darwin.write(fd, base.advanced(by: offset), buffer.count - offset)
                if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }

    static func readChunk(from fd: Int32, deadline: TimeInterval) -> Data? {
        var bytes = [UInt8](repeating: 0, count: 8192)
        while true {
            guard wait(fd, event: Int16(POLLIN), deadline: deadline) else { return nil }
            let count = Darwin.read(fd, &bytes, bytes.count)
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count >= 0 else { return nil }
            return Data(bytes.prefix(count))
        }
    }
}
