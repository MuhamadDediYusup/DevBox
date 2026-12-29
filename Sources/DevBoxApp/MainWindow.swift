import AppKit
import DevBoxCore

// MARK: - Main Window

enum MainWindowDestination: Int, CaseIterable {
    case databases, sites, services, runtimes, settings

    var title: String {
        switch self {
        case .databases: return "Databases"
        case .sites: return "Sites"
        case .services: return "Services"
        case .runtimes: return "Runtimes"
        case .settings: return "Settings"
        }
    }
}

protocol PageAccessoryProviding: AnyObject {
    var onSummaryUpdate: ((String, Bool) -> Void)? { get set }
    var filters: [NSView] { get }
    var accessoryViews: [NSView] { get }
}

extension PageAccessoryProviding {
    var filters: [NSView] { [] }
}

private extension NSToolbarItem.Identifier {
    static let addInstance = NSToolbarItem.Identifier("DevBox.addInstance")
    static let refreshList = NSToolbarItem.Identifier("DevBox.refresh")
    static let startAll = NSToolbarItem.Identifier("DevBox.startAll")
    static let stopAll = NSToolbarItem.Identifier("DevBox.stopAll")
    static let brand = NSToolbarItem.Identifier("DevBox.brand")
    static let pages = NSToolbarItem.Identifier("DevBox.pages")
    static let search = NSToolbarItem.Identifier("DevBox.search")
    static let actions = NSToolbarItem.Identifier("DevBox.actions")
}

