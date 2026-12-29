import AppKit
import DevBoxCore

// MARK: - DevBox Design Language (macOS 27 Pro Design System)
//
// Refined visual vocabulary inspired by Linear, Raycast, and Apple HIG:
// - True Dark/Light vibrancy with subtle depth and 0.5pt hairline borders
// - Apple continuous squircle iconography with brand-authentic colors
// - Strict typography rhythm with SF Pro & SF Mono
// - Micro-interactions (hover highlights, glowing status dots, toast feedback)

enum DS {
    static let canvas = adaptive(light: 0xF5F5F9, dark: 0x1A1A1E)
    static let surface = adaptive(light: 0xFFFFFF, dark: 0x232327)
    static let line = adaptive(light: 0xE0E0E4, dark: 0x2D2D32)
    static let muted = adaptive(light: 0x606064, dark: 0x86868F)
    static let ink = adaptive(light: 0x1D1D21, dark: 0xEDEDF1)

    private static func adaptive(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
                           green: CGFloat((value >> 8) & 0xFF) / 255,
                           blue: CGFloat(value & 0xFF) / 255,
                           alpha: 1)
        }
    }

    // Spacing scale
    static let gapXs: CGFloat = 4
    static let gapSm: CGFloat = 8
    static let gapMd: CGFloat = 12
    static let gapLg: CGFloat = 16
    static let gapXl: CGFloat = 20
    static let rowInset: CGFloat = 16
    static let rowHeight: CGFloat = 56

    // MARK: Engine Identity

    static func databaseDetail(_ db: ManagedDB) -> String {
        let version = db.version.split(separator: "_").first.map(String.init) ?? db.version
        let engine = [db.kind.displayName, version].filter { !$0.isEmpty }.joined(separator: " ")
        return "\(engine) · Port \(db.port)"
    }

    static func engineSymbol(_ kind: EngineKind) -> String {
        switch kind {
        case .redis: return "bolt.fill"
        case .mysql: return "cylinder.fill"
        case .mariadb: return "cylinder.split.1x2.fill"
        case .postgresql: return "cylinder.split.1x2.fill"
        }
    }

    static func engineFallbackSymbol(_ kind: EngineKind) -> String {
        switch kind {
        default: return "cylinder.fill"
        }
    }

    static func engineLogoAsset(_ kind: EngineKind) -> String? {
        switch kind {
        case .mysql: return "mysql"
        case .postgresql: return "postgresql"
        case .redis: return "redis"
        case .mariadb: return nil
        }
    }

    static func engineColor(_ kind: EngineKind) -> NSColor {
        switch kind {
        case .redis:
            return NSColor(calibratedRed: 0.92, green: 0.26, blue: 0.22, alpha: 1.0) // Redis Crimson
        case .mysql:
            return NSColor(calibratedRed: 0.00, green: 0.55, blue: 0.78, alpha: 1.0) // MySQL Ocean Blue
        case .mariadb:
            return NSColor(calibratedRed: 0.80, green: 0.48, blue: 0.20, alpha: 1.0) // MariaDB Bronze
        case .postgresql:
            return NSColor(calibratedRed: 0.20, green: 0.42, blue: 0.82, alpha: 1.0) // Postgres Royal Sapphire
        }
    }

    // MARK: Images & Symbols

    static func symbol(_ name: String, fallback: String? = nil, size: CGFloat,
                       weight: NSFont.Weight = .regular, tint: NSColor? = nil) -> NSImage? {
        // currentDrawing() is often the app default outside a draw pass, so key
        // on the resolved light/dark variant of the app's effective appearance.
        let appearance = (NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua])
            ?? NSApp?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) ?? .aqua)
        let appKey = NSApp?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])?.rawValue ?? "-"
        let key = "\(appearance.rawValue)|\(appKey)|\(name)|\(fallback ?? "")|\(size)|\(weight.rawValue)|\(tint.map { "\($0)" } ?? "-")"
        symbolLock.lock()
        let cached = symbolCache[key]
        symbolLock.unlock()
        if let cached { return cached }
        let made = makeSymbol(name, fallback: fallback, size: size, weight: weight, tint: tint)
        if let made {
            symbolLock.lock()
            // Keys are finite, but cap growth (e.g. many appearance flips).
            if symbolCache.count >= 512 { symbolCache.removeAll(keepingCapacity: true) }
            symbolCache[key] = made
            symbolLock.unlock()
        }
        return made
    }

    private static let symbolLock = NSLock()
    nonisolated(unsafe) private static var symbolCache: [String: NSImage] = [:]

    private static func makeSymbol(_ name: String, fallback: String?, size: CGFloat,
                                   weight: NSFont.Weight, tint: NSColor?) -> NSImage? {
        func load(_ symbolName: String) -> NSImage? {
            NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: size, weight: weight))
        }
        guard var image = load(name) ?? fallback.flatMap(load) else { return nil }
        if let tint { image = tinted(image, tint) }
        return image
    }

    static func tinted(_ base: NSImage, _ color: NSColor) -> NSImage {
        let scale: CGFloat = 2
        let wide = max(Int(base.size.width * scale), 1)
        let high = max(Int(base.size.height * scale), 1)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: wide, pixelsHigh: high,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return base }
        rep.size = base.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let rect = NSRect(origin: .zero, size: base.size)
        base.draw(in: rect)
        color.set()
        rect.fill(using: .sourceAtop)
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: base.size)
        image.addRepresentation(rep)
        image.isTemplate = false
        return image
    }

    // MARK: Control Builders

    static func button(title: String = "", symbol: String? = nil, size: NSControl.ControlSize = .small,
                       target: AnyObject?, action: Selector, toolTip: String? = nil, prominent: Bool = false) -> NSButton {
        let button = NSButton(title: title, target: target, action: action)
        button.bezelStyle = .rounded
        button.controlSize = size
        if let symbol {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        }
        if prominent {
            button.bezelColor = .controlAccentColor
            button.contentTintColor = .white
        }
        if let toolTip { button.toolTip = toolTip }
        return button
    }

    // MARK: Menu Text

    static func sectionHeader(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 12.5, weight: .semibold)
        label.textColor = .secondaryLabelColor
        return label
    }

    static func menuTitle(_ primary: String, secondary: String? = nil, note: String? = nil) -> NSAttributedString {
        let out = NSMutableAttributedString(string: primary, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.labelColor,
        ])
        if let secondary {
            out.append(NSAttributedString(string: "  \(secondary)", attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]))
        }
        if let note {
            out.append(NSAttributedString(string: "  ·  \(note)", attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor.tertiaryLabelColor,
            ]))
        }
        return out
    }
}

