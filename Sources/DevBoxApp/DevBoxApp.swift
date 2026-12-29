import AppKit
import DevBoxCore

extension Notification.Name {
    static let devboxStateDidChange = Notification.Name("devboxStateDidChange")
}

/// An operation currently in flight for one database row.
enum PendingOp: String {
    case starting, stopping, restarting, updating, deleting

    var label: String {
        switch self {
        case .starting: return "Starting"
        case .stopping: return "Stopping"
        case .restarting: return "Restarting"
        case .updating: return "Updating"
        case .deleting: return "Deleting"
        }
    }
}

// AppKit UI because the Command Line Tools lack SwiftUI macro plugins.
// Explicit main instead of @main: without a main nib, @main's NSApplicationMain
// stub never wires the delegate and the status item never appears.

final class DevBoxApp: NSObject, NSApplicationDelegate, NSMenuDelegate, NSPopoverDelegate {
    static let shared = DevBoxApp()

    private var statusItem: NSStatusItem!
    private var contextMenu: NSMenu!
    private var pollTimer: Timer?
    private var reloadInFlight = false
    private var forceAfterReload = false
    private var shuttingDown = false

    private lazy var trayController = TrayPopoverController()
    private var popover: NSPopover?

    private func trayPopover() -> NSPopover {
        if let popover { return popover }
        let p = NSPopover()
        p.contentSize = NSSize(width: 360, height: 480)
        p.behavior = .transient
        p.contentViewController = trayController
        p.delegate = self
        popover = p
        return p
    }

    private(set) var inventory: [ManagedDB] = []
    private var engineAvailability: [String: Bool] = [:]
    private(set) var pendingOps: [String: PendingOp] = [:]
    private(set) var scanning = false

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { openMainWindow() }
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        UpdateMonitor.automatic = true
        configureMainMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem.button {
            updateStatusItemIcon()
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        if let url = Bundle.module.url(forResource: "AppIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = image
        }

        if let dir = ProcessInfo.processInfo.environment["DEVBOX_TRAY_CAPTURE_DIR"] {
            captureRealTray(to: dir)
        }

        contextMenu = NSMenu()
        contextMenu.delegate = self
        contextMenu.autoenablesItems = false
        NotificationCenter.default.addObserver(self, selector: #selector(webStateChanged),
                                               name: .devboxWebStateDidChange, object: nil)

        WebUIAction.run({ NodeProjectRunner.shared.discardUnmanagedRoutes() }) { result in
            if !result.ok { WebUIAction.alert("Could not clear old project routes", result.message) }
        }
        reload()
        startDefaultServices(showErrors: true)

        observeVisibility()
        startPolling()
        SetupAssistantController.checkAtLaunch()
    }

    /// Starts the user's default services. Web/DNS are deferred while the
    /// helper is missing or outdated (the old daemon would refuse to run the
    /// binaries as root); setup calls this again once Install Helper succeeds.
    func startDefaultServices(showErrors: Bool) {
        let saved = ServicePreferences.load()
        guard saved.startOnOpen else { return }
        WebUIAction.run({
            var preferences = saved
            if (preferences.nginx || preferences.dns) && !SetupState.helperReady() {
                preferences.nginx = false
                preferences.dns = false
            }
            return ServiceOrchestrator.startDefaults(preferences)
        }, onFinish: { [weak self] result in
            if showErrors && !result.ok { self?.presentError("Some startup services failed", result.message) }
            self?.reload(forceFresh: true, quiet: true)
        })
    }

    @objc func openSetup() {
        guard !shuttingDown else { return }
        SetupAssistantController.shared.present()
    }

    func applicationWillTerminate(_ notification: Notification) {
        removeVisibilityObservers()
    }

