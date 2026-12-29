import AppKit
import DevBoxCore

// Shared geometry so the small views below can size themselves.
private enum Metrics {
    static let width: CGFloat = 360
    static let height: CGFloat = 480
    static let inset: CGFloat = 12
    static let listInset: CGFloat = 12
    static let rowPadding: CGFloat = 12
    static let headerSide: CGFloat = 24
    static let searchHeight: CGFloat = 28
    static let footerHeight: CGFloat = 44
    static let rowHeight: CGFloat = 46
    static let rowGap: CGFloat = 0
    static let sectionHeight: CGFloat = 24
    static let sectionGap: CGFloat = 6
    static let headerGap: CGFloat = 2
    static let emptyHeight: CGFloat = 96
    static let glyphSide: CGFloat = 24
}

// A compact control panel for the actions used most often from the menu bar.
final class TrayPopoverController: NSViewController, NSTextFieldDelegate {
    private enum Tab: Int, CaseIterable {
        case overview, databases, sites, services

        var title: String {
            switch self {
            case .overview: return "Overview"
            case .databases: return "Databases"
            case .sites: return "Sites"
            case .services: return "Services"
            }
        }
    }

    private var selectedTab: Tab = .overview
    private lazy var tabTrack = PageTabBar(titles: Tab.allCases.map(\.title),
                                           target: self, action: #selector(tabClicked(_:)))
    private let scrollView = NSScrollView()
    private let list = TrayFlippedStackView()
    private let searchField = NSTextField()
    private let searchIcon = NSImageView()
    private let searchClear = NSButton()
    private let searchWell = TraySearchWell()
    private var listBelowTabs: NSLayoutConstraint!
    private var listBelowSearch: NSLayoutConstraint!
    private let summaryLabel = NSTextField(labelWithString: "Checking services…")
    private var nginxOperation: String?

    /// Everything render() displays; identical snapshots skip the rebuild.
    private struct RenderSnapshot: Equatable {
        let tab: Int
        let query: String
        let web: WebStateMonitor.Snapshot?
        let inventory: [ManagedDB]
        let pending: [String: PendingOp]
        let nginxOperation: String?
        let appearance: String
        let loadError: String?
    }
    private var lastRendered: RenderSnapshot?
    private var closedScrollPosition: NSPoint?

    override func loadView() {
        let root = TrayCanvas(frame: NSRect(x: 0, y: 0, width: Metrics.width, height: Metrics.height))
        root.wantsLayer = true

        // MARK: Header

        let brandIcon = TrayGlyph(symbol: "shippingbox.fill", resourceName: "logo",
                                  color: TrayPalette.accent, side: Metrics.headerSide, solid: true)
        let brandName = label("DevBox", size: 16, weight: .semibold)
        configureLabel(summaryLabel, size: 11, weight: .medium, color: TrayPalette.secondary)
        summaryLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        summaryLabel.setAccessibilityIdentifier("tray-summary")
        let settingsButton = TrayButton(symbol: "gearshape", accessibility: "Settings", style: .icon)
        settingsButton.target = self
        settingsButton.action = #selector(openSettings)
        settingsButton.toolTip = "Settings"

        // MARK: Search

        // Composite field: our own well, a glyph, a plain text field and a
        // clear button. No NSSearchField cell, so nothing fights the insets.
        searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
        searchIcon.contentTintColor = .secondaryLabelColor
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.isBezeled = false
        searchField.focusRingType = .exterior
        searchField.font = .systemFont(ofSize: 12)
        searchField.usesSingleLineMode = true
        searchField.cell?.isScrollable = true
        searchField.cell?.wraps = false
        searchField.placeholderAttributedString = NSAttributedString(string: "Search sites…", attributes: [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.tertiaryLabelColor,
        ])
        searchField.delegate = self
        searchField.setAccessibilityLabel("Search sites")
        searchClear.isBordered = false
        searchClear.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Clear search")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
        searchClear.contentTintColor = .tertiaryLabelColor
        searchClear.setAccessibilityLabel("Clear search")
        searchClear.target = self
        searchClear.action = #selector(clearSearch)
        searchClear.isHidden = true
        searchWell.isHidden = true

        // MARK: List

        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets()
        list.orientation = .vertical
        list.alignment = .width
        list.spacing = Metrics.rowGap
        list.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = list

        // MARK: Footer

        let divider = HairlineView()
        let footer = NSView()
        let quitButton = TrayButton(symbol: "power", accessibility: "Quit DevBox", style: .icon)
        quitButton.target = self
        quitButton.action = #selector(quitApp)
        quitButton.toolTip = "Quit DevBox"
        let openButton = TrayButton(title: "Open DevBox", symbol: "arrow.up.right", style: .action)
        openButton.target = self
        openButton.action = #selector(openMainWindow)
        openButton.setAccessibilityLabel("Open DevBox")
        let tunnelButton = TrayButton(symbol: "globe", accessibility: "Open Public Tunnel", style: .icon)
        tunnelButton.target = self
        tunnelButton.action = #selector(openPublicTunnel)
        tunnelButton.toolTip = "Public Tunnel"

        for child in [brandIcon, brandName, summaryLabel, settingsButton, tabTrack,
                      searchWell, scrollView, divider, footer] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(child)
        }
        for child in [searchIcon, searchField, searchClear] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            searchWell.addSubview(child)
        }
        for child in [quitButton, tunnelButton, openButton] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            footer.addSubview(child)
        }

        listBelowTabs = scrollView.topAnchor.constraint(equalTo: tabTrack.bottomAnchor, constant: 8)
        listBelowSearch = scrollView.topAnchor.constraint(equalTo: searchWell.bottomAnchor, constant: 8)
        listBelowTabs.isActive = true

        NSLayoutConstraint.activate([
            // Header
            brandIcon.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Metrics.inset + 2),
            brandIcon.topAnchor.constraint(equalTo: root.topAnchor, constant: Metrics.inset),
            brandName.leadingAnchor.constraint(equalTo: brandIcon.trailingAnchor, constant: 8),
            brandName.centerYAnchor.constraint(equalTo: brandIcon.centerYAnchor),
            summaryLabel.leadingAnchor.constraint(greaterThanOrEqualTo: brandName.trailingAnchor, constant: 10),
            summaryLabel.centerYAnchor.constraint(equalTo: brandName.centerYAnchor),
            summaryLabel.trailingAnchor.constraint(equalTo: settingsButton.leadingAnchor, constant: -6),
            settingsButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Metrics.inset),
            settingsButton.centerYAnchor.constraint(equalTo: brandIcon.centerYAnchor),
            settingsButton.widthAnchor.constraint(equalToConstant: 28),
            settingsButton.heightAnchor.constraint(equalToConstant: 28),


            // Tabs
            tabTrack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Metrics.inset),
            tabTrack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Metrics.inset),
            tabTrack.topAnchor.constraint(equalTo: brandIcon.bottomAnchor, constant: 12),

            // Search
            searchWell.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Metrics.inset),
            searchWell.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Metrics.inset),
            searchWell.topAnchor.constraint(equalTo: tabTrack.bottomAnchor, constant: 12),
            searchWell.heightAnchor.constraint(equalToConstant: Metrics.searchHeight),
            searchIcon.leadingAnchor.constraint(equalTo: searchWell.leadingAnchor, constant: 10),
            searchIcon.centerYAnchor.constraint(equalTo: searchWell.centerYAnchor),
            searchIcon.widthAnchor.constraint(equalToConstant: 14),
            searchIcon.heightAnchor.constraint(equalToConstant: 14),
            searchField.leadingAnchor.constraint(equalTo: searchIcon.trailingAnchor, constant: 6),
            searchField.trailingAnchor.constraint(equalTo: searchWell.trailingAnchor, constant: -28),
            searchField.centerYAnchor.constraint(equalTo: searchWell.centerYAnchor),
            searchClear.trailingAnchor.constraint(equalTo: searchWell.trailingAnchor, constant: -8),
            searchClear.centerYAnchor.constraint(equalTo: searchWell.centerYAnchor),
            searchClear.widthAnchor.constraint(equalToConstant: 16),
            searchClear.heightAnchor.constraint(equalToConstant: 16),

            // List
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Metrics.listInset),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Metrics.listInset),
            scrollView.bottomAnchor.constraint(equalTo: divider.topAnchor),
            list.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            list.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),

            // Footer
            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: footer.topAnchor),
            divider.heightAnchor.constraint(equalToConstant: 0.5),
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: Metrics.footerHeight),
            quitButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -Metrics.inset),
            quitButton.widthAnchor.constraint(equalToConstant: 28),
            quitButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            quitButton.heightAnchor.constraint(equalToConstant: 28),
            tunnelButton.widthAnchor.constraint(equalToConstant: 28),
            tunnelButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            tunnelButton.heightAnchor.constraint(equalToConstant: 28),
            tunnelButton.trailingAnchor.constraint(equalTo: quitButton.leadingAnchor, constant: -6),
            openButton.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: Metrics.inset),
            openButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            openButton.heightAnchor.constraint(equalToConstant: 28),
        ])

        view = root
        preferredContentSize = NSSize(width: Metrics.width, height: Metrics.height)
        render()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        render()
    }

    func render() {
        render(resetScroll: false)
    }

    func discardRows() {
        guard isViewLoaded else { return }
        closedScrollPosition = scrollView.contentView.bounds.origin
        lastRendered = nil
        removeRows()
    }

    private func removeRows() {
        for row in list.arrangedSubviews {
            list.removeArrangedSubview(row)
            row.removeFromSuperview()
        }
    }

    private func render(resetScroll: Bool) {
        guard isViewLoaded else { return }
        dispatchPrecondition(condition: .onQueue(.main))
        let next = RenderSnapshot(
            tab: selectedTab.rawValue,
            query: searchField.stringValue,
            web: WebStateMonitor.shared.current,
            inventory: DevBoxApp.shared.inventory,
            pending: DevBoxApp.shared.pendingOps,
            nginxOperation: nginxOperation,
            appearance: view.effectiveAppearance.name.rawValue,
            loadError: Store.lastLoadError
        )
        if !resetScroll, next.web != nil, next == lastRendered { return }
        lastRendered = next.web == nil ? nil : next
        let previousPosition = closedScrollPosition ?? scrollView.contentView.bounds.origin
        closedScrollPosition = nil
        tabTrack.select(selectedTab.rawValue)
        searchWell.isHidden = selectedTab != .sites
        if selectedTab == .sites {
            listBelowTabs.isActive = false
            listBelowSearch.isActive = true
        } else {
            listBelowSearch.isActive = false
            listBelowTabs.isActive = true
        }

        removeRows()

        guard let snapshot = WebStateMonitor.shared.current else {
            summaryLabel.stringValue = "Checking services…"
            addEmptyState("Checking your workspace…", detail: "Your services will appear here.", symbol: "hourglass")
            WebStateMonitor.shared.refresh()
            finishRender(previousPosition, resetScroll: resetScroll)
            return
        }

        let inventory = DevBoxApp.shared.inventory
        let webRunning = snapshot.status.nginxRunning
        if let loadError = next.loadError { addLoadWarning(loadError) }

        summaryLabel.stringValue = summary(for: snapshot, inventory: inventory)
        summaryLabel.textColor = TrayPalette.secondary

        switch selectedTab {
        case .overview:
            addSection(title: "Databases", count: inventory.count,
                       showAll: inventory.count > 3 ? #selector(showDatabases) : nil)
            if inventory.isEmpty {
                addEmptyState("No databases yet", detail: "Create one in the DevBox window.", symbol: "cylinder.split.1x2")
            } else {
                let ordered = inventory.filter(\.isRunning) + inventory.filter { !$0.isRunning }
                for db in ordered.prefix(3) { addDatabase(db) }
            }
            addSection(title: "Sites", count: snapshot.sites.count,
                       showAll: snapshot.sites.count > 3 ? #selector(showSites) : nil)
            if snapshot.sites.isEmpty {
                addEmptyState("No sites yet", detail: "Park a folder in the DevBox window.", symbol: "globe")
            } else {
                for site in snapshot.sites.prefix(3) { addSite(site, settings: snapshot.settings, webRunning: webRunning) }
            }
        case .services:
            let status = snapshot.status
            let toggle = TrayToggle()
            toggle.target = self
            toggle.action = #selector(toggleNginxClicked)
            toggle.isOn = webRunning
            toggle.isEnabled = nginxOperation == nil
            toggle.setAccessibilityLabel(webRunning ? "Stop web server" : "Start web server")
            let state = nginxOperation ?? (webRunning ? "Running" : "Stopped")
            let detail = "\(state) · HTTP \(snapshot.settings.httpPort) · HTTPS \(snapshot.settings.httpsPort)"
            addRow(TrayRow(), icon: TrayGlyph(symbol: "globe", resourceName: "nginx", color: .systemGreen, side: Metrics.glyphSide),
                   name: label("Web server", size: 13, weight: .medium),
                   tone: nginxOperation == nil ? (webRunning ? .positive : .idle) : .pending,
                   status: label(detail, size: 11, color: TrayPalette.secondary),
                   trailing: [toggle], widths: [TrayToggle.size.width], spinning: nginxOperation != nil)
            addService("Local DNS", symbol: "network", running: status.dnsmasqRunning)
            for version in status.phpRunning.keys.sorted(by: { $0.localizedStandardCompare($1) == .orderedDescending }) {
                addService("PHP \(version)", symbol: "chevron.left.forwardslash.chevron.right",
                           running: status.phpRunning[version] == true)
            }
            for local in snapshot.localServices {
                addService(local.service.name, symbol: local.service.symbol, running: local.running)
            }
        case .databases:
            addSection(title: "Databases", count: inventory.count)
            if inventory.isEmpty {
                addEmptyState("No databases yet", detail: "Create one in the DevBox window.", symbol: "cylinder.split.1x2")
            } else {
                for db in inventory { addDatabase(db) }
            }
        case .sites:
            let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let sites = query.isEmpty ? snapshot.sites : snapshot.sites.filter {
                $0.name.localizedCaseInsensitiveContains(query) || LaravelEnvironment.siteURL(site: $0, settings: snapshot.settings).localizedCaseInsensitiveContains(query)
            }
            addSection(title: "Sites", count: sites.count)
            if sites.isEmpty {
                if query.isEmpty {
                    addEmptyState("No sites yet", detail: "Park a folder in the DevBox window.", symbol: "globe")
                } else {
                    addEmptyState("No matching sites", detail: "Try another name or domain.", symbol: "magnifyingglass")
                }
            } else {
                for site in sites { addSite(site, settings: snapshot.settings, webRunning: webRunning) }
            }
        }

        finishRender(previousPosition, resetScroll: resetScroll)
    }

    private func finishRender(_ previousPosition: NSPoint, resetScroll: Bool) {
        let rows = list.arrangedSubviews
        for (index, view) in rows.enumerated() {
            guard let row = view as? TrayRow else { continue }
            row.configureEdges(first: index == 0 || !(rows[index - 1] is TrayRow),
                               last: index + 1 == rows.count || !(rows[index + 1] is TrayRow))
        }
        view.layoutSubtreeIfNeeded()
        scrollView.contentView.scroll(to: resetScroll ? .zero : previousPosition)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        restoreHover()
    }

    /// Rebuilt rows get no mouseEntered for a cursor already inside them, so
    /// hit-test the current mouse location and seed hover state directly.
    private func restoreHover() {
        guard let window = view.window else { return }
        let point = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        for case let row as TrayRow in list.arrangedSubviews {
            row.setHovered(row.bounds.contains(row.convert(point, from: nil)))
        }
    }

    private func summary(for snapshot: WebStateMonitor.Snapshot, inventory: [ManagedDB]) -> String {
        let total = 2 + snapshot.status.phpRunning.count + inventory.count + snapshot.localServices.count
        let running = snapshot.runningCount(inventory: inventory)
        if running == 0 { return "No services running" }
        if running == 1 { return "1 service running" }
        if running == total { return "All services running" }
        return "\(running) of \(total) running"
    }

    // MARK: - List building

    private func addSection(title: String, count: Int, showAll: Selector? = nil) {
        if let previous = list.arrangedSubviews.last {
            list.setCustomSpacing(Metrics.sectionGap, after: previous)
        }
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        let heading = NSTextField(labelWithAttributedString: NSAttributedString(
            string: title.uppercased(),
            attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
                .foregroundColor: TrayPalette.secondary,
                .kern: 0.5,
            ]))
        heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        heading.textColor = TrayPalette.secondary
        heading.translatesAutoresizingMaskIntoConstraints = false
        let badge = label("\(count)", size: 10, weight: .medium, color: TrayPalette.secondary)
        badge.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(heading)
        row.addSubview(badge)
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: Metrics.sectionHeight),
            heading.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 2),
            heading.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            badge.leadingAnchor.constraint(equalTo: heading.trailingAnchor, constant: 6),
            badge.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        if let showAll {
            let button = TrayButton(title: "View all", symbol: "chevron.right", style: .link)
            button.setAccessibilityLabel("View all \(title.lowercased())")
            button.target = self
            button.action = showAll
            button.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(button)
            NSLayoutConstraint.activate([
                button.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                button.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                button.heightAnchor.constraint(equalToConstant: 22),
                badge.trailingAnchor.constraint(lessThanOrEqualTo: button.leadingAnchor, constant: -8),
            ])
        }
        list.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        list.setCustomSpacing(Metrics.headerGap, after: row)
    }

    private func addService(_ title: String, symbol: String, running: Bool) {
        let row = TrayRow()
        let manage = TrayButton(symbol: "chevron.right", accessibility: "Manage \(title)", style: .icon)
        manage.target = self
        manage.action = #selector(openServices)
        manage.toolTip = "Manage in Services"
        row.onClick = { [weak self] in self?.openServices() }
        addRow(row, icon: TrayGlyph(symbol: symbol, color: DS.muted, side: Metrics.glyphSide),
               name: label(title, size: 13, weight: .medium), tone: running ? .positive : .idle,
               status: label(running ? "Running" : "Stopped", size: 11, color: TrayPalette.secondary),
               trailing: [manage], widths: [TrayToggle.size.width])
    }

    private func addDatabase(_ db: ManagedDB) {
        let pending = DevBoxApp.shared.pendingOps[db.id]
        let statusText: String
        let tone: TrayTone
        if let pending {
            statusText = pending.label + "…"
            tone = .pending
        } else if db.isRunning {
            statusText = "Running"
            tone = .positive
        } else if !db.engineAvailable {
            statusText = "Engine missing"
            tone = .negative
        } else {
            statusText = "Stopped"
            tone = .idle
        }

        let row = TrayRow()
        let icon = TrayGlyph(symbol: DS.engineSymbol(db.kind), fallback: DS.engineFallbackSymbol(db.kind),
                             resourceName: DS.engineLogoAsset(db.kind), color: DS.engineColor(db.kind),
                             side: Metrics.glyphSide)
        let name = label(db.name, size: 13, weight: .medium)

        // The dot and switch already say running/stopped; spell out only exceptional states.
        let lead = (tone == .positive || tone == .idle) ? "" : "\(statusText) · "
        let status = NSAttributedString(string: lead + DS.databaseDetail(db), attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .regular),
            .foregroundColor: TrayPalette.secondary,
        ])
        let statusLabel = NSTextField(labelWithAttributedString: status)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.usesSingleLineMode = true
        statusLabel.textColor = TrayPalette.secondary
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let copy = TrayButton(symbol: "doc.on.doc", accessibility: "Copy connection string for \(db.name)", style: .icon)
        copy.identifier = NSUserInterfaceItemIdentifier(db.id)
        copy.toolTip = "Copy connection string"
        copy.target = self
        copy.action = #selector(copyDBStringClicked(_:))
        copy.alphaValue = 0

        let toggle = TrayToggle()
        toggle.isOn = db.isRunning
        toggle.identifier = NSUserInterfaceItemIdentifier(db.id)
        toggle.setAccessibilityLabel("\(db.isRunning ? "Stop" : "Start") \(db.name)")
        toggle.target = self
        toggle.action = #selector(toggleDBClicked(_:))
        toggle.isEnabled = pending == nil && (db.isRunning || db.engineAvailable)

        addRow(row, icon: icon, name: name, tone: tone, status: statusLabel,
               trailing: [copy, toggle], widths: [26, TrayToggle.size.width],
               spinning: pending != nil)
        row.onHoverChanged = { [weak copy] hovered in
            copy?.alphaValue = hovered ? 1 : 0
        }
    }

    private func addSite(_ site: Site, settings: WebSettings, webRunning: Bool) {
        let row = TrayRow()
        let icon = TrayGlyph(symbol: site.secured ? "lock.fill" : "globe",
                             color: site.secured ? NSColor.systemGreen : TrayPalette.accent,
                             side: Metrics.glyphSide)
        let name = label(site.name, size: 13, weight: .medium)
        let tone: TrayTone = webRunning ? .positive : .idle
        let url = LaravelEnvironment.siteURL(site: site, settings: settings)
        let host = url.components(separatedBy: "://").last ?? url
        let status = NSAttributedString(string: host, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .regular),
            .foregroundColor: TrayPalette.secondary,
        ])
        let statusLabel = NSTextField(labelWithAttributedString: status)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.usesSingleLineMode = true
        statusLabel.textColor = TrayPalette.secondary
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let open = TrayButton(symbol: "arrow.up.right", accessibility: "Open \(site.name) in browser", style: .icon)
        open.identifier = NSUserInterfaceItemIdentifier(site.name)
        open.toolTip = "Open in browser"
        open.target = self
        open.action = #selector(openSiteClicked(_:))
        open.alphaValue = 0

        row.onClick = { WebUIAction.openSite(site, settings: settings) }
        row.setAccessibilityHelp("Opens \(site.name) in the browser")
        addRow(row, icon: icon, name: name, tone: tone, status: statusLabel,
               trailing: [open], widths: [26], showsDot: false,
               accessory: site.secured ? TrayPill(text: "HTTPS") : nil)
        row.onHoverChanged = { [weak open] hovered in
            open?.alphaValue = hovered ? 1 : 0
        }
    }

    private func addRow(_ row: TrayRow, icon: NSView, name: NSTextField, tone: TrayTone,
                        status: NSTextField, trailing: [NSView], widths: [CGFloat],
                        spinning: Bool = false, showsDot: Bool = true, accessory: NSView? = nil) {
        let indicator: NSView
        var indicatorWidth: CGFloat
        if spinning {
            let spinner = TraySpinner(color: TrayPalette.secondary)
            spinner.startAnimation()
            indicator = spinner
            indicatorWidth = 10
        } else {
            let dot = TrayDot(color: tone.color)
            dot.isHidden = !showsDot
            indicator = dot
            indicatorWidth = showsDot ? 7 : 0
        }

        row.translatesAutoresizingMaskIntoConstraints = false
        name.usesSingleLineMode = false
        status.usesSingleLineMode = false
        name.maximumNumberOfLines = 1
        status.maximumNumberOfLines = 1
        indicator.isHidden = indicator.isHidden || indicatorWidth == 0
        // Text truncates; the stack gets a definite width from the trailing pin.
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let statusLine = NSStackView(views: [indicator] + (accessory.map { [$0] } ?? []) + [status])
        statusLine.orientation = .horizontal
        statusLine.alignment = .centerY
        statusLine.spacing = 6
        let text = NSStackView(views: [name, statusLine])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.setHuggingPriority(.defaultLow, for: .horizontal)
        for child in [icon, text] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(child)
        }
        indicator.translatesAutoresizingMaskIntoConstraints = false
        for child in trailing {
            child.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(child)
        }

        var constraints: [NSLayoutConstraint] = [
            row.heightAnchor.constraint(equalToConstant: Metrics.rowHeight),
            icon.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: Metrics.rowPadding),
            icon.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            text.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            indicator.widthAnchor.constraint(equalToConstant: max(indicatorWidth, 1)),
            indicator.heightAnchor.constraint(equalToConstant: spinning ? 12 : max(indicatorWidth, 1)),
        ]

        // Actions are laid out right-to-left from the row's trailing edge; the
        // text truncates against the leftmost one.
        if let first = trailing.first {
            constraints.append(text.trailingAnchor.constraint(equalTo: first.leadingAnchor, constant: -8))
        }
        var previous: NSView?
        for (index, view) in trailing.enumerated() {
            constraints.append(view.centerYAnchor.constraint(equalTo: row.centerYAnchor))
            constraints.append(view.widthAnchor.constraint(equalToConstant: widths[index]))
            constraints.append(view.heightAnchor.constraint(equalToConstant: view is TrayToggle ? TrayToggle.size.height : 26))
            if let previous {
                constraints.append(previous.trailingAnchor.constraint(equalTo: view.leadingAnchor, constant: -4))
            }
            previous = view
        }
        if let last = trailing.last {
            constraints.append(last.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -Metrics.rowPadding))
        }
        NSLayoutConstraint.activate(constraints)
        list.addArrangedSubview(row)
        // Cards always span the full content width, regardless of text length.
        row.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
    }

    private func addEmptyState(_ title: String, detail: String, symbol: String) {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        let icon = NSImageView()
        icon.image = DS.symbol(symbol, size: 22, weight: .regular)
        icon.contentTintColor = TrayPalette.tertiary
        icon.imageScaling = .scaleProportionallyDown
        let heading = label(title, size: 12, weight: .medium)
        let description = label(detail, size: 11, color: TrayPalette.secondary)
        heading.alignment = .center
        description.alignment = .center

        let stack = NSStackView(views: [icon, heading, description])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 4
        stack.setCustomSpacing(10, after: icon)
        stack.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(stack)

        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: Metrics.emptyHeight),
            stack.centerXAnchor.constraint(equalTo: row.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: row.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor, constant: -12),
        ])
        list.addArrangedSubview(row)
    }

    /// Compact warning shown when instances.json couldn't be read (it was preserved).
    private func addLoadWarning(_ error: String) {
        let icon = NSImageView()
        icon.image = DS.symbol("exclamationmark.triangle.fill", size: 11, weight: .semibold)
        icon.contentTintColor = TrayPalette.warning
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let text = label("instances.json couldn't be read and was preserved", size: 11, weight: .medium)
        text.textColor = TrayPalette.warning
        text.lineBreakMode = .byTruncatingTail
        text.toolTip = error
        let stack = NSStackView(views: [icon, text])
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        stack.toolTip = error
        list.addArrangedSubview(stack)
    }

    // MARK: - Labels

    private func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
                       color: NSColor = .labelColor) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        configureLabel(field, size: size, weight: weight, color: color)
        return field
    }

    private func configureLabel(_ field: NSTextField, size: CGFloat, weight: NSFont.Weight = .regular,
                                color: NSColor) {
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    // MARK: - Actions

    private func selectTab(_ tab: Tab) {
        guard selectedTab != tab else { return }
        selectedTab = tab
        render(resetScroll: true)
        DS.fadeIn(scrollView.contentView)
    }

    @objc private func tabClicked(_ sender: NSButton) {
        guard let tab = Tab(rawValue: sender.tag) else { return }
        selectTab(tab)
    }
    func debugSelectTab(_ index: Int) { if let tab = Tab(rawValue: index) { selectTab(tab) } }
    @objc private func showDatabases() { selectTab(.databases) }
    @objc private func showSites() { selectTab(.sites) }

    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSTextField === searchField else { return }
        searchClear.isHidden = searchField.stringValue.isEmpty
        render(resetScroll: true)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === searchField, selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        if searchField.stringValue.isEmpty { return false }
        clearSearch()
        return true
    }

    @objc private func clearSearch() {
        searchField.stringValue = ""
        searchField.currentEditor()?.string = ""
        searchClear.isHidden = true
        render(resetScroll: true)
    }

    /// Debug: focus the search field and type a query (real-app capture).
    func debugFocusSearch(_ text: String) {
        view.window?.makeFirstResponder(searchField)
        searchField.currentEditor()?.string = text
        searchField.stringValue = text
        controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: searchField))
        if let editor = searchField.currentEditor() { editor.selectedRange = NSRange(location: text.count, length: 0) }
    }

    @objc private func toggleDBClicked(_ sender: NSControl) {
        guard let id = sender.identifier?.rawValue,
              let db = DevBoxApp.shared.inventory.first(where: { $0.id == id }) else { return }
        DevBoxApp.shared.perform(db.isRunning ? .stopping : .starting, for: db)
    }

    @objc private func copyDBStringClicked(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue,
              let db = DevBoxApp.shared.inventory.first(where: { $0.id == id }) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(DBInventory.connectionString(db), forType: .string)
        ToastHUD.show(message: "Connection string copied", in: view)
    }

    @objc private func toggleNginxClicked() {
        guard nginxOperation == nil, let status = WebStateMonitor.shared.current?.status else { return }
        nginxOperation = status.nginxRunning ? "Stopping…" : "Starting…"
        render()
        WebUIAction.run({
            let settings = WebSettings.load()
            let running = WebServer.status(settings).nginxRunning
            if running { return WebServer.stopSelected(settings, nginx: true, dns: false) }
            let installed = PHPManager.installed()
            let defaultVersion = PHPManager.effectiveDefault(settings, available: installed)
            return WebServer.startSelected(settings, nginx: true, dns: false,
                phpVersions: Set(installed.filter {
                    $0.version == defaultVersion || settings.phpPins.values.contains($0.version)
                }.map(\.version)))
        }, onFinish: { [weak self] result in
            guard let self else { return }
            self.nginxOperation = nil
            if !result.ok { WebUIAction.alert("Web service action failed", result.message) }
            WebStateMonitor.shared.refresh(force: true)
            if self.view.window?.isVisible == true { self.render() }
        })
    }

    @objc private func openSiteClicked(_ sender: NSButton) {
        guard let name = sender.identifier?.rawValue,
              let snapshot = WebStateMonitor.shared.current,
              let site = snapshot.sites.first(where: { $0.name == name }) else { return }
        WebUIAction.openSite(site, settings: snapshot.settings)
    }
    @objc private func openMainWindow() {
        DevBoxApp.shared.togglePopover(openWindow: true)
        switch selectedTab {
        case .databases: MainWindowController.shared.showDatabasesPage(nil)
        case .sites: MainWindowController.shared.showSitesPage(nil)
        case .services: MainWindowController.shared.showServicesPage(nil)
        case .overview: break
        }
    }

    @objc private func openServices() {
        DevBoxApp.shared.togglePopover(openWindow: true)
        MainWindowController.shared.showServicesPage(nil)
    }

    @objc private func openPublicTunnel() {
        DevBoxApp.shared.togglePopover(openWindow: true)
        MainWindowController.shared.showPublicTunnel()
    }
    @objc private func quitApp() { NSApp.terminate(nil) }
    @objc private func openSettings() {
        view.window?.performClose(nil)
        DevBoxApp.shared.openPreferences()
    }
}

