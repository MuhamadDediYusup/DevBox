import AppKit
import DevBoxCore

extension Notification.Name {
    static let devboxUpdatesDidChange = Notification.Name("devboxUpdatesDidChange")
}

/// Looks for new versions at most once a day, and only when a page that shows
/// them opens. Nothing is scheduled, so a closed window never causes a check.
final class UpdateMonitor {
    static let shared = UpdateMonitor()
    /// Only the running app turns this on; UI harnesses never reach the network.
    static var automatic = false
    static var check: () -> OperationResult = UpdateChecker.check

    private(set) var checking = false

    static func summary(_ count: Int) -> String {
        count == 0 ? "" : " · \(count) update\(count == 1 ? "" : "s")"
    }

    func checkIfDue() {
        guard Self.automatic, !checking, UpdateChecker.isDue else { return }
        check()
    }

    func check(_ completion: ((OperationResult) -> Void)? = nil) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !checking, !ServiceOperations.isClosing else { return }
        checking = true
        NotificationCenter.default.post(name: .devboxUpdatesDidChange, object: nil)
        DispatchQueue.global(qos: .utility).async {
            let result = Self.check()
            DispatchQueue.main.async {
                self.checking = false
                NotificationCenter.default.post(name: .devboxUpdatesDidChange, object: nil)
                WebStateMonitor.shared.refresh(force: true)
                completion?(result)
            }
        }
    }
}

/// Every language, tool and database engine on this Mac, one row per tool.
/// Nothing here polls: the list is read when the page opens and after a change.
final class RuntimesTabController: NSViewController, PageAccessoryProviding {
    /// Injectable so the screenshot harness never reads the real machine.
    static var load: () -> [RuntimeTool] = RuntimeManager.inventory
    static var loadUpdates: ([RuntimeTool]) -> [String: String] = UpdateChecker.updates

