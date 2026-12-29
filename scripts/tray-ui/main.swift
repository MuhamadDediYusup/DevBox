import AppKit
@testable import DevBoxCore

extension Bundle {
    static var module: Bundle {
        guard let path = ProcessInfo.processInfo.environment["DEVBOX_TRAY_TEST_BUNDLE"],
              let bundle = Bundle(path: path) else {
            fatalError("Missing tray UI test resource bundle")
        }
        return bundle
    }
}

// The UI is compiled with these in-memory collaborators so tests never start,
// stop, scan, or open the user's services.
enum PendingOp: String {
    case starting, stopping, restarting, updating, deleting
    var label: String { rawValue.capitalized }
}

final class MainWindowController {
    static let shared = MainWindowController()
    private(set) var sitesRequested = false
    private(set) var servicesRequested = false
    func showDatabasesPage(_ sender: Any?) {}
    func showSitesPage(_ sender: Any?) { sitesRequested = true }
    func showPublicTunnel() { sitesRequested = true }
    func showServicesPage(_ sender: Any?) { servicesRequested = true }
}

final class DevBoxApp {
    static let shared = DevBoxApp()
    var inventory: [ManagedDB] = []
    var pendingOps: [String: PendingOp] = [:]
    var lastOperation: (PendingOp, String)?
    func perform(_ operation: PendingOp, for db: ManagedDB) { lastOperation = (operation, db.id) }
    func togglePopover(openWindow: Bool = false) {}
    private(set) var preferencesRequested = false
    func openPreferences() { preferencesRequested = true }
}

final class WebStateMonitor {
    struct Snapshot: Equatable {
        let settings: WebSettings
        let status: WebServerStatus
        let sites: [Site]
        var localServices: [LocalServices.Status] = []
    }
    static let shared = WebStateMonitor()
    var current: Snapshot?
    var refreshCount = 0
    func refresh(force: Bool = false) { refreshCount += 1 }
}

enum WebUIAction {
    static var openedURL: String?
    static var pendingCompletion: ((OperationResult) -> Void)?
    static func run(_ work: @escaping () -> OperationResult, onFinish: @escaping (OperationResult) -> Void) {
        pendingCompletion = onFinish
    }
    static func alert(_ title: String, _ message: String) {}
    static func open(_ url: String) { openedURL = url }
    static func openSite(_ site: Site, settings: WebSettings) {
        open(LaravelEnvironment.siteURL(site: site, settings: settings))
    }
}

func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
    var result: [T] = []
    if let matchingView = view as? T { result.append(matchingView) }
    for child in view.subviews { result += descendants(type, in: child) }
    return result
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

func labels(in view: NSView) -> [String] {
    descendants(NSTextField.self, in: view).filter { !$0.isEditable }.map(\.stringValue)
}

func traySVGNames(in view: NSView) -> Set<String> {
    Set(descendants(NSImageView.self, in: view).compactMap { imageView in
        let identifier = imageView.accessibilityIdentifier()
        guard identifier.hasPrefix("tray-svg-") else { return nil }
        return String(identifier.dropFirst("tray-svg-".count))
    })
}

func button(_ accessibility: String, in view: NSView) -> NSControl {
    guard let button = descendants(NSControl.self, in: view).first(where: { $0.accessibilityLabel() == accessibility }) else {
        fputs("FAIL: missing button: \(accessibility)\n", stderr)
        exit(1)
    }
    return button
}

func saveSnapshot(_ name: String, view: NSView) throws {
    guard let directory = ProcessInfo.processInfo.environment["DEVBOX_TRAY_SNAPSHOT_DIR"] else { return }
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
    view.cacheDisplay(in: view.bounds, to: bitmap)
    // Behind-window materials have nothing behind them offscreen; composite on a
    // typical desktop backdrop so the snapshot matches what users see.
    let dark = view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    let size = NSSize(width: bitmap.pixelsWide, height: bitmap.pixelsHigh)
    let image = NSImage(size: size)
    image.lockFocus()
    (dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.96, alpha: 1)).setFill()
    NSRect(origin: .zero, size: size).fill()
    bitmap.draw(in: NSRect(origin: .zero, size: size))
    image.unlockFocus()
    guard let tiff = image.tiffRepresentation, let composed = NSBitmapImageRep(data: tiff),
          let data = composed.representation(using: .png, properties: [:]) else { return }
    try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"))
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let temporaryRoot = URL(fileURLWithPath: ProcessInfo.processInfo.environment["DEVBOX_TRAY_TEST_ROOT"]!)
let bin = temporaryRoot.appendingPathComponent("bin")
try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
for binary in ["mysqld", "postgres", "redis-server"] {
    FileManager.default.createFile(atPath: bin.appendingPathComponent(binary).path, contents: Data())
}
let dbs: [(String, EngineKind, Int, Bool)] = [
    ("dbngin-pg17", .postgresql, 5432, false),
    ("dbngin-mysql95", .mysql, 3307, false),
    ("dbngin-mysql82", .mysql, 3306, true),
    ("redis-local", .redis, 6379, false),
]
DevBoxApp.shared.inventory = dbs.map { name, kind, port, running in
    ManagedDB(id: name, name: name, kind: kind, version: "1", port: port, source: .devbox,
              binDir: bin, dataDir: temporaryRoot, serviceName: nil, running: running)
}
let siteNames = ["Bangkom", "birthday26", "bookmark"] + (4...19).map { "project\($0)" }
let sites = siteNames.enumerated().map { index, name in
    Site(name: name, path: "/preview/\(name)", docroot: "/preview/\(name)",
         framework: .laravel, phpVersion: "8.4", secured: index == 0, tld: "test")
}
let status = WebServerStatus(nginxRunning: true, dnsmasqRunning: true, phpRunning: [:],
                             daemonInstalled: true, tld: "test", httpPort: 80,
                             httpsPort: 443, siteCount: sites.count, resolverInstalled: true,
                             caSource: "", daemonProtocolVersion: 2)