// MARK: - Palette

private final class TrayCanvas: NSView {
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = DS.canvas.trayCGColor(in: effectiveAppearance)
    }
}

private enum TrayPalette {
    private static func color(dark: NSColor, light: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        }
    }

    static let secondary = DS.muted
    static let tertiary = color(dark: NSColor(white: 1, alpha: 0.42), light: NSColor(white: 0, alpha: 0.40))
    static let accent = NSColor.controlAccentColor
    static let accentText = NSColor.linkColor
    static let positive = NSColor.systemGreen
    static let positiveFill = NSColor.systemGreen
    static let danger = NSColor.systemRed
    static let warning = NSColor.systemOrange
}

extension NSColor {
    /// Layer colors are static `CGColor`s, so a dynamic color has to be resolved
    /// against the view's appearance explicitly. Resolving it lazily (at draw
    /// time) would leave layers stuck with whichever appearance was current when
    /// the color was assigned.
    func trayCGColor(in appearance: NSAppearance) -> CGColor {
        var resolved = cgColor
        appearance.performAsCurrentDrawingAppearance {
            resolved = cgColor
        }
        return resolved
    }
}


private enum TrayTone {
    case positive, idle, pending, negative

    /// Dot / glyph accent color, readable on the popover material.
    var color: NSColor {
        switch self {
        case .positive: return TrayPalette.positive
        case .idle: return NSColor.systemGray
        case .pending: return TrayPalette.warning
        case .negative: return TrayPalette.danger
        }
    }
}