    var onSummaryUpdate: ((String, Bool) -> Void)?
    var onResultCount: ((Int, Int) -> Void)?
    private lazy var addButton = DS.pageActionButton("Add Runtime", target: self, action: #selector(addClicked))
    private lazy var checkButton = DS.textButton("Check for Updates", symbol: "arrow.down.circle", target: self, action: #selector(checkClicked))
    var accessoryViews: [NSView] { [addButton] }
    var filters: [NSView] { [checkButton] }

    private var tools: [RuntimeTool] = []
    private var updates: [String: String] = [:]
    private var updatesObserver: NSObjectProtocol?
    private var displayed: [RuntimeTool] = []
    private var pending: [String: String] = [:]
    private var shownIDs: [AnyHashable] = []
    private var filterQuery = ""
    private var loaded = false
    private var loading = false
    private var loadAgain = false

    private let tableView = DatabaseTableView()
    private let listBox = GroupedListBox(frame: .zero)
    private let emptyState = EmptyStateView(frame: .zero)

    override func loadView() {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 500))
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("runtime"))
        column.minWidth = 300
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.rowHeight = DS.rowHeight
        tableView.intercellSpacing = .zero
        tableView.gridStyleMask = .solidHorizontalGridLineMask
        tableView.gridColor = DS.line
        tableView.backgroundColor = .clear
        tableView.dataSource = self
        tableView.delegate = self
        tableView.setAccessibilityLabel("Runtimes")
        tableView.menuProvider = { [weak self] row in
            guard let self, self.displayed.indices.contains(row) else { return nil }
            return self.menu(for: self.displayed[row])
        }
        tableView.autoresizingMask = [.width]

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        listBox.embed(scroll)
        content.addSubview(listBox)
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(emptyState)
        NSLayoutConstraint.activate([
            listBox.topAnchor.constraint(equalTo: content.topAnchor),
            listBox.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: DS.pageInset),
            listBox.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -DS.pageInset),
            listBox.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -DS.pageInset),
            emptyState.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            emptyState.topAnchor.constraint(equalTo: content.topAnchor),
            emptyState.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        view = content
        applyFilters()
        updatesObserver = NotificationCenter.default.addObserver(
            forName: .devboxUpdatesDidChange, object: nil, queue: .main) { [weak self] _ in self?.updatesChanged() }
    }

    deinit { updatesObserver.map(NotificationCenter.default.removeObserver) }

    override func viewDidLayout() {
        super.viewDidLayout()
        tableView.sizeLastColumnToFit()
    }

    private func updatesChanged() {
        let checking = UpdateMonitor.shared.checking
        checkButton.updateTitle(checking ? "Checking…" : "Check for Updates")
        checkButton.isEnabled = !checking
        if !checking, view.window != nil { reload() }
    }

    @objc private func checkClicked() {
        UpdateMonitor.shared.check { [weak self] result in
            guard let self, self.view.window != nil else { return }
            if !result.ok { WebUIAction.alert("Couldn’t check for updates", result.message); return }
            let tools = self.tools
            DispatchQueue.global(qos: .userInitiated).async {
                let count = Self.loadUpdates(tools).count
                DispatchQueue.main.async {
                    ToastHUD.show(message: count == 0 ? "Everything is up to date"
                        : "\(count) update\(count == 1 ? "" : "s") available", in: self.view)
                }
            }
        }
    }

    func setFilterText(_ text: String) {
        filterQuery = text.lowercased()
        applyFilters()
    }

    func reload() {
        UpdateMonitor.shared.checkIfDue()
        if loading { loadAgain = true; return }
        loading = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let tools = Self.load()
            let updates = Self.loadUpdates(tools)
            DispatchQueue.main.async {
                guard let self else { return }
                self.loading = false
                self.loaded = true
                self.tools = tools
                self.updates = updates
                self.applyFilters()
                if self.loadAgain { self.loadAgain = false; self.reload() }
            }
        }
    }

    private func applyFilters() {
        guard isViewLoaded else { return }
        // A first install has no row yet, so its progress needs one of its own.
        let starting = RuntimeManager.offers().filter { offer in
            pending[offer.id] != nil && !tools.contains { $0.id == offer.id }
        }
        let all = tools + starting
        displayed = all.filter { tool in
            filterQuery.isEmpty || tool.name.lowercased().contains(filterQuery)
                || tool.source.lowercased().contains(filterQuery)
                || tool.versions.contains { $0.label.lowercased().contains(filterQuery) }
        }
        let ids = displayed.map { AnyHashable($0.id) }
        DS.updateTable(tableView, from: shownIDs, to: ids)
        shownIDs = ids
        onResultCount?(displayed.count, all.count)
        let versions = tools.reduce(0) { $0 + $1.versions.count }
        onSummaryUpdate?(tools.isEmpty ? "" : "\(tools.count) tools · \(versions) versions\(UpdateMonitor.summary(updates.count))", !tools.isEmpty)

        emptyState.setLoading(!loaded)
        if !loaded {
            emptyState.configure(symbol: "square.stack.3d.up", title: "Looking for runtimes…", detail: "")
        } else if all.isEmpty {
            emptyState.configure(symbol: "square.stack.3d.up", title: "No runtimes yet",
                                 detail: "Add PHP, Node.js, Python, Go and more. Versions from mise and Homebrew appear here on their own.",
                                 actionTitle: "Add Runtime…", action: { [weak self] in self?.addClicked() })
        } else {
            emptyState.configure(symbol: "magnifyingglass", title: "No matching runtimes",
                                 detail: "Nothing matches the current search.")
        }
        emptyState.isHidden = !displayed.isEmpty
        listBox.setRows(displayed.count, rowHeight: DS.rowHeight)
    }

    // MARK: Actions

    private func perform(_ label: String, on tool: RuntimeTool, failure: String,
                         _ work: @escaping (@escaping (String) -> Void) -> OperationResult) {
        guard pending[tool.id] == nil else { return }
        pending[tool.id] = label
        applyFilters()
        WebUIAction.run({
            work { message in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.pending[tool.id] != nil else { return }
                    self.pending[tool.id] = message
                    self.applyFilters()
                }
            }
        }, onFinish: { [weak self] result in
            guard let self else { return }
            self.pending[tool.id] = nil
            self.applyFilters()
            self.reload()
            DevBoxApp.shared.reload(forceFresh: true, quiet: true)
            WebStateMonitor.shared.refresh(force: true)
            if !result.ok { WebUIAction.alert(failure, result.message) }
            else if result.message.contains("\n") { WebUIAction.alert("Installed", result.message) }
            else if self.view.window != nil { ToastHUD.show(message: result.message, in: self.view) }
        })
    }

    @objc private func addClicked() { presentPicker(for: nil) }

    private func presentPicker(for tool: RuntimeTool?) {
        guard let window = view.window, window.attachedSheet == nil else { return }
        RuntimeVersionSheet.present(on: window, tool: tool, installed: tools) { [weak self] tool, version, makeDefault in
            let shown = ServiceCatalog.displayVersion(version.replacingOccurrences(of: "brew:", with: ""))
            self?.perform("Installing \(shown)…", on: tool, failure: "Couldn’t install \(tool.name) \(shown)") {
                RuntimeManager.install(tool, version: version, makeDefault: makeDefault, progress: $0)
            }
        }
    }

    private func update(_ tool: RuntimeTool) {
        perform("Updating…", on: tool, failure: "Couldn’t update \(tool.name)") { _ in RuntimeManager.update(tool) }
    }

    private func use(_ tool: RuntimeTool, _ version: RuntimeTool.Version) {
        guard !version.isDefault else { return }
        perform("Switching to \(version.label)…", on: tool, failure: "Couldn’t switch \(tool.name)") { _ in
            RuntimeManager.use(tool, version: version.id)
        }
    }

    private func remove(_ tool: RuntimeTool, _ version: RuntimeTool.Version) {
        // The blocker check reads the database list, so it runs off the main thread.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let blocker = RuntimeManager.removalBlocker(tool, version: version.id)
            DispatchQueue.main.async {
                guard let self else { return }
                if let blocker { WebUIAction.alert("Couldn’t remove \(tool.name) \(version.label)", blocker); return }
                self.confirmRemoval(tool, version)
            }
        }
    }

    private func confirmRemoval(_ tool: RuntimeTool, _ version: RuntimeTool.Version) {
        let title = tool.manager == .composer ? tool.name : "\(tool.name) \(version.label)"
        let alert = NSAlert()
        alert.messageText = "Remove \(title)?"
        alert.informativeText = Self.removalNote(tool)
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        perform("Removing \(version.label)…", on: tool, failure: "Couldn’t remove \(title)") { _ in
            RuntimeManager.remove(tool, version: version.id)
        }
    }

    private static func removalNote(_ tool: RuntimeTool) -> String {
        switch tool.manager {
        case .mise: return "mise deletes this version. Projects that ask for it will need to install it again."
        case .engine: return "Your databases and their data are not touched."
        case .php: return "Its PHP-FPM service stops. Sites without their own version use the default PHP."
        case .formula: return "Homebrew uninstalls it. If other packages need it, Homebrew keeps it and says which."
        case .node, .composer, .nginx, .external: return "You can install it again at any time."
        }
    }

    // MARK: Menu

    private final class MenuAction: NSObject {
        let run: () -> Void
        init(_ run: @escaping () -> Void) { self.run = run }
    }

    @objc private func runMenuAction(_ sender: NSMenuItem) { (sender.representedObject as? MenuAction)?.run() }

    private func item(_ title: String, _ symbol: String?, _ run: @escaping () -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(runMenuAction(_:)), keyEquivalent: "")
        item.target = self
        item.image = symbol.flatMap(DS.menuIcon)
        item.representedObject = MenuAction(run)
        return item
    }

    func menu(for tool: RuntimeTool) -> NSMenu? {
        guard pending[tool.id] == nil else { return nil }
        let menu = NSMenu()
        if tool.canAddVersion {
            menu.addItem(item("Install Another Version…", "plus") { [weak self] in self?.presentPicker(for: tool) })
        }
        if tool.canUpdate {
            menu.addItem(item("Update \(tool.name)", "arrow.down.circle") { [weak self] in
                self?.update(tool)
            })
        }
        func each(_ title: String, _ symbol: String, _ versions: [RuntimeTool.Version],
                  _ action: @escaping (RuntimeTool.Version) -> Void) {
            guard let first = versions.first else { return }
            if tool.versions.count == 1 {
                menu.addItem(item(title, symbol) { action(first) })
                return
            }
            let parent = NSMenuItem(title: title.replacingOccurrences(of: "…", with: ""), action: nil, keyEquivalent: "")
            parent.image = DS.menuIcon(symbol)
            let submenu = NSMenu()
            versions.forEach { version in submenu.addItem(item(version.label, nil) { action(version) }) }
            parent.submenu = submenu
            menu.addItem(parent)
        }
        each("Show in Finder", "folder", tool.versions.filter { !$0.path.isEmpty }) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: $0.path)])
        }
        let removable = tool.versions.filter(\.removable)
        if !removable.isEmpty {
            menu.addItem(.separator())
            each("Remove…", "trash", removable) { [weak self] in self?.remove(tool, $0) }
        }
        return menu
    }
}