final class MainWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    private static var active: MainWindowController?
    private static var lastClosedPage: MainWindowDestination?
    private static var lastClosedSearch = ""
    static var shared: MainWindowController {
        if let active { return active }
        let controller = MainWindowController()
        active = controller
        if let lastClosedPage {
            if controller.container.current != lastClosedPage { controller.sidebar.select(lastClosedPage) }
            controller.container.searchText = lastClosedSearch
        }
        return controller
    }
    static var hasVisibleWindow = false

    private let sidebar = SidebarController()
    private let container = ContentContainerController()
    private var splitController: MainSplitController!
    private var addSheet: AddInstanceSheet?
    private weak var searchButton: NSButton?
    private var runButtons: [NSButton] = []
    private lazy var tabs = PageTabBar(titles: MainWindowDestination.allCases.map(\.title),
                                       style: .dashboard, target: self, action: #selector(tabClicked(_:)))

    @objc private func tabClicked(_ button: NSButton) {
        guard let destination = MainWindowDestination(rawValue: button.tag) else { return }
        sidebar.select(destination)
    }


    private convenience init() {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "DevBox"
        win.backgroundColor = DS.canvas
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.toolbarStyle = .unified
        win.isReleasedWhenClosed = false
        win.contentMinSize = NSSize(width: 800, height: 480)
        win.center()
        self.init(window: win)
        win.delegate = self
        win.setFrameAutosaveName("DevBoxMainWindow")

        sidebar.onSelect = { [weak self] destination in self?.show(destination) }
        container.onSummary = { [weak self] _ in self?.sidebar.updateBadges() }

        let split = MainSplitController(sidebar: sidebar, content: container)
        splitController = split
        split.view.frame = NSRect(x: 0, y: 0, width: 980, height: 620)
        split.view.autoresizingMask = [.width, .height]
        win.contentView = split.view
        split.view.translatesAutoresizingMaskIntoConstraints = true

        _ = sidebar.view
        let toolbar = NSToolbar(identifier: "DevBox.main.v5")
        toolbar.centeredItemIdentifier = .pages
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        win.toolbar = toolbar
    }

    /// True only while the window is actually on screen: shown, not
    /// miniaturized and not fully occluded. Drives the poll timer.
    private func updateVisibility(closing: Bool = false) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard Self.active === self else { return }
        let wasVisible = Self.hasVisibleWindow
        if closing {
            Self.hasVisibleWindow = false
        } else if let window {
            Self.hasVisibleWindow = window.isVisible && !window.isMiniaturized
                && window.occlusionState.contains(.visible)
        } else {
            Self.hasVisibleWindow = false
        }
        if Self.hasVisibleWindow && !wasVisible {
            sidebar.updateBadges()
            DevBoxApp.shared.reload(forceFresh: true, quiet: true)
        }
        DevBoxApp.shared.startPolling()
    }

    override func showWindow(_ sender: Any?) {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        if window?.isMiniaturized == true { window?.deminiaturize(sender) }
        super.showWindow(sender)
        // Occlusion state lags ordering by a runloop turn; treat a freshly
        // shown window as visible and let the occlusion callback correct it.
        let wasVisible = Self.hasVisibleWindow
        Self.hasVisibleWindow = window?.isVisible == true && window?.isMiniaturized == false
        if Self.hasVisibleWindow && !wasVisible { sidebar.updateBadges() }
        DevBoxApp.shared.startPolling()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) { updateVisibility() }
    func windowDidMiniaturize(_ notification: Notification) { updateVisibility() }
    func windowDidDeminiaturize(_ notification: Notification) { updateVisibility() }

    func windowWillClose(_ notification: Notification) {
        updateVisibility(closing: true)
        Self.lastClosedPage = container.current
        Self.lastClosedSearch = container.searchText
        Self.active = nil
        NSApp.setActivationPolicy(.accessory)
    }

    private func show(_ destination: MainWindowDestination) {
        tabs.select(destination.rawValue)
        searchButton?.isEnabled = destination != .settings
        container.show(destination)
        window?.toolbar?.validateVisibleItems()
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.brand, .flexibleSpace, .pages, .flexibleSpace, .actions]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
            + [.space, .refreshList, .startAll, .stopAll, .search, .addInstance]
    }

    private func brandView() -> NSView {
        let logo = NSImageView()
        if let image = DS.logoImage("logo") {
            // Toolbars dim template images, so draw the ink colour directly.
            logo.image = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { rect in
                image.draw(in: rect)
                DS.ink.setFill()
                rect.fill(using: .sourceIn)
                return true
            }
        } else {
            logo.image = DS.symbol("shippingbox", size: 13)
        }
        logo.contentTintColor = .labelColor
        logo.imageScaling = .scaleProportionallyDown
        logo.translatesAutoresizingMaskIntoConstraints = false
        logo.widthAnchor.constraint(equalToConstant: 20).isActive = true
        logo.heightAnchor.constraint(equalToConstant: 20).isActive = true
        let name = NSTextField(labelWithString: "DevBox")
        name.textColor = DS.ink
        name.font = .systemFont(ofSize: 13, weight: .bold)
        let stack = NSStackView(views: [logo, name])
        stack.orientation = .horizontal
        stack.spacing = 7
        stack.alignment = .centerY
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        return stack
    }

    /// Start/Stop grouped apart from Refresh/Search; equal 28×28 hit areas.
    private func actionsView() -> NSView {
        func make(_ symbol: String, _ tip: String, _ action: Selector) -> DSIconButton {
            let button = DSIconButton()
            button.setSymbol(symbol, description: tip, pointSize: 13, weight: .regular)
            button.toolTip = tip
            button.target = self
            button.action = action
            if action == #selector(searchClicked) {
                searchButton = button
                button.isEnabled = container.current != .settings
            }
            return button
        }
        runButtons = [
            make("play", "Start all services and databases", #selector(startAllClicked)),
            make("stop", "Stop all services and databases", #selector(stopAllClicked)),
        ]
        let run = NSStackView(views: runButtons)
        let tools = NSStackView(views: [
            make("arrow.clockwise", "Rescan all services", #selector(refreshClicked)),
            make("magnifyingglass", "Search", #selector(searchClicked)),
        ])
        for group in [run, tools] {
            group.orientation = .horizontal
            group.spacing = 2
        }
        let all = NSStackView(views: [run, tools])
        all.orientation = .horizontal
        all.spacing = 12
        all.alignment = .centerY
        all.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 6)
        return all
    }

    private func iconItem(_ identifier: NSToolbarItem.Identifier, label: String, tip: String,
                          symbol: String, action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = label
        item.toolTip = tip
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .regular))
        item.isBordered = false
        item.target = self
        item.action = action
        return item
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch identifier {
        case .actions:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.view = actionsView()
            item.label = "Actions"
            item.visibilityPriority = .high
            return item
        case .brand:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.view = brandView()
            item.label = "DevBox"
            item.isBordered = false
            return item
        case .pages:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.view = tabs
            item.label = "Pages"
            return item
        case .startAll:
            return iconItem(identifier, label: "Start All", tip: "Start all local services",
                            symbol: "play", action: #selector(startAllClicked))
        case .stopAll:
            return iconItem(identifier, label: "Stop All", tip: "Stop all running services",
                            symbol: "stop", action: #selector(stopAllClicked))
        case .refreshList:
            return iconItem(identifier, label: "Refresh", tip: "Rescan all services",
                            symbol: "arrow.clockwise", action: #selector(refreshClicked))
        case .search:
            return iconItem(identifier, label: "Search", tip: "Search (⌘F)",
                            symbol: "magnifyingglass", action: #selector(searchClicked))
        case .addInstance:
            return iconItem(identifier, label: "New Database", tip: "Create a database",
                            symbol: "plus", action: #selector(addClicked))
        default:
            return nil
        }
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        if item.itemIdentifier == .search { return container.current != .settings }
        if item.itemIdentifier == .addInstance {
            return container.current == .databases
        }
        return true
    }

    @objc private func startAllClicked() {
        runAll("Starting", done: "Everything is running") { ServiceOrchestrator.startAll() }
    }

    @objc private func stopAllClicked() {
        runAll("Stopping", done: "Everything is stopped") { ServiceOrchestrator.stopAll() }
    }

    private func runAll(_ verb: String, done: String, _ work: @escaping () -> OperationResult) {
        guard let content = window?.contentView, runButtons.allSatisfy(\.isEnabled) else { return }
        runButtons.forEach { $0.isEnabled = false }
        ToastHUD.show(message: "\(verb) all services…", in: content, symbol: "hourglass", tint: .secondaryLabelColor)
        WebUIAction.run(work, onFinish: { [weak self] result in
            self?.runButtons.forEach { $0.isEnabled = true }
            if result.ok { ToastHUD.show(message: done, in: content) }
            else { WebUIAction.alert("\(verb) everything did not finish", result.message) }
            DevBoxApp.shared.reload(forceFresh: true, quiet: true)
            self?.refreshClicked()
        })
    }

    @objc private func refreshClicked() {
        switch container.current {
        case .databases: DevBoxApp.shared.reload(forceFresh: true)
        case .sites: container.sites.reload()
        case .services: container.services.reload()
        case .runtimes: container.runtimes.reload()
        case .settings: container.settings.refresh()
        }
        sidebar.updateBadges()
    }

    @objc private func searchClicked() {
        container.focusSearch()
    }

    // MARK: Menu & keyboard actions (dispatched through the responder chain)

    func showPublicTunnel() {
        sidebar.select(.sites)
        window?.contentView?.layoutSubtreeIfNeeded()
        container.sites.showTunnel()
    }

    func showSettingsPage() { sidebar.select(.settings) }

    @objc func showDatabasesPage(_ sender: Any?) { sidebar.select(.databases) }
    @objc func showSitesPage(_ sender: Any?) { sidebar.select(.sites) }
    @objc func showServicesPage(_ sender: Any?) { sidebar.select(.services) }
    @objc func showRuntimesPage(_ sender: Any?) { sidebar.select(.runtimes) }
    @objc func focusSearchField(_ sender: Any?) { container.focusSearch() }
    @objc func refreshAll(_ sender: Any?) { refreshClicked() }
    @objc func newInstance(_ sender: Any?) {
        if container.current != .databases { sidebar.select(.databases) }
        addClicked()
    }

    @objc func addService(_ sender: Any?) {
        guard let window else { return }
        AddServiceSheet.present(on: window)
    }

    @objc func addClicked() {
        guard container.current == .databases else { return }
        let sheet = AddInstanceSheet(existing: container.databases.inventory)
        addSheet = sheet
        guard let sheetWindow = sheet.window else { return }
        window?.beginSheet(sheetWindow) { [weak self] _ in
            self?.addSheet = nil
            DevBoxApp.shared.reload(forceFresh: true)
        }
    }
}

// MARK: - Split Controller

final class MainSplitController: NSSplitViewController {
    init(sidebar: SidebarController, content: ContentContainerController) {
        super.init(nibName: nil, bundle: nil)
        let side = NSSplitViewItem(sidebarWithViewController: sidebar)
        side.minimumThickness = 220
        side.maximumThickness = 280
        side.canCollapse = true
        addSplitViewItem(side)
        side.isCollapsed = true

        let main = NSSplitViewItem(viewController: content)
        main.minimumThickness = 540
        addSplitViewItem(main)
        splitView.autosaveName = "DevBoxTabLayout"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

// MARK: - Content Container

final class ContentContainerController: NSViewController, NSTextFieldDelegate {
    private(set) var current: MainWindowDestination = .databases
    private(set) lazy var databases: DatabasesViewController = {
        let controller = DatabasesViewController()
        controller.onResultCount = { [weak self] shown, total in self?.updateCount(.databases, shown, total) }
        return controller
    }()
    private(set) lazy var sites: SitesTabController = {
        let controller = SitesTabController()
        controller.onResultCount = { [weak self] shown, total in self?.updateCount(.sites, shown, total) }
        controller.onClearSearch = { [weak self] in self?.searchField.stringValue = "" }
        return controller
    }()
    private(set) lazy var services: ServicesTabController = {
        let controller = ServicesTabController()
        controller.onResultCount = { [weak self] shown, total in self?.updateCount(.services, shown, total) }
        return controller
    }()
    private(set) lazy var runtimes: RuntimesTabController = {
        let controller = RuntimesTabController()
        controller.onResultCount = { [weak self] shown, total in self?.updateCount(.runtimes, shown, total) }
        return controller
    }()
    private(set) lazy var settings = StartupSettingsController()
    var onSummary: ((String) -> Void)?

    private let searchField = DSSearchField()
    private let pageTitle = NSTextField(labelWithString: "")
    private let pageSummary = NSTextField(labelWithString: "")
    private let heading = NSStackView()
    private lazy var headingHeight = heading.heightAnchor.constraint(equalToConstant: 40)
    private let controlRow = NSStackView()
    private lazy var controlHeight = controlRow.heightAnchor.constraint(equalToConstant: 32)
    private let pageHost = NSView()
    private let countLabel = NSTextField(labelWithString: "")
    private var searchWork: DispatchWorkItem?
    private let loadBanner = NSTextField(wrappingLabelWithString: "")
    private lazy var pageTopPlain = pageHost.topAnchor.constraint(equalTo: controlRow.bottomAnchor, constant: 12)
    private lazy var pageTopBanner = pageHost.topAnchor.constraint(equalTo: loadBanner.bottomAnchor, constant: 10)

    deinit { NotificationCenter.default.removeObserver(self) }

    /// Shows/hides the "instances.json couldn't be read" warning from Store.lastLoadError.
    @objc func refreshLoadBanner() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.refreshLoadBanner() }
            return
        }
        _ = view
        let error = Store.lastLoadError
        let show = error != nil
        if let error {
            loadBanner.stringValue = "⚠︎ instances.json couldn't be read and was preserved unchanged: \(error)"
        }
        guard loadBanner.isHidden == show else { return }
        loadBanner.isHidden = !show
        pageTopPlain.isActive = !show
        pageTopBanner.isActive = show
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        refreshLoadBanner()
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 560))
        let inset = DS.pageInset

        pageTitle.font = .systemFont(ofSize: 20, weight: .semibold)
        pageTitle.textColor = DS.ink
        pageSummary.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        pageSummary.textColor = DS.muted
        pageSummary.lineBreakMode = .byTruncatingTail
        pageSummary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        heading.orientation = .horizontal
        heading.alignment = .centerY
        heading.spacing = DS.gapSm
        heading.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(heading)

        searchField.placeholderString = "Find a database"
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false
        let preferredWidth = searchField.widthAnchor.constraint(equalToConstant: 264)
        preferredWidth.priority = .defaultLow
        preferredWidth.isActive = true
        searchField.widthAnchor.constraint(greaterThanOrEqualToConstant: 96).isActive = true
        searchField.toolTip = "Filter this list (⌘F, Esc clears)"

        countLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        countLabel.textColor = DS.muted
        countLabel.lineBreakMode = .byTruncatingTail
        countLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        countLabel.isHidden = true

        controlRow.orientation = .horizontal
        controlRow.spacing = DS.gapSm
        controlRow.alignment = .centerY
        controlRow.translatesAutoresizingMaskIntoConstraints = false
        pageHost.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(controlRow)
        root.addSubview(pageHost)

        // Non-intrusive warning when instances.json couldn't be read.
        loadBanner.font = .systemFont(ofSize: 12)
        loadBanner.textColor = .systemOrange
        loadBanner.isSelectable = true
        loadBanner.isHidden = true
        loadBanner.maximumNumberOfLines = 3
        loadBanner.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(loadBanner)
        // loadView can run again if the view is ever reloaded; never double-register.
        NotificationCenter.default.removeObserver(self, name: .devboxStateDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshLoadBanner),
                                               name: .devboxStateDidChange, object: nil)

        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 10),
            heading.leadingAnchor.constraint(equalTo: controlRow.leadingAnchor),
            heading.trailingAnchor.constraint(equalTo: controlRow.trailingAnchor),
            headingHeight,
            controlRow.topAnchor.constraint(equalTo: heading.bottomAnchor),
            controlRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -inset),
            controlRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: inset),
            controlHeight,

            loadBanner.topAnchor.constraint(equalTo: controlRow.bottomAnchor, constant: 10),
            loadBanner.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: inset),
            loadBanner.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -inset),
            pageTopPlain,
            pageHost.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            pageHost.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            pageHost.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        view = root
    }

    func focusSearch() {
        guard current != .settings else { return }
        searchField.focus()
    }

    /// Live filtering, debounced ~120 ms.
    func controlTextDidChange(_ obj: Notification) {
        searchWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.applySearch() }
        searchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    /// Esc clears the search and returns focus to the list.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        searchField.stringValue = ""
        applySearch()
        view.window?.makeFirstResponder(nil)
        return true
    }

    private func applySearch() {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        switch current {
        case .databases: databases.setFilterText(query)
        case .sites: sites.setFilterText(query)
        case .services: services.setFilterText(query)
        case .runtimes: runtimes.setFilterText(query)
        case .settings: break
        }
    }

    var searchText: String {
        get { searchField.stringValue }
        set {
            searchField.stringValue = newValue
            applySearch()
        }
    }

    private func updateCount(_ page: MainWindowDestination, _ shown: Int, _ total: Int) {
        guard page == current else { return }
        countLabel.stringValue = "\(shown) of \(total)"
        countLabel.isHidden = shown == total
    }

    func show(_ destination: MainWindowDestination) {
        let target: NSViewController
        switch destination {
        case .databases: target = databases
        case .sites: target = sites
        case .services: target = services
        case .runtimes: target = runtimes
        case .settings: target = settings
        }
        let changed = destination != current
        let forward = destination.rawValue > current.rawValue
        current = destination
        _ = view

        searchField.stringValue = ""
        countLabel.isHidden = true
        switch destination {
        case .databases:
            searchField.placeholderString = "Find a database"
        case .sites:
            searchField.placeholderString = "Find a site"
        case .services:
            searchField.placeholderString = "Find a service"
        case .runtimes:
            searchField.placeholderString = "Find a tool or version"
        case .settings: break
        }

        guard changed || children.isEmpty else { applySearch(); return }

        pageTitle.stringValue = destination.title
        pageSummary.stringValue = ""
        let page = target as? PageAccessoryProviding
        page?.onSummaryUpdate = { [weak self] text, _ in
            guard let self, self.current == destination else { return }
            self.pageSummary.stringValue = text
            self.onSummary?(text)
        }

        for child in children {
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        addChild(target)
        target.view.translatesAutoresizingMaskIntoConstraints = false
        pageHost.addSubview(target.view)
        NSLayoutConstraint.activate([
            target.view.leadingAnchor.constraint(equalTo: pageHost.leadingAnchor),
            target.view.trailingAnchor.constraint(equalTo: pageHost.trailingAnchor),
            target.view.topAnchor.constraint(equalTo: pageHost.topAnchor),
            target.view.bottomAnchor.constraint(equalTo: pageHost.bottomAnchor),
        ])

        heading.arrangedSubviews.forEach { heading.removeArrangedSubview($0); $0.removeFromSuperview() }
        controlRow.arrangedSubviews.forEach { controlRow.removeArrangedSubview($0); $0.removeFromSuperview() }
        let showsSearch = destination != .settings
        headingHeight.constant = showsSearch ? 44 : 0
        heading.isHidden = !showsSearch
        controlHeight.constant = showsSearch ? 32 : 0
        controlRow.isHidden = !showsSearch
        pageTopPlain.constant = showsSearch ? 14 : 0
        if showsSearch {
            heading.addArrangedSubview(pageTitle)
            heading.addArrangedSubview(pageSummary)
            let titleSpacer = NSView()
            titleSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
            heading.addArrangedSubview(titleSpacer)
            page?.accessoryViews.forEach { heading.addArrangedSubview($0) }
            let spacer = NSView()
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            controlRow.addArrangedSubview(searchField)
            page?.filters.forEach { controlRow.addArrangedSubview($0) }
            controlRow.addArrangedSubview(countLabel)
            controlRow.addArrangedSubview(spacer)
            applySearch()
        }

        if changed { DS.slideIn(target.view, fromRight: forward) }

        switch destination {
        case .databases:
            DevBoxApp.shared.reload(quiet: true)
        case .sites:
            sites.reload()
        case .services:
            services.reload()
        case .runtimes:
            runtimes.reload()
        case .settings:
            settings.refresh()
        }
    }
}