extension WebStateMonitor.Snapshot {
    /// Everything DevBox is keeping up right now, databases included.
    func runningCount(inventory: [ManagedDB]) -> Int {
        (status.nginxRunning ? 1 : 0) + (status.dnsmasqRunning ? 1 : 0)
            + status.phpRunning.values.filter { $0 }.count
            + localServices.filter(\.running).count + inventory.filter(\.isRunning).count
    }
}

// A flipped document starts at the top even when its content is shorter than the viewport.
private final class TrayFlippedStackView: NSStackView {
    override var isFlipped: Bool { true }
}

// MARK: - Surfaces

private final class TraySearchWell: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = DS.surface.trayCGColor(in: effectiveAppearance)
        layer?.borderColor = DS.line.trayCGColor(in: effectiveAppearance)
    }
}

// MARK: - Glyph

private final class TrayGlyph: NSView {
    private let symbol: String
    private let fallback: String?
    private let resourceName: String?
    private let color: NSColor
    private let side: CGFloat
    private let imageView = NSImageView()

    private let solid: Bool

    init(symbol: String, fallback: String? = nil, resourceName: String? = nil, color: NSColor, side: CGFloat, solid: Bool = false) {
        self.solid = solid
        self.symbol = symbol
        self.fallback = fallback
        self.resourceName = resourceName
        self.color = color
        self.side = side
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.imageScaling = .scaleProportionallyDown
        addSubview(imageView)
        var constraints = [
            widthAnchor.constraint(equalToConstant: side),
            heightAnchor.constraint(equalToConstant: side),
            imageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            imageView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ]
        if let resourceName {
            let inset = solid ? 1.0 : 0.84
            constraints += [
                imageView.widthAnchor.constraint(equalToConstant: side * inset),
                imageView.heightAnchor.constraint(equalToConstant: side * inset),
            ]
            imageView.setAccessibilityIdentifier("tray-svg-\(resourceName)")
        }
        NSLayoutConstraint.activate(constraints)
        refreshAppearance()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }
    private func refreshAppearance() {
        // Tint through `contentTintColor` instead of baking the color into the
        // bitmap: rasterising a dynamic color captures whichever appearance was
        // active at that moment and would not follow a light/dark switch.
        if let resourceName, let image = DS.logoImage(resourceName) {
            image.isTemplate = true
            imageView.image = image
        } else {
            imageView.image = DS.symbol(symbol, fallback: fallback, size: 15,
                                        weight: .semibold)
        }
        let tint = solid ? DS.ink : (resourceName.flatMap { Self.brand[$0] } ?? color)
        imageView.contentTintColor = NSColor(cgColor: tint.trayCGColor(in: effectiveAppearance)) ?? tint
    }
}