extension RuntimesTabController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { displayed.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("runtime-row")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? RuntimeRowView ?? {
            let view = RuntimeRowView(frame: .zero)
            view.identifier = identifier
            view.onUse = { [weak self] tool, version in self?.use(tool, version) }
            view.onUpdate = { [weak self] tool in self?.update(tool) }
            view.onAdd = { [weak self] tool in self?.presentPicker(for: tool) }
            view.onMore = { [weak self] tool, anchor in
                if let menu = self?.menu(for: tool) { DS.openMenu(menu, at: anchor) }
            }
            return view
        }()
        let tool = displayed[row]
        cell.configure(tool, pending: pending[tool.id], update: updates[tool.id])
        return cell
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { DS.rowHeight }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { ListTableRowView() }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { true }
}

// MARK: - Row

final class RuntimeRowView: NSTableCellView {
    var onUse: ((RuntimeTool, RuntimeTool.Version) -> Void)?
    var onUpdate: ((RuntimeTool) -> Void)?
    var onAdd: ((RuntimeTool) -> Void)?
    var onMore: ((RuntimeTool, NSView) -> Void)?

    private var tool: RuntimeTool?
    private let card = ListRowBackground()
    private let chip = ChipIconView(side: 32, tile: true)
    private let nameLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let versionLabel = NSTextField(labelWithString: "")
    private let popup = NSPopUpButton()
    private let addButton = DSIconButton()
    private let moreButton = DSIconButton()
    private let spinner = NSProgressIndicator()
    private lazy var updateButton = DS.updateButton(target: self, action: #selector(updateClicked))

    override init(frame: NSRect) {
        super.init(frame: frame)
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)
        for view: NSView in [chip, nameLabel, detailLabel, updateButton, versionLabel, popup, addButton, moreButton, spinner] {
            view.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(view)
        }
        nameLabel.font = .systemFont(ofSize: 14, weight: .medium)
        detailLabel.font = .systemFont(ofSize: 11.5)
        detailLabel.textColor = .secondaryLabelColor
        versionLabel.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
        versionLabel.textColor = .secondaryLabelColor
        versionLabel.alignment = .right
        for label in [nameLabel, detailLabel, versionLabel] {
            label.lineBreakMode = .byTruncatingTail
            label.usesSingleLineMode = true
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        popup.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        popup.controlSize = .regular
        popup.target = self
        popup.action = #selector(versionChosen)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        addButton.setSymbol("plus", description: "Install another version")
        addButton.toolTip = "Install another version"
        addButton.target = self
        addButton.action = #selector(addClicked)
        moreButton.setSymbol("ellipsis", description: "More actions")
        moreButton.target = self
        moreButton.action = #selector(moreClicked)
        for button in [addButton, moreButton] { button.imagePosition = .imageOnly }

        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: leadingAnchor),
            card.trailingAnchor.constraint(equalTo: trailingAnchor),
            card.topAnchor.constraint(equalTo: topAnchor),
            card.bottomAnchor.constraint(equalTo: bottomAnchor),
            chip.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: DS.rowInset),
            chip.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            nameLabel.leadingAnchor.constraint(equalTo: chip.trailingAnchor, constant: DS.gapMd),
            nameLabel.bottomAnchor.constraint(equalTo: card.centerYAnchor, constant: -1),
            nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: updateButton.leadingAnchor, constant: -DS.gapMd),
            detailLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            detailLabel.topAnchor.constraint(equalTo: card.centerYAnchor, constant: 2),
            detailLabel.trailingAnchor.constraint(lessThanOrEqualTo: updateButton.leadingAnchor, constant: -DS.gapMd),
            updateButton.trailingAnchor.constraint(equalTo: popup.leadingAnchor, constant: -DS.gapMd),
            updateButton.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            moreButton.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -DS.gapSm),
            moreButton.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            addButton.trailingAnchor.constraint(equalTo: moreButton.leadingAnchor, constant: -DS.gapXs),
            addButton.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            popup.trailingAnchor.constraint(equalTo: addButton.leadingAnchor, constant: -DS.gapSm),
            popup.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            popup.widthAnchor.constraint(equalToConstant: 150),
            versionLabel.trailingAnchor.constraint(equalTo: popup.trailingAnchor, constant: -4),
            versionLabel.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            versionLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 150),
            spinner.trailingAnchor.constraint(equalTo: moreButton.trailingAnchor, constant: -4),
            spinner.centerYAnchor.constraint(equalTo: card.centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ tool: RuntimeTool, pending: String?, update: String? = nil) {
        self.tool = tool
        let busy = pending != nil
        if case .engine(let kind) = tool.manager {
            chip.configure(symbol: DS.engineSymbol(kind), fallback: DS.engineFallbackSymbol(kind),
                           tint: DS.engineColor(kind), chip: nil, logo: DS.engineLogoAsset(kind))
        } else if tool.manager == .nginx {
            chip.configure(symbol: "globe", tint: DS.muted, chip: nil, logo: "nginx")
        } else {
            chip.configure(monogram: tool.name)
        }
        nameLabel.stringValue = tool.name
        let available = update.map { $0 == "latest" ? "Update available · " : "\($0) available · " } ?? ""
        detailLabel.stringValue = pending ?? available + Self.detail(tool)
        updateButton.isHidden = busy || update == nil
        updateButton.toolTip = update.map { "Update \(tool.name) to \($0 == "latest" ? "the latest version" : $0)" }
        updateButton.setAccessibilityLabel(updateButton.toolTip)
        detailLabel.toolTip = detailLabel.stringValue

        popup.isHidden = busy || !tool.canSwitch
        versionLabel.isHidden = busy || tool.canSwitch
        // Several engine versions are listed in the detail line instead.
        versionLabel.stringValue = tool.versions.count == 1 ? tool.versions[0].label
            : tool.versions.isEmpty ? "Not installed" : "\(tool.versions.count) versions"
        addButton.isHidden = busy || !tool.canAddVersion
        moreButton.isHidden = busy
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }

        popup.removeAllItems()
        guard tool.canSwitch else { return }
        if tool.current == nil {
            popup.addItem(withTitle: "Choose a default")
        }
        for (index, version) in tool.versions.enumerated() {
            // Added through the menu: addItem(withTitle:) drops duplicate titles.
            let item = NSMenuItem(title: version.label, action: nil, keyEquivalent: "")
            item.tag = index
            item.toolTip = version.path
            popup.menu?.addItem(item)
            if version == tool.current { popup.select(item) }
        }
        popup.toolTip = "Default version"
        popup.setAccessibilityLabel("Default \(tool.name) version")
    }

    static func detail(_ tool: RuntimeTool) -> String {
        if tool.versions.isEmpty {
            return tool.requested.map { "\(tool.source) · \($0) is set but not installed" } ?? tool.source
        }
        if case .engine = tool.manager {
            return tool.versions.count == 1 ? tool.source
                : "\(tool.source) · \(tool.versions.map(\.label).joined(separator: ", "))"
        }
        let others = tool.versions.filter { !$0.isDefault }.map(\.label)
        if tool.canSwitch, !others.isEmpty {
            return "\(tool.source) · \(tool.current == nil ? "" : "also ")\(others.joined(separator: ", "))"
        }
        if let requested = tool.requested, requested != tool.current?.id { return "\(tool.source) · follows \(requested)" }
        return tool.versions.count > 1 ? "\(tool.source) · \(others.joined(separator: ", "))" : tool.source
    }

    @objc private func versionChosen() {
        guard let tool, let item = popup.selectedItem, let index = tool.versions.firstIndex(where: { $0.label == item.title }) else { return }
        let version = tool.versions.indices.contains(item.tag) && tool.versions[item.tag].label == item.title
            ? tool.versions[item.tag] : tool.versions[index]
        onUse?(tool, version)
    }

    @objc private func updateClicked() { if let tool { onUpdate?(tool) } }
    @objc private func addClicked() { if let tool { onAdd?(tool) } }
    @objc private func moreClicked() { if let tool { onMore?(tool, moreButton) } }
}

