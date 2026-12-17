import Darwin
import Foundation

// MARK: - Process execution

public struct CommandResult {
    public let exitCode: Int32
    public let output: String

    public init(exitCode: Int32, output: String) {
        self.exitCode = exitCode
        self.output = output
    }

    public var ok: Bool { exitCode == 0 }
    public var trimmed: String { output.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Runs binaries directly (no shell) with a hard timeout.
///
/// `posix_spawn` instead of Foundation's `Process`: launching `/bin/ps` through
/// `Process` plus `Pipe` costs ~104 ms, while the same spawn through
/// `posix_spawn` takes ~36 ms. Every other command saves the same fixed
/// overhead. Output is read on the calling thread with `O_NONBLOCK` + `poll`,
/// so a timed-out command cannot leak a reader thread or an open descriptor.
public enum Command {
    private static let maxCapturedOutputBytes = 4 * 1024 * 1024

    /// Detached daemons we must never `waitpid` for; reaped opportunistically.
    private static var detached: [pid_t] = []
    private static let detachedLock = NSLock()

    @discardableResult
    public static func run(_ executable: String, _ arguments: [String] = [],
                           timeout: TimeInterval = 30) -> CommandResult {
        let pid: pid_t
        let fd: Int32
        switch spawn(executable, arguments, outputToFile: nil) {
        case .failure(let message):
            return CommandResult(exitCode: -1, output: message)
        case .value(let childPID, let childFD):
            (pid, fd) = (childPID, childFD)
        }

        let deadline = Date().addingTimeInterval(timeout)
        return collect(pid: pid, fd: fd, deadline: deadline, timeout: timeout)
    }

    static func runWithInput(_ executable: String, _ arguments: [String],
                             input: Data, timeout: TimeInterval = 30) -> CommandResult {
        guard input.count <= 8192 else {
            return CommandResult(exitCode: -1, output: "input is too large")
        }
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else {
            return CommandResult(exitCode: -1, output: "couldn't open private input")
        }
        var noSigPipe: Int32 = 1
        guard setsockopt(sockets[0], SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
                         socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            close(sockets[0]); close(sockets[1])
            return CommandResult(exitCode: -1, output: "couldn't protect private input")
        }
        for fd in sockets { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        _ = fcntl(sockets[0], F_SETFL, O_NONBLOCK)

        let environmentValues: [String] = [
            "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG=en_US.UTF-8",
            "PGCONNECT_TIMEOUT=5",
            "PGPASSFILE=/dev/null",
            "PGCLIENTENCODING=UTF8",
            "MYSQL_HISTFILE=/dev/null",
        ]
        let environment: [UnsafeMutablePointer<CChar>?] = environmentValues.map { value in
            value.withCString { strdup($0) }
        } + [nil]
        defer { environment.forEach { if let pointer = $0 { free(pointer) } } }
        let pid: pid_t
        let outputFD: Int32
        switch spawn(executable, arguments, outputToFile: nil, environment: environment,
                     inputFD: sockets[1], detachedSession: true) {
        case .failure(let message):
            close(sockets[0]); close(sockets[1])
            return CommandResult(exitCode: -1, output: message)
        case .value(let childPID, let childFD):
            (pid, outputFD) = (childPID, childFD)
        }
        close(sockets[1])
        let deadline = Date().addingTimeInterval(timeout)
        input.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count && Date() < deadline {
                let written = Darwin.write(sockets[0], base.advanced(by: offset), bytes.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                    var descriptor = pollfd(fd: sockets[0], events: Int16(POLLOUT), revents: 0)
                    _ = poll(&descriptor, 1, 50)
                } else { break }
            }
        }
        _ = shutdown(sockets[0], SHUT_WR)
        close(sockets[0])
        return collect(pid: pid, fd: outputFD, deadline: deadline, timeout: timeout)
    }

    private static func collect(pid: pid_t, fd: Int32, deadline: Date,
                                timeout: TimeInterval) -> CommandResult {
        let (output, outputTimedOut, outputTruncated) = readOutput(fd, pid: pid, deadline: deadline)
        let (status, timedOut) = waitExit(pid, deadline: deadline, alreadyTimedOut: outputTimedOut)

        var text = String(decoding: output, as: UTF8.self)
        if outputTruncated {
            if !text.isEmpty { text += "\n" }
            text += "[command output truncated after \(maxCapturedOutputBytes) bytes]"
        }
        if timedOut {
            if !text.isEmpty { text += "\n" }
            text += "timed out after \(Int(timeout))s"
            return CommandResult(exitCode: -2, output: text)
        }
        return CommandResult(exitCode: status, output: text)
    }

    /// Starts a long-running daemon without waiting for it. Used for engines whose
    /// binary has no `--daemonize` flag (MariaDB). The caller verifies liveness.
    /// `environment` adds or overrides variables for the child (php-fpm gets
    /// its `PHPRC` this way) without touching this process's own environment.
    @discardableResult
    public static func spawnDetached(_ executable: String, _ arguments: [String],
                                     logURL: URL,
                                     environment: [String: String] = [:]) -> CommandResult {
        let descriptor = Darwin.open(logURL.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else {
            return CommandResult(exitCode: -1, output: "can't open \(logURL.path): \(String(cString: strerror(errno)))")
        }
        let log = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        // Keep the log out of any other child we spawn while it is open.
        _ = fcntl(log.fileDescriptor, F_SETFD, FD_CLOEXEC)

        let childEnvironment = childEnvironment(with: environment)
        // The environment array is ours (every entry strdup'ed), so free it
        // once posix_spawn has consumed it.
        defer { childEnvironment.forEach { if let pointer = $0 { free(pointer) } } }
        switch spawn(executable, arguments, outputToFile: log.fileDescriptor, environment: childEnvironment) {
        case .failure(let message):
            try? log.close()
            return CommandResult(exitCode: -1, output: message)
        case .value(let childPID, _):
            try? log.close()
            reapDetached()
            detachedLock.lock()
            detached.append(childPID)
            detachedLock.unlock()
            return CommandResult(exitCode: 0, output: "")
        }
    }

    /// A fresh `char**` = current environment + overrides. Every entry is
    /// `strdup`ed so the caller owns the whole array and frees it after spawn.
    static func childEnvironment(with overrides: [String: String]) -> [UnsafeMutablePointer<CChar>?] {
        var entries: [UnsafeMutablePointer<CChar>?] = []
        // Snapshot through Foundation instead of walking `environ` unlocked
        // (another thread's setenv could reallocate it mid-walk).
        let snapshot = ProcessInfo.processInfo.environment
        for key in snapshot.keys.sorted() {
            entries.append(strdup("\(key)=\(snapshot[key] ?? "")"))
        }
        for (key, value) in overrides {
            let replacement = "\(key)=\(value)"
            if let index = entries.firstIndex(where: {
                if let pointer = $0, let text = String(validatingUTF8: UnsafePointer(pointer)) {
                    return text.hasPrefix("\(key)=")
                }
                return false
            }) {
                free(entries[index])
                entries[index] = strdup(replacement)
            } else {
                entries.append(strdup(replacement))
            }
        }
        entries.append(nil)
        return entries
    }

    // MARK: Spawn

    private enum Spawned {
        case value(pid_t, Int32)
        case failure(String)
    }

    /// Returns the child pid and, for captured commands, the parent's read end.
    /// `environment` replaces the inherited environ for the child entirely;
    /// nil keeps the current process's environment.
    private static func spawn(_ executable: String, _ arguments: [String],
                              outputToFile file: Int32?,
                              environment envParameter: [UnsafeMutablePointer<CChar>?]? = nil,
                              inputFD: Int32? = nil, detachedSession: Bool = false) -> Spawned {
        let environment = envParameter
        guard executable.hasPrefix("/") else {
            return .failure("not an absolute path: \(executable)")
        }

        var readFD: Int32 = -1
        var writeFD: Int32 = -1
        if file == nil {
            var fds: [Int32] = [-1, -1]
            guard pipe(&fds) == 0 else {
                return .failure("pipe failed: \(String(cString: strerror(errno)))")
            }
            readFD = fds[0]
            writeFD = fds[1]
            // Never leak these into unrelated children spawned later.
            _ = fcntl(readFD, F_SETFD, FD_CLOEXEC)
            _ = fcntl(writeFD, F_SETFD, FD_CLOEXEC)
        }

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            close(readFD); close(writeFD)
            return .failure("can't prepare spawn for \(executable)")
        }
        defer { posix_spawn_file_actions_destroy(&actions) }

        let target = file ?? writeFD
        if let inputFD {
            if inputFD != 0 {
                _ = posix_spawn_file_actions_adddup2(&actions, inputFD, 0)
                _ = posix_spawn_file_actions_addclose(&actions, inputFD)
            }
        } else {
            _ = posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        }
        _ = posix_spawn_file_actions_adddup2(&actions, target, 1)
        _ = posix_spawn_file_actions_adddup2(&actions, target, 2)
        _ = posix_spawn_file_actions_addclose(&actions, target)
        if file == nil {
            _ = posix_spawn_file_actions_addclose(&actions, readFD)
        }

        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else {
            close(readFD); close(writeFD)
            return .failure("can't prepare spawn for \(executable)")
        }
        defer { posix_spawnattr_destroy(&attributes) }
        // Own process group: a timeout can then take down grandchildren too
        // (`brew` spawns `git`, `pg_ctl` spawns `postgres`).
        // CLOEXEC_DEFAULT: only stdin/stdout/stderr set up by the file actions
        // above reach the child, so a root daemon never leaks its listening
        // socket or client connections into nginx/dnsmasq.
        // SETSIGDEF/SETSIGMASK: a child must never inherit an ignored or
        // blocked SIGTERM/SIGQUIT from the spawning daemon (launchd, dispatch
        // signal sources); otherwise dnsmasq/nginx silently survive stop.
        var defaults = sigset_t()
        sigfillset(&defaults)
        sigdelset(&defaults, SIGKILL)
        sigdelset(&defaults, SIGSTOP)
        _ = posix_spawnattr_setsigdefault(&attributes, &defaults)
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        _ = posix_spawnattr_setsigmask(&attributes, &emptyMask)
        let groupFlag = detachedSession ? POSIX_SPAWN_SETSID : POSIX_SPAWN_SETPGROUP
        _ = posix_spawnattr_setflags(&attributes,
                                     Int16(groupFlag | POSIX_SPAWN_CLOEXEC_DEFAULT
                                           | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        if !detachedSession { _ = posix_spawnattr_setpgroup(&attributes, 0) }

        var argv: [UnsafeMutablePointer<CChar>?] = [strdup(executable)]
        argv += arguments.map { strdup($0) }
        argv.append(nil)
        defer { argv.forEach { if let pointer = $0 { free(pointer) } } }

        var pid: pid_t = 0
        let result: Int32
        if var envArray = environment {
            result = envArray.withUnsafeMutableBufferPointer { buffer in
                posix_spawn(&pid, executable, &actions, &attributes, &argv, buffer.baseAddress)
            }
        } else {
            result = posix_spawn(&pid, executable, &actions, &attributes, &argv, environ)
        }
        close(writeFD)

        guard result == 0 else {
            close(readFD)
            // `strerror(EBADARCH)` is "Bad CPU type in executable", which
            // startFailure() turns into the Rosetta hint.
            return .failure("can't run \(executable): \(String(cString: strerror(result)))")
        }
        return .value(pid, readFD)
    }

    // MARK: Read and wait

    /// Reads until EOF, honouring the deadline. The child gets SIGTERM at the
    /// deadline, SIGKILL after a 5 s grace, and stdout is abandoned after 2 more
    /// seconds — so even a child that ignores SIGTERM cannot hang the caller.
    private static func readOutput(_ fd: Int32, pid: pid_t,
                                   deadline: Date) -> (Data, Bool, Bool) {
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        var timedOut = false
        var killed = false
        var truncated = false
        let killDeadline = deadline.addingTimeInterval(5)
        let abandonDeadline = killDeadline.addingTimeInterval(2)

        while true {
            let now = Date()
            if now >= abandonDeadline { break }
            if !timedOut, now >= deadline {
                timedOut = true
                signalGroup(pid, SIGTERM)
            } else if timedOut, !killed, now >= killDeadline {
                killed = true
                signalGroup(pid, SIGKILL)
            }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                let remaining = max(0, maxCapturedOutputBytes - collected.count)
                let retained = min(count, remaining)
                if retained > 0 {
                    collected.append(contentsOf: buffer[0..<retained])
                }
                if retained < count { truncated = true }
                continue
            }
            if count == 0 { break }
            if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { break }

            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            _ = poll(&descriptor, 1, timedOut ? 100 : 50)
        }
        close(fd)
        return (collected, timedOut, truncated)
    }

    /// Signals the child's whole process group (it owns one, see `spawn`).
    private static func signalGroup(_ pid: pid_t, _ signal: Int32) {
        if kill(-pid, signal) != 0 { kill(pid, signal) }
    }

    /// EOF on the output pipe does not imply the child exited. Keep enforcing
    /// the same deadline while waiting for the process itself.
    private static func waitExit(_ pid: pid_t, deadline: Date,
                                 alreadyTimedOut: Bool) -> (Int32, Bool) {
        var status: Int32 = 0
        var timedOut = alreadyTimedOut
        // Sleep on a kqueue exit event instead of spinning. The source can miss
        // an exit that happened before registration (zombie), so each wait is
        // bounded to a slice and waitpid(WNOHANG) stays the source of truth.
        let exited = DispatchSemaphore(value: 0)
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit,
                                                      queue: DispatchQueue.global(qos: .utility))
        source.setEventHandler { exited.signal() }
        source.resume()
        defer { source.cancel() }
        var slice: TimeInterval = 0.001
        while true {
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid { return (exitCode(status), timedOut) }
            if result < 0 {
                if errno == EINTR { continue }
                return (-1, timedOut)
            }
            let now = Date()
            if !timedOut, now >= deadline {
                timedOut = true
                signalGroup(pid, SIGTERM)
            }
            let killAt = deadline.addingTimeInterval(5)
            if timedOut, now >= killAt {
                signalGroup(pid, SIGKILL)
                // Never block forever: a process stuck in uninterruptible I/O
                // can survive SIGKILL for a while. Poll with a hard cap and
                // hand it to the detached reaper if it still hasn't exited.
                let reapDeadline = Date().addingTimeInterval(5)
                while Date() < reapDeadline {
                    let reaped = waitpid(pid, &status, WNOHANG)
                    if reaped == pid { return (exitCode(status), true) }
                    if reaped < 0 && errno != EINTR { return (-1, true) }
                    _ = exited.wait(timeout: .now() + 0.05)
                }
                detachedLock.lock()
                detached.append(pid)
                detachedLock.unlock()
                return (-1, true)
            }
            let nextEvent = timedOut ? killAt : deadline
            let wait = max(0.001, min(slice, nextEvent.timeIntervalSince(now)))
            _ = exited.wait(timeout: .now() + wait)
            slice = min(slice * 2, 0.05)
        }
    }

    /// `WIFEXITED`/`WEXITSTATUS` are function-like macros and are not importable,
    /// so the wait status is decoded by hand.
    private static func exitCode(_ status: Int32) -> Int32 {
        let signal = status & 0x7f
        if signal == 0 { return (status >> 8) & 0xff }
        if signal == 0x7f { return -1 }
        return 128 + signal
    }

    private static func reapDetached() {
        detachedLock.lock()
        detached.removeAll { waitpid($0, nil, WNOHANG) == $0 }
        detachedLock.unlock()
    }
}

// MARK: - Results

public struct OperationResult {
    public let ok: Bool
    public let message: String

    public init(ok: Bool, message: String) {
        self.ok = ok
        self.message = message
    }

    public static func success(_ message: String) -> OperationResult {
        OperationResult(ok: true, message: message)
    }

    public static func failure(_ message: String) -> OperationResult {
        OperationResult(ok: false, message: message)
    }
}

public struct DevBoxError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

// MARK: - Validation

public enum InstanceValidation {
    public static let namePattern = #"^[a-zA-Z0-9][a-zA-Z0-9_-]*$"#

    /// Returns a human-readable error, or nil when the name/port are valid and free.
    public static func validate(name: String, port: Int,
                                existingNames: Set<String>,
                                existingPorts: Set<Int>) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "Name is required" }
        if trimmed.range(of: namePattern, options: .regularExpression) == nil {
            return "Name must start with a letter or digit and use only letters, digits, - or _"
        }
        if existingNames.contains(trimmed) {
            return "Name \"\(trimmed)\" is already used"
        }
        guard (1...65535).contains(port) else {
            return "Port must be between 1 and 65535"
        }
        if existingPorts.contains(port) {
            return "Port \(port) is already used"
        }
        return nil
    }
}