extension TrayGlyph {
    private static func tint(light: Int, dark: Int) -> NSColor {
        func rgb(_ v: Int) -> NSColor {
            NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                    blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        }
        let l = rgb(light), d = rgb(dark)
        return NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? d : l }
    }
    /// Brand tints; dark mode uses lighter variants so the marks stay visible on dark tiles.
    static let brand: [String: NSColor] = [
        "mysql": tint(light: 0x00758F, dark: 0x4FB3D9),
        "mariadb": tint(light: 0xC0765A, dark: 0xE0A080),
        "postgresql": tint(light: 0x336791, dark: 0x6FA8DC),
        "redis": tint(light: 0xDC382D, dark: 0xFF6B5E),
        "nginx": tint(light: 0x009639, dark: 0x2FCB6B),
    ]
}

// MARK: - Toggle

/// A compact switch drawn in-house so "on" is always the accent color, even
/// when the popover's window is inactive (NSSwitch greys out there).
final class TrayToggle: NSControl {
    static let size = NSSize(width: 32, height: 18)

    var isOn = false { didSet { if oldValue != isOn { animateKnob() } ; updateAccessibility() } }
    private var enabledFlag = true
    override var isEnabled: Bool {
        get { enabledFlag }
        set { enabledFlag = newValue; refresh() }
    }
    private let track = CALayer()
    private let knob = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: NSRect(origin: frameRect.origin, size: Self.size))
        wantsLayer = true
        layer?.addSublayer(track)
        track.addSublayer(knob)
        knob.backgroundColor = NSColor.white.cgColor
        knob.shadowColor = NSColor.black.cgColor
        knob.shadowOpacity = 0.25
        knob.shadowRadius = 1
        knob.shadowOffset = CGSize(width: 0, height: -0.5)
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        setAccessibilitySubrole(.switch)
        updateAccessibility()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { Self.size }
    override var acceptsFirstResponder: Bool { isEnabled }
    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { TrayRow.focusChanged(in: self) }
        return ok
    }
    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { TrayRow.focusChanged(in: self) }
        return ok
    }
    override var isFlipped: Bool { false }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        track.frame = bounds
        track.cornerRadius = bounds.height / 2
        let d = bounds.height - 4
        knob.bounds = CGRect(x: 0, y: 0, width: d, height: d)
        knob.cornerRadius = d / 2
        knob.position = knobPosition
        CATransaction.commit()
        refresh()
    }
    private var knobPosition: CGPoint {
        let d = bounds.height - 4
        return CGPoint(x: isOn ? bounds.width - 2 - d / 2 : 2 + d / 2, y: bounds.height / 2)
    }
    private func animateKnob() {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || window == nil
        CATransaction.begin()
        CATransaction.setAnimationDuration(reduce ? 0 : 0.15)
        CATransaction.setDisableActions(reduce)
        knob.position = knobPosition
        CATransaction.commit()
        refresh()
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
    private func refresh() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let on = TrayPalette.accent
        let off = dark ? NSColor(white: 0.39, alpha: 1) : NSColor(white: 0.71, alpha: 1)
        CATransaction.begin(); CATransaction.setDisableActions(window == nil || DS.reduceMotion)
        knob.backgroundColor = NSColor.white.cgColor
        track.backgroundColor = (isOn ? on : off).trayCGColor(in: effectiveAppearance)
        layer?.opacity = isEnabled ? 1 : 0.45
        CATransaction.commit()
    }
    private func updateAccessibility() {
        setAccessibilityValue(isOn ? 1 : 0)
        setAccessibilityEnabled(isEnabled)
    }

    private func flip() {
        guard isEnabled else { return }
        isOn.toggle()
        sendAction(action, to: target)
    }
    override func mouseDown(with event: NSEvent) { flip() }
    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " " { flip() } else { super.keyDown(with: event) }
    }
    override func performClick(_ sender: Any?) { flip() }
    override func accessibilityPerformPress() -> Bool { flip(); return true }
}