// MARK: - Version picker

/// Picks a tool and a version. Any version can also be typed, so a slow or
/// unreachable version list never blocks an install.
final class RuntimeVersionSheet: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    typealias Completion = (RuntimeTool, String, Bool) -> Void
    private static var active: RuntimeVersionSheet?

    /// Injectable for the screenshot harness.
    static var loadVersions: (RuntimeTool) -> Result<[AvailableVersion], DevBoxError> = RuntimeManager.available

    private let offers: [RuntimeTool]
    private let installed: [RuntimeTool]
    private let completion: Completion
    private var versions: [AvailableVersion] = []
    private var shown: [AvailableVersion] = []
    private var request = 0

    private let toolPopup = NSPopUpButton()
    private let search = NSTextField()
    private let table = NSTableView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let makeDefault = NSButton(checkboxWithTitle: "Use as the default version", target: nil, action: nil)
    private let installButton = NSButton(title: "Install", target: nil, action: nil)

    static func present(on parent: NSWindow, tool: RuntimeTool?, installed: [RuntimeTool], completion: @escaping Completion) {
        let sheet = RuntimeVersionSheet(tool: tool, installed: installed, completion: completion)
        active = sheet
        guard let window = sheet.window else { return }
        parent.beginSheet(window) { _ in active = nil }
        window.makeFirstResponder(sheet.search)
    }

    private init(tool: RuntimeTool?, installed: [RuntimeTool], completion: @escaping Completion) {
        offers = tool.map { [$0] } ?? RuntimeManager.offers()
        self.installed = installed
        self.completion = completion
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = tool.map { "Install \($0.name)" } ?? "Add Runtime"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        build(title: window.title, picksTool: tool == nil)
        toolChanged()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var tool: RuntimeTool { offers[max(0, toolPopup.indexOfSelectedItem)] }

    private var installedVersions: Set<String> {
        Set(installed.first { $0.id == tool.id }?.versions.map(\.id) ?? [])
    }

    private func build(title: String, picksTool: Bool) {
        guard let content = window?.contentView else { return }
        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 17, weight: .semibold)
        toolPopup.addItems(withTitles: offers.map(\.name))
        toolPopup.target = self
        toolPopup.action = #selector(toolChanged)
        toolPopup.setAccessibilityLabel("Runtime")
        toolPopup.isHidden = !picksTool
        search.placeholderString = "Search or type a version"
        search.delegate = self
        search.setAccessibilityLabel("Version")

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("version"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 28
        table.style = .plain
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.doubleAction = #selector(installClicked)
        table.target = self
        table.setAccessibilityLabel("Available versions")
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let box = GroupedListBox(frame: .zero)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        box.embed(scroll)
        // Taller than the sheet, so the list takes all the space the fields leave.
        box.setRows(20, rowHeight: table.rowHeight)

        message.font = .systemFont(ofSize: 12)
        message.textColor = .secondaryLabelColor
        message.alignment = .center
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelClicked))
        cancel.keyEquivalent = "\u{1b}"
        installButton.target = self
        installButton.action = #selector(installClicked)
        installButton.keyEquivalent = "\r"

        let fields = NSStackView(views: [heading, toolPopup, search])
        fields.orientation = .vertical
        fields.alignment = .leading
        fields.spacing = DS.gapMd
        for view in [fields, box, message, spinner, makeDefault, cancel, installButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        let inset: CGFloat = 24
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: 420),
            content.heightAnchor.constraint(equalToConstant: 480),
            fields.topAnchor.constraint(equalTo: content.topAnchor, constant: inset),
            fields.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset),
            fields.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -inset),
            toolPopup.widthAnchor.constraint(equalTo: fields.widthAnchor),
            search.widthAnchor.constraint(equalTo: fields.widthAnchor),
            box.topAnchor.constraint(equalTo: fields.bottomAnchor, constant: DS.gapMd),
            box.leadingAnchor.constraint(equalTo: fields.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: fields.trailingAnchor),
            box.bottomAnchor.constraint(equalTo: makeDefault.topAnchor, constant: -DS.gapMd),
            message.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            message.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: inset),
            message.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -inset),
            spinner.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            spinner.bottomAnchor.constraint(equalTo: message.topAnchor, constant: -DS.gapSm),
            makeDefault.leadingAnchor.constraint(equalTo: fields.leadingAnchor),
            makeDefault.bottomAnchor.constraint(equalTo: installButton.topAnchor, constant: -DS.gapLg),
            installButton.trailingAnchor.constraint(equalTo: fields.trailingAnchor),
            installButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            cancel.trailingAnchor.constraint(equalTo: installButton.leadingAnchor, constant: -DS.gapSm),
            cancel.centerYAnchor.constraint(equalTo: installButton.centerYAnchor),
        ])
    }

    @objc private func toolChanged() {
        let tool = tool
        search.stringValue = ""
        versions = []
        if case .engine = tool.manager { makeDefault.isHidden = true } else { makeDefault.isHidden = false }
        makeDefault.state = installed.contains { $0.id == tool.id } ? .off : .on
        request += 1
        let current = request
        spinner.startAnimation(nil)
        show("Loading versions…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Self.loadVersions(tool)
            DispatchQueue.main.async {
                guard let self, self.request == current else { return }
                self.spinner.stopAnimation(nil)
                switch result {
                case .success(let versions):
                    self.versions = versions
                    self.show("No matching version. Press Install to try what you typed.")
                case .failure(let error): self.show(error.message)
                }
            }
        }
    }

    private func show(_ text: String) {
        message.stringValue = text
        applySearch()
    }

    private func applySearch() {
        let query = search.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        shown = query.isEmpty ? versions : versions.filter {
            $0.version.lowercased().hasPrefix(query) || $0.note.lowercased().contains(query)
                || $0.version.lowercased().contains("@\(query)")
        }
        table.reloadData()
        message.isHidden = !shown.isEmpty
        // Preselect the newest version that is not installed; for Node.js that is the newest LTS.
        let fresh = shown.indices.filter { !installedVersions.contains(shown[$0].version) }
        if let row = fresh.first(where: { shown[$0].note.hasPrefix("LTS") }) ?? fresh.first {
            table.selectRowIndexes([row], byExtendingSelection: false)
            table.scrollRowToVisible(query.isEmpty ? max(0, row) : 0)
        }
        updateInstallButton()
    }

    private var choice: String? {
        if shown.indices.contains(table.selectedRow) { return shown[table.selectedRow].version }
        let typed = search.stringValue.trimmingCharacters(in: .whitespaces)
        return shown.isEmpty && !typed.isEmpty ? typed : nil
    }

    private func updateInstallButton() {
        installButton.isEnabled = choice.map { !installedVersions.contains($0) } ?? false
    }

    func controlTextDidChange(_ obj: Notification) { applySearch() }

    /// Arrow keys move through the list while the cursor stays in the field.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        let step = selector == #selector(NSResponder.moveDown(_:)) ? 1 : selector == #selector(NSResponder.moveUp(_:)) ? -1 : 0
        guard step != 0, !shown.isEmpty else { return false }
        let row = min(max(table.selectedRow + step, 0), shown.count - 1)
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
        return true
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }
    func tableViewSelectionDidChange(_ notification: Notification) { updateInstallButton() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("version-cell")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? VersionCell ?? VersionCell(identifier)
        let entry = shown[row]
        cell.configure(entry, installed: installedVersions.contains(entry.version))
        return cell
    }

    private func dismiss() {
        guard let window else { return }
        window.sheetParent?.endSheet(window)
    }

    @objc private func cancelClicked() { dismiss() }

    @objc private func installClicked() {
        guard installButton.isEnabled, let choice else { return }
        let tool = tool, isDefault = !makeDefault.isHidden && makeDefault.state == .on
        dismiss()
        completion(tool, choice, isDefault)
    }

    private final class VersionCell: NSTableCellView {
        private let title = NSTextField(labelWithString: "")
        private let note = NSTextField(labelWithString: "")

        init(_ identifier: NSUserInterfaceItemIdentifier) {
            super.init(frame: .zero)
            self.identifier = identifier
            title.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
            title.lineBreakMode = .byTruncatingMiddle
            title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            note.font = .systemFont(ofSize: 11.5)
            note.textColor = .secondaryLabelColor
            for view in [title, note] {
                view.translatesAutoresizingMaskIntoConstraints = false
                addSubview(view)
            }
            NSLayoutConstraint.activate([
                title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DS.gapSm),
                title.centerYAnchor.constraint(equalTo: centerYAnchor),
                title.trailingAnchor.constraint(lessThanOrEqualTo: note.leadingAnchor, constant: -DS.gapSm),
                note.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DS.gapMd),
                note.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func configure(_ entry: AvailableVersion, installed: Bool) {
            title.stringValue = ServiceCatalog.displayVersion(entry.version.replacingOccurrences(of: "brew:", with: ""))
            title.textColor = installed ? .tertiaryLabelColor : .labelColor
            note.stringValue = installed ? "Installed" : entry.note
        }
    }
}