WebStateMonitor.shared.current = .init(settings: WebSettings(), status: status, sites: sites)

let tray = TrayPopoverController()
let anchorWindow = NSWindow(contentRect: NSRect(x: 400, y: 650, width: 40, height: 24),
                            styleMask: [.borderless], backing: .buffered, defer: false)
let anchor = NSView(frame: NSRect(x: 0, y: 0, width: 40, height: 24))
anchorWindow.contentView = anchor
anchorWindow.appearance = NSAppearance(named: .darkAqua)
anchorWindow.makeKeyAndOrderFront(nil)
let popover = NSPopover()
popover.contentSize = NSSize(width: 360, height: 480)
popover.contentViewController = tray
popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
guard let window = tray.view.window else { fatalError("Popover did not open") }
window.appearance = NSAppearance(named: .darkAqua)
tray.view.layoutSubtreeIfNeeded()
RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
let root = tray.view
guard let scroll = descendants(NSScrollView.self, in: root).first,
      let list = scroll.documentView as? NSStackView else { fatalError("Missing tray list") }

let firstRow = list.arrangedSubviews[0]
let firstRowTop = root.convert(firstRow.bounds, from: firstRow).maxY
require(abs(scroll.frame.maxY - firstRowTop) < 1, "short overview starts at the top, without a large blank gap")
require(labels(in: root).contains("dbngin-mysql82"), "running database appears in overview")
require(!labels(in: root).contains("redis-local"), "overview limits database preview")
require(labels(in: root).contains("Bangkom") && labels(in: root).contains("birthday26"), "overview shows the first two sites")
require(!labels(in: root).contains("Web server"), "overview starts directly with workspace tabs")
require(labels(in: root).contains("3 of 6 running"), "summary counts databases, web and DNS")
require(list.frame.height <= scroll.contentView.bounds.height, "overview fits without scrolling")
require(root.frame.size == NSSize(width: 360, height: 480), "tray uses the fixed 360x480 canvas: \(root.frame.size)")
require(button("Databases", in: root).accessibilityLabel() == "Databases",
        "segment keeps a stable accessibility label")
require((button("Sites", in: root).accessibilityValue() as? String) != "Selected",
        "only the active segment reports itself as selected")
require(["logo", "mysql", "postgresql"].allSatisfy(traySVGNames(in: root).contains),
        "brand and database icons load from bundled SVGs")
func chromeFits() -> Bool {
    func check(_ view: NSView) -> Bool {
        if view.isHidden { return true }
        let frame = root.convert(view.bounds, from: view)
        guard frame.minX >= -0.5, frame.maxX <= root.bounds.maxX + 0.5 else { return false }
        return view.subviews.allSatisfy(check)
    }
    return check(root)
}
require(chromeFits(), "header, tabs and footer stay inside the tray canvas")
button("Settings", in: root).performClick(nil)
require(DevBoxApp.shared.preferencesRequested, "menu bar Settings routes through the app")
for name in ["Open DevBox", "View all databases", "View all sites"] {
    let control = button(name, in: root)
    require(control.frame.width >= control.intrinsicContentSize.width, "\(name) has enough room for its full title")
}
try saveSnapshot("overview-dark", view: root)
button("Open Public Tunnel", in: root).performClick(nil)
require(MainWindowController.shared.sitesRequested, "public tunnel navigates to Sites")