// MARK: - Small parts

/// A small static status dot.
private final class TrayDot: NSView {
    private var color: NSColor

    init(color: NSColor, diameter: CGFloat = 7) {
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = diameter / 2
        refreshAppearance()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    func configure(color: NSColor) {
        self.color = color
        refreshAppearance()
    }

    private func refreshAppearance() {
        layer?.backgroundColor = color.trayCGColor(in: effectiveAppearance)
    }
}

private final class TraySpinner: NSView {
    private let spokes = CAShapeLayer()
    private var color: NSColor
    private var animating = false

    init(color: NSColor = TrayPalette.secondary) {
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(spokes)
        setAccessibilityLabel("Operation in progress")
        refreshAppearance()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { NSSize(width: 12, height: 12) }

    override func layout() {
        super.layout()
        spokes.frame = bounds
        let path = CGMutablePath()
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let radius = min(bounds.width, bounds.height) / 2
        for index in 0..<12 {
            let angle = CGFloat(index) * (.pi / 6)
            path.move(to: CGPoint(x: center.x + cos(angle) * radius * 0.50,
                                  y: center.y + sin(angle) * radius * 0.50))
            path.addLine(to: CGPoint(x: center.x + cos(angle) * radius * 0.94,
                                     y: center.y + sin(angle) * radius * 0.94))
        }
        spokes.path = path
        spokes.lineWidth = max(0.8, radius * 0.15)
        spokes.lineCap = .round
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stopAnimation() } else if animating { startAnimation() }
    }