// MARK: - Vocabulary Extensions

extension EngineKind {
    var displayName: String {
        switch self {
        case .redis: return "Redis"
        case .mysql: return "MySQL"
        case .mariadb: return "MariaDB"
        case .postgresql: return "PostgreSQL"
        }
    }
}

extension ExternalSource {
    var displayName: String {
        switch self {
        case .devbox: return "DevBox"
        case .dbngin: return "DBngin"
        case .brew: return "Homebrew"
        }
    }
}

// MARK: - Premium Glass Card Container (Interactive Hover Support)

class GlassCardView: NSView {
    var cornerRadius: CGFloat = DS.radiusCard {
        didSet { layer?.cornerRadius = cornerRadius }
    }

    private var trackingArea: NSTrackingArea?
    private var isHovered = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.masksToBounds = true
        refreshAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        trackingArea = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        if let trackingArea { addTrackingArea(trackingArea) }
    }

    override func layout() {
        super.layout()
        if let layer { layer.shadowPath = CGPath(roundedRect: bounds, cornerWidth: layer.cornerRadius, cornerHeight: layer.cornerRadius, transform: nil) }
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
    }

    func refreshAppearance() {
        let dark = DS.isDark(self)
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = false
        layer?.borderWidth = 0.5
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOffset = CGSize(width: 0, height: -1)
        layer?.shadowRadius = isHovered ? 5 : 2.5
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            ctx.allowsImplicitAnimation = true
            layer?.backgroundColor = DS.cardFill(dark: dark, hovered: isHovered).cgColor
            layer?.borderColor = DS.cardBorder(dark: dark, hovered: isHovered).cgColor
            layer?.shadowOpacity = dark ? 0 : (isHovered ? 0.10 : 0.05)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }
}

// MARK: - Apple Squircle Engine Icon

final class ChipIconView: NSView {
    private let imageView = NSImageView()
    private var brandColor: NSColor?
    private let side: CGFloat
    private let tile: Bool
    private let monogram = NSTextField(labelWithString: "")
    private var logoSize: [NSLayoutConstraint] = []
    private var glyphSide: CGFloat { tile ? side * 0.64 : side * 0.95 }

    /// `tile` seats the icon on a neutral plate so logos of any shape line up.
    init(side: CGFloat = 36, tile: Bool = false) {
        self.side = side
        self.tile = tile
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = side * 0.28
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.imageScaling = .scaleProportionallyUpOrDown
        addSubview(imageView)
        monogram.font = .systemFont(ofSize: side * 0.44, weight: .semibold)
        monogram.textColor = DS.muted
        monogram.setAccessibilityElement(false)
        monogram.isHidden = true
        monogram.translatesAutoresizingMaskIntoConstraints = false
        addSubview(monogram)
        logoSize = [
            imageView.widthAnchor.constraint(equalToConstant: glyphSide),
            imageView.heightAnchor.constraint(equalToConstant: glyphSide),
        ]
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: side),
            heightAnchor.constraint(equalToConstant: side),
            imageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            imageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            monogram.centerXAnchor.constraint(equalTo: centerXAnchor),
            monogram.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refreshBackground()
    }

    func configure(monogram text: String) {
        monogram.stringValue = text.prefix(1).uppercased()
        monogram.isHidden = false
        imageView.isHidden = true
        refreshBackground()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Renders the bundled brand logo (SVG) when available, else an SF Symbol.
    func configure(symbol: String, fallback: String? = nil, tint: NSColor, chip: NSColor?, logo: String? = nil) {
        if let logo, let image = DS.logoImage(logo) {
            if chip != nil {
                image.isTemplate = true
                imageView.image = image
                imageView.contentTintColor = .white
            } else {
                // Brand-colored logo on a clear background.
                let px = glyphSide
                image.size = NSSize(width: px, height: px)
                imageView.image = DS.tinted(image, tint)
                imageView.contentTintColor = nil
            }
            NSLayoutConstraint.activate(logoSize)
        } else {
            NSLayoutConstraint.deactivate(logoSize)
            imageView.contentTintColor = nil
            imageView.image = DS.symbol(symbol, fallback: fallback, size: chip == nil ? side * (tile ? 0.44 : 0.7) : side * 0.42,
                                        weight: chip == nil ? .regular : .semibold, tint: chip == nil ? tint : .white)
        }
        brandColor = chip
        refreshBackground()
    }

    private func refreshBackground() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (brandColor ?? (tile ? DS.ink.withAlphaComponent(0.06) : nil))?.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshBackground()
    }
}

