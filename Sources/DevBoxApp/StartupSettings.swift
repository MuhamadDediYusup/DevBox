import AppKit
import ServiceManagement
import DevBoxCore

enum LoginLaunch {
    static var enabled: Bool { SMAppService.mainApp.status == .enabled }
    static var pending: Bool { SMAppService.mainApp.status == .requiresApproval }

    static func setEnabled(_ enabled: Bool) -> OperationResult {
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            return .failure("Open the built DevBox.app to change launch at login")
        }
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            return .success(pending ? "Approve DevBox in System Settings → General → Login Items" : "Login preference updated")
        } catch {
            return .failure("Couldn't change launch at login: \(error.localizedDescription)")
        }
    }
}

// MARK: - Settings building blocks

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

private final class SettingsGroupView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        refreshAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func refreshAppearance() {
        layer?.cornerCurve = .continuous
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = DS.surface.cgColor
            layer?.borderColor = DS.line.cgColor
        }
        layer?.borderWidth = 0.5
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }
}

private func settingsIcon(_ symbol: String) -> NSView {
    let icon = NSImageView()
    icon.image = DS.symbol(symbol, size: 14)
    icon.contentTintColor = DS.muted
    icon.imageScaling = .scaleNone
    icon.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
        icon.widthAnchor.constraint(equalToConstant: 24),
        icon.heightAnchor.constraint(equalToConstant: 24),
    ])
    return icon
}

final class StartupSettingsController: NSViewController {
    private enum SelectionKind { case php, database, local }
    private struct StartupSelection {
        let id: String
        let button: TrayToggle
        let kind: SelectionKind
    }

    private let startOnOpen = TrayToggle()
    private let login = TrayToggle()
    private let nginx = TrayToggle()
    private let dns = TrayToggle()
    private let serviceList = NSStackView()
    private let serviceCard = SettingsGroupView()
    private let selectionSummary = NSTextField(labelWithString: "")
    private var selections: [StartupSelection] = []
    private var recommendedPHPVersion: String?
    private let status = InlineStatusView()
    private let contentArea = NSView()
    private var panes: [NSView] = []
    private let packages = NSComboBox()
    private let phpDefault = NSPopUpButton()
    private let nginxDefault = NSPopUpButton()
    private let nodeDefault = NSPopUpButton()
    private var nginxPaths: [String] = []
    private let nodeVersion = NSTextField()
    private var busy = false
    private var refreshing = false
    private var changingLogin = false
    private var actionButtons: [NSButton] = []
    private func setStatus(_ kind: InlineStatusView.Kind, _ text: String) {
        status.isHidden = false
        status.toolTip = text
        status.set(kind, text)
    }

