import AppKit
import DevBoxCore

// MARK: - Shared Helpers

enum WebUIAction {
    static func portField(_ value: Int, label: String) -> NSTextField {
        let field = NSTextField(string: String(value))
        field.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        field.setAccessibilityLabel(label)
        field.widthAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true
        return field
    }

    static func run(_ work: @escaping () -> OperationResult,
                    onFinish: @escaping (OperationResult) -> Void) {
        let accepted = ServiceOperations.enqueue {
            let result = work()
            DispatchQueue.main.async {
                guard !ServiceOperations.isClosing else { return }
                onFinish(result)
            }
        }
        if !accepted { onFinish(.failure("DevBox is stopping services before quitting")) }
    }

    private static var alertShowing = false
    private static var pendingAlerts: [(title: String, message: String)] = []

    /// Main-thread only. Alerts raised while one is up are queued and shown
    /// after it closes instead of stacking nested modal sessions.
    static func alert(_ title: String, _ message: String) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { alert(title, message) }
            return
        }
        pendingAlerts.append((title, message))
        guard !alertShowing else { return }
        alertShowing = true
        defer { alertShowing = false }
        while !pendingAlerts.isEmpty {
            let batch = pendingAlerts
            pendingAlerts.removeAll()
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
    }

    static func open(_ url: String) {
        guard let target = URL(string: url) else { return }
        NSWorkspace.shared.open(target)
    }

    static func prepareSite(_ site: Site, onFinish: @escaping (OperationResult) -> Void) {
        guard site.framework.isNode else { onFinish(.success("Site ready")); return }
        run({
            guard WebServer.status(WebSettings.load(), phpVersions: [], siteCount: 0, probePHP: false).nginxRunning else {
                return .failure("Start the web server in Services, then try again.")
            }
            return NodeProjectRunner.shared.start(site)
        }, onFinish: { result in
            WebStateMonitor.shared.refresh(force: true)
            onFinish(result)
        })
    }

    static func saveSiteSettings(_ updated: WebSettings, previous: WebSettings) -> OperationResult {
        guard updated.save(replacing: previous) else { return .failure("Couldn't save site settings.") }
        let result = WebServer.reload(updated)
        guard result.ok else {
            guard previous.save(replacing: updated), WebServer.reload(previous).ok else {
                return .failure("\(result.message) Could not fully restore the previous settings.")
            }
            return .failure("\(result.message) Previous settings restored.")
        }
        PHPManager.syncCLILinks(settings: updated)
        return result
    }

    static func openSite(_ site: Site, settings: WebSettings) {
        prepareSite(site) { result in
            guard result.ok else { alert("Could not start \(site.name)", result.message); return }
            let current = site.framework.isNode ? WebSettings.load() : settings
            open(LaravelEnvironment.siteURL(site: site, settings: current))
        }
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: - Sites Pane (macOS 27 Pro Design)

final class SitesTabController: NSViewController, PageAccessoryProviding {
    private let tunnelController: QuickTunnelController
    private var tableView: DatabaseTableView!
    private lazy var parkButton = DS.pageActionButton("Add Site", target: self, action: #selector(parkMenuClicked))
    private lazy var tunnelLauncher = DS.textButton("Public Tunnel", symbol: "globe", target: self, action: #selector(showTunnel))
    private let tunnelPopover = NSPopover()
    var filters: [NSView] { [filterTabs] }
    var accessoryViews: [NSView] { [tunnelLauncher, parkButton] }
    private var emptyState: EmptyStateView!
    private var siteListBox: GroupedListBox!
    private var phpVersions: [String] = []
    private var projectDetails: ProjectDetailWindowController?
    var onResultCount: ((Int, Int) -> Void)?
    var onClearSearch: (() -> Void)?
    private lazy var filterTabs = PageTabBar(titles: ["All", "HTTPS", "HTTP"], style: .filter,
                                             target: self, action: #selector(filterChanged(_:)))
    private let tunnelSite = NSPopUpButton()
    private let tunnelButton = NSButton(title: "Start", target: nil, action: nil)
    private let tunnelCopy = NSButton(title: "Copy URL", target: nil, action: nil)
    private let tunnelStatus = NSTextField(labelWithString: "Stopped")
    private let tunnelURL = NSTextField(labelWithString: "")

    private var sites: [Site] = []
    private var tunnelTargets: [QuickTunnel.Target] = []
    private var nodeBusy = Set<String>()
    private var displayedSites: [Site] = []
    private var filterQuery: String = ""
    private var secureFilterIndex: Int = 0
    private var settings = WebSettings.load()
    var onSummaryUpdate: ((String, Bool) -> Void)?

    init(tunnelController: QuickTunnelController = .shared) {
        self.tunnelController = tunnelController
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        tunnelController = .shared
        super.init(coder: coder)
    }

    override func loadView() {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 500))

        filterTabs.select(0)
        filterTabs.setAccessibilityLabel("Site security")
        parkButton.toolTip = "Add a folder or project, or manage parked folders"
        configureTunnelPopover()

        // Table View
        tableView = DatabaseTableView(frame: NSRect(x: 0, y: 0, width: 720, height: 400))
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("site"))
        column.title = "Sites"
        column.width = 720
        column.minWidth = 300
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.rowHeight = DS.rowHeight
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.gridStyleMask = .solidHorizontalGridLineMask
        tableView.gridColor = DS.line
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(rowDoubleClicked)
        tableView.menuProvider = { [weak self] row in self?.siteMenu(forRow: row) }
        tableView.autoresizingMask = [.width]

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.verticalScrollElasticity = .allowed
        let siteBox = GroupedListBox(frame: .zero)
        siteBox.embed(scroll)
        siteBox.setRows(0, rowHeight: DS.rowHeight)
        siteListBox = siteBox
        content.addSubview(siteBox)

        // Empty state
        emptyState = EmptyStateView(frame: .zero)
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        emptyState.isHidden = true
        content.addSubview(emptyState)

        NSLayoutConstraint.activate([
            siteBox.topAnchor.constraint(equalTo: content.topAnchor),
            siteBox.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: DS.pageInset),
            siteBox.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -DS.pageInset),
            siteBox.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -DS.pageInset),

            emptyState.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            emptyState.topAnchor.constraint(equalTo: content.topAnchor),
            emptyState.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])

        view = content
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(self, selector: #selector(siteSnapshotChanged),
                                               name: .devboxWebStateDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(tunnelChanged),
                                               name: QuickTunnelController.didChange, object: tunnelController)
        NotificationCenter.default.addObserver(self, selector: #selector(nodeStateChanged),
                                               name: NodeProjectRunner.didChange, object: nil)
        tunnelChanged()
        emptyState.configure(
            symbol: "globe",
            title: "No sites yet",
            detail: "Choose your projects folder. Every project inside opens at <name>.\(settings.tld).",
            actionTitle: "Park Folder…",
            action: { [weak self] in self?.parkClicked() }
        )
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        tableView.sizeLastColumnToFit()
    }

    func setFilterText(_ text: String) {
        let query = text.lowercased()
        guard query != filterQuery else {
            onResultCount?(displayedSites.count, sites.count)
            return
        }
        filterQuery = query
        applyFilters(resetScroll: true)
    }

    @objc private func filterChanged(_ sender: NSButton) {
        filterTabs.select(sender.tag)
        secureFilterIndex = sender.tag
        applyFilters(resetScroll: true)
    }

    private func applyFilters(refreshRows: Bool = false, resetScroll: Bool = false) {
        let filteredSites = sites.filter { site in
            if !filterQuery.isEmpty {
                let matches = site.name.lowercased().contains(filterQuery) ||
                              LaravelEnvironment.siteURL(site: site, settings: settings).lowercased().contains(filterQuery) ||
                              site.framework.displayName.lowercased().contains(filterQuery)
                guard matches else { return false }
            }
            switch secureFilterIndex {
            case 1: return site.secured
            case 2: return !site.secured
            default: return true
            }
        }
        let rowsChanged = filteredSites != displayedSites
        if rowsChanged || refreshRows {
            let selectedName = displayedSites.indices.contains(tableView.selectedRow)
                ? displayedSites[tableView.selectedRow].name : nil
            displayedSites = filteredSites
            siteListBox.setRows(displayedSites.count, rowHeight: DS.rowHeight)
            tableView.reloadData()
            if let selectedName, let row = displayedSites.firstIndex(where: { $0.name == selectedName }) {
                tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            } else {
                tableView.deselectAll(nil)
            }
        }
        if (rowsChanged || resetScroll), let scroll = tableView.enclosingScrollView {
            // Resolve the new viewport before constraining its origin. A shorter
            // table can otherwise keep a clip origin beyond the last remaining row.
            view.layoutSubtreeIfNeeded()
            let clip = scroll.contentView
            var bounds = clip.bounds
            if resetScroll { bounds.origin.y = 0 }
            clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
            scroll.reflectScrolledClipView(clip)
        }
        onResultCount?(displayedSites.count, sites.count)
        emptyState.isHidden = !displayedSites.isEmpty
        guard displayedSites.isEmpty else { return }
        if sites.isEmpty {
            emptyState.configure(symbol: "globe", title: "No sites yet",
                                 detail: "Choose your projects folder. Every project inside opens at <name>.\(settings.tld).",
                                 actionTitle: "Park Folder…", action: { [weak self] in self?.parkClicked() })
        } else {
            emptyState.configure(symbol: "magnifyingglass", title: "No matching sites",
                                 detail: "Try a different search or switch the filter back to All.",
                                 actionTitle: "Show All", action: { [weak self] in
                                     guard let self else { return }
                                     self.filterQuery = ""
                                     self.filterTabs.select(0)
                                     self.secureFilterIndex = 0
                                     self.onClearSearch?()
                                     self.applyFilters(resetScroll: true)
                                 })
        }
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    func reload() {
        WebStateMonitor.shared.refresh(force: true)
        siteSnapshotChanged()
    }

    @objc private func siteSnapshotChanged() {
        guard isViewLoaded, let snapshot = WebStateMonitor.shared.current else { return }
        let versions = snapshot.php.map(\.version)
        let refreshRows = versions != phpVersions || snapshot.settings.defaultPHP != settings.defaultPHP
            || snapshot.settings.phpPins != settings.phpPins || snapshot.settings.httpPort != settings.httpPort
            || snapshot.settings.httpsPort != settings.httpsPort
        phpVersions = versions
        settings = snapshot.settings
        if sites != snapshot.sites {
            sites = snapshot.sites
        }
        let targets = QuickTunnel.targets(sites: snapshot.sites, settings: snapshot.settings)
        if targets != tunnelTargets {
            let selectedID = (tunnelSite.selectedItem?.representedObject as? QuickTunnel.Target)?.id
            tunnelTargets = targets
            tunnelSite.removeAllItems()
            for target in tunnelTargets {
                tunnelSite.addItem(withTitle: target.title)
                tunnelSite.lastItem?.representedObject = target
            }
            if let selectedID,
               let item = tunnelSite.itemArray.first(where: {
                   ($0.representedObject as? QuickTunnel.Target)?.id == selectedID
               }) {
                tunnelSite.select(item)
            }
            tunnelChanged()
        }
        applyFilters(refreshRows: refreshRows)

        let secured = sites.filter(\.secured).count
        onSummaryUpdate?(sites.isEmpty ? "" : "\(sites.count) sites · \(secured) HTTPS", secured > 0)
    }

    private func configureTunnelPopover() {
        let title = NSTextField(labelWithString: "Public Tunnel")
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        tunnelSite.setAccessibilityLabel("Site or proxy to share")
        tunnelStatus.usesSingleLineMode = false
        tunnelStatus.font = .systemFont(ofSize: 12)
        tunnelStatus.textColor = DS.muted
        tunnelStatus.maximumNumberOfLines = 0
        tunnelStatus.lineBreakMode = .byWordWrapping
        tunnelStatus.cell?.wraps = true
        tunnelStatus.preferredMaxLayoutWidth = 288
        tunnelURL.isSelectable = true
        tunnelURL.lineBreakMode = .byTruncatingMiddle
        tunnelURL.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        tunnelButton.target = self
        tunnelButton.action = #selector(tunnelToggle)
        tunnelCopy.target = self
        tunnelCopy.action = #selector(tunnelCopyURL)
        let actions = NSStackView(views: [tunnelSite, tunnelButton])
        actions.alignment = .centerY
        let panel = NSStackView(views: [title, actions, tunnelStatus, tunnelURL, tunnelCopy])
        panel.orientation = .vertical
        panel.alignment = .leading
        panel.spacing = 10
        panel.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        for view in [actions, tunnelStatus, tunnelURL] as [NSView] {
            view.widthAnchor.constraint(equalToConstant: 288).isActive = true
            view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        tunnelSite.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tunnelButton.setContentHuggingPriority(.required, for: .horizontal)
        let controller = NSViewController()
        controller.view = panel
        tunnelPopover.contentViewController = controller
        tunnelPopover.behavior = .transient
    }

    @objc func showTunnel() {
        guard tunnelLauncher.window != nil else { return }
        tunnelChanged()
        tunnelPopover.animates = !DS.reduceMotion
        tunnelPopover.show(relativeTo: tunnelLauncher.bounds, of: tunnelLauncher, preferredEdge: .maxY)
    }

    @objc private func tunnelChanged() {
        let tunnel = tunnelController
        tunnelButton.title = tunnel.isRunning ? "Stop" : "Start"
        tunnelButton.isEnabled = tunnel.isRunning || !tunnelTargets.isEmpty
        tunnelSite.isEnabled = !tunnel.isRunning && !tunnelTargets.isEmpty
        tunnelCopy.isEnabled = tunnel.url != nil
        tunnelStatus.stringValue = tunnel.status
        tunnelURL.stringValue = tunnel.url ?? ""
        tunnelLauncher.updateTitle(tunnel.isRunning ? "Tunnel active" : "Public Tunnel")
        tunnelLauncher.isOn = tunnel.isRunning
        tunnelLauncher.toolTip = tunnel.isRunning ? tunnel.status : "Share a local site or proxy using Cloudflare"
        tunnelURL.isHidden = tunnel.url == nil
        tunnelCopy.isHidden = tunnel.url == nil
        tunnelURL.toolTip = tunnel.url
        if let panel = tunnelPopover.contentViewController?.view {
            panel.layoutSubtreeIfNeeded()
            tunnelPopover.contentSize = panel.fittingSize
        }
    }

    @objc private func tunnelToggle() {
        let tunnel = tunnelController
        if tunnel.isRunning { tunnel.stop(); return }
        guard let target = tunnelSite.selectedItem?.representedObject as? QuickTunnel.Target else { return }
        tunnelButton.isEnabled = false
        tunnelStatus.stringValue = "Starting \(target.name)…"
        let finish: (OperationResult) -> Void = { [weak self] result in
            guard let self else { return }
            if result.ok {
                tunnel.start(target: target, settings: WebSettings.load())
            } else {
                WebUIAction.alert("Could not start public tunnel", result.message)
            }
            self.tunnelChanged()
        }
        if let site = sites.first(where: { $0.name == target.name }), site.framework.isNode {
            WebUIAction.prepareSite(site, onFinish: finish)
        } else {
            WebUIAction.run({
                let status = WebServer.status(WebSettings.load(), phpVersions: [], siteCount: 0, probePHP: false)
                return status.nginxRunning ? .success("Web server ready")
                    : .failure("Start the web server in Services, then try again.")
            }, onFinish: finish)
        }
    }

    @objc private func tunnelCopyURL() {
        guard let url = tunnelController.url else { return }
        WebUIAction.copy(url)
        ToastHUD.show(message: "Public URL copied", in: view)
    }

    func toggleSecure(site: Site) {
        let on = !site.secured
        WebUIAction.run({
            let previous = WebSettings.load()
            var updated = previous
            let result = SiteManager.secure(name: site.name, on: on, settings: &updated)
            guard result.ok else { return result }
            if on {
                let issued = TLSManager.issue(for: site.host)
                guard issued.ok else { return issued }
                _ = ViteSupport.publish(host: site.host, tld: updated.tld)
            } else {
                ViteSupport.unpublish(host: site.host)
            }
            guard updated.save(replacing: previous) else { return .failure("Couldn't save HTTPS settings") }
            return WebServer.reload(updated)
        }, onFinish: { result in
            if result.ok { ToastHUD.show(message: on ? "HTTPS enabled" : "HTTPS disabled", in: self.view) }
            else { WebUIAction.alert("HTTPS settings", result.message) }
            self.reload()
        })
    }

    func changePHP(site: Site, version: String?) {
        WebUIAction.run({
            let previous = WebSettings.load()
            var updated = previous
            let result = SiteManager.pin(name: site.name, php: version, settings: &updated)
            guard result.ok else { return result }
            guard updated.save(replacing: previous) else { return .failure("Couldn't save the site's PHP version") }
            PHPManager.syncCLILinks(settings: updated) // terminal php follows pins/links
            return WebServer.reload(updated)
        }, onFinish: { result in
            if result.ok { ToastHUD.show(message: "PHP updated for \(site.name)", in: self.view) }
            else { WebUIAction.alert("PHP version", result.message) }
            self.reload()
        })
    }

    @objc private func rowDoubleClicked() {
        let row = tableView.clickedRow
        guard row >= 0, row < displayedSites.count else { return }
        openSite(displayedSites[row])
    }

    private func openSite(_ site: Site) {
        WebUIAction.openSite(site, settings: settings)
    }

    @objc private func nodeStateChanged() {
        guard isViewLoaded else { return }
        applyFilters(refreshRows: true)
    }

    private func stopTunnelIfNeeded(for affected: [Site], onFailure: @escaping () -> Void = {},
                                    then action: @escaping () -> Void) {
        let tunnel = tunnelController
        guard tunnel.isRunning, let name = tunnel.siteName,
              affected.contains(where: { $0.name == name }) else { action(); return }
        tunnel.stop { stopped in
            if stopped { action() }
            else {
                onFailure()
                WebUIAction.alert("Could not stop public tunnel", "Stop the tunnel and try again.")
            }
        }
    }

    func toggleNode(_ site: Site) {
        guard nodeBusy.insert(site.path).inserted else { return }
        applyFilters(refreshRows: true)
        let stopping = NodeProjectRunner.shared.isRunning(site)
        let work = { [weak self] in
            WebUIAction.run({
                stopping ? NodeProjectRunner.shared.stop(site) : NodeProjectRunner.shared.start(site)
            }, onFinish: { [weak self] result in
                guard let self else { return }
                self.nodeBusy.remove(site.path)
                if !result.ok { WebUIAction.alert(stopping ? "Could not stop project" : "Could not start project", result.message) }
                self.reload()
                self.applyFilters(refreshRows: true)
            })
        }
        if stopping {
            let affected = sites.filter { $0.path == site.path }
            stopTunnelIfNeeded(for: affected, onFailure: { [weak self] in
                self?.nodeBusy.remove(site.path)
                self?.applyFilters(refreshRows: true)
            }, then: work)
        } else {
            work()
        }
    }

    @objc private func parkMenuClicked() {
        let menu = NSMenu()
        for (title, selector) in [
            ("Park Folder…", #selector(parkClicked)),
            ("Add Project…", #selector(addProjectClicked)),
            ("Unpark Folder…", #selector(unparkClicked)),
        ] {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        DS.openMenu(menu, at: parkButton)
    }

    @objc private func parkClicked() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Park"
        panel.message = "Every subfolder becomes <name>.\(settings.tld)"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        WebUIAction.run({
            var updated = WebSettings.load()
            let previous = updated
            let result = SiteManager.park(url.path, settings: &updated)
            guard result.ok else { return result }
            return WebUIAction.saveSiteSettings(updated, previous: previous)
        }, onFinish: { result in
            if result.ok { ToastHUD.show(message: "Folder parked successfully!", in: self.view) }
            else { WebUIAction.alert("Park failed", result.message) }
            self.reload()
        })
    }

    @objc private func addProjectClicked() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Project"
        panel.message = "Choose one project folder to serve."
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let alert = NSAlert()
        alert.messageText = "Add Project"
        alert.informativeText = "Choose the local domain name for this project."
        let field = NSTextField(string: url.lastPathComponent)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        field.setAccessibilityLabel("Project domain name")
        alert.accessoryView = field
        alert.addButton(withTitle: "Add Project")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        WebUIAction.run({
            var updated = WebSettings.load()
            let previous = updated
            guard SiteManager.isServeableName(name) else { return .failure("Invalid site name: \(name)") }
            guard !SiteManager.all(updated).contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }),
                  !updated.proxies.keys.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
                return .failure("A site or proxy named \(name) already exists.")
            }
            let result = SiteManager.link(name: name, path: url.path, settings: &updated)
            guard result.ok else { return result }
            return WebUIAction.saveSiteSettings(updated, previous: previous)
        }, onFinish: { [weak self] result in
            guard let self else { return }
            guard result.ok else { WebUIAction.alert("Add project failed", result.message); self.reload(); return }
            self.reload()
            let site = SiteManager.makeSite(name: name, path: url.path, settings: WebSettings.load())
            if site.framework.isNode {
                WebUIAction.prepareSite(site) { result in
                    if !result.ok { WebUIAction.alert("Project added, but could not start", result.message) }
                    self.reload()
                }
            } else {
                ToastHUD.show(message: "Project added", in: self.view)
            }
        })
    }

    @objc private func unparkClicked() {
        let paths = WebSettings.load().paths
        guard !paths.isEmpty else {
            WebUIAction.alert("No parked folders", "Add a folder first. Individual projects can be removed from their site menu.")
            return
        }
        let alert = NSAlert()
        alert.messageText = "Unpark Folder"
        alert.informativeText = "Sites from this folder will be removed from DevBox. Project files remain on disk."
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 360, height: 26))
        popup.setAccessibilityLabel("Parked folder")
        for path in paths { popup.addItem(withTitle: path); popup.lastItem?.representedObject = path }
        alert.accessoryView = popup
        alert.addButton(withTitle: "Unpark")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn,
              let path = popup.selectedItem?.representedObject as? String else { return }
        let before = WebSettings.load()
        var after = before
        guard SiteManager.unpark(path, settings: &after).ok else { return }
        let remaining = SiteManager.all(after)
        let removed = SiteManager.all(before).filter { site in
            !remaining.contains(where: { $0.name == site.name && $0.path == site.path })
        }
        stopTunnelIfNeeded(for: removed) { [weak self] in self?.unpark(path) }
    }

    private func unpark(_ path: String) {
        WebUIAction.run({
            let before = WebSettings.load()
            var updated = before
            let result = SiteManager.unpark(path, settings: &updated)
            guard result.ok else { return result }
            let remaining = SiteManager.all(updated)
            for site in SiteManager.all(before) where site.framework.isNode
                && !remaining.contains(where: { $0.path == site.path })
                && NodeProjectRunner.shared.isRunning(site) {
                let stopped = NodeProjectRunner.shared.stop(site)
                guard stopped.ok else { return stopped }
            }
            updated = WebSettings.load()
            let previous = updated
            let unparked = SiteManager.unpark(path, settings: &updated)
            guard unparked.ok else { return unparked }
            return WebUIAction.saveSiteSettings(updated, previous: previous)
        }, onFinish: { [weak self] result in
            guard let self else { return }
            if result.ok { ToastHUD.show(message: "Folder unparked", in: self.view) }
            else { WebUIAction.alert("Unpark failed", result.message) }
            self.reload()
        })
    }

    func popMoreMenu(for site: Site, from anchor: NSView) {
        guard let menu = siteMenu(forRow: displayedSites.firstIndex(where: { $0.name == site.name }) ?? -1) else { return }
        DS.openMenu(menu, at: anchor)
    }

    private func showDetails(for site: Site) {
        guard let parent = view.window, projectDetails == nil else { return }
        let details = ProjectDetailWindowController(site: site) { [weak self] site, version in
            self?.changePHP(site: site, version: version)
        }
        projectDetails = details
        guard let child = details.window else { projectDetails = nil; return }
        parent.beginSheet(child) { [weak self] _ in self?.projectDetails = nil }
    }

    private func siteMenu(forRow row: Int) -> NSMenu? {
        guard row >= 0, row < displayedSites.count else { return nil }
        let site = displayedSites[row]
        let menu = NSMenu()

        let details = NSMenuItem(title: "Project Details…", action: #selector(menuShowDetails(_:)), keyEquivalent: "")
        let open = NSMenuItem(title: "Open in Browser", action: #selector(menuOpenSite(_:)), keyEquivalent: "")
        details.image = DS.menuIcon("info.circle")
        let copy = NSMenuItem(title: "Copy URL", action: #selector(menuCopyURL(_:)), keyEquivalent: "")
        let reveal = NSMenuItem(title: "Reveal in Finder", action: #selector(menuRevealSite(_:)), keyEquivalent: "")
        let secure = NSMenuItem(
            title: site.secured ? "Serve over HTTP" : "Serve over HTTPS (TLS)",
            action: #selector(menuToggleSecure(_:)),
            keyEquivalent: ""
        )
        open.image = DS.menuIcon("arrow.up.right")
        copy.image = DS.menuIcon("link")
        reveal.image = DS.menuIcon("folder")
        secure.image = DS.menuIcon(site.secured ? "lock.open" : "lock")
        for item in [details, open, copy, reveal, secure] {
            item.target = self
            item.representedObject = site
            if item === secure { menu.addItem(.separator()) }
            menu.addItem(item)
        }

        if settings.linked[site.name] != nil {
            menu.addItem(.separator())
            let unlink = NSMenuItem(title: "Unlink Site", action: #selector(menuUnlinkSite(_:)), keyEquivalent: "")
            unlink.image = DS.menuIcon("link.badge.minus")
            unlink.target = self
            unlink.representedObject = site
            menu.addItem(unlink)
        }
        return menu
    }

    @objc private func menuShowDetails(_ sender: NSMenuItem) {
        guard let site = sender.representedObject as? Site else { return }
        showDetails(for: site)
    }

    @objc private func menuOpenSite(_ sender: NSMenuItem) {
        guard let site = sender.representedObject as? Site else { return }
        openSite(site)
    }

    @objc private func menuCopyURL(_ sender: NSMenuItem) {
        guard let site = sender.representedObject as? Site else { return }
        WebUIAction.copy(LaravelEnvironment.siteURL(site: site, settings: settings))
        ToastHUD.show(message: "URL copied to clipboard!", in: view)
    }

    @objc private func menuRevealSite(_ sender: NSMenuItem) {
        guard let site = sender.representedObject as? Site else { return }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: site.path)
    }

    @objc private func menuToggleSecure(_ sender: NSMenuItem) {
        guard let site = sender.representedObject as? Site else { return }
        toggleSecure(site: site)
    }

    @objc private func menuUnlinkSite(_ sender: NSMenuItem) {
        guard let site = sender.representedObject as? Site else { return }
        stopTunnelIfNeeded(for: [site]) { [weak self] in self?.unlink(site) }
    }

    private func unlink(_ site: Site) {
        WebUIAction.run({
            var preview = WebSettings.load()
            let removed = SiteManager.unlink(name: site.name, settings: &preview)
            guard removed.ok else { return removed }
            let remains = SiteManager.all(preview).contains { $0.path == site.path }
            if site.framework.isNode && !remains && NodeProjectRunner.shared.isRunning(site) {
                let stopped = NodeProjectRunner.shared.stop(site)
                guard stopped.ok else { return stopped }
            }
            var updated = WebSettings.load()
            let previous = updated
            let result = SiteManager.unlink(name: site.name, settings: &updated)
            guard result.ok else { return result }
            return WebUIAction.saveSiteSettings(updated, previous: previous)
        }, onFinish: { result in
            if !result.ok { WebUIAction.alert("Unlink failed", result.message) }
            self.reload()
        })
    }
}

extension SitesTabController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { displayedSites.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard displayedSites.indices.contains(row) else { return nil }
        let site = displayedSites[row]
        let identifier = NSUserInterfaceItemIdentifier("site-row")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? SiteRowView ?? {
            let view = SiteRowView(frame: .zero)
            view.identifier = identifier
            view.onSecureToggle = { [weak self] site in self?.toggleSecure(site: site) }
            view.onPHPChange = { [weak self] site, version in self?.changePHP(site: site, version: version) }
            view.onOpen = { [weak self] site in self?.openSite(site) }
            view.onNodeToggle = { [weak self] site in self?.toggleNode(site) }
            view.onMore = { [weak self] site, anchor in self?.popMoreMenu(for: site, from: anchor) }
            return view
        }()
        cell.configure(site, settings: settings, phpVersions: phpVersions, nodeBusy: nodeBusy.contains(site.path))
        return cell
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { DS.rowHeight }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { ListTableRowView() }
}

// MARK: - Modern Site Row View

final class SiteRowView: NSTableCellView {
    var onSecureToggle: ((Site) -> Void)?
    var onPHPChange: ((Site, String?) -> Void)?
    var onOpen: ((Site) -> Void)?
    var onMore: ((Site, NSView) -> Void)?
    var onNodeToggle: ((Site) -> Void)?

    private(set) var site: Site?
    private let card = ListRowBackground()
    private let chip = ChipIconView(side: 32, tile: true)
    private let nameLabel = NSTextField(labelWithString: "")
    private let frameworkTag = TextChipView()
    private let urlLabel = NSTextField(labelWithString: "")
    private let phpPopup = NSPopUpButton()
    private let nodeButton = NSButton()
    private let secureButton = NSButton()
    private let openButton = DSIconButton()
    private let moreButton = DSIconButton()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)

        for subview: NSView in [chip, nameLabel, frameworkTag, urlLabel, phpPopup, nodeButton, secureButton, openButton, moreButton] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(subview)
        }

        nameLabel.font = .systemFont(ofSize: 14, weight: .medium)
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingTail

        urlLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        urlLabel.textColor = .secondaryLabelColor
        urlLabel.lineBreakMode = .byTruncatingTail

        phpPopup.controlSize = .small
        phpPopup.target = self
        phpPopup.action = #selector(phpSelected)
        phpPopup.font = .systemFont(ofSize: 12, weight: .medium)
        phpPopup.isBordered = false
        phpPopup.contentTintColor = DS.muted
        nodeButton.bezelStyle = .rounded
        nodeButton.controlSize = .small
        nodeButton.target = self
        nodeButton.action = #selector(nodeClicked)

        secureButton.cell = DSLabelButtonCell()
        secureButton.isBordered = false
        secureButton.font = .systemFont(ofSize: 12, weight: .medium)
        secureButton.controlSize = .small
        secureButton.target = self
        secureButton.action = #selector(secureClicked)

        openButton.setSymbol("arrow.up.right", description: "Open in browser", weight: .regular)
        moreButton.setSymbol("ellipsis", description: "More actions")
        openButton.target = self
        openButton.action = #selector(openClicked)
        openButton.toolTip = "Open in browser"
        moreButton.target = self
        moreButton.action = #selector(moreClicked)
        moreButton.toolTip = "More actions"

        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: leadingAnchor),
            card.trailingAnchor.constraint(equalTo: trailingAnchor),
            card.topAnchor.constraint(equalTo: topAnchor),
            card.bottomAnchor.constraint(equalTo: bottomAnchor),

            chip.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: DS.rowInset),
            chip.centerYAnchor.constraint(equalTo: card.centerYAnchor),

            nameLabel.leadingAnchor.constraint(equalTo: chip.trailingAnchor, constant: DS.gapMd),
            nameLabel.bottomAnchor.constraint(equalTo: card.centerYAnchor, constant: -1),
            nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: frameworkTag.leadingAnchor, constant: -6),

            frameworkTag.leadingAnchor.constraint(equalTo: nameLabel.trailingAnchor, constant: 6),
            frameworkTag.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
            frameworkTag.trailingAnchor.constraint(lessThanOrEqualTo: phpPopup.leadingAnchor, constant: -10),

            urlLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            urlLabel.topAnchor.constraint(equalTo: card.centerYAnchor, constant: 2),
            urlLabel.trailingAnchor.constraint(lessThanOrEqualTo: phpPopup.leadingAnchor, constant: -10),

            moreButton.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -DS.gapSm),
            moreButton.centerYAnchor.constraint(equalTo: card.centerYAnchor),

            openButton.trailingAnchor.constraint(equalTo: moreButton.leadingAnchor, constant: -DS.gapXs),
            openButton.centerYAnchor.constraint(equalTo: card.centerYAnchor),

            secureButton.trailingAnchor.constraint(equalTo: openButton.leadingAnchor, constant: -8),
            secureButton.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            secureButton.widthAnchor.constraint(equalToConstant: 80),
            secureButton.heightAnchor.constraint(equalToConstant: 28),

            phpPopup.trailingAnchor.constraint(equalTo: secureButton.leadingAnchor, constant: -8),
            phpPopup.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            phpPopup.widthAnchor.constraint(equalToConstant: 84),
            nodeButton.leadingAnchor.constraint(equalTo: phpPopup.leadingAnchor),
            nodeButton.trailingAnchor.constraint(equalTo: phpPopup.trailingAnchor),
            nodeButton.centerYAnchor.constraint(equalTo: phpPopup.centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ site: Site, settings: WebSettings, phpVersions: [String], nodeBusy: Bool = false) {
        let defaultPHP = settings.defaultPHP
        let pinnedPHP = settings.phpPins[site.name]
        self.site = site
        chip.configure(monogram: site.name)
        nameLabel.stringValue = site.name
        urlLabel.stringValue = LaravelEnvironment.siteURL(site: site, settings: settings)
        frameworkTag.configure(text: site.framework.displayName, color: .secondaryLabelColor)

        phpPopup.isHidden = site.framework.isNode
        nodeButton.isHidden = !site.framework.isNode
        let running = NodeProjectRunner.shared.isRunning(site)
        nodeButton.title = nodeBusy ? "Working…" : (running ? "Stop" : "Start")
        nodeButton.isEnabled = !nodeBusy
        nodeButton.setAccessibilityLabel("\(running ? "Stop" : "Start") \(site.name)")
        phpPopup.setAccessibilityLabel("PHP version for \(site.name)")
        secureButton.toolTip = site.secured ? "Disable HTTPS" : "Enable HTTPS"
        phpPopup.removeAllItems()
        let defaultItem = NSMenuItem(title: defaultPHP.isEmpty ? "Default PHP" : "PHP \(defaultPHP)", action: nil, keyEquivalent: "")
        phpPopup.menu?.addItem(defaultItem)
        for version in phpVersions {
            phpPopup.menu?.addItem(NSMenuItem(title: "PHP \(version)", action: nil, keyEquivalent: ""))
        }
        if let pin = pinnedPHP {
            phpPopup.selectItem(withTitle: "PHP \(pin)")
        } else {
            phpPopup.selectItem(at: 0)
        }

        // Secure Button
        secureButton.title = site.secured ? "HTTPS" : "HTTP"
        secureButton.image = NSImage(systemSymbolName: site.secured ? "lock.fill" : "lock.open",
                                     accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
        let textColor: NSColor = site.secured ? .labelColor : DS.muted
        secureButton.contentTintColor = site.secured ? .systemGreen : DS.muted
        secureButton.attributedTitle = NSAttributedString(string: secureButton.title, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: textColor,
        ])
        secureButton.imagePosition = .imageLeading
        secureButton.setAccessibilityLabel("\(site.secured ? "Disable" : "Enable") HTTPS for \(site.name)")
    }

    @objc private func phpSelected() {
        guard let site else { return }
        let selected = phpPopup.titleOfSelectedItem ?? ""
        let version: String? = selected.hasPrefix("PHP ") ? selected.replacingOccurrences(of: "PHP ", with: "") : nil
        onPHPChange?(site, version)
    }

    @objc private func secureClicked() {
        guard let site else { return }
        onSecureToggle?(site)
    }

    @objc private func nodeClicked() {
        guard let site else { return }
        onNodeToggle?(site)
    }

    @objc private func openClicked() {
        guard let site else { return }
        onOpen?(site)
    }

    @objc private func moreClicked() {
        guard let site else { return }
        onMore?(site, moreButton)
    }
}

