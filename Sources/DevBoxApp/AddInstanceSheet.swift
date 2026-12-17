import AppKit
import DevBoxCore

// MARK: - Modern Add Instance Sheet (macOS 27 Pro Design)
//
// A modal with visual engine cards, intelligent port allocation,
// auto-version selection, and instant validation.

final class AddInstanceSheet: NSWindowController, NSWindowDelegate {
    private let existing: [ManagedDB]

    private var engines: [EngineVersion] = []
    private var kinds: [EngineKind] = []
    private var selectedKind: EngineKind = .postgresql
    private var busy = false
    private var installing = false
    private var finished = false

    private var engineCardViews: [EngineKind: EngineSelectCard] = [:]
    private var nameField: NSTextField!
    private var versionPopup: NSPopUpButton!
    private var portField: NSTextField!
    private var errorField: NSTextField!
    private var installButton: NSButton!
    private var createButton: NSButton!
    private var cancelButton: NSButton!

    init(existing: [ManagedDB]) {
        self.existing = existing
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = "New database"
        super.init(window: window)
        window.delegate = self
        buildForm()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func buildForm() {
        guard let content = window?.contentView else { return }

        engines = SharedRoot.discover()
        let localKinds = Set(engines.map { $0.kind })
        let preferred: [EngineKind] = [.postgresql, .mysql, .mariadb, .redis]
        kinds = preferred.filter { catalogKinds.contains($0) || localKinds.contains($0) }
        if let first = kinds.first { selectedKind = first }

        let width: CGFloat = 432   // 480 − 2 × 24 padding
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 16
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            root.widthAnchor.constraint(equalToConstant: width),
        ])

        // Header
        let titleLabel = NSTextField(labelWithString: "New database")
        titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        let subtitleLabel = NSTextField(labelWithString: "Choose an engine, then name the instance and pick a port.")
        subtitleLabel.font = .systemFont(ofSize: 12.5)
        subtitleLabel.textColor = .secondaryLabelColor
        let header = NSStackView(views: [titleLabel, subtitleLabel])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 3
        root.addArrangedSubview(header)

        // Engine picker
        let picker = NSStackView()
        picker.orientation = .horizontal
        picker.spacing = 8
        picker.distribution = .fillEqually
        for kind in kinds {
            let card = EngineSelectCard(kind: kind)
            card.onClick = { [weak self] chosen in self?.selectKind(chosen) }
            engineCardViews[kind] = card
            picker.addArrangedSubview(card)
        }
        root.addArrangedSubview(picker)
        picker.widthAnchor.constraint(equalToConstant: width).isActive = true

        // Form box
        nameField = NSTextField()
        nameField.placeholderString = "my-app-db"
        nameField.controlSize = .regular
        nameField.font = .systemFont(ofSize: 13)
        nameField.translatesAutoresizingMaskIntoConstraints = false
        nameField.widthAnchor.constraint(equalToConstant: 220).isActive = true

        versionPopup = NSPopUpButton()
        versionPopup.controlSize = .regular
        versionPopup.font = .systemFont(ofSize: 13)
        versionPopup.translatesAutoresizingMaskIntoConstraints = false
        versionPopup.widthAnchor.constraint(equalToConstant: 150).isActive = true