require(button("Stop dbngin-mysql82", in: root) is TrayToggle && button("Stop dbngin-mysql82", in: root).accessibilityRole() == .checkBox, "database toggles are accessible switches")
button("Stop dbngin-mysql82", in: root).performClick(nil)
require(DevBoxApp.shared.lastOperation?.0 == .stopping && DevBoxApp.shared.lastOperation?.1 == "dbngin-mysql82",
        "database action reaches the selected database")
button("Open Bangkom in browser", in: root).performClick(nil)
require(WebUIAction.openedURL == "https://Bangkom.test", "site action opens the correct URL")
WebStateMonitor.shared.current = .init(settings: WebSettings(httpPort: 8080, httpsPort: 8443), status: status, sites: sites)
tray.render()
button("Open Bangkom in browser", in: root).performClick(nil)
require(WebUIAction.openedURL == "https://Bangkom.test:8443" && labels(in: root).contains("birthday26.test:8080"),
        "custom ports are displayed and used for site actions")
WebStateMonitor.shared.current = .init(settings: WebSettings(), status: status, sites: sites)
button("Services", in: root).performClick(nil)
root.layoutSubtreeIfNeeded()
let tabs = descendants(PageTabBar.self, in: root).first!
let indicator = tabs.layer!.sublayers!.first { $0.cornerRadius == 1 }!
let servicesTab = button("Services", in: root)
require(abs(indicator.position.x - tabs.convert(servicesTab.bounds, from: servicesTab).midX) < 1,
        "the indicator moves to the selected tab")
require(DS.reduceMotion == (indicator.animation(forKey: "selection") == nil),
        "the indicator honors Reduce Motion")
require(labels(in: root).contains("Running · HTTP 80 · HTTPS 443"), "Services lists both ports")
require(labels(in: root).contains("Local DNS") && traySVGNames(in: root).contains("nginx"), "DNS and nginx are grouped")
try saveSnapshot("services-dark", view: root)
button("Open DevBox", in: root).performClick(nil)
require(MainWindowController.shared.servicesRequested, "footer opens the selected app page")
button("Stop web server", in: root).performClick(nil)
require(labels(in: root).contains(where: { $0.hasPrefix("Stopping…") }), "web action shows progress")
require(!button("Stop web server", in: root).isEnabled, "web action cannot be queued twice")
WebUIAction.pendingCompletion?(.success("Stopped"))
require(WebStateMonitor.shared.refreshCount > 0, "web action refreshes the status snapshot")

button("Overview", in: root).performClick(nil)
button("View all databases", in: root).performClick(nil)
require(!labels(in: root).contains("Web server"), "web controls only appear on Services")
require(dbs.allSatisfy { labels(in: root).contains($0.0) }, "database tab contains every database")
require(traySVGNames(in: root).contains("redis"), "Redis uses its bundled SVG logo")
DevBoxApp.shared.pendingOps["dbngin-pg17"] = .starting
tray.render()
require(labels(in: root).contains(where: { $0.contains("Starting") }), "pending database operation is visible")
require(!button("Start dbngin-pg17", in: root).isEnabled, "pending database cannot be started twice")
try saveSnapshot("databases-pending-dark", view: root)
DevBoxApp.shared.pendingOps = [:]
tray.render()
try saveSnapshot("databases-dark", view: root)

let longDBName = "database-with-an-especially-long-name-that-must-not-overlap-the-buttons"
let longDB = ManagedDB(id: "long-db", name: longDBName, kind: .postgresql, version: "1", port: 5433,
                       source: .devbox, binDir: bin, dataDir: temporaryRoot, serviceName: nil)
DevBoxApp.shared.inventory.append(longDB)
tray.render()
guard let longNameLabel = descendants(NSTextField.self, in: root).first(where: { $0.stringValue == longDBName }) else {
    fatalError("Missing long database name")
}
let longNameFrame = root.convert(longNameLabel.bounds, from: longNameLabel)
let copyButton = button("Copy connection string for \(longDBName)", in: root)
let copyFrame = root.convert(copyButton.bounds, from: copyButton)
require(longNameFrame.maxX <= copyFrame.minX - 2, "long database names do not overlap actions: name=\(longNameFrame), copy=\(copyFrame)")
scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, list.frame.height - scroll.contentView.bounds.height)))
scroll.reflectScrolledClipView(scroll.contentView)
try saveSnapshot("long-name-dark", view: root)
DevBoxApp.shared.inventory.removeLast()

