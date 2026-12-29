import AppKit
import DevBoxCore

// MARK: - First-run / repair setup
//
// Zero-terminal install: detects the privileged helper, installs it through
// the standard macOS admin prompt, wires PATH + PHP CLI shims and starts the
// web server. Reachable from Settings ("Repair setup…") and the app menu.

enum SetupState {
    static let helperPath = "/Library/PrivilegedHelperTools/dev.muhamad.DevBox.devboxd"
    static let completedKey = "DevBoxSetupCompleted"

    static var bundledHelper: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/devboxd").path
    }

    static var isBundledApp: Bool { Bundle.main.bundlePath.hasSuffix(".app") }

    static var runsFromApplications: Bool {
        let path = Bundle.main.bundlePath
        return !path.contains("/AppTranslocation/")
            && (path.hasPrefix("/Applications/") || path.hasPrefix(NSHomeDirectory() + "/Applications/"))
    }

    /// True when the installed helper is missing or differs from the bundled
    /// one (size mismatch, or the bundled binary is newer).
    static func helperOutdated() -> Bool {
        // Content hash, never mtime: install(1) and app copies restamp mtimes.
        HelperIdentity.isOutdated(bundled: HelperIdentity.digest(atPath: bundledHelper),
                                  installed: HelperIdentity.digest(atPath: helperPath))
    }

    /// One gate per app launch: auto-present once, install only on click.
    static var gate = InstallGate()

    static func helperReady() -> Bool { DaemonClient.isAvailable() && !helperOutdated() }

    static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    static func appleScriptString(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Runs a shell command as root via the macOS password prompt. Blocking;
    /// call off the main thread (osascript is a separate process, so this is safe).
    static func runAsAdmin(_ command: String) -> OperationResult {
        let script = "do shell script \(appleScriptString(command)) with administrator privileges"
        let r = Command.run("/usr/bin/osascript", ["-e", script], timeout: 300)
        if r.ok { return .success(r.trimmed.isEmpty ? "Done" : r.trimmed) }
        if r.output.contains("-128") { return .failure("Cancelled. The helper was not installed.") }
        return .failure(r.trimmed.isEmpty ? "Administrator command failed" : r.trimmed)
    }

    static func installHelper() -> OperationResult {
        guard FileManager.default.fileExists(atPath: bundledHelper) else {
            return .failure("Bundled helper not found at \(bundledHelper). Run DevBox from DevBox.app.")
        }
        let cmd = "SUDO_USER=\(shellQuote(NSUserName())) \(shellQuote(bundledHelper)) --install 2>&1"
        let result = runAsAdmin(cmd)
        guard result.ok else { return result }
        _ = Backoff.wait(timeout: 5) { DaemonClient.isAvailable() }
        return DaemonClient.isAvailable() ? result
            : .failure("The helper is installed but not answering.\n\(result.message)")
    }

    struct Check { let title: String; let ok: Bool; let detail: String }

    static func checks(databaseCount: Int) -> [Check] {
        let settings = WebSettings.load()
        let status = WebServer.status(settings, phpVersions: [], siteCount: 0)
        let daemon = status.daemonInstalled
        let outdated = daemon && helperOutdated()
        let shell = ShellSetup.status()
        let pathOK = shell.contains { $0.installed }
        let hasPHP = !PHPManager.installed().isEmpty
        let phpLink = FileManager.default.isExecutableFile(atPath: WebRuntime.binDir.appendingPathComponent("php").path)
        return [
            Check(title: "Helper service", ok: daemon && !outdated,
                  detail: !daemon ? "Not installed or not responding" : outdated ? "Update available" : "Running"),
            Check(title: "Web server (nginx)", ok: status.nginxRunning,
                  detail: status.nginxRunning ? "Running" : "Stopped"),
            Check(title: "DNS (.\(settings.tld))", ok: status.dnsmasqRunning && status.resolverInstalled,
                  detail: status.dnsmasqRunning ? (status.resolverInstalled ? "Resolving" : "Resolver missing") : "Stopped"),
            // PHP is optional, so a Mac without it can still finish setup.
            Check(title: "PHP in Terminal", ok: !hasPHP || pathOK && phpLink,
                  detail: !hasPHP ? "Not installed. Add it anytime from Services" : !phpLink ? "Not linked yet" : pathOK ? "php on PATH (open a new terminal)" : "PATH not set"),
            Check(title: "Databases ready", ok: true,
                  detail: databaseCount == 0 ? "None yet. Add one anytime from Databases" : "\(databaseCount) instance\(databaseCount == 1 ? "" : "s")"),
        ]
    }

    /// Everything after the helper: PATH, PHP shims, web server.
    static func finishSetup() -> OperationResult {
        var notes: [String] = []
        let path = ShellSetup.ensurePath()
        if !path.ok { notes.append(path.message) }
        var warnings: [String] = []
        if !PHPManager.installed().isEmpty {
            // Composer is optional: a failed download is a warning, not a failed setup.
            let composer = ComposerManager.ensureInstalled()
            if !composer.ok { warnings.append("Composer: \(composer.message)") }
            let links = PHPManager.syncCLILinks()
            if !links.ok { notes.append(links.message) }
        }
        if DaemonClient.isAvailable() {
            let web = WebServer.start(WebSettings.load())
            if !web.ok { notes.append(web.message) }
        }
        guard notes.isEmpty else { return .failure((notes + warnings).joined(separator: "\n")) }
        return .success((["DevBox is ready"] + warnings).joined(separator: "\n"))
    }

    /// Copies the app into /Applications and relaunches it from there.
    static func moveToApplications() -> OperationResult {
        let src = Bundle.main.bundlePath
        let dest = "/Applications/DevBox.app"
        let fm = FileManager.default
        var copied = false
        do {
            if fm.fileExists(atPath: dest) { try fm.removeItem(atPath: dest) }
            try fm.copyItem(atPath: src, toPath: dest)
            copied = true
        } catch {}
        if !copied {
            let r = runAsAdmin("/bin/rm -rf \(shellQuote(dest)) && /usr/bin/ditto \(shellQuote(src)) \(shellQuote(dest))")
            guard r.ok else { return r }
        }
        _ = Command.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", dest], timeout: 20)
        return .success(dest)
    }
}