    func setColor(_ color: NSColor) {
        self.color = color
        refreshAppearance()
    }

    func startAnimation() {
        animating = true
        guard window != nil else { return }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            spokes.removeAnimation(forKey: "spin")
            spokes.opacity = 1
            return
        }
        spokes.opacity = 1
        guard spokes.animation(forKey: "spin") == nil else { return }
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = -2 * Double.pi
        spin.duration = 0.9
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        spokes.add(spin, forKey: "spin")
    }

    func stopAnimation() {
        animating = false
        spokes.removeAnimation(forKey: "spin")
    }

    private func refreshAppearance() {
        spokes.strokeColor = color.trayCGColor(in: effectiveAppearance)
        spokes.fillColor = nil
    }
}

private final class TrayRow: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    /// Body click; explicit controls inside the card handle their own clicks.
    var onClick: (() -> Void)?
    private var tracking: NSTrackingArea?
    private var hovered = false {
        didSet {
            needsDisplay = true
            onHoverChanged?(hovered)
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        if let tracking { addTrackingArea(tracking) }
    }
    override func mouseEntered(with event: NSEvent) { pointerInside = true; syncHover() }
    override func mouseExited(with event: NSEvent) { pointerInside = false; syncHover() }
    func setHovered(_ inside: Bool) { pointerInside = inside; syncHover() }
    private var pointerInside = false
    /// Keyboard focus on a control inside the card also reveals its actions.
    private func syncHover() {
        var focused = false
        if let responder = window?.firstResponder as? NSView, responder.isDescendant(of: self) { focused = true }
        let value = pointerInside || focused
        if value != hovered { hovered = value }
    }
    /// Called by focusable controls inside a row when they gain/lose first
    /// responder. Deferred one turn so window.firstResponder is settled.
    static func focusChanged(in view: NSView) {
        var node = view.superview
        while let current = node, !(current is TrayRow) { node = current.superview }
        guard let row = node as? TrayRow else { return }
        DispatchQueue.main.async { [weak row] in row?.syncHover() }
    }
    override func mouseUp(with event: NSEvent) {
        guard let onClick, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onClick()
    }
    override func resetCursorRects() {
        if onClick != nil { addCursorRect(bounds, cursor: .pointingHand) }
    }
    private var first = false
    private var last = false

    func configureEdges(first: Bool, last: Bool) {
        self.first = first
        self.last = last
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        // Extend interior corners past the clip so adjacent rows share a straight edge.
        let radius: CGFloat = 10
        var rect = bounds
        if !first { rect.size.height += radius }
        if !last { rect.origin.y -= radius; rect.size.height += radius }
        bounds.clip()
        let fill = hovered ? DS.surface.blended(withFraction: 0.07, of: DS.ink) ?? DS.surface : DS.surface
        fill.setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        if !last {
            DS.line.setFill()
            let inset = Metrics.rowPadding + Metrics.glyphSide + 10
            NSRect(x: inset, y: 0, width: max(0, bounds.width - inset), height: 1 / (window?.backingScaleFactor ?? 1)).fill()
        }
    }
}