// MARK: - Search

/// Capsule search field: the ⌘F hint gives way to a clear button once there is text.
final class DSSearchField: NSView {
    private final class Field: NSTextField {
        var onFocus: (() -> Void)?
        override func becomeFirstResponder() -> Bool {
            let ok = super.becomeFirstResponder()
            if ok { onFocus?() }
            return ok
        }
    }

    private let field = Field()
    private let icon = NSImageView()
    private let hint = NSTextField(labelWithString: "⌘F")
    private let clear = NSButton()
    private var focused = false { didSet { refresh() } }

    var delegate: NSTextFieldDelegate? {
        get { field.delegate }
        set { field.delegate = newValue }
    }
    var stringValue: String {
        get { field.stringValue }
        set { field.stringValue = newValue; refresh() }
    }
    var placeholderString: String? {
        get { field.placeholderString }
        set { field.placeholderString = newValue; field.setAccessibilityLabel(newValue) }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        icon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.setAccessibilitySubrole(.searchField)
        field.onFocus = { [weak self] in self?.focused = true }
        hint.font = .systemFont(ofSize: 11, weight: .medium)
        hint.textColor = .tertiaryLabelColor
        hint.setAccessibilityElement(false)
        clear.isBordered = false
        clear.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Clear search")
        clear.contentTintColor = .secondaryLabelColor
        clear.setAccessibilityLabel("Clear search")
        clear.target = self
        clear.action = #selector(clearClicked)
        for view in [icon, field, hint, clear] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 32),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 15),
            field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -36),
            hint.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            hint.centerYAnchor.constraint(equalTo: centerYAnchor),
            clear.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            clear.centerYAnchor.constraint(equalTo: centerYAnchor),
            clear.widthAnchor.constraint(equalToConstant: 20),
            clear.heightAnchor.constraint(equalToConstant: 20),
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(editingEnded),
                                               name: NSControl.textDidEndEditingNotification, object: field)
        NotificationCenter.default.addObserver(self, selector: #selector(refresh),
                                               name: NSControl.textDidChangeNotification, object: field)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { NotificationCenter.default.removeObserver(self) }

    func focus() { window?.makeFirstResponder(field) }

    override func mouseDown(with event: NSEvent) { focus() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .iBeam) }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }

    @objc private func editingEnded() { focused = false }

    @objc private func clearClicked() {
        stringValue = ""
        delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        focus()
    }

    @objc private func refresh() {
        clear.isHidden = field.stringValue.isEmpty
        hint.isHidden = focused || !field.stringValue.isEmpty
        icon.contentTintColor = focused ? DS.ink : .secondaryLabelColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            DS.setBackground(layer, DS.ink.withAlphaComponent(focused ? 0.08 : 0.05).cgColor)
            DS.setBorder(layer, (focused ? NSColor.controlAccentColor : DS.ink.withAlphaComponent(0.10)).cgColor)
        }
    }
}

// MARK: - Modern Status Pill with Glowing Dot

final class StatusPillView: NSView {
    private let dot = NSView()
    private let label = NSTextField(labelWithString: "")
    private var color: NSColor?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.masksToBounds = true

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        dot.translatesAutoresizingMaskIntoConstraints = false

        label.font = .systemFont(ofSize: 12, weight: .regular)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dot)
        addSubview(label)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 22),
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7),
            label.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(color: NSColor, text: String) {
        let wasPending = self.color == .systemOrange
        self.color = color
        DS.setBackground(dot.layer, color.cgColor, duration: 0.2)
        if wasPending && color == .systemGreen { DS.pulse(dot.layer) }
        label.stringValue = text
        label.textColor = DS.muted
        refreshBackground()
    }

    private func refreshBackground() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            dot.layer?.backgroundColor = color?.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshBackground()
    }
}

// MARK: - Tag Chip (Subtle, Muted Capsule)

final class TextChipView: NSView {
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 4.5
        layer?.masksToBounds = true

        label.font = .systemFont(ofSize: 10, weight: .medium)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 18),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(text: String, color: NSColor = .secondaryLabelColor) {
        label.stringValue = text
        label.textColor = .secondaryLabelColor
        refreshBackground()
    }

    private func refreshBackground() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.backgroundColor = isDark
            ? NSColor(white: 1.0, alpha: 0.07).cgColor
            : NSColor(white: 0.0, alpha: 0.05).cgColor
        layer?.borderColor = isDark
            ? NSColor(white: 1.0, alpha: 0.08).cgColor
            : NSColor(white: 0.0, alpha: 0.06).cgColor
        layer?.borderWidth = 0.5
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshBackground()
    }
}

// MARK: - Empty State View

final class EmptyStateView: NSView {
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let actionButton = NSButton()
    private let loadingSpinner = NSProgressIndicator()
    var onAction: (() -> Void)?

    func setLoading(_ loading: Bool) {
        loadingSpinner.isHidden = !loading
        icon.isHidden = loading
        if loading { loadingSpinner.startAnimation(nil) } else { loadingSpinner.stopAnimation(nil) }
    }