// MARK: - Services Pane (macOS 27 Pro Design)

final class ServicesTabController: NSViewController, PageAccessoryProviding {
    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(self, selector: #selector(webSnapshotChanged),
                                               name: .devboxWebStateDidChange, object: nil)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func webSnapshotChanged() {
        guard isViewLoaded else { return }
        applyWebSnapshot()
    }
    private var tableView: DatabaseTableView!
    private var serviceEmptyState: EmptyStateView!
    private var serviceListBox: GroupedListBox!
    private var shownIDs: [AnyHashable] = []
    var onResultCount: ((Int, Int) -> Void)?
    private lazy var installDaemonBtn = DS.textButton("Install Helper…", symbol: "shield", target: self, action: #selector(installClicked))
    private lazy var addServiceBtn = DS.pageActionButton("Add Service", target: self, action: #selector(addServiceClicked))
    private lazy var webSettingsButton = DS.textButton("Web Settings…", symbol: "slider.horizontal.3", target: self, action: #selector(editWebSettings))
    var filters: [NSView] { [webSettingsButton] }
    var accessoryViews: [NSView] { [installDaemonBtn, addServiceBtn] }

    private var lastRowSig: [String] = []
    struct Row {
        let name: String
        let detail: String
        let running: Bool
        let kind: Kind
        var pending: PendingOp?
        /// The newer version, when there is one.
        var update: String?

        enum Kind { case nginx, dnsmasq, php(String, String), local(LocalService), brew(BrewService) }

        var updateKey: String {
            switch kind {
            case .nginx: return "nginx"
            case .dnsmasq: return "dnsmasq"
            case .php(let version, _): return "php:\(version)"
            case .local(let service): return "local:\(service.id)"
            case .brew(let service): return "brew:\(service.formula)"
            }
        }
    }

    private var rows: [Row] = []
    private var pending: [String: PendingOp] = [:]
    private var displayedRows: [Row] = []
    private var filterQuery: String = ""
    private var settings = WebSettings.load()
    var onSummaryUpdate: ((String, Bool) -> Void)?

    override func loadView() {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 500))

        tableView = DatabaseTableView(frame: NSRect(x: 0, y: 0, width: 720, height: 430))
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("service"))
        column.title = "Services"
        column.width = 720
        column.minWidth = 300
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.rowHeight = DS.rowHeight
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.gridStyleMask = .solidHorizontalGridLineMask
        tableView.gridColor = DS.line
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.dataSource = self
        tableView.delegate = self
        tableView.menuProvider = { [weak self] row in self?.serviceMenu(forRow: row) }
        tableView.onActivate = { [weak self] row in
            guard let self, row < self.displayedRows.count else { return }
            self.performToggle(for: self.displayedRows[row])
        }
        tableView.autoresizingMask = [.width]

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.verticalScrollElasticity = .allowed
        let svcBox = GroupedListBox(frame: .zero)
        svcBox.embed(scroll)
        serviceListBox = svcBox
        content.addSubview(svcBox)

        serviceEmptyState = EmptyStateView(frame: .zero)
        serviceEmptyState.translatesAutoresizingMaskIntoConstraints = false
        serviceEmptyState.isHidden = true
        content.addSubview(serviceEmptyState)

        NSLayoutConstraint.activate([
            svcBox.topAnchor.constraint(equalTo: content.topAnchor),
            svcBox.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: DS.pageInset),
            svcBox.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -DS.pageInset),
            svcBox.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -DS.pageInset),