// MARK: - Sidebar

final class SidebarController: NSViewController {
    var onSelect: ((MainWindowDestination) -> Void)?

    private var items: [SidebarItemView] = []
    private let webDot = NSView()
    private let webLabel = NSTextField(labelWithString: "")
    private let dbLabel = NSTextField(labelWithString: "")

    override func loadView() {
        let effect = SidebarBackdrop(frame: NSRect(x: 0, y: 0, width: 240, height: 500))

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        stack.translatesAutoresizingMaskIntoConstraints = false

        func add(_ view: NSView) {
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        func item(_ title: String, _ symbol: String, _ destination: MainWindowDestination) -> SidebarItemView {
            let view = SidebarItemView(title: title, symbol: symbol)
            view.onClick = { [weak self] in self?.select(destination) }
            view.destination = destination
            items.append(view)
            return view
        }

        add(item("Databases", "cylinder", .databases))
        add(item("Sites", "globe", .sites))
        add(item("Services", "server.rack", .services))
        add(item("Runtimes", "square.stack.3d.up", .runtimes))

        // Bottom: hairline, Settings, status
        let bottom = NSStackView()
        bottom.orientation = .vertical
        bottom.alignment = .leading
        bottom.spacing = 4
        bottom.translatesAutoresizingMaskIntoConstraints = false

        let line = HairlineView(frame: .zero)
        line.translatesAutoresizingMaskIntoConstraints = false
        let settings = item("Settings", "gearshape", .settings)

        webDot.wantsLayer = true
        webDot.layer?.cornerRadius = 3
        webDot.translatesAutoresizingMaskIntoConstraints = false
        webDot.widthAnchor.constraint(equalToConstant: 6).isActive = true
        webDot.heightAnchor.constraint(equalToConstant: 6).isActive = true
        for label in [webLabel, dbLabel] {
            label.font = .systemFont(ofSize: 11.5)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingTail
        }
        dbLabel.textColor = DS.muted
        let webRow = NSStackView(views: [webDot, webLabel])
        webRow.orientation = .horizontal
        webRow.spacing = 7
        webRow.alignment = .centerY
        let status = NSStackView(views: [webRow, dbLabel])
        status.orientation = .vertical
        status.alignment = .leading
        status.spacing = 2
        status.edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 0, right: 8)

        bottom.addArrangedSubview(settings)
        settings.widthAnchor.constraint(equalTo: bottom.widthAnchor).isActive = true
        bottom.addArrangedSubview(status)

        effect.addSubview(stack)
        effect.addSubview(line)
        effect.addSubview(bottom)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: effect.safeAreaLayoutGuide.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -12),