/// Tiny neutral pill, e.g. "HTTPS".
private final class TrayPill: NSView {
    private let label = NSTextField(labelWithString: "")
    init(text: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.cornerCurve = .continuous
        label.stringValue = text
        label.font = .systemFont(ofSize: 9, weight: .semibold)
        label.textColor = TrayPalette.secondary
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 14),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refresh()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refresh() }
    private func refresh() {
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).trayCGColor(in: effectiveAppearance)
    }
}

// MARK: - Buttons

final class TrayButton: NSButton {
    enum Style { case action, primary, icon, link, segment, dashboardTab }

    let style: Style
    var isSelectedTab = false { didSet { if oldValue != isSelectedTab { refreshAppearance() } } }
    /// `title` is rewritten whenever `attributedTitle` is assigned (it mirrors
    /// the attributed string), so keep the original text separately.
    private let baseTitle: String
    private var tracking: NSTrackingArea?
    private var hovered = false

    init(title: String = "", symbol: String? = nil, accessibility: String? = nil, style: Style) {
        self.style = style
        self.baseTitle = title
        super.init(frame: .zero)
        cell = DSLabelButtonCell()
        self.title = title
        isBordered = false
        wantsLayer = true
        layer?.cornerCurve = .continuous
        switch style {
        case .action: layer?.cornerRadius = 7
        case .icon: layer?.cornerRadius = 7
        case .link: layer?.cornerRadius = 6
        case .segment: layer?.cornerRadius = 7
        case .primary, .dashboardTab: layer?.cornerRadius = 14
        }
        if let symbol {
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: accessibility ?? title)?
                .withSymbolConfiguration(.init(pointSize: style == .icon ? 13 : 11, weight: .medium))
        }
        if let accessibility { setAccessibilityLabel(accessibility) }
        refreshAppearance()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isEnabled: Bool { didSet { refreshAppearance() } }
    // Unbordered buttons reserve focus-ring padding; zeroing it keeps the frame
    // identical to the layout constraints so rows stay pixel-aligned.
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }
    override var intrinsicContentSize: NSSize { cell?.cellSize ?? super.intrinsicContentSize }

    private var preferredImagePosition: NSButton.ImagePosition {
        guard image != nil else { return .noImage }
        if baseTitle.isEmpty { return .imageOnly }
        switch style {
        case .action, .link: return .imageTrailing
        default: return .imageLeading
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        if let tracking { addTrackingArea(tracking) }
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; refreshAppearance() }
    override func mouseExited(with event: NSEvent) { hovered = false; refreshAppearance() }
    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { TrayRow.focusChanged(in: self) }
        return ok
    }
    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { TrayRow.focusChanged(in: self) }
        return ok
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refreshAppearance() }

    func refreshAppearance() {
        let accent = TrayPalette.accent
        var foreground: NSColor
        var fill = NSColor.clear

        switch style {
        case .action, .primary:
            foreground = isEnabled ? DS.canvas : TrayPalette.secondary
            fill = DS.ink.withAlphaComponent(isEnabled ? (hovered ? 0.84 : 1) : 0.05)
        case .icon:
            foreground = isEnabled ? (hovered ? .labelColor : TrayPalette.secondary) : .tertiaryLabelColor
            fill = NSColor.labelColor.withAlphaComponent(hovered ? 0.09 : 0)
        case .link:
            foreground = isEnabled ? TrayPalette.accentText : .tertiaryLabelColor
            fill = accent.withAlphaComponent(hovered ? 0.10 : 0)
        case .segment, .dashboardTab:
            foreground = isSelectedTab || hovered ? DS.ink : DS.muted
            fill = DS.ink.withAlphaComponent(hovered && !isSelectedTab ? 0.06 : 0)
        }

        contentTintColor = foreground
        DS.setBackground(layer, fill.trayCGColor(in: effectiveAppearance), duration: 0.12)
        let size: CGFloat = style == .link ? 11 : 12
        let weight: NSFont.Weight
        switch style {
        case .link: weight = .medium
        case .segment, .dashboardTab: weight = isSelectedTab ? .semibold : .medium
        default: weight = .semibold
        }
        let font = NSFont.systemFont(ofSize: size, weight: weight)
        self.font = font

        attributedTitle = NSAttributedString(string: baseTitle, attributes: [
            .font: font, .foregroundColor: foreground,
        ])
        // Re-assert after the title assignment: NSButton recalculates its cell
        // layout and would otherwise reorder the icon.
        imagePosition = preferredImagePosition
        imageHugsTitle = true
        if style == .segment || style == .dashboardTab {
            setAccessibilityValue(isSelectedTab ? "Selected" : "")
        }
    }
}