            serviceEmptyState.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            serviceEmptyState.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            serviceEmptyState.topAnchor.constraint(equalTo: content.topAnchor),
            serviceEmptyState.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])

        view = content
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        tableView.sizeLastColumnToFit()
    }

    func setFilterText(_ text: String) {
        filterQuery = text.lowercased()
        applyFilters()
    }

    private func applyFilters() {
        displayedRows = rows.filter {
            filterQuery.isEmpty || $0.name.lowercased().contains(filterQuery) || $0.detail.lowercased().contains(filterQuery)
        }.map {
            var row = $0
            row.pending = pending[row.name]
            return row
        }
        let newIDs = displayedRows.map { AnyHashable($0.name) }
        let sig = displayedRows.map { "\($0.name)|\($0.detail)|\($0.running)|\($0.pending?.rawValue ?? "")|\($0.update ?? "")" }
        if newIDs != shownIDs || sig != lastRowSig || shownIDs.isEmpty {
            DS.updateTable(tableView, from: shownIDs, to: newIDs)
        }
        lastRowSig = sig
        shownIDs = newIDs
        onResultCount?(displayedRows.count, rows.count)
        if rows.isEmpty {
            serviceEmptyState.configure(symbol: "server.rack", title: "No services detected",
                                        detail: "Install the DevBox helper to run nginx and local DNS, then add a PHP version for your sites.",
                                        actionTitle: "Install Helper…", action: { [weak self] in self?.installClicked() })
        } else {
            serviceEmptyState.configure(symbol: "magnifyingglass", title: "No matching services",
                                        detail: "Nothing matches the current search.")
        }
        serviceEmptyState.isHidden = !displayedRows.isEmpty
        serviceListBox.setRows(displayedRows.count, rowHeight: DS.rowHeight)
    }

    func reload() {
        UpdateMonitor.shared.checkIfDue()
        WebStateMonitor.shared.refresh(force: true)
        applyWebSnapshot()
    }

    private func applyWebSnapshot() {
        guard let snapshot = WebStateMonitor.shared.current else { return }
        settings = snapshot.settings
        let status = snapshot.status
        let nginxVersion = snapshot.nginxVersion
        updateHelperButton(compatible: status.daemonCompatible, installed: status.daemonInstalled)
        let helperNote = "Needs the DevBox helper"
        var fresh: [Row] = [
            Row(name: "Web server",
                detail: !status.daemonInstalled ? helperNote : "nginx\(nginxVersion == "-" ? "" : " " + nginxVersion) · HTTP \(settings.httpPort) · HTTPS \(settings.httpsPort)",
                running: status.nginxRunning, kind: .nginx),
            Row(name: "Local DNS",
                detail: !status.daemonInstalled ? helperNote : status.resolverInstalled
                    ? "dnsmasq · *.\(settings.tld) → \(settings.loopback)"
                    : "Not set up for .\(settings.tld). Run Repair Setup in Settings.",
                running: status.dnsmasqRunning, kind: .dnsmasq),
        ]
        let php = snapshot.php
        let defaultVersion = PHPManager.effectiveDefault(settings, available: php) ?? "-"
        for version in php {
            let isDefault = version.version == defaultVersion
            let sourceName: String
            switch version.source {
            case .devbox: sourceName = "DevBox"
            case .herd: sourceName = "Herd"
            case .brew: sourceName = "Homebrew"
            }
            fresh.append(Row(
                name: "PHP \(version.version)\(isDefault ? " (default)" : "")",
                detail: "\(sourceName) PHP-FPM",
                running: status.phpRunning[version.version] == true,
                kind: .php(version.version, version.source.rawValue)))
        }
        for status in snapshot.localServices {
            fresh.append(Row(name: status.service.name,
                             detail: "\(status.service.endpoint) · \(status.service.summary)",
                             running: status.running, kind: .local(status.service)))
        }
        for service in snapshot.brewServices {
            fresh.append(Row(name: service.formula,
                             detail: "Homebrew service\(service.startsAtLogin ? " · starts at login" : "")",
                             running: service.running, kind: .brew(service)))
        }
        rows = fresh.map {
            var row = $0
            row.update = snapshot.updates[$0.updateKey]
            return row
        }
        applyFilters()

        let runningCount = rows.filter(\.running).count
        let updates = UpdateMonitor.summary(rows.filter { $0.update != nil }.count)
        onSummaryUpdate?("\(runningCount) of \(rows.count) services running\(updates)", runningCount > 0)
    }

    private func updateHelperButton(compatible: Bool, installed: Bool) {
        installDaemonBtn.isHidden = compatible
        installDaemonBtn.updateTitle(installed ? "Update Helper…" : "Install Helper…")
    }

    // MARK: Actions

    private func perform(_ operation: PendingOp, on entry: Row, failure: String, announce: Bool = false,
                         _ work: @escaping () -> OperationResult) {
        guard pending[entry.name] == nil else { return }
        pending[entry.name] = operation
        applyFilters()
        WebUIAction.run(work, onFinish: { [weak self] result in
            self?.pending[entry.name] = nil
            self?.applyFilters()
            if !result.ok { WebUIAction.alert(failure, result.message) }
            else if announce, let self, self.view.window != nil { ToastHUD.show(message: result.message, in: self.view) }
            self?.reload()
        })
    }

    func performToggle(for entry: Row) {
        perform(entry.running ? .stopping : .starting, on: entry,
                failure: "Couldn’t \(entry.running ? "stop" : "start") \(entry.name)") {
            let settings = WebSettings.load()
            switch entry.kind {
            case .nginx:
                let running = WebServer.status(settings).nginxRunning
                return running ? WebServer.stopSelected(settings, nginx: true, dns: false)
                    : WebServer.startSelected(settings, nginx: true, dns: false,
                        phpVersions: Set(PHPManager.installed().filter {
                            $0.version == PHPManager.effectiveDefault(settings, available: PHPManager.installed())
                                || settings.phpPins.values.contains($0.version)
                        }.map(\.version)))
            case .dnsmasq:
                let running = WebServer.status(settings).dnsmasqRunning
                return running ? WebServer.stopSelected(settings, nginx: false, dns: true)
                    : WebServer.startSelected(settings, nginx: false, dns: true, phpVersions: [])
            case .php(let version, _):
                guard let php = PHPManager.installed().first(where: { $0.version == version }) else {
                    return .failure("PHP \(version) is no longer installed")
                }
                return PHPManager.isRunning(php) ? PHPManager.stop(php) : PHPManager.start(php)
            case .local(let service):
                return LocalServices.isRunning(service) ? LocalServices.stop(service) : LocalServices.start(service)
            case .brew(let service):
                return BrewServices.set(service.formula, running: !service.running)
            }
        }
    }

    func performUpdate(for entry: Row) {
        perform(.updating, on: entry, failure: "Couldn’t update \(entry.name)", announce: true) {
            switch entry.kind {
            case .nginx: return NginxManager.update(settings: WebSettings.load())
            case .dnsmasq: return .failure("Local DNS is updated with DevBox")
            case .php(let version, _): return PHPInstaller.update(version)
            case .local(let service): return LocalServices.update(service)
            case .brew(let service): return BrewServices.update(service.formula)
            }
        }
    }

    func performRestart(for entry: Row) {
        perform(.restarting, on: entry, failure: "Couldn’t restart \(entry.name)") {
            let settings = WebSettings.load()
            switch entry.kind {
            case .nginx:
                let stopped = WebServer.stopSelected(settings, nginx: true, dns: false)
                guard stopped.ok else { return stopped }
                return WebServer.startSelected(settings, nginx: true, dns: false, phpVersions: [])
            case .dnsmasq:
                let stopped = WebServer.stopSelected(settings, nginx: false, dns: true)
                guard stopped.ok else { return stopped }
                return WebServer.startSelected(settings, nginx: false, dns: true, phpVersions: [])
            case .php(let version, _):
                guard let php = PHPManager.installed().first(where: { $0.version == version }) else {
                    return .failure("PHP \(version) is no longer installed")
                }
                let stopped = PHPManager.stop(php)
                guard stopped.ok else { return stopped }
                return PHPManager.start(php)
            case .local(let service):
                let stopped = LocalServices.stop(service)
                guard stopped.ok else { return stopped }
                return LocalServices.start(service)
            case .brew(let service):
                let stopped = BrewServices.set(service.formula, running: false)
                guard stopped.ok else { return stopped }
                return BrewServices.set(service.formula, running: true)
            }
        }
    }

    @objc private func editWebSettings() {
        guard webSettingsButton.isEnabled else { return }
        guard let snapshot = WebStateMonitor.shared.current else {
            WebStateMonitor.shared.refresh(force: true)
            ToastHUD.show(message: "Loading web settings…", in: view)
            return
        }
        let current = snapshot.settings
        let http = WebUIAction.portField(current.httpPort, label: "HTTP port")
        let https = WebUIAction.portField(current.httpsPort, label: "HTTPS port")
        let php = NSPopUpButton()
        php.setAccessibilityLabel("Default PHP")
        let versions = snapshot.php.map(\.version)
        php.addItems(withTitles: versions)
        if !versions.contains(current.defaultPHP) {
            php.addItem(withTitle: current.defaultPHP.isEmpty ? "Automatic" : current.defaultPHP)
        }
        php.selectItem(withTitle: current.defaultPHP.isEmpty ? "Automatic" : current.defaultPHP)
        php.isEnabled = !versions.isEmpty
        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "HTTP port"), http],
            [NSTextField(labelWithString: "HTTPS port"), https],
            [NSTextField(labelWithString: "Default PHP"), php],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = DS.gapSm
        grid.frame.size = grid.fittingSize
        let alert = NSAlert()
        alert.messageText = "Web Settings"
        alert.informativeText = "Ports apply to all local sites. Default PHP applies to Terminal and sites without a pinned version."
        alert.accessoryView = grid
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = http
        while alert.runModal() == .alertFirstButtonReturn {
            guard let plain = Int(http.stringValue), let secure = Int(https.stringValue),
                  (1...65535).contains(plain), (1...65535).contains(secure), plain != secure else {
                alert.informativeText = "Enter two different ports from 1 to 65535."
                continue
            }
            let version = versions.indices.contains(php.indexOfSelectedItem) ? versions[php.indexOfSelectedItem] : current.defaultPHP
            if QuickTunnelController.shared.isRunning && (plain != current.httpPort || secure != current.httpsPort) {
                alert.informativeText = "Stop the public tunnel in Sites before changing ports."
                continue
            }
            webSettingsButton.isEnabled = false
            WebUIAction.run({
                WebServer.configure(expected: current, http: plain, https: secure, defaultPHP: version)
            }, onFinish: { [weak self] result in
                self?.webSettingsButton.isEnabled = true
                WebStateMonitor.shared.refresh(force: true)
                if !result.ok { WebUIAction.alert("Couldn’t apply web settings", result.message) }
                else if let self { ToastHUD.show(message: result.message, in: self.view) }
            })
            break
        }
    }

    @objc private func installClicked() { DevBoxApp.shared.openSetup() }

    @objc private func addServiceClicked() {
        guard let window = view.window else { return }
        AddServiceSheet.present(on: window)
    }

    func popMoreMenu(for entry: Row, from anchor: NSView) {
        DS.openMenu(serviceMenu(for: entry), at: anchor)
    }

    private func serviceMenu(for entry: Row) -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, symbol: String, action: Selector, representedObject: Any? = nil) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.image = DS.menuIcon(symbol)
            item.representedObject = representedObject
            item.isEnabled = entry.pending == nil
            menu.addItem(item)
        }

        menu.autoenablesItems = false
        add(entry.running ? "Stop" : "Start", symbol: entry.running ? "stop" : "play",
            action: #selector(menuServiceToggle(_:)), representedObject: entry)
        if entry.running {
            add("Restart", symbol: "arrow.clockwise", action: #selector(menuServiceRestart(_:)), representedObject: entry)
        }

        switch entry.kind {
        case .nginx:
            menu.addItem(.separator())
            add("Web Settings…", symbol: "gearshape", action: #selector(editWebSettings))
            add("Edit nginx.conf Overrides", symbol: "slider.horizontal.3", action: #selector(menuEditNginx))
            add("Update nginx (brew)", symbol: "arrow.down.circle", action: #selector(menuUpdateService(_:)), representedObject: entry)
        case .dnsmasq:
            break
        case .php(let version, _):
            menu.addItem(.separator())
            add("Worker Metrics (FastCGI)", symbol: "chart.bar", action: #selector(menuPhpStatus(_:)), representedObject: version)
            add("Edit php.ini", symbol: "doc.text", action: #selector(menuEditPhpIni(_:)), representedObject: version)
            add("Update PHP \(version) (brew)", symbol: "arrow.down.circle", action: #selector(menuUpdateService(_:)),
                representedObject: entry)
        case .local(let service):
            menu.addItem(.separator())
            if service.webURL != nil {
                add("Open in Browser", symbol: "safari", action: #selector(menuOpenLocalService(_:)), representedObject: service)
            }
            add("Copy Laravel .env Settings", symbol: "doc.on.doc", action: #selector(menuCopyEnvironment(_:)), representedObject: service)
            add("Open Log", symbol: "doc.text", action: #selector(menuOpenLocalServiceLog(_:)), representedObject: service)
            add("Update \(service.name) (brew)", symbol: "arrow.down.circle", action: #selector(menuUpdateService(_:)),
                representedObject: entry)
            menu.addItem(.separator())
            add("Remove \(service.name)…", symbol: "trash", action: #selector(menuRemoveLocalService(_:)), representedObject: service)
        case .brew(let service):
            add("Start at Login", symbol: "power", action: #selector(menuBrewLogin(_:)), representedObject: entry)
            menu.items.last?.state = service.startsAtLogin ? .on : .off
            menu.addItem(.separator())
            add("Update \(service.formula) (brew)", symbol: "arrow.down.circle", action: #selector(menuUpdateService(_:)),
                representedObject: entry)
            add("Uninstall \(service.formula)…", symbol: "trash", action: #selector(menuUninstallBrew(_:)), representedObject: entry)
        }
        return menu
    }

    @objc private func menuBrewLogin(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? Row, case .brew(let service) = entry.kind else { return }
        perform(service.running ? .restarting : .starting, on: entry, failure: "Couldn’t change \(service.formula)") {
            BrewServices.setStartsAtLogin(service.formula, !service.startsAtLogin)
        }
    }

    @objc private func menuUninstallBrew(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? Row, case .brew(let service) = entry.kind else { return }
        let alert = NSAlert()
        alert.messageText = "Uninstall \(service.formula)?"
        alert.informativeText = "Homebrew stops the service and uninstalls the package. Its settings and data stay on this Mac."
        alert.addButton(withTitle: "Uninstall")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        perform(.deleting, on: entry, failure: "Couldn’t uninstall \(service.formula)") {
            BrewServices.uninstall(service.formula)
        }
    }

    @objc private func menuOpenLocalService(_ sender: NSMenuItem) {
        guard let service = sender.representedObject as? LocalService, let url = service.webURL else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func menuCopyEnvironment(_ sender: NSMenuItem) {
        guard let service = sender.representedObject as? LocalService else { return }
        WebUIAction.copy(service.environment)
        ToastHUD.show(message: "\(service.name) settings copied", in: view)
    }

    @objc private func menuOpenLocalServiceLog(_ sender: NSMenuItem) {
        guard let service = sender.representedObject as? LocalService else { return }
        NSWorkspace.shared.open(service.logURL)
    }

    @objc private func menuRemoveLocalService(_ sender: NSMenuItem) {
        guard let service = sender.representedObject as? LocalService else { return }
        let alert = NSAlert()
        alert.messageText = "Remove \(service.name)?"
        alert.informativeText = "DevBox stops it and moves its data to the Trash. The Homebrew package stays installed."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        WebUIAction.run({ LocalServices.remove(service) }, onFinish: { [weak self] result in
            if !result.ok { WebUIAction.alert("Couldn’t remove \(service.name)", result.message) }
            self?.reload()
        })
    }

    @objc private func menuEditNginx() {
        // File IO + subprocess: keep off the main thread.
        DispatchQueue.global(qos: .userInitiated).async {
            NginxManager.ensureUserConf()
            _ = Command.run("/usr/bin/open", ["-t", NginxManager.userConfPath], timeout: 30)
        }
    }

    @objc private func menuUpdateService(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? Row else { return }
        performUpdate(for: entry)
    }

    @objc private func menuPhpStatus(_ sender: NSMenuItem) {
        guard let version = sender.representedObject as? String else { return }
        WebUIAction.run({
            guard let php = PHPManager.installed().first(where: { $0.version == version }),
                  PHPManager.isRunning(php) else { return .failure("PHP \(version) is stopped") }
            guard let metrics = FastCGIStatus.query(socketPath: php.socketPath) else {
                return .failure("Could not query status from \(php.socketPath)")
            }
            return .success("""
            Pool: \(metrics.pool) (\(metrics.processManager))
            Workers: \(metrics.activeProcesses) active / \(metrics.idleProcesses) idle / \(metrics.totalProcesses) total
            Queue: \(metrics.listenQueue)/\(metrics.listenQueueMax)
            Connections: \(metrics.acceptedConnections) accepted, \(metrics.slowRequests) slow requests
            """)
        }, onFinish: { result in
            WebUIAction.alert(result.ok ? "PHP \(version) Metrics" : "PHP metrics unavailable", result.message)
        })
    }

    @objc private func menuEditPhpIni(_ sender: NSMenuItem) {
        guard let version = sender.representedObject as? String else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            guard let php = PHPManager.installed().first(where: { $0.version == version }),
                  let ini = php.iniPath else { return }
            _ = Command.run("/usr/bin/open", ["-t", ini], timeout: 30)
        }
    }

    private func serviceMenu(forRow row: Int) -> NSMenu? {
        guard row >= 0, row < displayedRows.count else { return nil }
        return serviceMenu(for: displayedRows[row])
    }

    @objc private func menuServiceToggle(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? Row else { return }
        performToggle(for: entry)
    }

    @objc private func menuServiceRestart(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? Row else { return }
        performRestart(for: entry)
    }
}

extension ServicesTabController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { displayedRows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let entry = displayedRows[row]
        let identifier = NSUserInterfaceItemIdentifier("svc-row")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? ServiceRowView ?? {
            let view = ServiceRowView(frame: .zero)
            view.identifier = identifier
            view.onToggle = { [weak self] entry in self?.performToggle(for: entry) }
            view.onRestart = { [weak self] entry in self?.performRestart(for: entry) }
            view.onUpdate = { [weak self] entry in self?.performUpdate(for: entry) }
            view.onMore = { [weak self] entry, anchor in self?.popMoreMenu(for: entry, from: anchor) }
            return view
        }()
        cell.configure(entry)
        return cell
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { DS.rowHeight }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { ListTableRowView() }
}

// MARK: - Modern Service Row View

final class ServiceRowView: NSTableCellView {
    var onToggle: ((ServicesTabController.Row) -> Void)?
    var onRestart: ((ServicesTabController.Row) -> Void)?
    var onUpdate: ((ServicesTabController.Row) -> Void)?
    var onMore: ((ServicesTabController.Row, NSView) -> Void)?

    private(set) var entry: ServicesTabController.Row?
    private let card = ListRowBackground()
    private let chip = ChipIconView(side: 32, tile: true)
    private let nameLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let statusPill = StatusPillView()
    private let actionButton = TrayToggle()
    private let restartButton = DSIconButton()
    private let moreButton = DSIconButton()
    private let spinner = NSProgressIndicator()
    private lazy var updateButton = DS.updateButton(target: self, action: #selector(updateClicked))

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)

        for subview: NSView in [chip, nameLabel, detailLabel, updateButton, statusPill, actionButton, restartButton, moreButton, spinner] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(subview)
        }

        nameLabel.font = .systemFont(ofSize: 14, weight: .medium)
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.usesSingleLineMode = true
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detailLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.usesSingleLineMode = true
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        actionButton.target = self
        actionButton.action = #selector(toggleClicked)

        restartButton.bezelStyle = .texturedRounded
        restartButton.isBordered = false
        restartButton.setSymbol("arrow.clockwise", description: "Restart service")
        restartButton.imagePosition = .imageOnly
        restartButton.target = self
        restartButton.action = #selector(restartClicked)
        restartButton.toolTip = "Restart Service"

        moreButton.bezelStyle = .rounded
        moreButton.controlSize = .small
        moreButton.setSymbol("ellipsis", description: "More actions")
        moreButton.imagePosition = .imageOnly
        moreButton.target = self
        moreButton.action = #selector(moreClicked)

        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: leadingAnchor),
            card.trailingAnchor.constraint(equalTo: trailingAnchor),
            card.topAnchor.constraint(equalTo: topAnchor),
            card.bottomAnchor.constraint(equalTo: bottomAnchor),

            chip.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: DS.rowInset),
            chip.centerYAnchor.constraint(equalTo: card.centerYAnchor),

            nameLabel.leadingAnchor.constraint(equalTo: chip.trailingAnchor, constant: DS.gapMd),
            nameLabel.bottomAnchor.constraint(equalTo: card.centerYAnchor, constant: -1),
            nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: updateButton.leadingAnchor, constant: -10),

            detailLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            detailLabel.topAnchor.constraint(equalTo: card.centerYAnchor, constant: 2),
            detailLabel.trailingAnchor.constraint(lessThanOrEqualTo: updateButton.leadingAnchor, constant: -10),

            updateButton.trailingAnchor.constraint(equalTo: statusPill.leadingAnchor, constant: -10),
            updateButton.centerYAnchor.constraint(equalTo: card.centerYAnchor),

            moreButton.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -DS.gapSm),
            moreButton.centerYAnchor.constraint(equalTo: card.centerYAnchor),

            restartButton.trailingAnchor.constraint(equalTo: moreButton.leadingAnchor, constant: -DS.gapXs),
            restartButton.centerYAnchor.constraint(equalTo: card.centerYAnchor),

            actionButton.trailingAnchor.constraint(equalTo: restartButton.leadingAnchor, constant: -10),
            actionButton.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            spinner.centerXAnchor.constraint(equalTo: actionButton.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: card.centerYAnchor),

            statusPill.trailingAnchor.constraint(equalTo: actionButton.leadingAnchor, constant: -10),
            statusPill.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            statusPill.widthAnchor.constraint(equalToConstant: 92),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ entry: ServicesTabController.Row) {
        self.entry = entry
        let glyph: (symbol: String, tint: NSColor)
        var logo: String?
        switch entry.kind {
        case .nginx:
            logo = "nginx"
            glyph = ("globe", NSColor(calibratedRed: 0.18, green: 0.72, blue: 0.45, alpha: 1.0))
        case .dnsmasq: glyph = ("network", NSColor(calibratedRed: 0.10, green: 0.65, blue: 0.80, alpha: 1.0))
        case .php: glyph = ("chevron.left.forwardslash.chevron.right", NSColor(calibratedRed: 0.58, green: 0.44, blue: 0.88, alpha: 1.0))
        case .local(let service): glyph = (service.symbol, DS.muted)
        case .brew: glyph = ("gearshape.2", DS.muted)
        }

        chip.configure(symbol: glyph.symbol, tint: glyph.tint, chip: nil, logo: logo)
        nameLabel.stringValue = entry.name
        // First, so a narrow window cuts off the description instead.
        detailLabel.stringValue = entry.update.map { "\($0) available · \(entry.detail)" } ?? entry.detail
        detailLabel.toolTip = detailLabel.stringValue

        let busy = entry.pending != nil
        updateButton.isHidden = busy || entry.update == nil
        updateButton.toolTip = entry.update.map { "Update \(entry.name) to \($0)\(entry.running ? " and restart it" : "")" }
        updateButton.setAccessibilityLabel(updateButton.toolTip)
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        actionButton.isHidden = busy
        restartButton.isHidden = busy || !entry.running
        moreButton.isEnabled = !busy
        if let pending = entry.pending {
            statusPill.configure(color: .systemOrange, text: pending.label)
        } else if entry.running {
            statusPill.configure(color: .systemGreen, text: "Running")
        } else {
            statusPill.configure(color: .tertiaryLabelColor, text: "Stopped")
        }
        actionButton.isOn = entry.running
        actionButton.toolTip = entry.running ? "Stop \(entry.name)" : "Start \(entry.name)"
        actionButton.setAccessibilityLabel(actionButton.toolTip)
    }

    @objc private func toggleClicked() {
        guard let entry else { return }
        onToggle?(entry)
    }

    @objc private func restartClicked() {
        guard let entry else { return }
        onRestart?(entry)
    }

    @objc private func updateClicked() {
        guard let entry else { return }
        onUpdate?(entry)
    }

    @objc private func moreClicked() {
        guard let entry else { return }
        onMore?(entry, moreButton)
    }
}