final class SetupAssistantController: NSWindowController {
    static let shared = SetupAssistantController()

    private let stack = NSStackView()
    private let listStack = NSStackView()
    private let banner = NSTextField(wrappingLabelWithString: "")
    private let output = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let primary = NSButton(title: "Set Up DevBox", target: nil, action: nil)
    private let moveButton = NSButton(title: "Move to Applications", target: nil, action: nil)
    private var busy = false

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 420),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "DevBox Setup"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        build()
        window.center()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        guard let content = window?.contentView else { return }
        let title = NSTextField(labelWithString: "Set up DevBox")
        title.font = .systemFont(ofSize: 20, weight: .semibold)
        let sub = NSTextField(wrappingLabelWithString:
            "DevBox needs a small helper to serve .test sites on ports 80/443 and DNS. macOS will ask for your password once.")
        sub.textColor = .secondaryLabelColor
        banner.textColor = .systemOrange
        output.textColor = .systemRed
        output.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        output.isSelectable = true
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        primary.bezelStyle = .rounded
        primary.keyEquivalent = "\r"
        primary.target = self
        primary.action = #selector(runSetup)
        moveButton.bezelStyle = .rounded
        moveButton.target = self
        moveButton.action = #selector(moveApp)
        let refresh = NSButton(title: "Recheck", target: self, action: #selector(recheck))
        refresh.bezelStyle = .rounded
        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 8
        let buttons = NSStackView(views: [spinner, NSView(), refresh, moveButton, primary])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 20, right: 24)
        [title, sub, banner, listStack, output, buttons].forEach { stack.addArrangedSubview($0) }
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -48),
            sub.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -48),
            output.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -48),
            banner.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -48),
        ])
    }

    func present(reason: String? = nil) {
        banner.stringValue = reason ?? ""
        banner.isHidden = reason == nil
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        recheck()
    }

    @objc func recheck() {
        let inApps = SetupState.runsFromApplications || !SetupState.isBundledApp
        moveButton.isHidden = inApps
        if !inApps {
            banner.isHidden = false
            banner.stringValue = "DevBox is running outside /Applications. Move it there first so the helper keeps a stable path."
        }
        let databaseCount = DevBoxApp.shared.inventory.count
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let checks = SetupState.checks(databaseCount: databaseCount)
            DispatchQueue.main.async { self?.render(checks) }
        }
    }

    private func render(_ checks: [SetupState.Check]) {
        listStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for check in checks {
            let icon = NSImageView(image: NSImage(systemSymbolName: check.ok ? "checkmark.circle.fill" : "circle.dashed",
                                                  accessibilityDescription: nil) ?? NSImage())
            icon.contentTintColor = check.ok ? .systemGreen : .tertiaryLabelColor
            let name = NSTextField(labelWithString: check.title)
            name.font = .systemFont(ofSize: 13, weight: .medium)
            let detail = NSTextField(labelWithString: check.detail)
            detail.textColor = .secondaryLabelColor
            let row = NSStackView(views: [icon, name, detail])
            row.spacing = 8
            listStack.addArrangedSubview(row)
        }
        let helperOK = checks.first?.ok == true
        primary.title = helperOK ? (checks.allSatisfy(\.ok) ? "Done" : "Finish Setup") : "Install Helper"
        if helperOK && checks.allSatisfy(\.ok) { UserDefaults.standard.set(true, forKey: SetupState.completedKey) }
    }

    @objc private func runSetup() {
        guard !busy else { return }
        if primary.title == "Done" {
            close()
            DevBoxApp.shared.openMainWindow()
            return
        }
        guard SetupState.gate.beginInstall(userInitiated: true) else { return }
        busy = true
        primary.isEnabled = false
        spinner.startAnimation(nil)
        output.stringValue = ""
        DispatchQueue.global(qos: .userInitiated).async {
            var result: OperationResult = .success("")
            var installed = false
            if !SetupState.helperReady() { result = SetupState.installHelper(); installed = result.ok }
            if result.ok { result = SetupState.finishSetup() }
            if installed {
                DispatchQueue.main.async { DevBoxApp.shared.startDefaultServices(showErrors: false) }
            }
            DispatchQueue.main.async {
                SetupState.gate.finish(ok: result.ok, message: result.message)
                self.busy = false
                self.primary.isEnabled = true
                self.spinner.stopAnimation(nil)
                self.output.textColor = result.ok ? .systemGreen : .systemRed
                self.output.stringValue = result.message
                if result.ok { UserDefaults.standard.set(true, forKey: SetupState.completedKey) }
                DevBoxApp.shared.reload(forceFresh: true, quiet: true)
                self.recheck()
            }
        }
    }

    @objc private func moveApp() {
        guard !busy else { return }
        busy = true
        spinner.startAnimation(nil)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = SetupState.moveToApplications()
            DispatchQueue.main.async {
                self.busy = false
                self.spinner.stopAnimation(nil)
                guard result.ok else { self.output.stringValue = result.message; return }
                let config = NSWorkspace.OpenConfiguration()
                config.createsNewApplicationInstance = true
                NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: result.message),
                                                   configuration: config) { _, _ in
                    DispatchQueue.main.async { NSApp.terminate(nil) }
                }
            }
        }
    }

    /// Launch hook: first run → open setup; daemon unreachable → open once
    /// with a banner. Never blocks launch, never shows a modal alert.
    static func checkAtLaunch() {
        if ProcessInfo.processInfo.environment["DEVBOX_SKIP_SETUP"] != nil { return }
        let firstRun = !UserDefaults.standard.bool(forKey: SetupState.completedKey)
        DispatchQueue.global(qos: .utility).async {
            let available = DaemonClient.isAvailable()
            let ready = available && !SetupState.helperOutdated()
            DispatchQueue.main.async {
                // Auto-present at most once per launch; never auto-install.
                guard SetupState.gate.shouldAutoPresent(helperReady: ready && !firstRun) else { return }
                if firstRun { shared.present() }
                else if !ready {
                    shared.present(reason: available
                        ? "A newer helper is bundled with this version of DevBox. Click Install Helper to update."
                        : "The DevBox helper isn't responding, so .test sites won't load. Click Install Helper to repair.")
                }
            }
        }
    }
}
