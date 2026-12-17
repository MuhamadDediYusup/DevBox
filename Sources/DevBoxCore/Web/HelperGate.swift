import Foundation

// MARK: - Root-safe path resolution + helper gating
//
// Code that runs as root (devboxd --install / --serve) must never derive the
// user's tree from NSHomeDirectory/homeDirectoryForCurrentUser: under sudo or
// launchd those resolve to /var/root. Everything here takes the home
// explicitly so it is testable without root.

public enum UserHome {
    /// The real user's home. Honors DEVBOX_HOME (`<home>/Library/Application
    /// Support/DevBox`) so the root daemon resolves the same tree as the app.
    public static var path: String {
        if let override = ProcessInfo.processInfo.environment["DEVBOX_HOME"], !override.isEmpty,
           let home = home(fromDevBoxRoot: override) {
            return home
        }
        return FileManager.default.homeDirectoryForCurrentUser.path
    }

    /// `/Users/x/Library/Application Support/DevBox` → `/Users/x`; nil otherwise.
    public static func home(fromDevBoxRoot root: String) -> String? {
        var trimmed = root
        while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }
        let suffix = "/Library/Application Support/DevBox"
        guard trimmed.hasSuffix(suffix) else { return nil }
        let home = String(trimmed.dropLast(suffix.count))
        return home.isEmpty ? nil : home
    }
}

public enum DaemonBinaryPlan {
    public static let names = ["nginx", "dnsmasq"]

    /// User-facing (non-root) sources for a daemon binary, in preference order,
    /// for an explicit user home. Pure: no environment, no filesystem.
    public static func sourceCandidates(_ name: String, home: String) -> [String] {
        let devbox = home + "/Library/Application Support/DevBox/runtime/\(name)"
        return [
            devbox,
            "/Applications/Herd.app/Contents/Resources/\(name)-arm64",
            "/Applications/Herd.app/Contents/Resources/\(name)",
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
        ]
    }

    /// First candidate accepted by `isExecutable`.
    public static func resolveSource(_ name: String, home: String,
                                     isExecutable: (String) -> Bool) -> String? {
        sourceCandidates(name, home: home).first(where: isExecutable)
    }

    /// Names with no usable source, for an actionable install error.
    public static func missing(home: String, isExecutable: (String) -> Bool) -> [String] {
        names.filter { resolveSource($0, home: home, isExecutable: isExecutable) == nil }
    }

    public static func missingMessage(_ missing: [String]) -> String {
        "DevBox couldn't find \(missing.joined(separator: " and ")). Install with `brew install \(missing.joined(separator: " "))` (or let DevBox download its runtime), then click Install Helper again."
    }

    /// True when a root-owned copy is missing, or a source is newer/different size.
    public static func needsRefresh(installed: (size: Int64, date: Date)?,
                                    source: (size: Int64, date: Date)?) -> Bool {
        guard let source else { return false }
        guard let installed else { return true }
        return installed.size != source.size || source.date > installed.date.addingTimeInterval(1)
    }
}

/// Deterministic "is the installed helper the bundled one?" check. Compares
/// file contents (SHA-256), never mtimes: `/usr/bin/install` stamps a new
/// mtime and copies between build/ and /Applications change it too.
public enum HelperIdentity {
    public static func digest(atPath path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return digest(of: data)
    }

    public static func digest(of data: Data) -> String {
        SHA256Lite.hex(data)
    }

    /// Bundled missing (dev run) → never outdated. Installed unreadable → outdated.
    public static func isOutdated(bundled: String?, installed: String?) -> Bool {
        guard let bundled else { return false }
        guard let installed else { return true }
        return bundled != installed
    }
}

/// Single-shot install gating, one instance per app launch. Pure state machine
/// so it is testable without root or AppKit.
public struct InstallGate {
    public private(set) var inFlight = false
    public private(set) var autoPrompted = false
    public private(set) var lastFailure: String?

    public init() {}

    /// Launch-time auto presentation of the setup window: at most once per launch.
    public mutating func shouldAutoPresent(helperReady: Bool) -> Bool {
        guard !helperReady, !autoPrompted else { return false }
        autoPrompted = true
        return true
    }

    /// Only an explicit user click may start an install, never while one runs.
    public mutating func beginInstall(userInitiated: Bool) -> Bool {
        guard userInitiated, !inFlight else { return false }
        inFlight = true
        lastFailure = nil
        return true
    }

    public mutating func finish(ok: Bool, message: String) {
        inFlight = false
        lastFailure = ok ? nil : message
    }
}

/// Minimal SHA-256 (no CryptoKit dependency in the root helper's core).
enum SHA256Lite {
    private static let k: [UInt32] = [
        0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
        0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
        0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
        0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
        0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
        0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
        0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
        0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2]

    static func hex(_ data: Data) -> String {
        var h: [UInt32] = [0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19]
        var msg = [UInt8](data)
        let bitLen = UInt64(msg.count) * 8
        msg.append(0x80)
        while msg.count % 64 != 56 { msg.append(0) }
        for i in (0..<8).reversed() { msg.append(UInt8((bitLen >> (UInt64(i) * 8)) & 0xff)) }
        var w = [UInt32](repeating: 0, count: 64)
        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
        for chunk in stride(from: 0, to: msg.count, by: 64) {
            for t in 0..<16 {
                let b = chunk + t * 4
                w[t] = UInt32(msg[b]) << 24 | UInt32(msg[b+1]) << 16 | UInt32(msg[b+2]) << 8 | UInt32(msg[b+3])
            }
            for t in 16..<64 {
                let s0 = rotr(w[t-15], 7) ^ rotr(w[t-15], 18) ^ (w[t-15] >> 3)
                let s1 = rotr(w[t-2], 17) ^ rotr(w[t-2], 19) ^ (w[t-2] >> 10)
                w[t] = w[t-16] &+ s0 &+ w[t-7] &+ s1
            }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
            for t in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ (~e & g)
                let t1 = hh &+ s1 &+ ch &+ k[t] &+ w[t]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let t2 = s0 &+ maj
                hh = g; g = f; f = e; e = d &+ t1; d = c; c = b; b = a; a = t1 &+ t2
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d
            h[4] = h[4] &+ e; h[5] = h[5] &+ f; h[6] = h[6] &+ g; h[7] = h[7] &+ hh
        }
        return h.map { String(format: "%08x", $0) }.joined()
    }
}

public enum HelperGate {
    /// Web/DNS autostart needs a responding, current helper: otherwise the old
    /// (or absent) daemon refuses non-root-owned binaries and the user sees a
    /// confusing error before they ever reach "Install Helper".
    public static func shouldAutostartWeb(helperAvailable: Bool, helperOutdated: Bool) -> Bool {
        helperAvailable && !helperOutdated
    }
}