            bottom.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 10),
            bottom.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -12),
            bottom.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -14),

            line.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 14),
            line.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -14),
            line.heightAnchor.constraint(equalToConstant: 0.5),
            line.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -8),
        ])
        view = effect
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(self, selector: #selector(updateBadges),
                                               name: .devboxWebStateDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(updateBadges),
                                               name: .devboxStateDidChange, object: nil)
        let saved = UserDefaults.standard.string(forKey: "DevBox.lastPage")
        select(saved == "sites" ? .sites : saved == "services" ? .services : saved == "runtimes" ? .runtimes : .databases)
        updateBadges()
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    func select(_ destination: MainWindowDestination) {
        _ = view
        let key: String?
        switch destination {
        case .databases: key = "databases"
        case .sites: key = "sites"
        case .services: key = "services"
        case .runtimes: key = "runtimes"
        case .settings: key = nil
        }
        if let key { UserDefaults.standard.set(key, forKey: "DevBox.lastPage") }
        items.forEach { $0.isSelected = $0.destination == destination }
        onSelect?(destination)
    }

    @objc func updateBadges() {
        _ = view
        let inventory = DevBoxApp.shared.inventory
        let running = inventory.filter { $0.isRunning }.count
        let sites = WebStateMonitor.shared.current?.sites ?? []
        let webStatus = WebStateMonitor.shared.current?.status
        let svcCount = WebStateMonitor.shared.current.map { 2 + $0.php.count + $0.localServices.count + $0.brewServices.count } ?? 0
        for item in items {
            switch item.destination {
            case .databases: item.count = inventory.isEmpty ? "" : "\(inventory.count)"
            case .sites: item.count = sites.isEmpty ? "" : "\(sites.count)"
            case .services: item.count = svcCount > 0 ? "\(svcCount)" : ""
            case .runtimes, .settings, nil: break
            }
        }
        let webUp = webStatus?.nginxRunning == true
        webDot.layer?.backgroundColor = (webUp ? NSColor.systemGreen : NSColor.tertiaryLabelColor).cgColor
        webLabel.stringValue = webUp ? "Web server  127.0.0.1" : "Web server stopped"
        dbLabel.stringValue = inventory.isEmpty
            ? "No databases"
            : "\(running) of \(inventory.count) databases running"
    }
}

