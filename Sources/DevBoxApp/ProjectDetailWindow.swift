import AppKit
import DevBoxCore

/// A sheet keeps project actions next to the site without changing the
/// dashboard's navigation or starting any service implicitly.
final class ProjectDetailWindowController: NSWindowController, NSTabViewDelegate, NSSearchFieldDelegate, NSMenuDelegate {
    private var site: Site
    private let changePHP: (Site, String?) -> Void
    private var connections = ProjectConnections()
    private var connectionsLoaded = false
    private var connectionsDirty = false
    private var saving = false
    private var nodeBusy = false
    private var openChoiceMenus = Set<ObjectIdentifier>()
    private var connectionRefreshPending = false
    private var runtimeRefreshPending = false
    private struct ConnectionChoices: Equatable {
        let inventory: [ManagedDB]
        let connections: ProjectConnections
    }
    private var lastConnectionChoices: ConnectionChoices?
    private struct NodeChoices: Equatable {
        let pinned: String?
        let versions: [String]
    }
    private var lastNodeChoices: NodeChoices?
    private var logGeneration = 0
    private var sourceGeneration = 0
    private var logLoading = false
    private var logContent: SiteLogContent = .missing
    private var sources: [SiteLogSource] = []

    private let database = NSPopUpButton()
    private let redis = NSPopUpButton()
    private let php = NSPopUpButton()
    private let node = NSPopUpButton()
    private let status = NSTextField(wrappingLabelWithString: "Loading project settings…")
    private let subtitle = NSTextField(labelWithString: "")
    private let save = NSButton(title: "Save Connections", target: nil, action: nil)
    private let copy = NSButton(title: "Copy Laravel .env", target: nil, action: nil)
    private let source = NSPopUpButton()
    private let search = NSSearchField()
    private let logHint = NSTextField(wrappingLabelWithString: "")
    private let logText = NSTextView()
    private let doctorText = NSTextView()
    private let runDoctor = NSButton(title: "Run Doctor", target: nil, action: nil)
    private let tabs = NSTabView()

    init(site: Site, changePHP: @escaping (Site, String?) -> Void) {
        self.site = site
        self.changePHP = changePHP
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 430),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Project Details"
        super.init(window: window)
        build()
        NotificationCenter.default.addObserver(self, selector: #selector(inventoryChanged),
                                               name: .devboxStateDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(webStateChanged),
                                               name: .devboxWebStateDidChange, object: nil)
        refreshRuntimeChoices()
        loadConnections()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { NotificationCenter.default.removeObserver(self) }