extension DS {
    /// The one prominent button of a page.
    static func pageActionButton(_ title: String, target: AnyObject?, action: Selector) -> NSButton {
        let b = TrayButton(title: title, symbol: "plus", style: .primary)
        b.target = target
        b.action = action
        b.heightAnchor.constraint(equalToConstant: 28).isActive = true
        b.widthAnchor.constraint(equalToConstant: ceil(b.intrinsicContentSize.width) + 10).isActive = true
        return b
    }
}

final class PageTabBar: NSView {
    enum Style { case compact, dashboard, filter }
    private var isCapsule: Bool { style != .compact }

    private let style: Style
    private let stack = NSStackView()
    private let indicator = CALayer()
    private var buttons: [TrayButton] = []
    private var selection: Int?
    private var animateSelection = false

    init(titles: [String], style: Style = .compact, target: AnyObject, action: Selector) {
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
        if isCapsule {
            layer?.cornerCurve = .continuous
            layer?.borderWidth = 0.5
        }
        indicator.cornerRadius = 1
        indicator.cornerCurve = .continuous
        layer?.addSublayer(indicator)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.distribution = style == .filter ? .fill : .fillEqually
        stack.spacing = isCapsule ? 2 : 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        for (index, title) in titles.enumerated() {
            let button = TrayButton(title: title, accessibility: title,
                                    style: isCapsule ? .dashboardTab : .segment)
            button.tag = index
            button.target = target
            button.action = action
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            button.heightAnchor.constraint(equalToConstant: 26).isActive = true
            if style == .dashboard {
                button.widthAnchor.constraint(greaterThanOrEqualToConstant: 82).isActive = true
            } else if style == .filter {
                button.widthAnchor.constraint(equalToConstant: ceil(button.intrinsicContentSize.width) + 12).isActive = true
            }
            buttons.append(button)
            stack.addArrangedSubview(button)
        }
        let inset: CGFloat = isCapsule ? 3 : 0
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: isCapsule ? inset : 1),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: isCapsule ? -inset : -4),
        ])
        refreshAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func select(_ index: Int) {
        guard buttons.indices.contains(index), selection != index else { return }
        animateSelection = selection != nil
        selection = index
        for button in buttons { button.isSelectedTab = button.tag == index }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        if isCapsule {
            layer?.cornerRadius = bounds.height / 2
            indicator.cornerRadius = bounds.height / 2 - 3
        }
        guard let selection else { return }
        stack.layoutSubtreeIfNeeded()
        let button = buttons[selection]
        let rect = convert(button.bounds, from: button)
        let width = min(rect.width, ceil(button.attributedTitle.size().width) + 12)
        let destination = isCapsule ? rect : NSRect(x: rect.midX - width / 2, y: bounds.minY, width: width, height: 2)
        let animate = animateSelection && window != nil && !DS.reduceMotion && !indicator.frame.isEmpty
        animateSelection = false
        guard indicator.frame != destination else { return }
        let start = indicator.presentation() ?? indicator
        let fromPosition = start.position
        let fromBounds = start.bounds
        indicator.removeAnimation(forKey: "selection")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        indicator.frame = destination
        CATransaction.commit()
        if animate {
            let position = DS.spring("position", from: fromPosition)
            let bounds = DS.spring("bounds", from: fromBounds)
            let group = CAAnimationGroup()
            group.animations = [position, bounds]
            group.duration = position.duration
            indicator.add(group, forKey: "selection")
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    private func refreshAppearance() {
        if isCapsule {
            indicator.backgroundColor = (DS.isDark(self) ? DS.ink.withAlphaComponent(0.14) : DS.surface).trayCGColor(in: effectiveAppearance)
            // From macOS 26 the toolbar already draws a glass capsule around the page tabs.
            if style == .dashboard, #available(macOS 26.0, *) {
                layer?.borderWidth = 0
                return
            }
            layer?.backgroundColor = DS.ink.withAlphaComponent(0.05).trayCGColor(in: effectiveAppearance)
            layer?.borderColor = DS.ink.withAlphaComponent(0.10).trayCGColor(in: effectiveAppearance)
        } else {
            indicator.backgroundColor = TrayPalette.accent.trayCGColor(in: effectiveAppearance)
        }
    }
}