        installButton = DS.textButton("Download", symbol: "arrow.down.circle",
                                      target: self, action: #selector(installClicked))
        installButton.toolTip = "Download this engine version"
        let versionControls = NSStackView(views: [installButton, versionPopup])
        versionControls.orientation = .horizontal
        versionControls.spacing = 10

        portField = NSTextField()
        portField.placeholderString = "5432"
        portField.controlSize = .regular
        portField.alignment = .right
        portField.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        portField.translatesAutoresizingMaskIntoConstraints = false
        portField.widthAnchor.constraint(equalToConstant: 80).isActive = true

        let box = FormBoxView(rows: [
            ("Name", nameField),
            ("Version", versionControls),
            ("Port", portField),
        ])
        root.addArrangedSubview(box)
        box.widthAnchor.constraint(equalToConstant: width).isActive = true

        // Inline validation / status
        errorField = NSTextField(wrappingLabelWithString: "")
        errorField.font = .systemFont(ofSize: 12)
        errorField.textColor = .systemRed
        errorField.preferredMaxLayoutWidth = width
        root.addArrangedSubview(errorField)
        root.setCustomSpacing(8, after: box)

        // Footer
        cancelButton = NSButton(title: "Cancel", target: self, action: #selector(cancelClicked))
        cancelButton.bezelStyle = .rounded
        cancelButton.controlSize = .regular
        cancelButton.keyEquivalent = "\u{1b}"

        createButton = NSButton(title: "Create", target: self, action: #selector(createClicked))
        createButton.bezelStyle = .rounded
        createButton.controlSize = .regular
        createButton.keyEquivalent = "\r"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let footer = NSStackView(views: [spacer, cancelButton, createButton])
        footer.orientation = .horizontal
        footer.spacing = 10
        root.addArrangedSubview(footer)
        footer.widthAnchor.constraint(equalToConstant: width).isActive = true
        root.setCustomSpacing(12, after: errorField)

        selectKind(selectedKind)
        content.layoutSubtreeIfNeeded()
        window?.setContentSize(NSSize(width: 480, height: content.fittingSize.height))
    }

    private func selectKind(_ kind: EngineKind) {
        let changed = selectedKind != kind
        selectedKind = kind
        if changed, portField != nil { DS.flash(portField) }
        for (k, card) in engineCardViews {
            card.setSelected(k == kind)
        }
        refreshVersionPopup(kind: kind)
        portField.stringValue = "\(kind.defaultPort)"
    }

    private var catalogKinds: [EngineKind] {
        Set(EngineInstaller.catalog.map { $0.kind }).sorted { $0.rawValue < $1.rawValue }
    }

    private func refreshVersionPopup(kind: EngineKind) {
        versionPopup.removeAllItems()
        let local = engines.filter { $0.kind == kind }.map { $0.version }
        let catalogVersions = EngineInstaller.catalog.filter { $0.kind == kind }.map { $0.version }
        var seen = Set<String>()
        for version in local where seen.insert(version).inserted {
            versionPopup.addItem(withTitle: version)
        }
        for version in catalogVersions where !seen.contains(version) {
            versionPopup.addItem(withTitle: "\(version) (Download)")
            versionPopup.lastItem?.representedObject = version
        }
    }

    private var chosenVersionString: String? {
        guard let title = versionPopup.titleOfSelectedItem else { return nil }
        return title.replacingOccurrences(of: " (Download)", with: "")
    }

    private func setError(_ message: String) {
        errorField.stringValue = message
    }

    private var validationError: String? {
        let name = nameField.stringValue.trimmingCharacters(in: .whitespaces)
        let stored = Store.load()
        let names = Set(stored.map { $0.name }).union(existing.map { $0.name })
        let ports = Set(stored.map { $0.port }).union(existing.map { $0.port })
        let port = Int(portField.stringValue) ?? -1
        if let error = InstanceValidation.validate(
            name: name,
            port: port,
            existingNames: names,
            existingPorts: ports
        ) {
            return error
        }
        if versionPopup.numberOfItems == 0 { return "No engine version available" }
        return nil
    }

    private func setBusy(_ value: Bool, _ message: String?) {
        busy = value
        nameField.isEnabled = !value
        versionPopup.isEnabled = !value
        portField.isEnabled = !value
        installButton.isEnabled = !value && !installing
        createButton.isEnabled = !value
        cancelButton.isEnabled = !value
        if let message { setError(message) }
    }

    @objc private func installClicked() {
        guard !busy, !installing else { return }
        guard let version = chosenVersionString else { return }
        guard let target = EngineInstaller.catalog.first(where: {
            $0.kind == selectedKind && $0.version == version
        }) else {
            setError("\(selectedKind.displayName) \(version) is already installed locally")
            return
        }

        installing = true
        installButton.isEnabled = false
        createButton.isEnabled = false
        setError("Downloading \(selectedKind.displayName) \(version)…")

        ServiceOperations.enqueue { [weak self] in
            guard let self else { return }
            let result = EngineInstaller.install(target) { message in
                DispatchQueue.main.async { self.setError(message) }
            }
            // Engine discovery scans the filesystem: keep it off the main thread.
            let discovered = result == "ok" ? SharedRoot.discover() : []
            DispatchQueue.main.async {
                self.installing = false
                self.installButton.isEnabled = !self.busy
                self.createButton.isEnabled = !self.busy
                if result == "ok" {
                    self.engines = discovered
                    self.setError("")
                    self.refreshVersionPopup(kind: self.selectedKind)
                    self.versionPopup.selectItem(withTitle: version)
                } else {
                    self.setError(result)
                }
            }
        }
    }

    @objc private func cancelClicked() {
        guard !busy else { return }
        closeSheet()
    }

    @objc private func createClicked() {
        guard !busy else { return }
        if let error = validationError {
            setError(error)
            return
        }
        guard let version = chosenVersionString,
              let port = Int(portField.stringValue) else {
            setError("Select engine version and enter port")
            return
        }

        let name = nameField.stringValue.trimmingCharacters(in: .whitespaces)
        let kind = selectedKind
        let localEngines = engines
        setBusy(true, "Creating \(kind.displayName) instance…")

        ServiceOperations.enqueue { [weak self] in
            guard let self else { return }
            var engine = localEngines.first { $0.kind == kind && $0.version == version }

            if engine == nil {
                guard let catalogEntry = EngineInstaller.catalog.first(where: {
                    $0.kind == kind && $0.version == version
                }) else {
                    self.finishCreate(error: "Version \(version) is not available")
                    return
                }
                let result = EngineInstaller.install(catalogEntry) { message in
                    DispatchQueue.main.async { self.setError(message) }
                }
                guard result == "ok" else {
                    self.finishCreate(error: result)
                    return
                }
                let discovered = SharedRoot.discover()
                DispatchQueue.main.async { self.engines = discovered }
                engine = discovered.first { $0.kind == kind && $0.version == version }
            }

            guard let engine else {
                self.finishCreate(error: "Version \(version) is not available")
                return
            }

            do {
                let instance = try ServiceManager.createInstance(name: name, engine: engine, port: port)
                guard Store.save([instance]) else {
                    self.finishCreate(error: "Couldn't write instances.json")
                    return
                }
                self.finishCreate(error: nil)
            } catch {
                self.finishCreate(error: error.localizedDescription)
            }
        }
    }

    private func finishCreate(error: String?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.setBusy(false, nil)
            if let error {
                self.setError(error)
            } else {
                self.closeSheet()
            }
        }
    }

    private func closeSheet() {
        guard !finished else { return }
        finished = true
        if let window, let parent = window.sheetParent {
            parent.endSheet(window)
        } else {
            window?.close()
        }
    }
}

// MARK: - Engine Select Card Component

final class EngineSelectCard: NSView {
    let kind: EngineKind
    var onClick: ((EngineKind) -> Void)?

