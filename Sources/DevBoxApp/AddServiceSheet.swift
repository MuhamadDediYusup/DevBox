import AppKit
import DevBoxCore

/// The one place to add anything: each row installs, configures and starts its
/// service. The sheet can be closed while an install runs; reopening it shows
/// the same install still in progress.
final class AddServiceSheet: NSWindowController {
    private static var active: AddServiceSheet?

    /// Injectable so the screenshot harness never reads the real machine.
    static var loadState: () -> ServiceCatalog.State = ServiceCatalog.state

    private static let width: CGFloat = 580
    private static let rowHeight: CGFloat = 52
    private var rows: [String: AddServiceRow] = [:]
    private var installing: String?
    private let closeButton = NSButton(title: "Done", target: nil, action: nil)
    private let hint = NSTextField(labelWithString: "You can close this window. The install keeps going.")

    static func present(on parent: NSWindow) {
        guard parent.attachedSheet == nil else { return }
        let sheet = active ?? AddServiceSheet()
        active = sheet
        guard let window = sheet.window else { return }
        sheet.refresh()
        parent.beginSheet(window) { _ in
            if sheet.installing == nil { active = nil }
        }
    }

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 604),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Add a service"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        build()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func build() {
        guard let content = window?.contentView else { return }
        let title = NSTextField(labelWithString: "Add a service")
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        let subtitle = NSTextField(labelWithString: "DevBox downloads it, picks a free port for databases and starts it.")
        subtitle.font = .systemFont(ofSize: 12.5)
        subtitle.textColor = .secondaryLabelColor
        let header = NSStackView(views: [title, subtitle])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 3

        let list = NSStackView()
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = DS.gapSm
        for group in ServiceOffer.Group.allCases {
            let heading = NSTextField(labelWithString: group.rawValue)
            heading.font = .systemFont(ofSize: 12, weight: .medium)
            heading.textColor = .secondaryLabelColor
            if let last = list.arrangedSubviews.last { list.setCustomSpacing(DS.gapLg, after: last) }
            list.addArrangedSubview(heading)
            let box = groupBox(ServiceCatalog.offers.filter { $0.group == group })
            list.addArrangedSubview(box)
            box.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }

        let document = AddServiceDocumentView()
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = document
        document.addSubview(list)

        closeButton.target = self
        closeButton.action = #selector(close(_:))
        closeButton.bezelStyle = .rounded
        closeButton.keyEquivalent = "\u{1b}"

        hint.font = .systemFont(ofSize: 11.5)
        hint.textColor = .secondaryLabelColor
        hint.isHidden = true

        for view in [header, scroll, hint, closeButton, document, list] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        for view in [header, scroll, hint, closeButton] { content.addSubview(view) }
        let inset: CGFloat = 24
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: Self.width),
            content.heightAnchor.constraint(equalToConstant: 604),
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: inset),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset),
            header.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -inset),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: DS.gapLg),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: closeButton.topAnchor, constant: -DS.gapMd),
            closeButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -inset),
            closeButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            hint.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset),
            hint.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            list.topAnchor.constraint(equalTo: document.topAnchor),
            list.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: inset),
            list.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -inset),
            list.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -DS.gapSm),
        ])
    }

    private func groupBox(_ offers: [ServiceOffer]) -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 0
        for (index, offer) in offers.enumerated() {
            let row = AddServiceRow(offer: offer, separated: index > 0)
            row.onInstall = { [weak self] version in self?.install(offer, version: version) }
            rows[offer.id] = row
            stack.addArrangedSubview(row)
            row.heightAnchor.constraint(equalToConstant: Self.rowHeight).isActive = true
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        let box = GroupedListBox(frame: .zero)
        box.embed(stack)
        box.setRows(offers.count, rowHeight: Self.rowHeight)
        return box
    }

    private func refresh() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let state = Self.loadState()
            DispatchQueue.main.async {
                self?.rows.values.forEach { $0.apply(state) }
            }
        }
    }

    private func install(_ offer: ServiceOffer, version: String?) {
        guard installing == nil, let row = rows[offer.id] else { return }
        installing = offer.id
        hint.isHidden = false
        for (id, other) in rows where id != offer.id { other.isLocked = true }
        row.setProgress("Waiting for other work to finish…")
        WebUIAction.run({
            ServiceCatalog.install(offer, version: version) { message in
                DispatchQueue.main.async { row.setProgress(message) }
            }
        }, onFinish: { [self] result in
            installing = nil
            hint.isHidden = true
            rows.values.forEach { $0.isLocked = false }
            row.finish(result, followUp: result.ok ? followUp(offer) : nil)
            refresh()
            DevBoxApp.shared.reload(forceFresh: true, quiet: true)
            if window?.isVisible != true { Self.active = nil }
            if !result.ok { WebUIAction.alert("Couldn’t add \(offer.name)", result.message) }
        })
    }

    /// What the user most likely wants next, offered in place of Install.
    private func followUp(_ offer: ServiceOffer) -> (title: String, action: () -> Void)? {
        switch offer.kind {
        case .database:
            return ("Show", { [weak self] in
                self?.close(nil)
                MainWindowController.shared.showDatabasesPage(nil)
            })
        case .local(let service):
            guard let url = service.webURL else { return nil }
            return ("Open", { NSWorkspace.shared.open(url) })
        case .php, .node, .composer:
            return nil
        }
    }

    @objc private func close(_ sender: Any?) {
        guard let window else { return }
        window.sheetParent?.endSheet(window)
    }
}