    private func configureMainMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)

        let appMenu = NSMenu(title: "DevBox")
        appItem.submenu = appMenu

        let settings = NSMenuItem(title: "Settings…", action: #selector(openPreferences), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(settings)
        let repair = NSMenuItem(title: "Repair Setup…", action: #selector(openSetup), keyEquivalent: "")
        repair.target = self
        appMenu.addItem(repair)
        appMenu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit DevBox", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        appMenu.addItem(quit)

        // Discoverable shortcuts; actions travel the responder chain to the
        // main window (MainWindowController) or the focused control.
        func entry(_ title: String, _ action: Selector, _ key: String,
                   _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            return item
        }
        func submenu(_ title: String, _ items: [NSMenuItem]) {
            let holder = NSMenuItem()
            let menu = NSMenu(title: title)
            items.forEach { menu.addItem($0) }
            holder.submenu = menu
            mainMenu.addItem(holder)
        }
        submenu("File", [
            entry("New Database…", #selector(MainWindowController.newInstance(_:)), "n"),
            entry("Add Service…", #selector(MainWindowController.addService(_:)), "n", [.command, .shift]),
        ])
        submenu("Edit", [
            entry("Undo", Selector(("undo:")), "z"),
            entry("Redo", Selector(("redo:")), "z", [.command, .shift]),
            NSMenuItem.separator(),
            entry("Cut", #selector(NSText.cut(_:)), "x"),
            entry("Copy", #selector(NSText.copy(_:)), "c"),
            entry("Paste", #selector(NSText.paste(_:)), "v"),
            entry("Select All", #selector(NSText.selectAll(_:)), "a"),
            NSMenuItem.separator(),
            entry("Find", #selector(MainWindowController.focusSearchField(_:)), "f"),
        ])
        submenu("View", [
            entry("Databases", #selector(MainWindowController.showDatabasesPage(_:)), "1"),
            entry("Sites", #selector(MainWindowController.showSitesPage(_:)), "2"),
            entry("Services", #selector(MainWindowController.showServicesPage(_:)), "3"),
            entry("Runtimes", #selector(MainWindowController.showRuntimesPage(_:)), "4"),
            NSMenuItem.separator(),
            entry("Refresh", #selector(MainWindowController.refreshAll(_:)), "r"),
            entry("Toggle Sidebar", #selector(NSSplitViewController.toggleSidebar(_:)), "s", [.command, .control]),
        ])
        NSApp.mainMenu = mainMenu
    }

    /// Runs the 5 s poll only while the menu, popover or main window is on
    /// screen; an idle tray app keeps no timer at all. The menu bar count then
    /// follows DevBox's own operations and the next time something is opened.
    func startPolling() {
        dispatchPrecondition(condition: .onQueue(.main))
        // Screens asleep / session inactive / app hidden override any stale
        // menu or popover flags: nothing is on screen, so never poll.
        let suspended = screensAsleep || sessionInactive || NSApp.isHidden
        let visible = !shuttingDown && !suspended
            && (menuOpen || popover?.isShown == true || MainWindowController.hasVisibleWindow)
        guard visible else {
            pollTimer?.invalidate()
            pollTimer = nil
            return
        }
        guard pollTimer == nil else { return }
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.reload(quiet: true)
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    var menuOpen = false
    private var screensAsleep = false
    private var sessionInactive = false
    private var visibilityObservers: [(NotificationCenter, NSObjectProtocol)] = []

    /// App hide/unhide, display sleep, fast-user-switch/lock and system wake
    /// all re-evaluate the poll timer; returning to screen forces a fresh scan.
    private func observeVisibility() {
        guard visibilityObservers.isEmpty else { return }
        let app = NotificationCenter.default
        let ws = NSWorkspace.shared.notificationCenter
        func on(_ center: NotificationCenter, _ name: Notification.Name, _ block: @escaping (DevBoxApp) -> Void) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                block(self)
            }
            visibilityObservers.append((center, token))
        }
        on(app, NSApplication.didHideNotification) { $0.startPolling() }
        on(app, NSApplication.didUnhideNotification) { $0.becameVisible() }
        on(ws, NSWorkspace.screensDidSleepNotification) { $0.screensAsleep = true; $0.startPolling() }
        on(ws, NSWorkspace.screensDidWakeNotification) { $0.screensAsleep = false; $0.becameVisible() }
        on(ws, NSWorkspace.sessionDidResignActiveNotification) { $0.sessionInactive = true; $0.startPolling() }
        on(ws, NSWorkspace.sessionDidBecomeActiveNotification) { $0.sessionInactive = false; $0.becameVisible() }
        on(ws, NSWorkspace.didWakeNotification) { $0.becameVisible() }
    }

    private func removeVisibilityObservers() {
        for (center, token) in visibilityObservers { center.removeObserver(token) }
        visibilityObservers.removeAll()
    }

    private func becameVisible() {
        startPolling()
        if pollTimer != nil { reload(forceFresh: true, quiet: true) }
    }

    // MARK: - Tray Click & Popover Handling

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            togglePopover()
            return
        }

        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            // AppKit sends menuWillOpen/menuNeedsUpdate to the delegate itself.
            statusItem.menu = contextMenu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            togglePopover()
        }
    }

    /// Debug: open the real popover and save one PNG per tab (DEVBOX_TRAY_CAPTURE_DIR).
    private func captureRealTray(to dir: String) {
        switch ProcessInfo.processInfo.environment["DEVBOX_TRAY_APPEARANCE"] {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
        let suffix = ProcessInfo.processInfo.environment["DEVBOX_TRAY_APPEARANCE"].map { "-\($0)" } ?? ""
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
            trayPopover().appearance = NSApp.appearance
            togglePopover()
            func shot(_ index: Int) {
                guard index < 5 else { exit(0) }
                trayController.debugSelectTab(index == 4 ? 3 : min(index, 2))
                if index == 3 { trayController.debugFocusSearch("bang") }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in
                    if let window = trayController.view.window,
                       let cg = CGWindowListCreateImage(.null, .optionIncludingWindow,
                                                        CGWindowID(window.windowNumber), [.bestResolution, .boundsIgnoreFraming]) {
                        let rep = NSBitmapImageRep(cgImage: cg)
                        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                        try? rep.representation(using: .png, properties: [:])?
                            .write(to: URL(fileURLWithPath: dir).appendingPathComponent("real-\(["overview", "databases", "sites", "sites-focused", "services"][index])\(suffix).png"))
                    }
                    shot(index + 1)
                }
            }
            shot(0)
        }
    }

    func togglePopover(openWindow: Bool = false) {
        guard !shuttingDown else { return }
        if openWindow {
            popover?.performClose(nil)
            openMainWindow()
            return
        }

        guard let button = statusItem.button else { return }
        let popover = trayPopover()
        if popover.isShown {
            popover.performClose(nil)
        } else {
            trayController.render()
            popover.animates = !DS.reduceMotion
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            reload(quiet: true)
            startPolling()
        }
    }

    private func updateStatusItemIcon() {
        guard let button = statusItem.button else { return }
        button.layer?.removeAnimation(forKey: "devbox.stopping")
        if shuttingDown {
            button.title = ""
            button.image = DS.menuBarPill("Stopping…")
            button.imagePosition = .imageOnly
            button.setAccessibilityLabel("DevBox, stopping services")
            guard !DS.reduceMotion else { return }
            button.wantsLayer = true
            let breathe = CABasicAnimation(keyPath: "opacity")
            breathe.toValue = 0.55
            breathe.duration = 0.8
            breathe.autoreverses = true
            breathe.repeatCount = .infinity
            breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            button.layer?.add(breathe, forKey: "devbox.stopping")
            return
        }
        let count = WebStateMonitor.shared.current?.runningCount(inventory: inventory)
            ?? inventory.filter(\.isRunning).count
        if let image = DS.logoImage("logo") ?? NSImage(systemSymbolName: "shippingbox.fill", accessibilityDescription: "DevBox") {
            image.size = NSSize(width: 17, height: 17)
            image.isTemplate = true
            button.image = image
        }
        button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        button.title = count > 0 ? " \(count)" : ""
        button.imagePosition = count > 0 ? .imageLeading : .imageOnly
        button.imageHugsTitle = true
        let summary = count == 1 ? "1 service running" : "\(count) services running"
        button.toolTip = "DevBox: \(summary)"
        button.setAccessibilityLabel("DevBox, \(summary)")
    }

    // MARK: - State

    /// `quiet` polls happen every 5 s and must not flash the loading UI.
    func reload(forceFresh: Bool = false, quiet: Bool = false) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !shuttingDown else { return }
        WebStateMonitor.shared.refresh(force: forceFresh)
        if reloadInFlight {
            if forceFresh { forceAfterReload = true }
            return
        }
        reloadInFlight = true
        if !quiet {
            scanning = true
            postState()
        }

        DBInventory.asyncReload(forceFresh: forceFresh) { [weak self] fresh in
            guard let self else { return }
            self.reloadInFlight = false
            self.scanning = false
            self.apply(fresh, announce: !quiet)
            if self.forceAfterReload {
                self.forceAfterReload = false
                self.reload(forceFresh: true)
            }
        }
    }

    private func apply(_ fresh: [ManagedDB], announce: Bool = true) {
        let availability = fresh.reduce(into: [String: Bool]()) { $0[$1.id] = $1.engineAvailable }
        let changed = fresh != inventory || availability != engineAvailability
        inventory = fresh
        engineAvailability = availability
        if changed || announce { postState() }
    }

    private var renderScheduled = false

    /// Coalesces bursts of DB/web changes into one notification + render on
    /// the next main-queue turn (still prompt: no delay beyond that turn).
    private func postState() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !renderScheduled else { return }
        renderScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.renderScheduled = false
            self.renderState()
        }
    }

    private func renderState() {
        updateStatusItemIcon()
        NotificationCenter.default.post(name: .devboxStateDidChange, object: nil)
        if popover?.isShown == true {
            trayController.render()
        }
        if menuOpen, let contextMenu {
            menuNeedsUpdate(contextMenu)
        }
    }

    @objc private func webStateChanged() { postState() }

    // MARK: - Operations

    func perform(_ op: PendingOp, for db: ManagedDB) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !shuttingDown, pendingOps[db.id] == nil else { return }
        pendingOps[db.id] = op
        postState()

        ServiceOperations.enqueue { [weak self] in
            let result: OperationResult
            switch op {
            case .starting:
                result = DBInventory.toggle(db, on: true)
            case .stopping:
                result = DBInventory.toggle(db, on: false)
            case .restarting:
                result = DBInventory.restart(db)
            case .deleting:
                result = Self.delete(db)
            case .updating:
                result = .failure("Database engines are updated in Runtimes")
            }

            DispatchQueue.main.async {
                guard let self else { return }
                if !self.shuttingDown && !result.ok {
                    self.presentError("\(op.label) failed", result.message)
                }
                self.finishPending(db.id)
                self.reload(forceFresh: true, quiet: true)
            }
        }
    }

    private static func delete(_ db: ManagedDB) -> OperationResult {
        guard let inst = Store.load().first(where: { "devbox-\($0.id)" == db.id }) else {
            return .failure("\(db.name) no longer exists")
        }
        do {
            try ServiceManager.deleteInstance(inst)
            return .success("Deleted \(db.name)")
        } catch {
            return .failure("Couldn't delete \(db.name): \(error.localizedDescription)")
        }
    }

    private func finishPending(_ id: String) {
        pendingOps.removeValue(forKey: id)
        postState()
    }

    private var alertShowing = false
    private var pendingErrors: [(title: String, message: String)] = []

    /// Errors arriving while an alert is up are queued and shown together in
    /// one follow-up alert instead of stacking nested modal sessions.
    private func presentError(_ title: String, _ message: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        pendingErrors.append((title, message))
        guard !alertShowing else { return }
        alertShowing = true
        while !pendingErrors.isEmpty {
            let batch = pendingErrors
            pendingErrors.removeAll()
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .warning
            if batch.count == 1 {
                alert.messageText = batch[0].title
                alert.informativeText = batch[0].message
            } else {
                alert.messageText = "\(batch.count) problems occurred"
                alert.informativeText = batch.map { "\($0.title)\n\($0.message)" }.joined(separator: "\n\n")
            }
            alert.runModal()
        }
        alertShowing = false
    }

    // MARK: - Status Bar Context Menu (Right Click & Quick Menu)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let open = NSMenuItem(title: "Open DevBox", action: #selector(openMainWindow), keyEquivalent: "o")
        open.image = DS.symbol("macwindow.on.rectangle", size: 13)
        open.target = self
        menu.addItem(open)

        do {
            let running = inventory.filter { $0.isRunning }.count
            var summary = inventory.isEmpty ? "No databases" : "\(running) running · \(inventory.count - running) stopped"
            if scanning { summary += " · scanning…" }
            let line = NSMenuItem(title: summary, action: nil, keyEquivalent: "")
            line.attributedTitle = NSAttributedString(string: summary, attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: NSColor.secondaryLabelColor,
            ])
            line.isEnabled = false
            menu.addItem(line)
        }
        menu.addItem(.separator())

        if let webStatus = WebStateMonitor.shared.current?.status,
           webStatus.siteCount > 0 || webStatus.nginxRunning {
            menu.addItem(sectionHeader("Web"))
            let web = NSMenuItem(
                title: "nginx · \(webStatus.siteCount) site(s) · .\(webStatus.tld)",
                action: #selector(openMainWindow),
                keyEquivalent: ""
            )
            web.image = DS.symbol("globe", size: 13, tint: webStatus.nginxRunning ? .systemGreen : .systemGray)
            web.target = self
            menu.addItem(web)
        }

        do {
            let startAll = NSMenuItem(title: "Start Everything", action: #selector(startEverything(_:)), keyEquivalent: "")
            startAll.image = DS.symbol("play.fill", size: 11, tint: .secondaryLabelColor)
            let stopAll = NSMenuItem(title: "Stop Everything", action: #selector(stopEverything(_:)), keyEquivalent: "")
            stopAll.image = DS.symbol("stop.fill", size: 11, tint: .secondaryLabelColor)
            for item in [startAll, stopAll] {
                item.target = self
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }

        if inventory.isEmpty {
            let empty = NSMenuItem(title: scanning ? "Scanning databases…" : "No databases yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            if !scanning {
                let hint = NSMenuItem(title: "Create one in the DevBox window", action: nil, keyEquivalent: "")
                hint.isEnabled = false
                menu.addItem(hint)
            }
        } else {
            var currentSource: ExternalSource?
            for db in inventory {
                if db.source != currentSource {
                    currentSource = db.source
                    menu.addItem(sectionHeader(db.source.displayName))
                }
                menu.addItem(databaseItem(for: db))
            }
        }

        menu.addItem(.separator())
        let preferences = NSMenuItem(title: "Settings…", action: #selector(openPreferences), keyEquivalent: ",")
        preferences.target = self
        menu.addItem(preferences)
        let quit = NSMenuItem(title: "Quit DevBox", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    private func sectionHeader(_ title: String) -> NSMenuItem {
        if #available(macOS 14.0, *) {
            return NSMenuItem.sectionHeader(title: title)
        }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.attributedTitle = NSAttributedString(string: title.uppercased(), attributes: [
            .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor,
            .kern: 0.8,
        ])
        item.isEnabled = false
        return item
    }

    private func trayImage(for db: ManagedDB, pending: PendingOp?) -> NSImage? {
        if pending != nil {
            return DS.symbol("circle.dotted", size: 12, tint: .systemOrange)
        }
        if !db.engineAvailable && !db.isRunning {
            return DS.symbol("exclamationmark.triangle.fill", size: 12, tint: .systemRed)
        }
        return DS.symbol(
            DS.engineSymbol(db.kind),
            fallback: DS.engineFallbackSymbol(db.kind),
            size: 12,
            tint: db.isRunning ? .systemGreen : .systemGray
        )
    }

    private func databaseItem(for db: ManagedDB) -> NSMenuItem {
        let pending = pendingOps[db.id]
        let item = NSMenuItem(title: db.name, action: #selector(toggleDB(_:)), keyEquivalent: "")
        item.attributedTitle = DS.menuTitle(
            db.name,
            secondary: ":\(db.port)",
            note: pending?.label ?? (!db.engineAvailable && !db.isRunning ? "Engine missing" : (db.isRunning ? "Running" : "Stopped"))
        )
        item.image = trayImage(for: db, pending: pending)
        item.representedObject = db
        item.submenu = databaseSubmenu(for: db, pending: pending)
        return item
    }

    private func databaseSubmenu(for db: ManagedDB, pending: PendingOp?) -> NSMenu {
        let sub = NSMenu()
        let start = NSMenuItem(title: "Start", action: #selector(trayStart(_:)), keyEquivalent: "")
        let stop = NSMenuItem(title: "Stop", action: #selector(trayStop(_:)), keyEquivalent: "")
        let restart = NSMenuItem(title: "Restart", action: #selector(trayRestart(_:)), keyEquivalent: "")
        start.isEnabled = pending == nil && !db.isRunning && db.engineAvailable
        stop.isEnabled = pending == nil && db.isRunning
        restart.isEnabled = pending == nil
        for entry in [start, stop, restart] {
            entry.target = self
            entry.representedObject = db
            sub.addItem(entry)
        }
        sub.addItem(.separator())

        let copy = NSMenuItem(title: "Copy Connection String", action: #selector(trayCopy(_:)), keyEquivalent: "c")
        copy.target = self
        copy.representedObject = db
        sub.addItem(copy)
        return sub
    }

    @objc private func toggleDB(_ sender: NSMenuItem) {
        guard let db = sender.representedObject as? ManagedDB,
              pendingOps[db.id] == nil else { return }
        perform(db.isRunning ? .stopping : .starting, for: db)
    }

    @objc private func startEverything(_ sender: NSMenuItem) {
        WebUIAction.run({ ServiceOrchestrator.startAll() }, onFinish: { [weak self] result in
            if !result.ok { self?.presentError("Start failed", result.message) }
            self?.reload(forceFresh: true, quiet: true)
        })
    }

    @objc private func stopEverything(_ sender: NSMenuItem) {
        WebUIAction.run({ ServiceOrchestrator.stopAll() }, onFinish: { [weak self] result in
            if !result.ok { self?.presentError("Stop failed", result.message) }
            self?.reload(forceFresh: true, quiet: true)
        })
    }

    @objc private func trayStart(_ sender: NSMenuItem) {
        guard let db = sender.representedObject as? ManagedDB else { return }
        perform(.starting, for: db)
    }

    @objc private func trayStop(_ sender: NSMenuItem) {
        guard let db = sender.representedObject as? ManagedDB else { return }
        perform(.stopping, for: db)
    }

    @objc private func trayRestart(_ sender: NSMenuItem) {
        guard let db = sender.representedObject as? ManagedDB else { return }
        perform(.restarting, for: db)
    }

    @objc private func trayCopy(_ sender: NSMenuItem) {
        guard let db = sender.representedObject as? ManagedDB else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(DBInventory.connectionString(db), forType: .string)
    }

    @objc func openMainWindow() {
        guard !shuttingDown else { return }
        MainWindowController.shared.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        reload(quiet: true)
        startPolling()
    }

    @objc func openPreferences() {
        guard !shuttingDown else { return }
        MainWindowController.shared.showSettingsPage()
        openMainWindow()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !shuttingDown else { return .terminateLater }
        shuttingDown = true
        pollTimer?.invalidate()
        pollTimer = nil
        popover?.performClose(nil)
        // Nothing in the windows works while quitting; the menu bar pill reports progress.
        sender.hide(nil)
        updateStatusItemIcon()
        ServiceOperations.shutdown {
            let result = ServiceOrchestrator.stopAll()
            DispatchQueue.main.async {
                guard result.ok else {
                    self.cancelQuit(sender, reason: result.message)
                    return
                }
                QuickTunnelController.shared.stop { stopped in
                    if stopped {
                        sender.reply(toApplicationShouldTerminate: true)
                    } else {
                        self.cancelQuit(sender, reason: "The public tunnel is still running. Stop it and quit again.")
                    }
                }
            }
        }
        return .terminateLater
    }

    private func cancelQuit(_ sender: NSApplication, reason: String) {
        shuttingDown = false
        ServiceOperations.resume()
        updateStatusItemIcon()
        startPolling()
        sender.reply(toApplicationShouldTerminate: false)
        sender.unhide(nil)
        presentError("DevBox is still open", reason)
        reload(forceFresh: true)
    }

    // MARK: - NSMenuDelegate

    /// Renders cached inventory immediately (menuNeedsUpdate) and refreshes
    /// asynchronously; postState rebuilds the open menu when fresh data lands.
    func menuWillOpen(_ menu: NSMenu) {
        dispatchPrecondition(condition: .onQueue(.main))
        menuOpen = true
        startPolling()
        reload(quiet: true)
    }

    func menuDidClose(_ menu: NSMenu) {
        menuOpen = false
        startPolling()
    }

    // MARK: - NSPopoverDelegate

    func popoverDidClose(_ notification: Notification) {
        trayController.discardRows()
        startPolling()
    }
}