    private let logo = ChipIconView(side: 18)
    private let titleLabel = NSTextField(labelWithString: "")
    private let portLabel = NSTextField(labelWithString: "")
    private var selected = false
    private var hovered = false
    private var tracking: NSTrackingArea?

    init(kind: EngineKind) {
        self.kind = kind
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous

        logo.configure(symbol: DS.engineSymbol(kind), fallback: DS.engineFallbackSymbol(kind),
                       tint: DS.engineColor(kind), chip: nil, logo: DS.engineLogoAsset(kind))
        titleLabel.stringValue = kind.displayName
        titleLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail
        portLabel.stringValue = "\(kind.defaultPort)"
        portLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        portLabel.textColor = .tertiaryLabelColor

        let texts = NSStackView(views: [titleLabel, portLabel])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 0
        for v: NSView in [logo, texts] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 44),
            logo.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            logo.centerYAnchor.constraint(equalTo: centerYAnchor),
            texts.leadingAnchor.constraint(equalTo: logo.trailingAnchor, constant: 8),
            texts.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
            texts.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setSelected(_ isSelected: Bool) {
        selected = isSelected
        updateAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; updateAppearance() }
    override func mouseExited(with event: NSEvent) { hovered = false; updateAppearance() }

    private func updateAppearance() {
        let dark = DS.isDark(self)
        let base = dark ? NSColor(white: 1, alpha: 0.03) : NSColor(white: 0, alpha: 0.02)
        let fill = selected
            ? NSColor.labelColor.withAlphaComponent(dark ? 0.08 : 0.06)
            : (hovered ? NSColor.labelColor.withAlphaComponent(0.05) : base)
        DS.setBackground(layer, fill.cgColor, duration: 0.15)
        layer?.borderWidth = selected ? 1 : 0.5
        DS.setBorder(layer, selected
            ? NSColor.controlAccentColor.withAlphaComponent(0.7).cgColor
            : DS.cardBorder(dark: dark).cgColor)
        titleLabel.textColor = selected ? .labelColor : .secondaryLabelColor
    }

    override func mouseDown(with event: NSEvent) {
        onClick?(kind)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }
}

/// Grouped form: hairline-separated rows, label left, control right-aligned.
final class FormBoxView: NSView {
    init(rows: [(String, NSView)]) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        for (index, (title, control)) in rows.enumerated() {
            if index > 0 {
                let line = HairlineView(frame: .zero)
                line.translatesAutoresizingMaskIntoConstraints = false
                stack.addArrangedSubview(line)
                line.heightAnchor.constraint(equalToConstant: 0.5).isActive = true
                line.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28).isActive = true
            }
            let row = NSView()
            row.translatesAutoresizingMaskIntoConstraints = false
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 13)
            label.textColor = .labelColor
            for v in [label, control] {
                v.translatesAutoresizingMaskIntoConstraints = false
                row.addSubview(v)
            }
            NSLayoutConstraint.activate([
                row.heightAnchor.constraint(equalToConstant: 44),
                label.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 14),
                label.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                control.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -12),
                control.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                control.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 16),
            ])
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        refresh()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func refresh() {
        let dark = DS.isDark(self)
        layer?.backgroundColor = (dark ? NSColor(white: 1, alpha: 0.035) : NSColor(white: 1, alpha: 0.75)).cgColor
        layer?.borderColor = DS.cardBorder(dark: dark).cgColor
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
}