button("Sites", in: root).performClick(nil)
root.layoutSubtreeIfNeeded()
require(list.arrangedSubviews.count == 20, "all 19 sites are present")
require(list.frame.height > scroll.contentView.bounds.height, "long site list is scrollable")
require(root.frame.height == 480, "tray height never changes")
scroll.contentView.scroll(to: NSPoint(x: 0, y: list.frame.height - scroll.contentView.bounds.height))
scroll.reflectScrolledClipView(scroll.contentView)
let lastRow = list.arrangedSubviews.last!
let lastRowFrame = scroll.contentView.convert(lastRow.bounds, from: lastRow)
require(scroll.contentView.bounds.intersects(lastRowFrame), "last site can be reached by scrolling")
let scrolledPosition = scroll.contentView.bounds.origin.y
tray.render()
require(abs(scroll.contentView.bounds.origin.y - scrolledPosition) < 1, "state refresh preserves scroll position")
tray.discardRows()
require(list.arrangedSubviews.isEmpty, "closed popover releases every rendered row")
tray.render()
require(list.arrangedSubviews.count == 20, "reopened popover rebuilds the selected tab")
require(abs(scroll.contentView.bounds.origin.y - scrolledPosition) < 1, "reopened popover restores scroll position")

guard let search = descendants(NSTextField.self, in: root).first(where: { $0.accessibilityLabel() == "Search sites" }) else { fatalError("Missing site search") }
search.stringValue = "project19"
tray.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
require(labels(in: root).contains("project19") && !labels(in: root).contains("Bangkom"), "site search filters names")
require(scroll.contentView.bounds.origin.y == 0, "search resets the scroll position")
search.stringValue = "BANGKOM.TEST"
tray.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
require(labels(in: root).contains("Bangkom"), "site search matches domains without case sensitivity")
search.stringValue = "no-such-site"
tray.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
require(labels(in: root).contains("No matching sites"), "search has a useful empty state")
search.stringValue = ""
tray.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
let searchWell = search.superview
require(searchWell?.isHidden == false, "sites tab keeps the search field visible")
require(search.frame.height > 0 && search.frame.width > 200, "search field is comfortably sized")
try saveSnapshot("sites-dark", view: root)

window.appearance = NSAppearance(named: .aqua)
root.layoutSubtreeIfNeeded()
button("Overview", in: root).performClick(nil)
try saveSnapshot("overview-light", view: root)
button("Databases", in: root).performClick(nil)
root.layoutSubtreeIfNeeded()
try saveSnapshot("databases-light", view: root)
button("Sites", in: root).performClick(nil)
root.layoutSubtreeIfNeeded()
try saveSnapshot("sites-light", view: root)
button("Overview", in: root).performClick(nil)
root.layoutSubtreeIfNeeded()
WebStateMonitor.shared.current = .init(settings: WebSettings(), status: status, sites: [])
DevBoxApp.shared.inventory = []
tray.render()
require(labels(in: root).contains("No databases yet") && labels(in: root).contains("No sites yet"),
        "empty workspace explains how to get started")
try saveSnapshot("empty-light", view: root)
require(labels(in: root).contains("All services running"), "summary counts web and DNS without databases")
button("Services", in: root).performClick(nil)
let stoppedStatus = WebServerStatus(nginxRunning: false, dnsmasqRunning: false, phpRunning: [:],
                                    daemonInstalled: true, tld: "test", httpPort: 80, httpsPort: 443,
                                    siteCount: 0, resolverInstalled: true, caSource: "", daemonProtocolVersion: 2)
WebStateMonitor.shared.current = .init(settings: WebSettings(), status: stoppedStatus, sites: [])
tray.render()
require(labels(in: root).contains("No services running"), "summary reports an idle workspace")
require(labels(in: root).contains(where: { $0.hasPrefix("Stopped") }), "web status shows the stopped state")
WebStateMonitor.shared.current = nil
tray.render()
require(labels(in: root).contains("Checking your workspace…"), "loading state is visible")
require(WebStateMonitor.shared.refreshCount > 0, "loading requests a background refresh")

popover.performClose(nil)
let dashboardTabs = PageTabBar(titles: ["Databases", "Sites", "Services", "Settings"],
                               style: .dashboard, target: tray, action: NSSelectorFromString("tabClicked:"))
anchorWindow.setContentSize(NSSize(width: 340, height: 34))
anchorWindow.contentView = dashboardTabs
dashboardTabs.select(0)
dashboardTabs.layoutSubtreeIfNeeded()
dashboardTabs.select(2)
dashboardTabs.layoutSubtreeIfNeeded()
let selected = button("Services", in: dashboardTabs)
let highlight = dashboardTabs.layer!.sublayers!.first { $0.animation(forKey: "selection") != nil || $0.cornerRadius == 7 }!
require(highlight.frame == dashboardTabs.convert(selected.bounds, from: selected), "dashboard highlight follows selection")
require(DS.reduceMotion == (highlight.animation(forKey: "selection") == nil), "dashboard honors Reduce Motion")
try saveSnapshot("dashboard-tabs", view: anchorWindow.contentView!.superview!)
anchorWindow.orderOut(nil)
print("Tray UI checks passed: layout, actions, scrolling, search, pending, empty and loading states.")
