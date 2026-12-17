import Darwin
import Foundation

// MARK: - Vite / laravel-vite-plugin support
//
// laravel-vite-plugin's `detectTls` looks for `<configDir>/Certificates/<host>.crt|key`
// in Herd's dir, then Valet's (`~/.config/valet`), and reads `tld` from
// `<configDir>/config.json`. DevBox publishes symlinks to its own certificates in
// the Valet layout so `npm run dev` serves Vite over https with no manual config.
// Files DevBox did not create are never overwritten or removed.

public enum ViteSupport {
    /// `~/.config/valet`, overridable for tests with `DEVBOX_VALET_HOME`.
    public static var valetConfigDir: URL {
        if let override = ProcessInfo.processInfo.environment["DEVBOX_VALET_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/valet", isDirectory: true)
    }

    static var valetCertsDir: URL { valetConfigDir.appendingPathComponent("Certificates", isDirectory: true) }

    static func devboxPath(_ host: String, _ ext: String) -> String {
        WebRuntime.certsDir.appendingPathComponent("\(host).\(ext)").path
    }

    /// True when `path` is a symlink pointing at DevBox's certificate directory.
    static func isOurLink(_ path: String) -> Bool {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return false }
        return target.hasPrefix(WebRuntime.certsDir.path + "/")
    }

    static func exists(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }

    /// Links `<host>.crt/.key` into the Valet layout. Returns a note for the user.
    @discardableResult
    public static func publish(host: String, tld: String) -> OperationResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: devboxPath(host, "crt")), fm.fileExists(atPath: devboxPath(host, "key")) else {
            return .failure("no DevBox certificate for \(host)")
        }
        do {
            try fm.createDirectory(at: valetCertsDir, withIntermediateDirectories: true)
            let config = valetConfigDir.appendingPathComponent("config.json").path
            if !exists(config) {
                let json = "{\n    \"tld\": \"\(tld)\",\n    \"devbox\": true\n}\n"
                try json.write(toFile: config, atomically: true, encoding: .utf8)
            }
            var skipped: [String] = []
            for ext in ["crt", "key"] {
                let link = valetCertsDir.appendingPathComponent("\(host).\(ext)").path
                if exists(link) {
                    guard isOurLink(link) else { skipped.append(link); continue }
                    try fm.removeItem(atPath: link)
                }
                try fm.createSymbolicLink(atPath: link, withDestinationPath: devboxPath(host, ext))
            }
            if !skipped.isEmpty {
                return .success("kept existing non-DevBox files: \(skipped.joined(separator: ", "))")
            }
        } catch {
            return .failure("couldn't publish Vite certificate: \(error.localizedDescription)")
        }
        return .success("Vite can detect https for \(host)")
    }

    /// Removes only DevBox-created links for `host`.
    public static func unpublish(host: String) {
        for ext in ["crt", "key"] {
            let link = valetCertsDir.appendingPathComponent("\(host).\(ext)").path
            if isOurLink(link) { try? FileManager.default.removeItem(atPath: link) }
        }
    }

    /// Ready-to-paste `vite.config.js` server block for a DevBox site.
    public static func snippet(host: String, secured: Bool) -> String {
        guard secured else {
            return """
            // \(host) is not secured; Vite on http works as-is.
            // Run `devboxctl site secure <name>` for https, then re-run this command.
            server: {
                host: '127.0.0.1',
                cors: { origin: ['http://\(host)'] },
                hmr: { host: '\(host)' },
            },
            """
        }
        return """
        // vite.config.js — add at the top:
        //   import fs from 'node:fs';
        server: {
            host: '\(host)',
            https: {
                key: fs.readFileSync(\(jsString(devboxPath(host, "key")))),
                cert: fs.readFileSync(\(jsString(devboxPath(host, "crt")))),
            },
            cors: { origin: ['https://\(host)', 'http://\(host)'] },
            hmr: { host: '\(host)' },
        },
        // Or rely on laravel-vite-plugin: laravel({ ..., detectTls: '\(host)' })
        // (DevBox links its certificate into ~/.config/valet/Certificates).
        """
    }

    static func jsString(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
    }
}