    private func build() {
        guard let content = window?.contentView else { return }
        let title = NSTextField(labelWithString: site.name)
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        title.lineBreakMode = .byTruncatingMiddle
        subtitle.stringValue = "\(LaravelEnvironment.siteURL(site: site, settings: WebStateMonitor.shared.current?.settings))  ·  \(site.framework.displayName)"
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        subtitle.lineBreakMode = .byTruncatingMiddle
        let header = NSStackView(views: [title, subtitle])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 3

        let open = NSButton(title: "Open Site", target: self, action: #selector(openSite))
        let terminal = NSButton(title: "Terminal", target: self, action: #selector(openTerminal))
        let finder = NSButton(title: "Finder", target: self, action: #selector(revealSite))
        let actions = NSStackView(views: [open, terminal, finder])
        actions.spacing = 6

        tabs.delegate = self
        tabs.tabViewType = .topTabsBezelBorder
        addTab("Project", view: projectPage())
        addTab("Logs", view: logsPage())
        addTab("Doctor", view: doctorPage())

        let done = NSButton(title: "Done", target: self, action: #selector(closeSheet))
        done.keyEquivalent = "\u{1b}"
        for view in [header, actions, tabs, done] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            header.trailingAnchor.constraint(lessThanOrEqualTo: actions.leadingAnchor, constant: -12),
            actions.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            actions.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            tabs.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
            tabs.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            tabs.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            tabs.bottomAnchor.constraint(equalTo: done.topAnchor, constant: -10),
            done.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            done.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
    }

    private func addTab(_ title: String, view: NSView) {
        let item = NSTabViewItem(identifier: title)
        item.label = title
        item.view = view
        tabs.addTabViewItem(item)
    }

    private func projectPage() -> NSView {
        let view = NSView()
        for (popup, label) in [(database, "Database"), (redis, "Redis"), (php, "PHP"), (node, "Node")] {
            popup.setAccessibilityLabel(label)
            popup.widthAnchor.constraint(equalToConstant: 285).isActive = true
        }
        database.target = self
        database.action = #selector(connectionsChanged)
        redis.target = self
        redis.action = #selector(connectionsChanged)
        php.target = self
        php.action = #selector(phpChanged)
        node.target = self
        node.action = #selector(nodeChanged)
        for popup in [database, redis, php, node] { popup.menu?.delegate = self }
        let box = FormBoxView(rows: [("Database", database), ("Redis", redis), ("PHP", php), ("Node", node)])
        status.font = .systemFont(ofSize: 11.5)
        status.textColor = .secondaryLabelColor
        status.maximumNumberOfLines = 2
        save.target = self
        save.action = #selector(saveConnections)
        copy.target = self
        copy.action = #selector(copyEnvironment)
        let actions = NSStackView(views: [save, copy])
        actions.spacing = 8
        for subview in [box, status, actions] as [NSView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
            box.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
            box.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            status.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            status.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            status.topAnchor.constraint(equalTo: box.bottomAnchor, constant: 7),
            actions.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            actions.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 7),
            actions.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -8),
        ])
        database.isEnabled = false
        redis.isEnabled = false
        save.isEnabled = false
        copy.isEnabled = false
        return view
    }

    private func logsPage() -> NSView {
        let view = NSView()
        source.setAccessibilityLabel("Log source")
        source.target = self
        source.action = #selector(sourceChanged)
        source.widthAnchor.constraint(equalToConstant: 200).isActive = true
        search.placeholderString = "Filter last 500 lines"
        search.setAccessibilityLabel("Filter logs")
        search.delegate = self
        search.target = self
        search.action = #selector(filterLogs)
        search.sendsSearchStringImmediately = true
        let refresh = NSButton(title: "Refresh", target: self, action: #selector(refreshLogs))
        let controls = NSStackView(views: [source, search, refresh])
        controls.orientation = .horizontal
        controls.spacing = 8
        search.setContentHuggingPriority(.defaultLow, for: .horizontal)
        logHint.font = .systemFont(ofSize: 11)
        logHint.textColor = .secondaryLabelColor
        logHint.maximumNumberOfLines = 2
        let scroll = textScroll(logText)
        for subview in [controls, logHint, scroll] as [NSView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            controls.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            controls.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            controls.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            logHint.topAnchor.constraint(equalTo: controls.bottomAnchor, constant: 6),
            logHint.leadingAnchor.constraint(equalTo: controls.leadingAnchor),
            logHint.trailingAnchor.constraint(equalTo: controls.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: logHint.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: controls.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: controls.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -10),
        ])
        logHint.stringValue = "Choose a log and refresh. nginx and PHP logs are shared across sites."
        logText.string = "Open Logs to load recent entries."
        return view
    }

    private func doctorPage() -> NSView {
        let view = NSView()
        runDoctor.target = self
        runDoctor.action = #selector(diagnose)
        let hint = NSTextField(labelWithString: "Check the web server, document root, DNS, PHP and URL configuration.")
        hint.font = .systemFont(ofSize: 11.5)
        hint.textColor = .secondaryLabelColor
        hint.lineBreakMode = .byTruncatingTail
        let header = NSStackView(views: [runDoctor, hint])
        header.spacing = 10
        let scroll = textScroll(doctorText)
        doctorText.string = "Run Doctor to check this site. This does not change your project or services."
        for subview in [header, scroll] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -10),
        ])
        return view
    }

    private func textScroll(_ text: NSTextView) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        text.isEditable = false
        text.isSelectable = true
        text.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        text.textColor = .textColor
        text.backgroundColor = .textBackgroundColor
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.textContainer?.widthTracksTextView = true
        text.autoresizingMask = [.width]
        scroll.documentView = text
        return scroll
    }

    private func loadConnections() {
        let selectedSite = site
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try ProjectConnectionsStore().load(site: selectedSite) }
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let value):
                    self.connections = value
                    self.connectionsLoaded = true
                    self.status.stringValue = "Connections are saved in DevBox. Credentials are not stored or changed."
                    self.refreshConnectionChoices()
                case .failure(let error):
                    self.status.stringValue = error.localizedDescription
                }
            }
        }
    }

    @objc private func inventoryChanged() { if connectionsLoaded && !saving { refreshConnectionChoices() } }

    @objc private func webStateChanged() {
        if let current = WebStateMonitor.shared.current?.sites.first(where: {
            $0.name == site.name && $0.path == site.path
        }) {
            site = current
            subtitle.stringValue = "\(LaravelEnvironment.siteURL(site: site, settings: WebStateMonitor.shared.current?.settings))  ·  \(site.framework.displayName)"
            refreshRuntimeChoices()
        }
    }

    private func refreshConnectionChoices() {
        guard openChoiceMenus.isEmpty else { connectionRefreshPending = true; return }
        let inventory = DevBoxApp.shared.inventory
        func fill(_ popup: NSPopUpButton, selected: String?, candidates: [ManagedDB]) {
            popup.removeAllItems()
            popup.addItem(withTitle: "Not connected")
            for db in candidates {
                popup.addItem(withTitle: "\(db.name)  ·  \(db.kind.displayName) :\(db.port)\(db.isRunning ? "" : " (stopped)")")
                popup.lastItem?.representedObject = db.id
            }
            if let selected {
                if let item = popup.itemArray.first(where: { ($0.representedObject as? String) == selected }) {
                    popup.select(item)
                } else {
                    popup.addItem(withTitle: "Unavailable — choose another")
                    popup.lastItem?.representedObject = selected
                    popup.selectItem(at: popup.numberOfItems - 1)
                }
            }
        }
        let choices = ConnectionChoices(inventory: inventory, connections: connections)
        if choices != lastConnectionChoices {
            lastConnectionChoices = choices
            fill(database, selected: connections.databaseID, candidates: inventory.filter { $0.kind != .redis })
            fill(redis, selected: connections.redisID, candidates: inventory.filter { $0.kind == .redis })
        }
        database.isEnabled = connectionsLoaded && !saving
        redis.isEnabled = connectionsLoaded && !saving
        copy.isEnabled = connectionsLoaded && !saving
        save.isEnabled = connectionsLoaded && !saving
    }

    private func refreshRuntimeChoices() {
        guard openChoiceMenus.isEmpty else { runtimeRefreshPending = true; return }
        let snapshot = WebStateMonitor.shared.current
        php.removeAllItems()
        let defaultVersion = snapshot?.settings.defaultPHP ?? ""
        php.addItem(withTitle: defaultVersion.isEmpty ? "Default" : "Default (\(defaultVersion))")
        for version in snapshot?.php.map(\.version) ?? [] {
            php.addItem(withTitle: version)
            php.lastItem?.representedObject = version
        }
        if let pinned = snapshot?.settings.phpPins[site.name] {
            if let item = php.itemArray.first(where: { ($0.representedObject as? String) == pinned }) {
                php.select(item)
            } else {
                php.addItem(withTitle: "\(pinned) (not installed)")
                php.lastItem?.representedObject = pinned
                php.selectItem(at: php.numberOfItems - 1)
            }
        }
        php.isEnabled = snapshot != nil

        let file = URL(fileURLWithPath: site.path).appendingPathComponent(".node-version")
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? 0
        let pinned = size > 0 && size < 4096
            ? (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil
        let choices = NodeChoices(pinned: pinned, versions: NodeManager.installed().map(\.version))
        if choices != lastNodeChoices {
            lastNodeChoices = choices
            node.removeAllItems()
            node.addItem(withTitle: "No project pin")
            for version in choices.versions {
                node.addItem(withTitle: version)
                node.lastItem?.representedObject = version
            }
            if let pinned, !pinned.isEmpty {
                if let item = node.itemArray.first(where: { ($0.representedObject as? String) == pinned }) {
                    node.select(item)
                } else {
                    node.addItem(withTitle: "\(pinned) (not installed by DevBox)")
                    node.lastItem?.representedObject = pinned
                    node.selectItem(at: node.numberOfItems - 1)
                }
            }
        }
        node.isEnabled = !nodeBusy && (node.numberOfItems > 1 || FileManager.default.fileExists(atPath: file.path))
        node.toolTip = "Changes .node-version. Activate it with a compatible Node version manager."
    }

    func menuWillOpen(_ menu: NSMenu) {
        if [database, redis, php, node].contains(where: { $0.menu === menu }) {
            openChoiceMenus.insert(ObjectIdentifier(menu))
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        guard [database, redis, php, node].contains(where: { $0.menu === menu }) else { return }
        openChoiceMenus.remove(ObjectIdentifier(menu))
        guard openChoiceMenus.isEmpty, connectionRefreshPending || runtimeRefreshPending else { return }
        let refreshConnections = connectionRefreshPending
        let refreshRuntime = runtimeRefreshPending
        connectionRefreshPending = false
        runtimeRefreshPending = false
        // Rebuilding synchronously here can replace the selected item before
        // the popup dispatches its action.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if refreshConnections { self.refreshConnectionChoices() }
            if refreshRuntime { self.refreshRuntimeChoices() }
        }
    }

    @objc private func connectionsChanged() {
        connections = ProjectConnections(databaseID: database.selectedItem?.representedObject as? String,
                                         redisID: redis.selectedItem?.representedObject as? String)
        connectionsDirty = true
        status.stringValue = "Unsaved changes. Save connections before closing."
    }

    @objc private func saveConnections() {
        guard connectionsLoaded, !saving else { return }
        let selectedSite = site
        let selected = connections
        saving = true
        refreshConnectionChoices()
        status.stringValue = "Saving connections…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try ProjectConnectionsStore().save(site: selectedSite, connections: selected) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.saving = false
                switch result {
                case .success:
                    self.connectionsDirty = false
                    self.status.stringValue = "Connections saved. No passwords were stored."
                case .failure(let error): self.status.stringValue = error.localizedDescription
                }
                self.refreshConnectionChoices()
            }
        }
    }

    @objc private func copyEnvironment() {
        do {
            let snippet = try LaravelEnvironment.render(site: site, connections: connections,
                                                         inventory: DevBoxApp.shared.inventory,
                                                         settings: WebStateMonitor.shared.current?.settings)
            WebUIAction.copy(snippet)
            status.stringValue = "Copied. Set database credentials yourself; your .env was not changed."
        } catch {
            status.stringValue = error.localizedDescription
        }
    }

    @objc private func phpChanged() {
        changePHP(site, php.selectedItem?.representedObject as? String)
    }

    @objc private func nodeChanged() {
        let version = node.selectedItem?.representedObject as? String
        let nodeFile = (site.path as NSString).appendingPathComponent(".node-version")
        guard version != nil || FileManager.default.fileExists(atPath: nodeFile) else {
            lastNodeChoices = nil
            refreshRuntimeChoices()
            return
        }
        let alert = NSAlert()
        alert.messageText = version == nil ? "Remove .node-version?" : "Change .node-version?"
        alert.informativeText = "This changes the .node-version file in this project. Your shell must use a compatible Node version manager."
        alert.addButton(withTitle: version == nil ? "Remove" : "Write")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else {
            lastNodeChoices = nil
            refreshRuntimeChoices()
            return
        }
        let path = site.path
        nodeBusy = true
        lastNodeChoices = nil
        refreshRuntimeChoices()
        WebUIAction.run({
            let result = NodeManager.pin(sitePath: path, version: version)
            if version == nil && FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent(".node-version")) {
                return .failure("Couldn't remove .node-version.")
            }
            return result
        }, onFinish: { [weak self] result in
            guard let self else { return }
            self.nodeBusy = false
            self.status.stringValue = result.ok ? "Node project pin updated." : result.message
            self.refreshRuntimeChoices()
        })
    }

    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        if tabViewItem?.identifier as? String == "Logs" { refreshLogs() }
    }

    @objc private func refreshLogs() {
        let previous = source.selectedItem?.representedObject as? String
        let selectedSite = site
        sourceGeneration += 1
        let generation = sourceGeneration
        logGeneration += 1
        logLoading = true
        source.isEnabled = false
        logText.string = "Loading log sources…"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let sources = SiteLogs.sources(site: selectedSite)
            DispatchQueue.main.async {
                guard let self, self.sourceGeneration == generation else { return }
                self.sources = sources
                self.source.removeAllItems()
                for entry in sources {
                    self.source.addItem(withTitle: entry.title)
                    self.source.lastItem?.representedObject = entry.path
                }
                if let previous, let item = self.source.itemArray.first(where: { ($0.representedObject as? String) == previous }) {
                    self.source.select(item)
                }
                self.source.isEnabled = true
                self.sourceChanged()
            }
        }
    }

    @objc private func sourceChanged() {
        guard source.indexOfSelectedItem >= 0, source.indexOfSelectedItem < sources.count else { return }
        let selected = sources[source.indexOfSelectedItem]
        logHint.stringValue = selected.shared
            ? "Shared log, may include other sites. Showing up to 500 lines / 1 MiB."
            : "Project log. Showing up to 500 lines / 1 MiB."
        logText.string = "Loading log…"
        logLoading = true
        logGeneration += 1
        let generation = logGeneration
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let content = SiteLogs.read(path: selected.path)
            DispatchQueue.main.async {
                guard let self, self.logGeneration == generation else { return }
                self.logLoading = false
                self.logContent = content
                self.renderLog()
            }
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSSearchField === search { renderLog() }
    }

    @objc private func filterLogs() { renderLog() }

    private func renderLog() {
        guard !logLoading else { return }
        switch logContent {
        case .content(let text):
            let query = search.stringValue
            let lines = query.isEmpty ? text : text.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { $0.localizedCaseInsensitiveContains(query) }.joined(separator: "\n")
            logText.string = lines.isEmpty ? "No matching log lines." : lines
        case .missing:
            logText.string = "Log file not found. It will appear after the application or service writes a log."
        case .empty:
            logText.string = "This log is empty."
        case .unreadable:
            logText.string = "This log cannot be read. Check its permissions and ensure it is a regular file."
        }
        logText.scrollToEndOfDocument(nil)
    }

    @objc private func diagnose() {
        runDoctor.isEnabled = false
        doctorText.string = "Checking this site…"
        let selectedSite = site
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let settings = WebSettings.load()
            let status = WebServer.status(settings, siteCount: 1)
            let checks = Doctor.siteChecks(selectedSite, settings: settings, status: status)
            let report = checks.map { check in
                let hint = check.hint.map { "\n    \($0)" } ?? ""
                return "\(check.ok ? "OK" : "CHECK")  \(check.name): \(check.detail)\(hint)"
            }.joined(separator: "\n\n")
            DispatchQueue.main.async {
                guard let self else { return }
                self.doctorText.string = report
                self.runDoctor.isEnabled = true
            }
        }
    }

    @objc private func openSite() {
        WebUIAction.openSite(site, settings: WebStateMonitor.shared.current?.settings ?? WebSettings.load())
    }

    @objc private func revealSite() {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: site.path)
    }

    @objc private func openTerminal() {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
            status.stringValue = "Terminal.app could not be found."
            return
        }
        NSWorkspace.shared.open([URL(fileURLWithPath: site.path, isDirectory: true)], withApplicationAt: app,
                                configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
            if let error {
                DispatchQueue.main.async { self?.status.stringValue = "Could not open Terminal: \(error.localizedDescription)" }
            }
        }
    }

    @objc private func closeSheet() {
        guard let window, let parent = window.sheetParent else { return }
        guard !saving else { return }
        if connectionsDirty {
            let alert = NSAlert()
            alert.messageText = "Discard unsaved connections?"
            alert.informativeText = "Your changes to the database and Redis selections have not been saved."
            alert.addButton(withTitle: "Discard")
            alert.addButton(withTitle: "Keep Editing")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        parent.endSheet(window)
    }
}