    override var isHidden: Bool {
        didSet {
            guard oldValue, !isHidden, !DS.reduceMotion else { return }
            alphaValue = 0
            DS.animate(0.2) { self.animator().alphaValue = 1 }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        for subview: NSView in [icon, title, detail, actionButton] {
            subview.translatesAutoresizingMaskIntoConstraints = false
        }
        title.font = .systemFont(ofSize: 14, weight: .medium)
        title.textColor = .labelColor
        title.alignment = .center

        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor
        detail.alignment = .center
        detail.widthAnchor.constraint(lessThanOrEqualToConstant: 320).isActive = true

        actionButton.bezelStyle = .rounded
        actionButton.controlSize = .regular
        actionButton.target = self
        actionButton.action = #selector(buttonTapped)
        actionButton.isHidden = true
        actionButton.bezelStyle = .texturedRounded
        actionButton.isBordered = false
        actionButton.contentTintColor = .controlAccentColor
        actionButton.font = .systemFont(ofSize: 13, weight: .medium)
        loadingSpinner.style = .spinning
        loadingSpinner.controlSize = .small
        loadingSpinner.isDisplayedWhenStopped = false
        loadingSpinner.isHidden = true

        let stack = NSStackView(views: [loadingSpinner, icon, title, detail, actionButton])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.setCustomSpacing(14, after: detail)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(symbol: String, title: String, detail: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        icon.image = DS.symbol(symbol, size: 26, weight: .light, tint: .tertiaryLabelColor)
        self.title.stringValue = title
        self.detail.stringValue = detail
        if let actionTitle, let action {
            actionButton.title = actionTitle
            actionButton.isHidden = false
            self.onAction = action
        } else {
            actionButton.isHidden = true
        }
    }

    @objc private func buttonTapped() {
        onAction?()
    }
}

/// Flat sidebar backdrop. A vibrancy material samples the desktop behind the
/// window, which would leave the sidebar a different color from the rest of the
/// chrome; painting the window color keeps both sides of the split identical.
final class SidebarBackdrop: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func refresh() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = DS.canvas.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }
}

// MARK: - Hairline View

final class HairlineView: NSView {
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.backgroundColor = isDark
            ? NSColor(white: 1.0, alpha: 0.08).cgColor
            : NSColor(white: 0.0, alpha: 0.08).cgColor
    }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class FooterBar: NSVisualEffectView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .headerView
        blendingMode = .withinWindow
        state = .followsWindowActiveState
        translatesAutoresizingMaskIntoConstraints = false

        let hairline = HairlineView(frame: .zero)
        hairline.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hairline)
        NSLayoutConstraint.activate([
            hairline.topAnchor.constraint(equalTo: topAnchor),
            hairline.leadingAnchor.constraint(equalTo: leadingAnchor),
            hairline.trailingAnchor.constraint(equalTo: trailingAnchor),
            hairline.heightAnchor.constraint(equalToConstant: 0.5),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

// MARK: - Toast HUD Notification

final class ToastHUD {
    private static weak var current: NSView?

    /// Small pill at the bottom centre: slides up + fades in, then dismisses itself.
    static func show(message: String, in view: NSView, symbol: String = "checkmark.circle.fill",
                     tint: NSColor = .systemGreen) {
        current?.removeFromSuperview()
        let toast = NSVisualEffectView()
        toast.material = .hudWindow
        toast.blendingMode = .withinWindow
        toast.state = .active
        toast.wantsLayer = true
        toast.layer?.cornerRadius = 15
        toast.layer?.cornerCurve = .continuous
        toast.layer?.masksToBounds = true
        toast.layer?.borderWidth = 0.5
        toast.layer?.borderColor = NSColor.separatorColor.cgColor
        toast.translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView()
        icon.image = DS.symbol(symbol, size: 12, weight: .semibold, tint: tint)
        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingMiddle
        let stack = NSStackView(views: [icon, label])
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        toast.addSubview(stack)
        view.addSubview(toast)
        current = toast

        let rest: CGFloat = -20
        let bottom = toast.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: DS.reduceMotion ? rest : rest + 12)
        NSLayoutConstraint.activate([
            toast.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            toast.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -48),
            bottom,
            toast.heightAnchor.constraint(equalToConstant: 30),
            stack.leadingAnchor.constraint(equalTo: toast.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: toast.trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: toast.centerYAnchor),
        ])
        view.layoutSubtreeIfNeeded()
        toast.alphaValue = 0
        DS.animate(0.2) {
            bottom.constant = rest
            toast.animator().alphaValue = 1
            toast.superview?.layoutSubtreeIfNeeded()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            guard toast.superview != nil else { return }
            DS.animate(0.2, {
                bottom.constant = rest + 6
                toast.animator().alphaValue = 0
                toast.superview?.layoutSubtreeIfNeeded()
            }, completion: { toast.removeFromSuperview() })
        }
    }
}

// MARK: - Redesign Tokens & Components (2026-11)

extension DS {
    /// Horizontal page inset shared by header, tiles, filters and cards.
    static let pageInset: CGFloat = 20
    /// Width reserved at the leading edge of a page's filter row for the search field.
    static let searchReserve: CGFloat = 252

    private static let logoLock = NSLock()
    nonisolated(unsafe) private static var logoCache: [String: NSImage] = [:]
    static func logoImage(_ name: String) -> NSImage? {
        logoLock.lock()
        let cached = logoCache[name]
        logoLock.unlock()
        if let cached { return cached.copy() as? NSImage }
        guard let url = Bundle.module.url(forResource: name, withExtension: "svg"),
              let image = NSImage(contentsOf: url), image.isValid else { return nil }
        logoLock.lock()
        logoCache[name] = image
        logoLock.unlock()
        return image.copy() as? NSImage
    }