private final class AddServiceDocumentView: NSView {
    override var isFlipped: Bool { true }
}

private final class AddServiceRow: NSView {
    var onInstall: ((String?) -> Void)?
    var isLocked = false { didSet { updateControls() } }

    private let offer: ServiceOffer
    private let detail = NSTextField(labelWithString: "")
    private let versions = NSPopUpButton()
    private let button = NSButton(title: "Install", target: nil, action: nil)
    private let spinner = NSProgressIndicator()
    private var state: ServiceCatalog.State?
    private var busy = false
    private var outcome: OperationResult?
    private var followUp: (title: String, action: () -> Void)?

    init(offer: ServiceOffer, separated: Bool) {
        self.offer = offer
        super.init(frame: .zero)
        let icon = ChipIconView(side: 24)
        switch offer.kind {
        case .database(let kind):
            icon.configure(symbol: DS.engineSymbol(kind), fallback: DS.engineFallbackSymbol(kind),
                           tint: DS.engineColor(kind), chip: nil, logo: DS.engineLogoAsset(kind))
        case .php: icon.configure(symbol: "chevron.left.forwardslash.chevron.right", tint: .secondaryLabelColor, chip: nil)
        case .node: icon.configure(symbol: "hexagon", tint: .secondaryLabelColor, chip: nil)
        case .composer: icon.configure(symbol: "shippingbox", tint: .secondaryLabelColor, chip: nil)
        case .local(let service): icon.configure(symbol: service.symbol, tint: .secondaryLabelColor, chip: nil)
        }

        let name = NSTextField(labelWithString: offer.name)
        name.font = .systemFont(ofSize: 13, weight: .medium)
        detail.font = .systemFont(ofSize: 11.5)
        detail.lineBreakMode = .byTruncatingTail
        let texts = NSStackView(views: [name, detail])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 2
        for view in [detail, texts] { view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }

        for version in offer.versions {
            versions.addItem(withTitle: ServiceCatalog.displayVersion(version))
            versions.lastItem?.representedObject = version
        }
        versions.isHidden = offer.versions.count < 2
        versions.controlSize = .small
        versions.font = .systemFont(ofSize: 11.5)
        versions.target = self
        versions.action = #selector(versionChanged)
        versions.setAccessibilityLabel("\(offer.name) version")

        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = .systemFont(ofSize: 11.5)
        button.target = self
        button.action = #selector(installClicked)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.setAccessibilityLabel("Installing \(offer.name)")

        let line = HairlineView(frame: .zero)
        line.isHidden = !separated
        for view in [icon, texts, versions, button, spinner, line] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DS.gapMd),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            texts.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: DS.gapMd),
            texts.centerYAnchor.constraint(equalTo: centerYAnchor),
            texts.trailingAnchor.constraint(lessThanOrEqualTo: versions.isHidden ? button.leadingAnchor : versions.leadingAnchor,
                                            constant: -DS.gapMd),
            versions.trailingAnchor.constraint(equalTo: button.leadingAnchor, constant: -DS.gapSm),
            versions.centerYAnchor.constraint(equalTo: centerYAnchor),
            versions.widthAnchor.constraint(equalToConstant: 84),
            button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DS.gapMd),
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
            button.widthAnchor.constraint(equalToConstant: 92),
            spinner.centerXAnchor.constraint(equalTo: button.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            line.topAnchor.constraint(equalTo: topAnchor),
            line.leadingAnchor.constraint(equalTo: texts.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.heightAnchor.constraint(equalToConstant: 0.5),
        ])
        updateControls()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var version: String? { versions.selectedItem?.representedObject as? String }

    func apply(_ state: ServiceCatalog.State) {
        self.state = state
        updateControls()
    }

    func setProgress(_ message: String) {
        busy = true
        outcome = nil
        followUp = nil
        spinner.startAnimation(nil)
        updateControls()
        showDetail(message, color: .secondaryLabelColor)
    }

    func finish(_ result: OperationResult, followUp: (title: String, action: () -> Void)?) {
        busy = false
        self.followUp = followUp
        outcome = result
        spinner.stopAnimation(nil)
        updateControls()
    }

    private func updateControls() {
        let needsBrew = offer.needsHomebrew && state?.homebrew == false
        let installed = state?.isInstalled(offer, version: version) == true
        let have = state?.installed[offer.id]
        button.isHidden = busy
        button.title = followUp?.title ?? (installed ? "Installed" : offer.allowsMultiple && have != nil ? "Add Another" : "Install")
        button.isEnabled = followUp != nil || state != nil && !isLocked && !installed && !needsBrew
        button.setAccessibilityLabel("\(button.title) \(offer.name)")
        versions.isEnabled = !busy && !isLocked
        guard !busy else { return }
        if let outcome {
            showDetail(outcome.message, color: outcome.ok ? .systemGreen : .systemRed)
        } else if needsBrew {
            showDetail("Needs Homebrew. Install it from brew.sh first.", color: .systemOrange)
        } else if let have, !have.isEmpty {
            showDetail("Installed: \(have.joined(separator: ", "))", color: .secondaryLabelColor)
        } else {
            showDetail(offer.summary, color: .secondaryLabelColor)
        }
    }

    private func showDetail(_ text: String, color: NSColor) {
        detail.stringValue = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        detail.textColor = color
        detail.toolTip = text
    }

    @objc private func versionChanged() {
        outcome = nil
        followUp = nil
        updateControls()
    }

    @objc private func installClicked() {
        if let followUp { followUp.action() } else { onInstall?(version) }
    }
}
