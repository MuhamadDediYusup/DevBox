import Darwin
import Foundation

// MARK: - TLS certificates

public enum TLSManager {
    public static var caCertPath: String { WebRuntime.caDir.appendingPathComponent("DevBoxCA.pem").path }
    public static var caKeyPath: String { WebRuntime.caDir.appendingPathComponent("DevBoxCA.key").path }

    /// DevBox's own copy of a CA, whether generated here or migrated from Herd.
    static var ownCACert: String? {
        let candidates = [
            WebRuntime.caDir.appendingPathComponent("LaravelValetCASelfSigned.pem").path,
            caCertPath,
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    static var ownCAKey: String? {
        let candidates = [
            WebRuntime.caDir.appendingPathComponent("LaravelValetCASelfSigned.key").path,
            caKeyPath,
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    /// Herd's CA, if it is present and readable.
    static var herdCACert: String? {
        let candidates = [
            WebRuntime.herdCA.appendingPathComponent("LaravelValetCASelfSigned.pem").path,
            WebRuntime.herdCA.appendingPathComponent("DevBoxCA.pem").path,
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    static var herdCAKey: String? {
        let path = WebRuntime.herdCA.appendingPathComponent("LaravelValetCASelfSigned.key").path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    public static var hasCA: Bool { ownCACert != nil || herdCACert != nil }

    public static var caSource: String {
        if let own = ownCACert { return "DevBox CA (\(own))" }
        if let herd = herdCACert { return "Herd CA (\(herd)) — run `devboxctl migrate ca` to make it independent" }
        return "none"
    }

    /// The CA pair to sign with: DevBox's own copy first, then Herd's.
    static func activeCA() -> (cert: String, key: String)? {
        if let cert = ownCACert, let key = ownCAKey { return (cert, key) }
        if let cert = herdCACert, let key = herdCAKey { return (cert, key) }
        return nil
    }

    /// Creates DevBox's own CA. Only used when Herd's CA is unavailable.
    @discardableResult
    public static func createCA() -> OperationResult {
        if FileManager.default.fileExists(atPath: caCertPath),
           FileManager.default.fileExists(atPath: caKeyPath) {
            guard securePrivateKey(caKeyPath), certificateMatchesKey(cert: caCertPath, key: caKeyPath) else {
                return .failure("existing DevBox CA key is insecure or does not match its certificate")
            }
            return .success("CA already exists")
        }

        do {
            try FileManager.default.createDirectory(at: WebRuntime.caDir, withIntermediateDirectories: true)
            guard let lock = acquireLock(at: WebRuntime.caDir.appendingPathComponent(".create-ca.lock")) else {
                return .failure("couldn't lock DevBox CA while creating it")
            }
            defer { releaseLock(lock) }
            if FileManager.default.fileExists(atPath: caCertPath),
               FileManager.default.fileExists(atPath: caKeyPath) {
                guard securePrivateKey(caKeyPath), certificateMatchesKey(cert: caCertPath, key: caKeyPath) else {
                    return .failure("existing DevBox CA key is insecure or does not match its certificate")
                }
                return .success("CA already exists")
            }
            let stagedKey = try preparePrivateOutput(in: WebRuntime.caDir, prefix: "DevBoxCA")
            let stagedCert = WebRuntime.caDir.appendingPathComponent(".DevBoxCA-\(UUID().uuidString).pem").path
            defer {
                try? FileManager.default.removeItem(atPath: stagedKey)
                try? FileManager.default.removeItem(atPath: stagedCert)
            }

            let key = Command.run("/usr/bin/openssl", ["genrsa", "-out", stagedKey, "2048"], timeout: 60)
            guard key.ok else { return .failure("openssl genrsa failed: \(key.trimmed)") }
            guard securePrivateKey(stagedKey) else { return .failure("couldn't secure staged CA private key") }

            let cert = Command.run("/usr/bin/openssl", [
                "req", "-x509", "-new", "-nodes", "-key", stagedKey,
                "-sha256", "-days", "3650", "-out", stagedCert,
                "-subj", "/CN=DevBox Local CA/O=DevBox",
                "-addext", "basicConstraints=critical,CA:TRUE",
                "-addext", "keyUsage=critical,keyCertSign,cRLSign",
            ], timeout: 60)
            guard cert.ok else { return .failure("openssl req failed: \(cert.trimmed)") }
            try replacePair(stagedCert: stagedCert, stagedKey: stagedKey,
                            cert: caCertPath, key: caKeyPath)
        } catch {
            return .failure("couldn't create DevBox CA: \(error.localizedDescription)")
        }
        return .success("Created DevBox CA at \(caCertPath)")
    }

    /// Issues a certificate for one DNS host, signed by whichever CA is active.
    /// Host whose certificate backs HTTPS→HTTP redirects for unsecured names
    /// and the default 443 server. Covers `*.<tld>` so most names validate.
    public static func fallbackHost(tld: String) -> String { "devbox-fallback.\(tld)" }

    /// Issues (or reuses) the fallback certificate for `tld`.
    @discardableResult
    public static func ensureFallback(tld: String) -> OperationResult {
        guard isValidHost(tld) else { return .failure("invalid tld: \(tld)") }
        return issue(for: fallbackHost(tld: tld), altNames: ["*.\(tld)", fallbackHost(tld: tld), "localhost"])
    }

    /// True when both halves of `host`'s certificate pair exist.
    public static func hasCertificate(for host: String) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: WebRuntime.certsDir.appendingPathComponent("\(host).crt").path)
            && fm.fileExists(atPath: WebRuntime.certsDir.appendingPathComponent("\(host).key").path)
    }

    public static func issue(for host: String, altNames: [String]? = nil) -> OperationResult {
        guard isValidHost(host) else { return .failure("invalid certificate host: \(host)") }
        let sans = altNames ?? [host, "www.\(host)", "*.\(host)"]
        guard sans.allSatisfy({ isValidHost($0.hasPrefix("*.") ? String($0.dropFirst(2)) : $0) }) else {
            return .failure("invalid certificate names for \(host)")
        }
        do {
            try FileManager.default.createDirectory(at: WebRuntime.certsDir, withIntermediateDirectories: true)
        } catch {
            return .failure("couldn't create certificate directory: \(error.localizedDescription)")
        }
        guard let lock = acquireLock(at: WebRuntime.certsDir.appendingPathComponent(".\(host).lock")) else {
            return .failure("couldn't lock certificate for \(host)")
        }
        defer { releaseLock(lock) }

        let crt = WebRuntime.certsDir.appendingPathComponent("\(host).crt").path
        let key = WebRuntime.certsDir.appendingPathComponent("\(host).key").path
        if FileManager.default.fileExists(atPath: crt),
           FileManager.default.fileExists(atPath: key),
           !isExpired(crt) {
            guard securePrivateKey(key) else {
                return .failure("couldn't secure certificate private key at \(key)")
            }
            if certificateMatchesKey(cert: crt, key: key) {
                return .success("Certificate for \(host) already valid")
            }
            // A valid but mismatched pair is regenerated below instead of being
            // treated as a usable certificate.
        }

        let caCert: String
        let caKey: String
        if let active = activeCA() {
            caCert = active.cert
            caKey = active.key
            if caKey == ownCAKey {
                guard securePrivateKey(caKey) else { return .failure("couldn't secure CA private key at \(caKey)") }
            } else if !privateKeyIsOwnerOnly(caKey) {
                return .failure("Herd CA private key permissions are broader than owner-only; migrate the CA first")
            }
        } else {
            let created = createCA()
            guard created.ok else { return created }
            caCert = caCertPath
            caKey = caKeyPath
        }

        let stagedKey: String
        do {
            stagedKey = try preparePrivateOutput(in: WebRuntime.certsDir, prefix: host)
        } catch {
            return .failure("couldn't create private key safely: \(error.localizedDescription)")
        }
        let stagedCSR = WebRuntime.certsDir.appendingPathComponent(".\(host)-\(UUID().uuidString).csr").path
        let stagedExt = WebRuntime.certsDir.appendingPathComponent(".\(host)-\(UUID().uuidString).ext").path
        let stagedCert = WebRuntime.certsDir.appendingPathComponent(".\(host)-\(UUID().uuidString).crt").path
        defer {
            for path in [stagedKey, stagedCSR, stagedExt, stagedCert] {
                try? FileManager.default.removeItem(atPath: path)
            }
        }

        let keyResult = Command.run("/usr/bin/openssl", ["genrsa", "-out", stagedKey, "2048"], timeout: 60)
        guard keyResult.ok else { return .failure("genrsa failed: \(keyResult.trimmed)") }
        guard securePrivateKey(stagedKey) else { return .failure("couldn't secure staged private key") }

        let csrResult = Command.run("/usr/bin/openssl", [
            "req", "-new", "-key", stagedKey, "-out", stagedCSR,
            "-subj", "/CN=\(host)/O=DevBox",
        ], timeout: 60)
        guard csrResult.ok else { return .failure("csr failed: \(csrResult.trimmed)") }

        let extensions = """
        subjectAltName=\(sans.map { "DNS:\($0)" }.joined(separator: ","))
        basicConstraints=CA:FALSE
        keyUsage=digitalSignature,keyEncipherment
        extendedKeyUsage=serverAuth
        """
        do {
            try extensions.write(toFile: stagedExt, atomically: true, encoding: .utf8)
        } catch {
            return .failure("couldn't write certificate extensions: \(error.localizedDescription)")
        }

        let sign = Command.run("/usr/bin/openssl", [
            "x509", "-req", "-in", stagedCSR, "-CA", caCert, "-CAkey", caKey,
            "-CAcreateserial", "-out", stagedCert, "-days", "825", "-sha256",
            "-extfile", stagedExt,
        ], timeout: 60)
        guard sign.ok else { return .failure("signing failed: \(sign.trimmed)") }
        guard certificateMatchesKey(cert: stagedCert, key: stagedKey) else {
            return .failure("generated certificate and private key do not match")
        }
        do {
            try replacePair(stagedCert: stagedCert, stagedKey: stagedKey, cert: crt, key: key)
        } catch {
            return .failure("couldn't install certificate for \(host): \(error.localizedDescription)")
        }
        return .success("Issued certificate for \(host)")
    }

    public static func isExpired(_ certPath: String) -> Bool {
        !Command.run("/usr/bin/openssl", ["x509", "-checkend", "0", "-noout", "-in", certPath], timeout: 15).ok
    }

    public static func expiry(_ certPath: String) -> String? {
        let result = Command.run("/usr/bin/openssl", ["x509", "-noout", "-enddate", "-in", certPath], timeout: 15)
        guard result.ok else { return nil }
        return result.trimmed.replacingOccurrences(of: "notAfter=", with: "")
    }

    /// True when macOS already trusts the certificate's issuer.
    public static func isTrusted(_ certPath: String) -> Bool {
        Command.run("/usr/bin/security", ["verify-cert", "-c", certPath], timeout: 20).ok
    }

    /// Adds the CA to the login keychain; displayed for explicit user execution.
    public static func trustCommand() -> String {
        let cert = herdCACert ?? caCertPath
        return "security add-trusted-cert -d -r trustRoot -k \"$HOME/Library/Keychains/login.keychain-db\" \(shellQuote(cert))"
    }

    public static func remove(for host: String) {
        guard isValidHost(host) else { return }
        guard let lock = acquireLock(at: WebRuntime.certsDir.appendingPathComponent(".\(host).lock")) else { return }
        defer { releaseLock(lock) }
        for ext in ["crt", "key", "csr", "ext"] {
            try? FileManager.default.removeItem(at: WebRuntime.certsDir.appendingPathComponent("\(host).\(ext)"))
        }
    }

    private static func isValidHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= 253, !host.hasSuffix(".") else { return false }
        return host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            guard label.utf8.count <= 63,
                  let first = label.utf8.first, let last = label.utf8.last,
                  isASCIIAlphaNumeric(first), isASCIIAlphaNumeric(last) else { return false }
            return label.utf8.allSatisfy { isASCIIAlphaNumeric($0) || $0 == 45 }
        }
    }

    private static func isASCIIAlphaNumeric(_ byte: UInt8) -> Bool {
        (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
    }

    private static func preparePrivateOutput(in directory: URL, prefix: String) throws -> String {
        let path = directory.appendingPathComponent(".\(prefix)-\(UUID().uuidString).key").path
        let descriptor = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        guard descriptor >= 0 else {
            let code = errno
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                          userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(code))])
        }
        guard close(descriptor) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(atPath: path)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                          userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(code))])
        }
        return path
    }

    private static func acquireLock(at url: URL) -> Int32? {
        let descriptor = Darwin.open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else { return nil }
        guard flock(descriptor, LOCK_EX) == 0 else {
            close(descriptor)
            return nil
        }
        return descriptor
    }

    private static func releaseLock(_ descriptor: Int32) {
        _ = flock(descriptor, LOCK_UN)
        close(descriptor)
    }

    private static func privateKeyIsOwnerOnly(_ path: String) -> Bool {
        var metadata = stat()
        guard lstat(path, &metadata) == 0,
              metadata.st_mode & S_IFMT == S_IFREG else { return false }
        let number = Int(metadata.st_mode & 0o777)
        return number & 0o077 == 0
    }

    @discardableResult
    private static func securePrivateKey(_ path: String) -> Bool {
        var metadata = stat()
        guard lstat(path, &metadata) == 0,
              metadata.st_mode & S_IFMT == S_IFREG else { return false }
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            guard lstat(path, &metadata) == 0,
                  metadata.st_mode & S_IFMT == S_IFREG else { return false }
            return metadata.st_mode & 0o077 == 0
        } catch {
            return false
        }
    }

    private static func certificateMatchesKey(cert: String, key: String) -> Bool {
        let publicKey = Command.run("/usr/bin/openssl", ["x509", "-in", cert, "-pubkey", "-noout"], timeout: 15)
        let privateKeyPublic = Command.run("/usr/bin/openssl", ["pkey", "-in", key, "-pubout"], timeout: 15)
        return publicKey.ok && privateKeyPublic.ok && publicKey.trimmed == privateKeyPublic.trimmed
    }

    /// Replaces a cert/key pair and restores the old files if either install fails.
    private static func replacePair(stagedCert: String, stagedKey: String,
                                    cert: String, key: String) throws {
        guard securePrivateKey(stagedKey) else {
            throw NSError(domain: "DevBoxTLS", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "private key permissions are not owner-only"])
        }
        let fm = FileManager.default
        let oldCert = cert + ".backup-\(UUID().uuidString)"
        let oldKey = key + ".backup-\(UUID().uuidString)"
        var movedOldCert = false
        var movedOldKey = false
        var installedNewKey = false
        do {
            if fm.fileExists(atPath: key), !securePrivateKey(key) {
                throw NSError(domain: "DevBoxTLS", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "couldn't secure existing private key"])
            }
            if fm.fileExists(atPath: cert) {
                try fm.moveItem(atPath: cert, toPath: oldCert)
                movedOldCert = true
            }
            if fm.fileExists(atPath: key) {
                try fm.moveItem(atPath: key, toPath: oldKey)
                movedOldKey = true
            }
            try fm.moveItem(atPath: stagedKey, toPath: key)
            installedNewKey = true
            try fm.moveItem(atPath: stagedCert, toPath: cert)
            if movedOldCert { try? fm.removeItem(atPath: oldCert) }
            if movedOldKey { try? fm.removeItem(atPath: oldKey) }
        } catch {
            if installedNewKey { try? fm.removeItem(atPath: key) }
            var recoveryFailures: [String] = []
            if movedOldCert {
                do { try fm.moveItem(atPath: oldCert, toPath: cert) }
                catch { recoveryFailures.append("certificate backup remains at \(oldCert)") }
            }
            if movedOldKey {
                do { try fm.moveItem(atPath: oldKey, toPath: key) }
                catch { recoveryFailures.append("private key backup remains at \(oldKey)") }
            }
            if !recoveryFailures.isEmpty {
                throw NSError(domain: "DevBoxTLS", code: 3,
                              userInfo: [NSLocalizedDescriptionKey:
                                "install failed (\(error.localizedDescription)); \(recoveryFailures.joined(separator: "; "))"])
            }
            throw error
        }
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