    static let radiusCard: CGFloat = 12
    static let radiusTile: CGFloat = 12

    static func isDark(_ view: NSView) -> Bool {
        view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    static func cardFill(dark: Bool, hovered: Bool = false) -> NSColor {
        dark ? NSColor(white: 1, alpha: hovered ? 0.085 : 0.055)
             : NSColor(white: 1, alpha: hovered ? 1.0 : 0.92)
    }

    static func cardBorder(dark: Bool, hovered: Bool = false) -> NSColor {
        dark ? NSColor(white: 1, alpha: hovered ? 0.16 : 0.09)
             : NSColor(white: 0, alpha: hovered ? 0.12 : 0.075)
    }

    static func primaryButton(_ title: String, symbol: String? = nil, target: AnyObject?, action: Selector) -> NSButton {
        let b = button(title: title, symbol: symbol, size: .regular, target: target, action: action, prominent: true)
        b.keyEquivalent = ""
        return b
    }

    static func secondaryButton(_ title: String, symbol: String? = nil, target: AnyObject?, action: Selector) -> NSButton {
        button(title: title, symbol: symbol, size: .regular, target: target, action: action)
    }

    static func updateButton(target: AnyObject?, action: Selector) -> NSButton {
        let b = button(title: "Update", target: target, action: action)
        b.setContentCompressionResistancePriority(.required, for: .horizontal)
        return b
    }

    static func iconButton(_ symbol: String, toolTip: String, target: AnyObject?, action: Selector) -> NSButton {
        let b = DSIconButton()
        b.target = target
        b.action = action
        b.setSymbol(symbol, description: toolTip)
        b.toolTip = toolTip
        return b
    }
}

/// Consistent 28×28 borderless icon button with a rounded hover background.
final class DSIconButton: NSButton {
    var baseTint: NSColor = .secondaryLabelColor { didSet { refresh() } }
    var hoverTint: NSColor?
    private var hovered = false
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title = ""
        bezelStyle = .texturedRounded
        isBordered = false
        imagePosition = .imageOnly
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 28),
            heightAnchor.constraint(equalToConstant: 28),
        ])
        refresh()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setSymbol(_ name: String, description: String, pointSize: CGFloat = 12, weight: NSFont.Weight = .semibold) {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight, scale: .medium)
        image = NSImage(systemSymbolName: name, accessibilityDescription: description)?
            .withSymbolConfiguration(config)
        setAccessibilityLabel(description)
    }

    override var isEnabled: Bool { didSet { refresh() } }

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

    private func refresh() {
        let active = hovered && isEnabled
        DS.setBackground(layer, active
            ? NSColor.labelColor.withAlphaComponent(DS.isDark(self) ? 0.12 : 0.08).cgColor
            : NSColor.clear.cgColor)
        contentTintColor = active ? (hoverTint ?? .labelColor) : baseTint
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
}

/// Elevated card with soft shadow; adapts to light/dark.
class DSCardView: NSView {
    var hoverEnabled = false
    private var hovered = false
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = DS.radiusCard
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOffset = CGSize(width: 0, height: -1)
        layer?.shadowRadius = 3
        refreshAppearance()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        guard hoverEnabled else { return }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func layout() {
        super.layout()
        if let layer { layer.shadowPath = CGPath(roundedRect: bounds, cornerWidth: layer.cornerRadius, cornerHeight: layer.cornerRadius, transform: nil) }
    }
    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    private func setHovered(_ value: Bool) {
        hovered = value
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            ctx.allowsImplicitAnimation = true
            refreshAppearance()
        }
    }

    func refreshAppearance() {
        let dark = DS.isDark(self)
        layer?.backgroundColor = DS.cardFill(dark: dark, hovered: hovered).cgColor
        layer?.borderColor = DS.cardBorder(dark: dark, hovered: hovered).cgColor
        layer?.shadowOpacity = dark ? 0 : (hovered ? 0.10 : 0.05)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }
}

/// Summary tile: tinted icon, big value, caption.
final class StatTileView: DSCardView {
    private let iconBack = NSView()
    private let icon = NSImageView()
    private let valueLabel = NSTextField(labelWithString: "–")
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private var tint: NSColor = .controlAccentColor
    var onClick: (() -> Void)?