final class SidebarItemView: NSView {
    var destination: MainWindowDestination?
    var onClick: (() -> Void)?
    var isSelected = false { didSet { refresh() } }
    var count: String = "" { didSet { countLabel.stringValue = count } }

    private let icon = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let symbol: String
    private var hovered = false
    private var tracking: NSTrackingArea?

    init(title: String, symbol: String) {
        self.symbol = symbol
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 13)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        countLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        countLabel.textColor = .tertiaryLabelColor
        countLabel.alignment = .right
        for v: NSView in [icon, titleLabel, countLabel] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 28),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            titleLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: countLabel.leadingAnchor, constant: -6),
            countLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            countLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; refresh() }
    override func mouseExited(with event: NSEvent) { hovered = false; refresh() }
    override func mouseDown(with event: NSEvent) { onClick?() }

    /// Colours are resolved here, so they must resolve in this view's appearance:
    /// a theme switch arrives outside any drawing pass.
    private func refresh() {
        effectiveAppearance.performAsCurrentDrawingAppearance { applyColors() }
    }

    private func applyColors() {
        let dark = DS.isDark(self)
        let fill: NSColor
        if isSelected {
            fill = dark ? NSColor(white: 1, alpha: 0.08) : NSColor(white: 0, alpha: 0.06)
        } else if hovered {
            fill = dark ? NSColor(white: 1, alpha: 0.04) : NSColor(white: 0, alpha: 0.035)
        } else {
            fill = .clear
        }
        DS.setBackground(layer, fill.cgColor, duration: isSelected ? 0.18 : 0.12)
        icon.image = DS.symbol(symbol, size: 14, weight: .regular,
                               tint: isSelected ? .labelColor : .secondaryLabelColor)
        titleLabel.textColor = isSelected ? .labelColor : .secondaryLabelColor
        titleLabel.font = .systemFont(ofSize: 13, weight: isSelected ? .medium : .regular)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }
}

// MARK: - Databases

final class DatabasesViewController: NSViewController, PageAccessoryProviding {
    private(set) var inventory: [ManagedDB] = []
    private var displayedInventory: [ManagedDB] = []
    private var filterQuery: String = ""
    private var runningOnly = false
    private var sourceIndex = 0
    private var shownIDs: [AnyHashable] = []
    private var lastRendered: [ManagedDB] = []
    private var lastPendingSig: [String] = []
    var onResultCount: ((Int, Int) -> Void)?

    private var tableView: DatabaseTableView!
    private var listBox: GroupedListBox!
    private var emptyState: EmptyStateView!
    private var accountSheet: DatabaseAccountSheet?

    private lazy var runningToggle = DS.textButton("Running only", symbol: "line.3.horizontal.decrease",
                                                   target: self, action: #selector(runningToggled))
    private lazy var sourcePopup: NSPopUpButton = {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItems(withTitles: ["All sources", "DevBox", "DBngin", "Homebrew"])
        popup.isBordered = false
        popup.font = .systemFont(ofSize: 12.5, weight: .medium)
        popup.contentTintColor = DS.muted
        popup.target = self
        popup.action = #selector(sourceChanged)
        return popup
    }()
    private lazy var newButton = DS.pageActionButton("New Database",
                                                     target: self, action: #selector(newDatabaseClicked))

    var filters: [NSView] { [runningToggle, sourcePopup] }
    var accessoryViews: [NSView] { [newButton] }
    var onSummaryUpdate: ((String, Bool) -> Void)? {
        didSet { if isViewLoaded { updateSummary() } }
    }

    override func loadView() {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 500))

        tableView = DatabaseTableView(frame: NSRect(x: 0, y: 0, width: 680, height: 400))
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("row"))
        column.title = "Databases"
        column.width = 680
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
        tableView.menuProvider = { [weak self] row in self?.contextMenu(forRow: row) }
        tableView.onActivate = { [weak self] row in self?.toggleRow(row) }
        tableView.onCopy = { [weak self] row in
            guard let self, row < self.displayedInventory.count else { return }
            self.copyConnection(self.displayedInventory[row])
        }
        tableView.autoresizingMask = [.width]

        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.verticalScrollElasticity = .allowed

        listBox = GroupedListBox(frame: .zero)
        content.addSubview(listBox)
        listBox.embed(scroll)

        emptyState = EmptyStateView(frame: .zero)
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        emptyState.isHidden = true
        content.addSubview(emptyState)