    private lazy var recommendedButton = button("Use Recommended", #selector(useRecommendedStartup))
    private lazy var clearButton = button("Clear", #selector(clearStartupSelection))

    private lazy var navigation = PageTabBar(titles: ["General", "Startup", "Runtimes"], style: .filter,
                                             target: self, action: #selector(sectionChanged(_:)))

    override func loadView() {
        let root = NSView()
        panes = [generalView(), startupView(), runtimeView()]

        navigation.setAccessibilityLabel("Settings section")

        status.heightAnchor.constraint(equalToConstant: 22).isActive = true
        status.isHidden = true
        let header = hstack([navigation, status])
        header.spacing = DS.gapLg
        header.translatesAutoresizingMaskIntoConstraints = false
        navigation.setContentHuggingPriority(.required, for: .horizontal)
        navigation.setContentCompressionResistancePriority(.required, for: .horizontal)

        contentArea.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(header)
        root.addSubview(contentArea)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: DS.pageInset),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -DS.pageInset),
            header.heightAnchor.constraint(equalToConstant: 32),

            contentArea.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            contentArea.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            contentArea.topAnchor.constraint(equalTo: header.bottomAnchor, constant: DS.gapLg),
            contentArea.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        view = root
        select(0)
    }

    @objc private func sectionChanged(_ sender: NSButton) {
        select(sender.tag)
    }

    private func select(_ index: Int) {
        guard panes.indices.contains(index) else { return }
        let pane = panes[index]
        navigation.select(index)
        guard pane.superview !== contentArea else { return }
        let previous = panes.firstIndex { $0.superview === contentArea } ?? index
        contentArea.subviews.forEach { $0.removeFromSuperview() }
        pane.translatesAutoresizingMaskIntoConstraints = false
        contentArea.addSubview(pane)
        NSLayoutConstraint.activate([
            pane.leadingAnchor.constraint(equalTo: contentArea.leadingAnchor),
            pane.trailingAnchor.constraint(equalTo: contentArea.trailingAnchor),
            pane.topAnchor.constraint(equalTo: contentArea.topAnchor),
            pane.bottomAnchor.constraint(equalTo: contentArea.bottomAnchor),
        ])
        DS.slideIn(pane, fromRight: index > previous)
    }

    // MARK: Builders

    private func button(_ title: String, _ action: Selector) -> NSButton {
        let result = DS.secondaryButton(title, target: self, action: action)
        actionButtons.append(result)
        return result
    }

    private func label(_ text: String) -> NSTextField {
        let result = NSTextField(wrappingLabelWithString: text)
        result.font = .systemFont(ofSize: 12)
        result.textColor = DS.muted
        return result
    }

    private func hstack(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.spacing = DS.gapSm
        stack.alignment = .centerY
        return stack
    }

    /// Icon + title + description on the left, control on the right.
    private func row(_ symbol: String, _ title: String, _ detail: String?, _ control: NSView?) -> NSView {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false
        let icon = settingsIcon(symbol)
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail
        let texts = NSStackView(views: [titleLabel])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 2
        if let detail {
            let detailLabel = label(detail)
            detailLabel.font = .systemFont(ofSize: 11.5)
            detailLabel.preferredMaxLayoutWidth = 460
            detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            texts.addArrangedSubview(detailLabel)
        }
        texts.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        texts.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(icon)
        root.addSubview(texts)
        var constraints = [
            root.heightAnchor.constraint(greaterThanOrEqualToConstant: 54),
            icon.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: DS.rowInset),
            icon.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            texts.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: DS.gapMd),
            texts.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            texts.topAnchor.constraint(greaterThanOrEqualTo: root.topAnchor, constant: 10),
            texts.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -10),
        ]
        if let control {
            if let toggle = control as? TrayToggle { toggle.setAccessibilityLabel(title) }
            control.translatesAutoresizingMaskIntoConstraints = false
            control.setContentCompressionResistancePriority(.required, for: .horizontal)
            root.addSubview(control)
            constraints += [
                control.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -DS.rowInset),
                control.centerYAnchor.constraint(equalTo: root.centerYAnchor),
                texts.trailingAnchor.constraint(lessThanOrEqualTo: control.leadingAnchor, constant: -16),
            ]
        } else {
            constraints.append(texts.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -DS.rowInset))
        }
        NSLayoutConstraint.activate(constraints)
        return root
    }

    private func card(_ rows: [NSView]) -> NSView {
        let group = SettingsGroupView()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .trailing
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        for (index, row) in rows.enumerated() {
            if index > 0 {
                let line = HairlineView(frame: .zero)
                line.translatesAutoresizingMaskIntoConstraints = false
                stack.addArrangedSubview(line)
                line.heightAnchor.constraint(equalToConstant: 0.5).isActive = true
                line.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -(DS.rowInset + 24 + DS.gapMd)).isActive = true
            }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        group.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: group.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: group.trailingAnchor),
            stack.topAnchor.constraint(equalTo: group.topAnchor),
            stack.bottomAnchor.constraint(equalTo: group.bottomAnchor),
        ])
        return group
    }

    private func padded(_ view: NSView, leading: CGFloat = DS.rowInset + 24 + DS.gapMd) -> NSView {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false
        view.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: leading),
            view.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -DS.rowInset),
            view.topAnchor.constraint(equalTo: root.topAnchor, constant: 4),
            view.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -DS.rowInset),
        ])
        return root
    }

    private func section(_ title: String?, _ views: [NSView], footer: String? = nil) -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        if let title {
            let header = SectionHeaderView(title)
            stack.addArrangedSubview(header)
            header.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -8).isActive = true
        }
        for view in views {
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        if let footer {
            let note = label(footer)
            note.font = .systemFont(ofSize: 11)
            note.textColor = DS.muted
            note.preferredMaxLayoutWidth = 560
            stack.addArrangedSubview(note)
            note.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    private func pane(_ sections: [NSView]) -> NSView {
        let stack = NSStackView(views: sections)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = DS.gapLg
        stack.translatesAutoresizingMaskIntoConstraints = false
        for view in stack.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = document
        NSLayoutConstraint.activate([
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: DS.pageInset),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -DS.pageInset),
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -DS.pageInset),
        ])
        return scroll
    }

    private func serviceSectionLabel(_ text: String) -> NSView {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false
        let result = NSTextField(labelWithString: text)
        result.font = .systemFont(ofSize: 12, weight: .medium)
        result.textColor = .secondaryLabelColor
        result.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(result)
        NSLayoutConstraint.activate([
            result.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            result.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            result.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -2),
        ])
        return root
    }

    private func serviceChoice(_ toggle: TrayToggle, symbol: String, title: String, detail: String) -> NSView {
        toggle.target = self
        toggle.action = #selector(startupSelectionChanged)
        return row(symbol, title, detail, toggle)
    }

    private func emptyRow(_ text: String) -> NSView {
        let note = label(text)
        return padded(note, leading: 14)
    }

    private func addServiceListView(_ view: NSView) {
        serviceList.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: serviceList.widthAnchor).isActive = true
    }

    // MARK: Panes

    private func generalView() -> NSView {
        login.target = self
        login.action = #selector(loginChanged)
        let loginItemsButton = button("Open Login Items…", #selector(openLoginSettings))
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let versionLabel = NSTextField(labelWithString: version.map { "Version \($0)" } ?? "Development build")
        versionLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        versionLabel.textColor = .secondaryLabelColor

        return pane([
            section("Mac login", [card([
                row("power", "Open DevBox when I log in",
                    "Launch DevBox in the menu bar after you sign in to this Mac.", login),
                row("person.badge.key.fill", "Login Items",
                    "Review or approve DevBox in System Settings.", loginItemsButton),
            ])]),
            section("Setup", [card([
                row("wrench.and.screwdriver.fill", "Repair setup",
                    "Reinstall the helper, terminal PATH and PHP CLI, then start the web server.",
                    button("Repair Setup…", #selector(repairSetup))),
            ])]),
            section("About", [card([
                row("shippingbox.fill", "DevBox",
                    "Local databases, sites and services for development.", versionLabel),
            ])]),
        ])
    }

    private func startupView() -> NSView {
        startOnOpen.target = self
        startOnOpen.action = #selector(startOnOpenChanged)
        nginx.target = self
        nginx.action = #selector(startupSelectionChanged)
        dns.target = self
        dns.action = #selector(startupSelectionChanged)

        serviceList.orientation = .vertical
        serviceList.alignment = .leading
        serviceList.spacing = 0
        serviceList.translatesAutoresizingMaskIntoConstraints = false
        serviceCard.addSubview(serviceList)
        NSLayoutConstraint.activate([
            serviceList.leadingAnchor.constraint(equalTo: serviceCard.leadingAnchor),
            serviceList.trailingAnchor.constraint(equalTo: serviceCard.trailingAnchor),
            serviceList.topAnchor.constraint(equalTo: serviceCard.topAnchor),
            serviceList.bottomAnchor.constraint(equalTo: serviceCard.bottomAnchor, constant: -6),
        ])

        selectionSummary.font = .systemFont(ofSize: 12, weight: .medium)
        selectionSummary.textColor = .secondaryLabelColor
        selectionSummary.lineBreakMode = .byTruncatingTail
        selectionSummary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let summaryBar = hstack([selectionSummary, spacer, recommendedButton, clearButton])
        summaryBar.spacing = 8

        return pane([
            section(nil, [card([
                row("bolt.fill", "Start services when DevBox opens",
                    "Only the services you select below will run automatically.", startOnOpen),
            ])]),
            section("Services to start", [summaryBar, serviceCard]),
        ])
    }

    private func runtimeView() -> NSView {
        packages.isEditable = true
        packages.placeholderString = "php@8.4, postgresql@17, nginx…"
        packages.setAccessibilityLabel("Homebrew package")
        nodeVersion.placeholderString = "22.20.0"
        nodeVersion.setAccessibilityLabel("Node.js version")
        nodeVersion.widthAnchor.constraint(equalToConstant: 130).isActive = true
        for (popup, action) in [(phpDefault, #selector(usePHP)), (nginxDefault, #selector(useNginx)),
                                (nodeDefault, #selector(useNode))] {
            popup.target = self
            popup.action = action
            popup.widthAnchor.constraint(equalToConstant: 180).isActive = true
            actionButtons.append(popup)
        }

        let packageButtons = hstack([
            button("Load Versions", #selector(refreshPackages)),
            button("Install", #selector(installPackage)),
            button("Update", #selector(updatePackage)),
        ])
        let packageControls = NSStackView(views: [packages, packageButtons])
        packageControls.orientation = .vertical
        packageControls.alignment = .leading
        packageControls.spacing = 10
        packages.widthAnchor.constraint(equalTo: packageControls.widthAnchor).isActive = true

        return pane([
            section("Defaults", [card([
                row("chevron.left.forwardslash.chevron.right", "PHP",
                    "Used in Terminal and by sites without their own version.", phpDefault),
                row("hexagon.fill", "Node.js", "Used in Terminal and by Node projects.", nodeDefault),
                row("server.rack", "nginx", "Serves your .test sites.", nginxDefault),
            ])]),
            section("Add", [card([
                row("plus.circle.fill", "Services and languages",
                    "Databases, PHP, Node.js, Mailpit and more, in one click.",
                    button("Add Service…", #selector(addService))),
            ])]),
            section("Specific versions", [card([
                row("hexagon.fill", "Node.js version", "Enter a full version number.",
                    hstack([nodeVersion, button("Install", #selector(installNode))])),
                row("shippingbox.fill", "Homebrew package", "Install or update one PHP, database or nginx version.", nil),
                padded(packageControls),
            ])], footer: "A new database version does not upgrade existing databases. Create a new database to use it."),
        ])
    }

    // MARK: State

    func refresh() {
        guard !busy, !refreshing else { return }
        _ = view
        refreshing = true
        actionButtons.forEach { $0.isEnabled = false }
        login.isEnabled = false
        startOnOpen.isEnabled = false
        let preferences = ServicePreferences.load()
        startOnOpen.isOn = preferences.startOnOpen
        if !changingLogin {
            login.isOn = LoginLaunch.enabled || LoginLaunch.pending
        }
        if status.isHidden, LoginLaunch.pending {
            setStatus(.warning, "Approve DevBox in System Settings → General → Login Items.")
        }
        serviceList.arrangedSubviews.forEach { serviceList.removeArrangedSubview($0); $0.removeFromSuperview() }
        selections = []
        nginx.isOn = preferences.nginx
        dns.isOn = preferences.dns
        addServiceListView(serviceSectionLabel("Web stack"))
        updateStartupControls()
        // PHP discovery, settings, database discovery and binary version
        // probes all touch the filesystem/subprocesses: run off the UI thread.
        ServiceOperations.enqueue { [weak self] in
            guard self != nil else { return }
            let php = PHPManager.installed()
            let current = WebSettings.load()
            let recommended = PHPManager.effectiveDefault(current, available: php)
            let databases = DBInventory.all(forceFresh: true)
            let nginx = NginxManager.candidates()
            let localServices = LocalServices.added()
            let node = NodeManager.installed().map(\.version)
            let currentNode = NodeManager.defaultVersion()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.recommendedPHPVersion = recommended
                self.addServiceListView(self.serviceChoice(self.nginx, symbol: "server.rack", title: "Web server",
                    detail: "Serve local sites on HTTP \(current.httpPort) and HTTPS \(current.httpsPort)."))
                self.addServiceListView(self.serviceChoice(self.dns, symbol: "network", title: "Local DNS",
                    detail: "Resolve every .\(current.tld) domain to this Mac."))
                for version in php {
                    let isDefault = version.version == recommended
                    let toggle = TrayToggle()
                    toggle.isOn = preferences.phpVersions.contains(version.version)
                    self.selections.append(StartupSelection(id: version.version, button: toggle, kind: .php))
                    let source = ["devbox": "DevBox", "brew": "Homebrew"][version.source.rawValue] ?? version.source.rawValue.capitalized
                    let detail = isDefault ? "\(source) runtime · default for unpinned sites" : "\(source) runtime"
                    self.addServiceListView(self.serviceChoice(toggle, symbol: "chevron.left.forwardslash.chevron.right",
                                                               title: "PHP \(version.version)", detail: detail))
                }
                self.phpDefault.removeAllItems()
                self.phpDefault.addItems(withTitles: php.map(\.version))
                if php.isEmpty { self.phpDefault.addItem(withTitle: "Not installed") }
                if let recommended { self.phpDefault.selectItem(withTitle: recommended) }
                self.addServiceListView(self.serviceSectionLabel("Databases"))
                self.nginxPaths = nginx.map(\.path)
                self.nginxDefault.removeAllItems()
                if nginx.isEmpty { self.nginxDefault.addItem(withTitle: "Not installed") }
                for build in nginx {
                    // addItem(withTitle:) drops an earlier item with the same title,
                    // which would shift the rows away from nginxPaths.
                    let item = NSMenuItem(title: build.label, action: nil, keyEquivalent: "")
                    item.toolTip = build.path
                    self.nginxDefault.menu?.addItem(item)
                }
                self.nodeDefault.removeAllItems()
                if currentNode.map(node.contains) != true {
                    self.nodeDefault.addItem(withTitle: node.isEmpty ? "Not installed" : "Choose a version")
                }
                self.nodeDefault.addItems(withTitles: node)
                if let currentNode { self.nodeDefault.selectItem(withTitle: currentNode) }
                if databases.isEmpty {
                    self.addServiceListView(self.emptyRow("No databases configured yet."))
                }
                for db in databases.sorted(by: { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) {
                    let toggle = TrayToggle()
                    toggle.isOn = preferences.databaseIDs.contains(db.id)
                    self.selections.append(StartupSelection(id: db.id, button: toggle, kind: .database))
                    let detail = "\(db.kind.displayName) \(db.version) · port \(db.port)"
                    self.addServiceListView(self.serviceChoice(toggle, symbol: DS.engineSymbol(db.kind),
                                                               title: db.name, detail: detail))
                }
                if !localServices.isEmpty {
                    self.addServiceListView(self.serviceSectionLabel(ServiceOffer.Group.tools.rawValue))
                }
                for service in localServices {
                    let toggle = TrayToggle()
                    toggle.isOn = preferences.localServiceIDs.contains(service.id)
                    self.selections.append(StartupSelection(id: service.id, button: toggle, kind: .local))
                    self.addServiceListView(self.serviceChoice(toggle, symbol: service.symbol, title: service.name,
                                                               detail: service.endpoint))
                }
                self.refreshing = false
                self.actionButtons.forEach { $0.isEnabled = true }
                self.phpDefault.isEnabled = !php.isEmpty
                self.nginxDefault.isEnabled = !nginx.isEmpty
                self.nodeDefault.isEnabled = !node.isEmpty
                self.login.isEnabled = !self.changingLogin
                self.startOnOpen.isEnabled = true
                self.updateStartupControls()
            }
        }
    }

    private var selectedServiceCount: Int {
        (nginx.isOn ? 1 : 0)
            + (dns.isOn ? 1 : 0)
            + selections.filter { $0.button.isOn }.count
    }

    private func updateStartupControls() {
        let automatic = startOnOpen.isOn
        let choicesEnabled = automatic && !refreshing && !busy
        nginx.isEnabled = choicesEnabled
        dns.isEnabled = choicesEnabled
        selections.forEach { $0.button.isEnabled = choicesEnabled }
        serviceCard.alphaValue = automatic ? 1 : 0.6
        recommendedButton.isEnabled = !refreshing && !busy
        clearButton.isEnabled = !refreshing && !busy && selectedServiceCount > 0

        let count = selectedServiceCount
        if !automatic {
            selectionSummary.stringValue = count == 0
                ? "Automatic service startup is off."
                : "Automatic startup is off · \(count) selection\(count == 1 ? "" : "s") saved."
            selectionSummary.textColor = .secondaryLabelColor
        } else if count == 0 {
            selectionSummary.stringValue = "Choose at least one service to start."
            selectionSummary.textColor = .systemOrange
        } else {
            selectionSummary.stringValue = "\(count) service\(count == 1 ? "" : "s") will start when DevBox opens."
            selectionSummary.textColor = .secondaryLabelColor
        }
    }

    private func run(_ work: @escaping () -> OperationResult) {
        guard !busy, !refreshing else { return }
        busy = true
        actionButtons.forEach { $0.isEnabled = false }
        setStatus(.working, "Working… this can take several minutes for a new runtime.")
        WebUIAction.run(work, onFinish: { result in
            self.busy = false
            self.actionButtons.forEach { $0.isEnabled = true }
            self.refresh()
            self.setStatus(result.ok ? .success : .failure, result.message)
            if result.ok {
                if self.view.window != nil { ToastHUD.show(message: result.message, in: self.contentArea) }
            } else {
                WebUIAction.alert("Action failed", result.message)
            }
            DevBoxApp.shared.reload(forceFresh: true, quiet: true)
        })
    }

    private func saveStartup() {
        guard !refreshing, !busy else { return }
        var preferences = ServicePreferences.load()
        preferences.startOnOpen = startOnOpen.isOn
        preferences.nginx = nginx.isOn
        preferences.dns = dns.isOn
        preferences.phpVersions = Set(selections.filter {
            $0.kind == .php && $0.button.isOn
        }.map(\.id))
        preferences.databaseIDs = Set(selections.filter {
            $0.kind == .database && $0.button.isOn
        }.map(\.id))
        preferences.localServiceIDs = Set(selections.filter {
            $0.kind == .local && $0.button.isOn
        }.map(\.id))
        let result = preferences.save()
        setStatus(result.ok ? .success : .failure, result.ok ? "Startup preferences saved." : result.message)
        if !result.ok { WebUIAction.alert("Couldn't save startup services", result.message) }
        updateStartupControls()
    }

    @objc private func startOnOpenChanged() {
        if startOnOpen.isOn && selectedServiceCount == 0 {
            applyRecommendedSelection()
        }
        saveStartup()
    }

    @objc private func startupSelectionChanged() {
        saveStartup()
    }

    private func applyRecommendedSelection() {
        startOnOpen.isOn = true
        nginx.isOn = true
        dns.isOn = true
        for selection in selections {
            switch selection.kind {
            case .php:
                selection.button.isOn = selection.id == recommendedPHPVersion
            case .database, .local:
                selection.button.isOn = false
            }
        }
    }

    @objc private func useRecommendedStartup() {
        guard !refreshing, !busy else { return }
        applyRecommendedSelection()
        saveStartup()
    }

    @objc private func clearStartupSelection() {
        guard !refreshing, !busy else { return }
        startOnOpen.isOn = false
        nginx.isOn = false
        dns.isOn = false
        selections.forEach { $0.button.isOn = false }
        saveStartup()
    }

    @objc private func loginChanged() {
        changingLogin = true
        login.isEnabled = false
        let wanted = login.isOn
        // SMAppService register/unregister/status are synchronous XPC calls
        // to the login-items daemon; keep them off the main thread.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = LoginLaunch.setEnabled(wanted)
            let on = LoginLaunch.enabled || LoginLaunch.pending
            let pending = LoginLaunch.pending
            DispatchQueue.main.async {
                guard let self else { return }
                self.login.isOn = on
                self.changingLogin = false
                self.login.isEnabled = !self.refreshing
                self.setStatus(result.ok ? (pending ? .warning : .success) : .failure, result.message)
                if !result.ok { WebUIAction.alert("Launch at login", result.message) }
            }
        }
    }
    @objc private func repairSetup() { SetupAssistantController.shared.present() }

    @objc private func openLoginSettings() { SMAppService.openSystemSettingsLoginItems() }

    @objc private func refreshPackages() {
        run {
            let response = RuntimeInstaller.availablePackages()
            DispatchQueue.main.async {
                self.packages.removeAllItems()
                self.packages.addItems(withObjectValues: response.packages)
            }
            return response.result
        }
    }

    @objc private func installPackage() { changePackage(update: false) }
    @objc private func updatePackage() { changePackage(update: true) }
    private func changePackage(update: Bool) {
        let package = packages.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        run {
            if package == "nginx" { return NginxManager.update(settings: WebSettings.load()) }
            return RuntimeInstaller.install(package, update: update)
        }
    }

    @objc private func usePHP() {
        guard let version = phpDefault.titleOfSelectedItem else { return }
        run {
            // Saves webserver.json and repoints the terminal `php` shims.
            let cli = PHPManager.useCLI(version: version)
            guard cli.ok else { return cli }
            let settings = WebSettings.load()
            if WebServer.status(settings).nginxRunning {
                let started = PHPManager.installed().first { $0.version == version }.map { PHPManager.start($0) }
                if let started, !started.ok { return started }
                return WebServer.reload(settings)
            }
            return .success("Default PHP is now \(version)")
        }
    }

    @objc private func useNginx() {
        let index = nginxDefault.indexOfSelectedItem
        guard nginxPaths.indices.contains(index) else { return }
        let path = nginxPaths[index]
        run { NginxManager.use(path, settings: WebSettings.load()) }
    }
    @objc private func installNode() {
        let version = nodeVersion.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        run { NodeManager.install(version) }
    }
    @objc private func addService() {
        guard let window = view.window else { return }
        AddServiceSheet.present(on: window)
    }
    @objc private func useNode() {
        guard let version = nodeDefault.titleOfSelectedItem, NodeManager.isVersion(version) else { return }
        run { NodeManager.use(version) }
    }
}