    /// Layout: CAPTION (top-left) · icon (top-right) · big value + muted detail.
    init(title: String, symbol: String, tint: NSColor) {
        super.init(frame: .zero)
        hoverEnabled = true
        self.tint = tint
        translatesAutoresizingMaskIntoConstraints = false
        iconBack.wantsLayer = true
        iconBack.layer?.cornerRadius = 6
        iconBack.layer?.cornerCurve = .continuous
        icon.image = DS.symbol(symbol, size: 11, weight: .semibold, tint: tint)
        titleLabel.stringValue = title.uppercased()
        titleLabel.font = .systemFont(ofSize: 10.5, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        valueLabel.font = .monospacedDigitSystemFont(ofSize: 22, weight: .semibold)
        valueLabel.textColor = .labelColor
        detailLabel.font = .systemFont(ofSize: 11.5)
        detailLabel.textColor = .tertiaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for v: NSView in [iconBack, icon, valueLabel, titleLabel, detailLabel] {
            v.translatesAutoresizingMaskIntoConstraints = false
        }
        addSubview(iconBack); iconBack.addSubview(icon)
        addSubview(valueLabel); addSubview(titleLabel); addSubview(detailLabel)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 68),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 11),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: iconBack.leadingAnchor, constant: -6),
            iconBack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            iconBack.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            iconBack.widthAnchor.constraint(equalToConstant: 20),
            iconBack.heightAnchor.constraint(equalToConstant: 20),
            icon.centerXAnchor.constraint(equalTo: iconBack.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: iconBack.centerYAnchor),
            valueLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            valueLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -9),
            detailLabel.leadingAnchor.constraint(equalTo: valueLabel.trailingAnchor, constant: 6),
            detailLabel.firstBaselineAnchor.constraint(equalTo: valueLabel.firstBaselineAnchor),
            detailLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
        ])
        refreshAppearance()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(value: String, detail: String = "") {
        if valueLabel.stringValue != value {
            valueLabel.stringValue = value
            valueLabel.alphaValue = 0.3
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                valueLabel.animator().alphaValue = 1
            }
        }
        detailLabel.stringValue = detail
    }

    override func mouseDown(with event: NSEvent) { onClick?() }

    override func refreshAppearance() {
        super.refreshAppearance()
        iconBack.layer?.backgroundColor = tint.withAlphaComponent(DS.isDark(self) ? 0.22 : 0.14).cgColor
    }
}

/// Small rounded count badge (sidebar).
final class CountBadgeView: NSView {
    private let label = NSTextField(labelWithString: "")
    var highlighted = false { didSet { refresh() } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        label.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 16),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 20),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refresh()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func set(_ text: String) {
        label.stringValue = text
        isHidden = text.isEmpty
    }

    private func refresh() {
        let dark = DS.isDark(self)
        layer?.backgroundColor = highlighted
            ? NSColor.controlAccentColor.cgColor
            : (dark ? NSColor(white: 1, alpha: 0.10) : NSColor(white: 0, alpha: 0.07)).cgColor
        label.textColor = highlighted ? .white : .secondaryLabelColor
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
}

/// Uppercase section header with optional trailing accessory.
final class SectionHeaderView: NSView {
    init(_ text: String, accessory: NSView? = nil) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        var c = [
            heightAnchor.constraint(equalToConstant: 22),
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ]
        if let accessory {
            accessory.translatesAutoresizingMaskIntoConstraints = false
            addSubview(accessory)
            c += [accessory.trailingAnchor.constraint(equalTo: trailingAnchor),
                  accessory.centerYAnchor.constraint(equalTo: centerYAnchor)]
        }
        NSLayoutConstraint.activate(c)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// Inline status banner: idle / working (with progress) / success / failure.
final class InlineStatusView: NSView {
    enum Kind { case idle, working, success, failure, warning }
    private let icon = NSImageView()
    private let spinner = NSProgressIndicator()
    private let label = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        bar.style = .bar
        bar.isIndeterminate = true
        bar.controlSize = .small
        bar.isDisplayedWhenStopped = false
        label.font = .systemFont(ofSize: 11.5, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for v: NSView in [icon, spinner, label, bar] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 14),
            spinner.centerXAnchor.constraint(equalTo: icon.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            bar.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 12),
            bar.centerYAnchor.constraint(equalTo: centerYAnchor),
            bar.widthAnchor.constraint(equalToConstant: 120),
            bar.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func set(_ kind: Kind, _ text: String) {
        label.stringValue = text
        let working = kind == .working
        if working { spinner.startAnimation(nil); bar.startAnimation(nil) }
        else { spinner.stopAnimation(nil); bar.stopAnimation(nil) }
        icon.isHidden = working
        switch kind {
        case .idle:
            icon.image = DS.symbol("checkmark.seal", size: 11, tint: .tertiaryLabelColor)
            label.textColor = .secondaryLabelColor
        case .working:
            label.textColor = .labelColor
        case .success:
            icon.image = DS.symbol("checkmark.circle.fill", size: 12, weight: .semibold, tint: .systemGreen)
            label.textColor = .labelColor
        case .failure:
            icon.image = DS.symbol("xmark.octagon.fill", size: 12, weight: .semibold, tint: .systemRed)
            label.textColor = .systemRed
        case .warning:
            icon.image = DS.symbol("exclamationmark.triangle.fill", size: 12, weight: .semibold, tint: .systemOrange)
            label.textColor = .systemOrange
        }
    }
}


final class DSLabelButtonCell: NSButtonCell {
    private let iconSlot: CGFloat = 14
    private let gap: CGFloat = 6
    private let padding: CGFloat = 8
    private var cachedImage: (source: NSImage, color: NSColor, tinted: NSImage)?

    override var cellSize: NSSize {
        let text = attributedTitle.size()
        let hasTitle = !title.isEmpty
        let extra = image == nil ? 0 : iconSlot + (hasTitle ? gap : 0)
        return NSSize(width: ceil(text.width) + extra + 2 * padding, height: 28)
    }

    override func cellSize(forBounds rect: NSRect) -> NSSize { cellSize }