        NSLayoutConstraint.activate([
            listBox.topAnchor.constraint(equalTo: content.topAnchor),
            listBox.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: DS.pageInset),
            listBox.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -DS.pageInset),
            listBox.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -DS.pageInset),

            emptyState.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            emptyState.topAnchor.constraint(equalTo: content.topAnchor),
            emptyState.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -40),
        ])
        view = content
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(self, selector: #selector(stateChanged),
                                               name: .devboxStateDidChange, object: nil)
        let defaults = UserDefaults.standard
        runningOnly = defaults.bool(forKey: "DevBox.db.runningOnly")
        sourceIndex = min(max(defaults.integer(forKey: "DevBox.db.source"), 0), 3)
        runningToggle.isOn = runningOnly
        sourcePopup.selectItem(at: sourceIndex)
        render()
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    func setFilterText(_ text: String) {
        filterQuery = text.lowercased()
        applyFilters()
    }

    @objc private func runningToggled() {
        runningOnly.toggle()
        runningToggle.isOn = runningOnly
        UserDefaults.standard.set(runningOnly, forKey: "DevBox.db.runningOnly")
        applyFilters()
    }

    @objc private func sourceChanged() {
        sourceIndex = sourcePopup.indexOfSelectedItem
        UserDefaults.standard.set(sourceIndex, forKey: "DevBox.db.source")
        applyFilters()
    }

    private func clearFilters() {
        filterQuery = ""
        runningOnly = false
        runningToggle.isOn = false
        sourceIndex = 0
        sourcePopup.selectItem(at: 0)
        applyFilters()
    }

    private func applyFilters() {
        guard isViewLoaded else { return }
        displayedInventory = inventory.filter { db in
            if !filterQuery.isEmpty {
                let matches = db.name.lowercased().contains(filterQuery) ||
                              "\(db.port)".contains(filterQuery) ||
                              db.kind.rawValue.lowercased().contains(filterQuery)
                guard matches else { return false }
            }
            if runningOnly && !db.isRunning { return false }
            switch sourceIndex {
            case 1: return db.source == .devbox
            case 2: return db.source == .dbngin
            case 3: return db.source == .brew
            default: return true
            }
        }
        let newIDs = displayedInventory.map { AnyHashable($0.id) }
        let pendingSig = DevBoxApp.shared.pendingOps.map { "\($0.key)=\($0.value.label)" }.sorted()
        let unchanged = newIDs == shownIDs && displayedInventory == lastRendered
            && pendingSig == lastPendingSig && !shownIDs.isEmpty
        lastRendered = displayedInventory
        lastPendingSig = pendingSig
        if !unchanged { DS.updateTable(tableView, from: shownIDs, to: newIDs) } // skip idle-poll rebuilds
        shownIDs = newIDs
        onResultCount?(displayedInventory.count, inventory.count)
        listBox.setRows(displayedInventory.count, rowHeight: DS.rowHeight)

        let loading = inventory.isEmpty && DevBoxApp.shared.scanning
        emptyState.setLoading(loading)
        if loading {
            emptyState.configure(symbol: "cylinder", title: "Looking for databases…",
                                 detail: "Scanning DevBox, DBngin and Homebrew.")
        } else if inventory.isEmpty {
            emptyState.configure(symbol: "cylinder", title: "No databases yet",
                                 detail: "Add PostgreSQL, MySQL or Redis. Databases from DBngin and Homebrew appear here on their own.",
                                 actionTitle: "New Database…", action: { [weak self] in self?.newDatabaseClicked() })
        } else {
            emptyState.configure(symbol: "magnifyingglass", title: "No matching databases",
                                 detail: "Nothing matches the current search or filters.",
                                 actionTitle: "Clear filters", action: { [weak self] in self?.clearFilters() })
        }
        emptyState.isHidden = !displayedInventory.isEmpty
    }

    @objc private func stateChanged() {
        render()
    }

    private func render() {
        updateInventory(DevBoxApp.shared.inventory)
    }

    func updateInventory(_ current: [ManagedDB]) {
        inventory = current
        applyFilters()
        updateSummary()
    }

    private func updateSummary() {
        let running = inventory.filter { $0.isRunning }.count
        let summaryText = inventory.isEmpty
            ? ""
            : "\(running) of \(inventory.count) running"
        onSummaryUpdate?(summaryText, running > 0)
    }

    @objc private func newDatabaseClicked() {
        MainWindowController.shared.addClicked()
    }

    private func copyConnection(_ db: ManagedDB) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(DBInventory.connectionString(db), forType: .string)
        ToastHUD.show(message: "Copied connection string", in: view)
    }

    @objc private func rowDoubleClicked() {
        let row = tableView.clickedRow
        guard row >= 0, row < displayedInventory.count else { return }
        copyConnection(displayedInventory[row])
    }

    private func toggleRow(_ row: Int) {
        guard row >= 0, row < displayedInventory.count else { return }
        let db = displayedInventory[row]
        guard DevBoxApp.shared.pendingOps[db.id] == nil, db.isRunning || db.engineAvailable else {
            NSSound.beep()
            return
        }
        DevBoxApp.shared.perform(db.isRunning ? .stopping : .starting, for: db)
    }

    private func contextMenu(forRow row: Int) -> NSMenu? {
        guard row >= 0, row < displayedInventory.count else { return nil }
        let db = displayedInventory[row]
        let pending = DevBoxApp.shared.pendingOps[db.id]
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ symbol: String, _ action: Selector, enabled: Bool = true) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.image = DS.menuIcon(symbol)
            item.target = self
            item.representedObject = db
            item.isEnabled = enabled
            menu.addItem(item)
        }
        if db.isRunning {
            add("Stop", "stop", #selector(actionStop(_:)), enabled: pending == nil)
        } else {
            add("Start", "play", #selector(actionStart(_:)), enabled: pending == nil && db.engineAvailable)
        }
        add("Restart", "arrow.clockwise", #selector(actionRestart(_:)), enabled: pending == nil)
        menu.addItem(.separator())
        add("Copy Connection String", "link", #selector(actionCopyString(_:)))
        add("Copy Port", "number", #selector(actionCopyPort(_:)))
        add("Copy CLI Command", "terminal", #selector(actionCopyCommand(_:)))
        if db.kind != .redis {
            add("Manage Username & Password…", "person.badge.key", #selector(actionManageAccount(_:)),
                enabled: pending == nil)
        }
        menu.addItem(.separator())
        add("Open in Terminal", "apple.terminal", #selector(actionOpenClient(_:)))
        add("Show Data Folder in Finder", "folder", #selector(actionReveal(_:)),
            enabled: FileManager.default.fileExists(atPath: db.dataDir.path))
        if db.source == .devbox {
            menu.addItem(.separator())
            add("Change Port…", "number", #selector(actionChangePort(_:)), enabled: pending == nil)
            add("Rename…", "pencil", #selector(actionRename(_:)), enabled: pending == nil)
            add("Delete Instance…", "trash", #selector(actionDelete(_:)), enabled: pending == nil && !db.isRunning)
        }
        return menu
    }

    @objc private func actionChangePort(_ sender: NSMenuItem) {
        guard let db = sender.representedObject as? ManagedDB, db.source == .devbox,
              let id = UUID(uuidString: String(db.id.dropFirst("devbox-".count))) else { return }
        guard !db.isRunning else {
            WebUIAction.alert("Stop \(db.name) first", "Stop the database before changing its port.")
            return
        }
        let alert = NSAlert()
        alert.messageText = "Change port for \(db.name)"
        alert.informativeText = "The new port takes effect on the next start. Update your project’s connection settings to match."
        let field = WebUIAction.portField(db.port, label: "Database port")
        field.frame.size = NSSize(width: 250, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        while alert.runModal() == .alertFirstButtonReturn {
            guard let port = Int(field.stringValue), (1024...65535).contains(port) else {
                alert.informativeText = "Enter a port from 1024 to 65535."
                continue
            }
            guard port != db.port else { return }
            WebUIAction.run({ Store.changePort(id: id, from: db.port, to: port) }, onFinish: { [weak self] result in
                DevBoxApp.shared.reload(forceFresh: true)
                if !result.ok { WebUIAction.alert("Couldn’t change port", result.message) }
                else if let self { ToastHUD.show(message: result.message, in: self.view) }
            })
            break
        }
    }

    @objc private func actionManageAccount(_ sender: NSMenuItem) {
        guard let db = sender.representedObject as? ManagedDB, db.kind != .redis else { return }
        guard db.isRunning else {
            WebUIAction.alert("Start \(db.name) first", "The database must be running to manage its accounts.")
            return
        }
        guard accountSheet == nil, let parent = view.window else { return }
        let sheet = DatabaseAccountSheet(database: db)
        accountSheet = sheet
        guard let child = sheet.window else { accountSheet = nil; return }
        parent.beginSheet(child) { [weak self] _ in self?.accountSheet = nil }
    }

    @objc private func actionStart(_ sender: NSMenuItem) {
        guard let db = sender.representedObject as? ManagedDB else { return }
        DevBoxApp.shared.perform(.starting, for: db)
    }

    @objc private func actionStop(_ sender: NSMenuItem) {
        guard let db = sender.representedObject as? ManagedDB else { return }
        DevBoxApp.shared.perform(.stopping, for: db)
    }

    @objc private func actionRestart(_ sender: NSMenuItem) {
        guard let db = sender.representedObject as? ManagedDB else { return }
        DevBoxApp.shared.perform(.restarting, for: db)
    }

    @objc private func actionCopyString(_ sender: NSMenuItem) {
        guard let db = sender.representedObject as? ManagedDB else { return }
        copyConnection(db)
    }

    @objc private func actionCopyCommand(_ sender: NSMenuItem) {
        guard let db = sender.representedObject as? ManagedDB else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(DBInventory.clientCommand(db), forType: .string)
        ToastHUD.show(message: "CLI command copied", in: view)
    }

    @objc private func actionOpenClient(_ sender: NSMenuItem) {
        guard let db = sender.representedObject as? ManagedDB else { return }
        let command = DBInventory.clientCommand(db)
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "tell application \"Terminal\"\nactivate\ndo script \"\(escaped)\"\nend tell"
        if let appleScript = NSAppleScript(source: script) {
            var error: NSDictionary?
            appleScript.executeAndReturnError(&error)
        }
    }

    @objc private func actionCopyPort(_ sender: NSMenuItem) {
        guard let db = sender.representedObject as? ManagedDB else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("\(db.port)", forType: .string)
        ToastHUD.show(message: "Copied port \(db.port)", in: view)
    }

    @objc private func actionReveal(_ sender: NSMenuItem) {
        guard let db = sender.representedObject as? ManagedDB else { return }
        NSWorkspace.shared.activateFileViewerSelecting([db.dataDir])
    }

    @objc private func actionDelete(_ sender: NSMenuItem) {
        guard let db = sender.representedObject as? ManagedDB else { return }
        confirmDelete(db)
    }

    @objc private func actionRename(_ sender: NSMenuItem) {
        guard let db = sender.representedObject as? ManagedDB else { return }
        promptRename(db)
    }

    /// Modal rename prompt: Return saves, Esc cancels, validation errors are
    /// shown inside the same prompt. Only the display name changes.
    private func promptRename(_ db: ManagedDB, initial: String? = nil, error: String? = nil) {
        guard db.source == .devbox,
              let uuid = UUID(uuidString: String(db.id.dropFirst("devbox-".count))) else { return }
        let alert = NSAlert()
        alert.messageText = "Rename \"\(db.name)\""
        alert.informativeText = error ?? "Only the display name changes. Data, port and running state are kept."
        if error != nil { alert.alertStyle = .warning }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = initial ?? db.name
        field.placeholderString = "Instance name"
        alert.accessoryView = field
        alert.addButton(withTitle: "Rename")   // Return
        alert.addButton(withTitle: "Cancel")   // Esc
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let newName = field.stringValue
        let reserved = Set(DevBoxApp.shared.inventory.filter { $0.source != .devbox }.map(\.name))
        let result = Store.rename(id: uuid, to: newName, reservedNames: reserved)
        guard result.ok else {
            promptRename(db, initial: newName, error: result.message)
            return
        }
        ToastHUD.show(message: result.message, in: view)
        DevBoxApp.shared.reload(forceFresh: true)
    }

    private func confirmDelete(_ db: ManagedDB) {
        guard db.source == .devbox else { return }
        guard !db.isRunning else {
            let alert = NSAlert()
            alert.messageText = "Stop \"\(db.name)\" before deleting"
            alert.runModal()
            return
        }
        let alert = NSAlert()
        alert.messageText = "Delete \"\(db.name)\"?"
        alert.informativeText = "Data directory will be removed:\n\(db.dataDir.path)"
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        DevBoxApp.shared.perform(.deleting, for: db)
    }

    func popMoreMenu(for db: ManagedDB, from anchor: NSView) {
        guard let menu = contextMenu(forRow: displayedInventory.firstIndex(where: { $0.id == db.id }) ?? -1) else { return }
        DS.openMenu(menu, at: anchor)
    }
}

// MARK: - Database Row

final class DBRowView: NSTableCellView {
    var onStartStop: ((ManagedDB) -> Void)?
    var onMore: ((ManagedDB, NSView) -> Void)?
    var onCopyPort: ((ManagedDB) -> Void)?

    private(set) var db: ManagedDB?
    private let background = ListRowBackground()
    private let logo = ChipIconView(side: 32, tile: true)
    private let nameLabel = NSTextField(labelWithString: "")
    private let sourceTag = TextChipView()
    private let metaLabel = NSTextField(labelWithString: "")
    private let statusPill = StatusPillView()
    private let toggle = TrayToggle()
    private let spinner = NSProgressIndicator()
    private lazy var moreButton = DS.iconButton("ellipsis", toolTip: "More actions",
                                                target: self, action: #selector(moreClicked))

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        background.translatesAutoresizingMaskIntoConstraints = false
        addSubview(background)
        for subview: NSView in [logo, nameLabel, sourceTag, metaLabel, statusPill, toggle, spinner, moreButton] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            background.addSubview(subview)
        }

        nameLabel.font = .systemFont(ofSize: 14, weight: .medium)
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        metaLabel.font = .systemFont(ofSize: 12)
        metaLabel.textColor = .secondaryLabelColor
        metaLabel.lineBreakMode = .byTruncatingTail
        metaLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        toggle.target = self
        toggle.action = #selector(startStopClicked)

        spinner.controlSize = .small
        spinner.style = .spinning
        spinner.isDisplayedWhenStopped = false

        NSLayoutConstraint.activate([
            background.leadingAnchor.constraint(equalTo: leadingAnchor),
            background.trailingAnchor.constraint(equalTo: trailingAnchor),
            background.topAnchor.constraint(equalTo: topAnchor),
            background.bottomAnchor.constraint(equalTo: bottomAnchor),

            logo.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: DS.rowInset),
            logo.centerYAnchor.constraint(equalTo: background.centerYAnchor),

            nameLabel.leadingAnchor.constraint(equalTo: logo.trailingAnchor, constant: DS.gapMd),
            nameLabel.bottomAnchor.constraint(equalTo: background.centerYAnchor, constant: -1),
            nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: sourceTag.leadingAnchor, constant: -8),

            sourceTag.leadingAnchor.constraint(equalTo: nameLabel.trailingAnchor, constant: 8),
            sourceTag.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
            sourceTag.trailingAnchor.constraint(lessThanOrEqualTo: statusPill.leadingAnchor, constant: -12),

            metaLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            metaLabel.topAnchor.constraint(equalTo: background.centerYAnchor, constant: 2),
            metaLabel.trailingAnchor.constraint(lessThanOrEqualTo: statusPill.leadingAnchor, constant: -12),

            moreButton.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -DS.gapSm),
            moreButton.centerYAnchor.constraint(equalTo: background.centerYAnchor),

            toggle.trailingAnchor.constraint(equalTo: moreButton.leadingAnchor, constant: -DS.gapMd),
            toggle.centerYAnchor.constraint(equalTo: background.centerYAnchor),

            spinner.centerXAnchor.constraint(equalTo: toggle.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: background.centerYAnchor),

            statusPill.trailingAnchor.constraint(equalTo: toggle.leadingAnchor, constant: -DS.gapMd),
            statusPill.centerYAnchor.constraint(equalTo: background.centerYAnchor),
            statusPill.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ db: ManagedDB, pending: PendingOp?) {
        self.db = db
        logo.configure(symbol: DS.engineSymbol(db.kind), fallback: DS.engineFallbackSymbol(db.kind),
                       tint: DS.engineColor(db.kind), chip: nil, logo: DS.engineLogoAsset(db.kind))
        nameLabel.stringValue = db.name
        nameLabel.toolTip = db.name
        sourceTag.configure(text: db.source.displayName, color: .secondaryLabelColor)
        metaLabel.stringValue = DS.databaseDetail(db)
        metaLabel.toolTip = "\(db.kind.displayName) \(db.version) · Port \(db.port)"

        if let pending {
            statusPill.configure(color: .systemOrange, text: pending.label)
        } else if !db.engineAvailable && !db.isRunning {
            statusPill.configure(color: .systemRed, text: "Missing")
        } else if db.isRunning {
            statusPill.configure(color: .systemGreen, text: "Running")
        } else {
            statusPill.configure(color: .tertiaryLabelColor, text: "Stopped")
        }

        let busy = pending != nil
        toggle.isHidden = busy
        spinner.isHidden = !busy
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        toggle.isOn = db.isRunning
        toggle.isEnabled = !busy && (db.isRunning || db.engineAvailable)
        toggle.toolTip = db.isRunning ? "Stop \(db.name)" : "Start \(db.name)"
        toggle.setAccessibilityLabel(toggle.toolTip)
        moreButton.isEnabled = !busy
        toolTip = "Double-click to copy the connection string"
    }

    @objc private func portClicked() {
        guard let db else { return }
        onCopyPort?(db)
    }

    @objc private func startStopClicked() {
        guard let db else { return }
        onStartStop?(db)
    }

    @objc private func moreClicked() {
        guard let db else { return }
        onMore?(db, moreButton)
    }
}

// MARK: - Table View with Context Menu

final class DatabaseTableView: NSTableView {
    var menuProvider: ((Int) -> NSMenu?)?
    /// Space / Return on the selected row.
    var onActivate: ((Int) -> Void)?
    /// ⌘C (Edit ▸ Copy) on the selected row.
    var onCopy: ((Int) -> Void)?

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let row = self.row(at: point)
        guard row >= 0 else { return nil }
        if !selectedRowIndexes.contains(row) {
            selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        return menuProvider?(row)
    }

    override func keyDown(with event: NSEvent) {
        let activationKeys: Set<UInt16> = [36, 49, 76]   // Return, Space, keypad Enter
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if activationKeys.contains(event.keyCode), modifiers.isEmpty, selectedRow >= 0, let onActivate {
            onActivate(selectedRow)
            return
        }
        super.keyDown(with: event)
    }

    @objc func copy(_ sender: Any?) {
        guard selectedRow >= 0, let onCopy else { NSSound.beep(); return }
        onCopy(selectedRow)
    }
}

// MARK: - Databases Table Delegate

extension DatabasesViewController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        displayedInventory.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let db = displayedInventory[row]
        let identifier = NSUserInterfaceItemIdentifier("db-row")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? DBRowView ?? {
            let view = DBRowView(frame: .zero)
            view.identifier = identifier
            view.onStartStop = { [weak self] db in
                guard self != nil else { return }
                DevBoxApp.shared.perform(db.isRunning ? .stopping : .starting, for: db)
            }
            view.onMore = { [weak self] db, anchor in
                self?.popMoreMenu(for: db, from: anchor)
            }
            view.onCopyPort = { [weak self] db in
                self?.copyConnection(db)
            }
            return view
        }()
        cell.configure(db, pending: DevBoxApp.shared.pendingOps[db.id])
        return cell
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        DS.rowHeight
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        ListTableRowView()
    }
}