    override func drawInterior(withFrame frame: NSRect, in controlView: NSView) {
        if isHighlighted {
            DS.ink.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: frame.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6).fill()
        }
        let text = attributedTitle
        let hasTitle = !title.isEmpty
        let textSize = text.size()
        let extra = image == nil ? 0 : iconSlot + (hasTitle ? gap : 0)
        let titleWidth = min(ceil(textSize.width), max(0, frame.width - 2 * padding - extra))
        let x = frame.midX - (titleWidth + extra) / 2
        let rtl = controlView.userInterfaceLayoutDirection == .rightToLeft
        let iconFirst = (imagePosition != .imageTrailing) != rtl
        if let image {
            let tint = (controlView as? NSButton)?.contentTintColor ?? DS.ink
            let color = tint.usingColorSpace(.sRGB) ?? tint
            if cachedImage?.source !== image || cachedImage?.color != color {
                cachedImage = (image, color, DS.tinted(image, color))
            }
            let iconX = x + (iconFirst || !hasTitle ? 0 : titleWidth + gap)
            var size = image.size
            let scale = min(1, iconSlot / max(size.width, size.height, 1))
            size.width *= scale
            size.height *= scale
            let rect = NSRect(x: iconX + (iconSlot - size.width) / 2,
                              y: frame.midY - size.height / 2, width: size.width, height: size.height)
            cachedImage?.tinted.draw(in: rect, from: .zero, operation: .sourceOver,
                                     fraction: 1, respectFlipped: true, hints: nil)
        }
        let origin = NSPoint(x: x + (iconFirst ? extra : 0), y: frame.midY - ceil(textSize.height) / 2)
        text.draw(with: NSRect(origin: origin, size: NSSize(width: titleWidth, height: ceil(textSize.height))),
                  options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

extension DS {
    static func fadeIn(_ view: NSView, from opacity: Float = 0.68) {
        let key = "devbox.appear"
        view.layer?.removeAnimation(forKey: key)
        guard !reduceMotion, view.window != nil else { return }
        view.wantsLayer = true
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = opacity
        fade.toValue = 1
        fade.duration = 0.16
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        view.layer?.add(fade, forKey: key)
    }

    static func menuIcon(_ symbol: String) -> NSImage? {
        self.symbol(symbol, size: 13)
    }

    static func openMenu(_ menu: NSMenu, at button: NSView) {
        guard !menu.items.isEmpty else { return }
        let x = button.userInterfaceLayoutDirection == .rightToLeft ? button.bounds.minX : button.bounds.maxX - menu.size.width
        let y = button.isFlipped ? button.bounds.maxY + 4 : button.bounds.minY - 4
        menu.popUp(positioning: nil, at: NSPoint(x: x, y: y), in: button)
    }
}

// MARK: - List Controls

extension DS {
    static func textButton(_ title: String, symbol: String? = nil, target: AnyObject?, action: Selector) -> DSTextButton {
        let b = DSTextButton(title: title, symbol: symbol)
        b.target = target
        b.action = action
        return b
    }
}

/// Borderless text button, secondary color, label color on hover / when on.
final class DSTextButton: NSButton {
    var isOn = false { didSet { refresh() } }
    private var hovered = false
    private var tracking: NSTrackingArea?

    init(title: String, symbol: String?) {
        super.init(frame: .zero)
        cell = DSLabelButtonCell()
        self.title = title
        bezelStyle = .texturedRounded
        isBordered = false
        font = .systemFont(ofSize: 12.5, weight: .medium)
        if let symbol {
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
            imagePosition = .imageLeading
            imageHugsTitle = true
        }
        wantsLayer = true
        layer?.cornerRadius = 6
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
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

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }
    override var intrinsicContentSize: NSSize { cell?.cellSize ?? super.intrinsicContentSize }
    override var isEnabled: Bool { didSet { refresh() } }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }

    func updateTitle(_ title: String) {
        self.title = title
        refresh()
        invalidateIntrinsicContentSize()
    }

    private func refresh() {
        let color = isEnabled ? (isOn ? .controlAccentColor : hovered ? DS.ink : DS.muted) : NSColor.disabledControlTextColor
        contentTintColor = color
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: font ?? NSFont.systemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: color,
        ])
        let fill = DS.ink.withAlphaComponent(hovered && isEnabled ? 0.07 : 0)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            DS.setBackground(layer, fill.cgColor, duration: 0.12)
        }
    }
}

/// One rounded, hairline-bordered container that hosts a list; its height
/// follows the row count (up to the space available).
final class GroupedListBox: NSView {
    private var heightConstraint: NSLayoutConstraint!

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        translatesAutoresizingMaskIntoConstraints = false
        heightConstraint = heightAnchor.constraint(equalToConstant: 0)
        // Below NSWindow's stay-put priority (500) so a long list never grows
        // the window; the box shrinks to the space available and scrolls.
        heightConstraint.priority = .defaultLow
        heightConstraint.isActive = true
        refresh()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func embed(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    func setRows(_ count: Int, rowHeight: CGFloat) {
        heightConstraint.constant = CGFloat(count) * rowHeight
        isHidden = count == 0
    }

    private func refresh() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = DS.surface.cgColor
            layer?.borderColor = DS.line.cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
}

/// Row background inside a grouped list: subtle hover fill only.
final class ListRowBackground: NSView {
    private var hovered = false
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
        if hovered {
            let point = window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) }
            hovered = point.map { visibleRect.contains($0) } ?? false
            refresh()
        }
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; refresh() }
    override func mouseExited(with event: NSEvent) { hovered = false; refresh() }

    private func refresh() {
        DS.setBackground(layer, hovered
            ? NSColor.labelColor.withAlphaComponent(DS.isDark(self) ? 0.07 : 0.05).cgColor
            : NSColor.clear.cgColor)
    }
}


// MARK: - Motion (honours Reduce Motion)

extension DS {
    static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    static func animate(_ duration: TimeInterval = 0.18, _ changes: @escaping () -> Void,
                        completion: (() -> Void)? = nil) {
        guard !reduceMotion else { changes(); completion?(); return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ctx.allowsImplicitAnimation = true
            changes()
        }, completionHandler: completion)
    }

    private static func crossfade(_ layer: CALayer, _ key: String, from: CGColor?, to: CGColor, _ duration: CFTimeInterval) {
        guard !reduceMotion, let from else { return }
        if from == to { return }
        let anim = CABasicAnimation(keyPath: key)
        anim.fromValue = from
        anim.toValue = to
        anim.duration = duration
        anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(anim, forKey: key)
    }

    /// Fades a layer's background colour (hover / selection fills).
    static func setBackground(_ layer: CALayer?, _ color: CGColor, duration: CFTimeInterval = 0.15) {
        guard let layer else { return }
        crossfade(layer, "backgroundColor", from: layer.presentation()?.backgroundColor ?? layer.backgroundColor, to: color, duration)
        layer.backgroundColor = color
    }

    static func setBorder(_ layer: CALayer?, _ color: CGColor, duration: CFTimeInterval = 0.15) {
        guard let layer else { return }
        crossfade(layer, "borderColor", from: layer.presentation()?.borderColor ?? layer.borderColor, to: color, duration)
        layer.borderColor = color
    }

    /// Settles in about a third of a second with a barely visible overshoot.
    static func spring(_ keyPath: String, from value: Any?) -> CASpringAnimation {
        let animation = CASpringAnimation(keyPath: keyPath)
        animation.fromValue = value
        animation.stiffness = 480
        animation.damping = 36
        animation.duration = animation.settlingDuration
        return animation
    }

    /// Brings a page in from the side its tab is on.
    static func slideIn(_ view: NSView, fromRight: Bool) {
        guard !reduceMotion, view.window != nil else { return }
        view.wantsLayer = true
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.duration = 0.18
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        view.layer?.add(fade, forKey: "devbox.appear")
        view.layer?.add(spring("transform.translation.x", from: fromRight ? 18 : -18), forKey: "devbox.slide")
    }

    /// Solid capsule for the menu bar: white with black text on a dark bar, the
    /// reverse on a light one.
    static func menuBarPill(_ text: String) -> NSImage {
        let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let textSize = (text as NSString).size(withAttributes: [.font: font])
        let size = NSSize(width: ceil(textSize.width) + 16, height: 18)
        return NSImage(size: size, flipped: false) { rect in
            let dark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            (dark ? NSColor.white : .black).setFill()
            NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
            (text as NSString).draw(at: NSPoint(x: 8, y: (rect.height - textSize.height) / 2),
                                    withAttributes: [.font: font, .foregroundColor: dark ? NSColor.black : .white])
            return true
        }
    }

    static func pulse(_ layer: CALayer?) {
        guard let layer, !reduceMotion else { return }
        let ring = CALayer()
        ring.frame = layer.bounds
        ring.cornerRadius = layer.bounds.height / 2
        ring.backgroundColor = layer.backgroundColor
        layer.superlayer?.insertSublayer(ring, below: layer)
        ring.frame = layer.frame
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 1; scale.toValue = 1.6
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.6; fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 0.6
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        CATransaction.begin()
        CATransaction.setCompletionBlock { ring.removeFromSuperlayer() }
        ring.opacity = 0
        ring.add(group, forKey: "pulse")
        CATransaction.commit()
    }

    static func flash(_ view: NSView) {
        guard !reduceMotion else { return }
        view.alphaValue = 0.25
        animate(0.2) { view.animator().alphaValue = 1 }
    }

    /// Applies a list change with animated removals, moves and insertions.
    static func updateTable(_ table: NSTableView, from old: [AnyHashable], to new: [AnyHashable]) {
        let oldSet = Set(old), newSet = Set(new)
        guard !reduceMotion, table.window != nil, !old.isEmpty,
              oldSet.count == old.count, newSet.count == new.count else {
            table.reloadData()
            return
        }
        let removed = IndexSet(old.indices.filter { !newSet.contains(old[$0]) })
        let keptNew = new.filter { oldSet.contains($0) }
        var order = old.filter { newSet.contains($0) }
        let inserted = IndexSet(new.indices.filter { !oldSet.contains(new[$0]) })
        let reordered = order != keptNew
        if !removed.isEmpty || !inserted.isEmpty || reordered {
            table.beginUpdates()
            if !removed.isEmpty { table.removeRows(at: removed, withAnimation: [.effectFade, .slideUp]) }
            for (target, id) in keptNew.enumerated() where order[target] != id {
                guard let from = order.firstIndex(of: id) else { continue }
                table.moveRow(at: from, to: target)
                order.remove(at: from); order.insert(id, at: target)
            }
            if !inserted.isEmpty { table.insertRows(at: inserted, withAnimation: [.effectFade, .slideDown]) }
            table.endUpdates()
        }
        let kept = IndexSet(new.indices.filter { oldSet.contains(new[$0]) })
        if !kept.isEmpty {
            table.reloadData(forRowIndexes: kept, columnIndexes: IndexSet(integersIn: 0..<max(table.numberOfColumns, 1)))
        }
    }
}

/// Row view with a subtle, non-accent selection fill.
final class ListTableRowView: NSTableRowView {
    override var isEmphasized: Bool { get { false } set {} }
    override func drawSelection(in dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(DS.isDark(self) ? 0.07 : 0.05).setFill()
        bounds.fill()
    }
}
