import AppKit
@testable import DevBoxCore

// Renders the real AppKit window, pages and sheet with in-memory collaborators,
// then captures each window as PNG for the README. Nothing here reads the
// user's databases, sites or services: every source of state is faked below.

extension Bundle {
    static var module: Bundle {
        guard let path = ProcessInfo.processInfo.environment["DEVBOX_SCREENSHOT_BUNDLE"],
              let bundle = Bundle(path: path) else {
            fatalError("Missing screenshot resource bundle")
        }
        return bundle
    }
}

// MARK: - In-memory collaborators

extension Notification.Name {
    static let devboxStateDidChange = Notification.Name("devboxStateDidChange")
    static let devboxWebStateDidChange = Notification.Name("devboxWebStateDidChange")
}

enum PendingOp: String {
    case starting, stopping, restarting, updating, deleting

    var label: String {
        switch self {
        case .starting: return "Starting"
        case .stopping: return "Stopping"
        case .restarting: return "Restarting"
        case .updating: return "Updating"
        case .deleting: return "Deleting"
        }
    }
}

final class DevBoxApp {
    static let shared = DevBoxApp()
    var inventory: [ManagedDB] = []
    var pendingOps: [String: PendingOp] = [:]
    var scanning = false
    func reload(forceFresh: Bool = false, quiet: Bool = false) {}
    func startPolling() {}
    func perform(_ operation: PendingOp, for db: ManagedDB) {}
    func togglePopover(openWindow: Bool = false) {}
    func openPreferences() {}
    func openSetup() {}
}

final class WebStateMonitor {
    struct Snapshot: Equatable {
        var brewServices: [BrewService] = []
        var updates: [String: String] = [:]
        let settings: WebSettings
        let status: WebServerStatus
        let sites: [Site]
        let php: [PHPVersion]
        let nginxVersion: String
        let localServices: [LocalServices.Status]
    }

    static let shared = WebStateMonitor()
    var current: Snapshot?
    func refresh(force: Bool = false) {}
}

final class StartupSettingsController: NSViewController {
    override func loadView() { view = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 500)) }
    func refresh() {}
}

// MARK: - Helpers

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
    print("PASS: \(message)")
}

func property<T>(_ name: String, of object: Any) -> T {
    guard let value = Mirror(reflecting: object).children.first(where: { $0.label == name })?.value as? T else {
        fatalError("Missing UI property \(name)")
    }
    return value
}

func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
    var result: [T] = []
    if let match = view as? T { result.append(match) }
    for child in view.subviews { result += descendants(type, in: child) }
    return result
}

func labels(in view: NSView) -> [String] {
    descendants(NSTextField.self, in: view).filter { !$0.isEditable }.map(\.stringValue)
}

func pump(_ seconds: TimeInterval) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["DEVBOX_SCREENSHOT_DIR"]
    ?? "docs/screenshots", isDirectory: true)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

/// Share of sampled pixels taken by the single most common colour: a blank
/// window renders as one flat fill, so this catches empty captures.
func dominantShare(_ rep: NSBitmapImageRep) -> (colors: Int, share: Double) {
    var counts: [String: Int] = [:]
    var total = 0
    let step = 7
    var y = 0
    while y < rep.pixelsHigh {
        var x = 0
        while x < rep.pixelsWide {
            if let color = rep.colorAt(x: x, y: y) {
                let key = String(format: "%.2f-%.2f-%.2f",
                                 color.redComponent, color.greenComponent, color.blueComponent)
                counts[key, default: 0] += 1
                total += 1
            }
            x += step
        }
        y += step
    }
    let top = Double(counts.values.max() ?? 0)
    return (counts.count, top / Double(max(total, 1)))
}

@discardableResult
func capture(_ window: NSWindow, _ name: String, minimumColors: Int = 24) throws -> URL {
    window.displayIfNeeded()
    pump(0.45)
    guard let image = CGWindowListCreateImage(
        .null, .optionIncludingWindow, CGWindowID(window.windowNumber), [.bestResolution, .boundsIgnoreFraming]
    ) else {
        fatalError("Could not capture window for \(name)")
    }
    let rep = NSBitmapImageRep(cgImage: image)
    let stats = dominantShare(rep)
    expect(rep.pixelsWide > 400 && rep.pixelsHigh > 300,
           "\(name) captured at \(rep.pixelsWide)x\(rep.pixelsHigh)")
    expect(stats.colors > minimumColors && stats.share < 0.92,
           "\(name) renders content (colors: \(stats.colors), dominant: \(String(format: "%.2f", stats.share)))")
    guard let data = rep.representation(using: .png, properties: [:]) else {
        fatalError("PNG encoding failed for \(name)")
    }
    let url = output.appendingPathComponent("\(name).png")
    try data.write(to: url)
    return url
}

// MARK: - Fixtures

let app = NSApplication.shared
app.setActivationPolicy(.regular)

let bin = URL(fileURLWithPath: ProcessInfo.processInfo.environment["DEVBOX_SCREENSHOT_BIN"]!)
try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
for binary in ["mysqld", "mariadbd", "postgres", "redis-server"] {
    FileManager.default.createFile(atPath: bin.appendingPathComponent(binary).path, contents: Data())
}

func database(_ id: String, _ kind: EngineKind, _ version: String, _ port: Int,
              _ source: ExternalSource = .devbox, running: Bool) -> ManagedDB {
    ManagedDB(id: id, name: id, kind: kind, version: version, port: port, source: source,
              binDir: bin, dataDir: bin, serviceName: nil, running: running)
}

let inventory = [
    database("postgres-17", .postgresql, "17.2", 5432, running: true),
    database("mysql-8.4", .mysql, "8.4.1", 3306, running: true),
    database("redis-cache", .redis, "7.4.0", 6379, running: true),
    database("mariadb-11", .mariadb, "11.4.2", 3307, running: false),
    database("mysql-legacy", .mysql, "8.0.39", 3308, .dbngin, running: false),
    database("postgres-analytics", .postgresql, "16.4", 5433, .brew, running: true),
]
DevBoxApp.shared.inventory = inventory

let php = [
    PHPVersion(version: "8.4", cliPath: "/opt/devbox/php84/bin/php", fpmPath: "/opt/devbox/php84/sbin/php-fpm",
               iniPath: nil, source: .devbox),
    PHPVersion(version: "8.3", cliPath: "/opt/homebrew/opt/php@8.3/bin/php",
               fpmPath: "/opt/homebrew/opt/php@8.3/sbin/php-fpm", iniPath: nil, source: .brew),
    PHPVersion(version: "8.2", cliPath: "/opt/devbox/php82/bin/php", fpmPath: "/opt/devbox/php82/sbin/php-fpm",
               iniPath: nil, source: .herd),
]

func site(_ name: String, _ framework: SiteFramework, _ php: String, secured: Bool) -> Site {
    Site(name: name, path: "/Users/you/Dev/Sites/\(name)", docroot: "/Users/you/Dev/Sites/\(name)/public",
         framework: framework, phpVersion: php, secured: secured, tld: "test")
}

let sites = [
    site("acme-api", .laravel, "8.4", secured: true),
    site("acme-admin", .next, "8.4", secured: true),
    site("blog", .wordpress, "8.3", secured: true),
    site("docs", .statamic, "8.4", secured: true),
    site("marketing", .vite, "8.4", secured: false),
    site("billing", .symfony, "8.3", secured: false),
    site("legacy-portal", .plain, "8.2", secured: false),
    site("status", .staticSite, "8.4", secured: false),
]

let settings = WebSettings(tld: "test", httpPort: 80, httpsPort: 443,
                           paths: ["/Users/you/Dev/Sites"], defaultPHP: "8.4",
                           phpPins: ["blog": "8.3", "legacy-portal": "8.2"],
                           secured: ["acme-api", "acme-admin", "blog", "docs"])
let status = WebServerStatus(nginxRunning: true, dnsmasqRunning: true,
                             phpRunning: ["8.4": true, "8.3": true, "8.2": false],
                             daemonInstalled: true, tld: "test", httpPort: 80, httpsPort: 443,
                             siteCount: sites.count, resolverInstalled: true,
                             caSource: "DevBox Local CA", daemonProtocolVersion: 2)
WebStateMonitor.shared.current = .init(settings: settings, status: status, sites: sites,
                                       php: php, nginxVersion: "1.27.4",
                                       localServices: LocalServices.all.map { .init(service: $0, running: $0.id == "mailpit") })
WebStateMonitor.shared.current?.brewServices = [
    BrewService(formula: "cloudflared", running: true, startsAtLogin: true),
]
WebStateMonitor.shared.current?.updates = ["nginx": "1.31.11", "brew:cloudflared": "2026.12.2"]

// MARK: - Main window

app.appearance = NSAppearance(named: .darkAqua)
let controller = MainWindowController.shared
controller.showWindow(nil)
guard let window = controller.window else { fatalError("Main window did not open") }
window.setFrame(NSRect(x: 90, y: 120, width: 980, height: 680), display: true)
window.appearance = NSAppearance(named: .darkAqua)

// Collapsed is the default; a frame saved by an earlier run must not change the shot.
let split: MainSplitController = property("splitController", of: controller)
split.splitViewItems[0].isCollapsed = true
window.contentView?.layoutSubtreeIfNeeded()

let container: ContentContainerController = property("container", of: controller)

controller.showDatabasesPage(nil)
container.databases.updateInventory(inventory)
window.contentView?.layoutSubtreeIfNeeded()
expect(labels(in: container.databases.view).contains("postgres-17"),
       "database list renders the fixture inventory")
let databasesShot = try capture(window, "databases-dark")

controller.showSitesPage(nil)
window.contentView?.layoutSubtreeIfNeeded()
expect(labels(in: container.sites.view).contains("acme-api"), "sites list renders the fixture sites")
let sitesShot = try capture(window, "sites-dark")

controller.showServicesPage(nil)
container.services.reload()
window.contentView?.layoutSubtreeIfNeeded()
expect(labels(in: container.services.view).contains("Mailpit"), "added services are listed")
let servicesShot = try capture(window, "services-dark")

expect(labels(in: container.services.view).contains("cloudflared"), "other Homebrew services are listed")

func versions(_ list: [String], current: String?) -> [RuntimeTool.Version] {
    list.map { .init(id: $0, label: $0, path: "/tmp/\($0)", isDefault: $0 == current) }
}
RuntimesTabController.load = {
    [
        RuntimeTool(key: "php", name: "PHP", manager: .php, versions: versions(["8.4", "8.3", "8.2"], current: "8.4")),
        RuntimeTool(key: "composer", name: "Composer", manager: .composer, versions: [
            .init(id: "composer", label: "DevBox", path: "/tmp/composer", isDefault: true),
        ]),
        RuntimeTool(key: "bun", name: "Bun", manager: .mise, versions: versions(["1.3.9"], current: "1.3.9"), requested: "latest"),
        RuntimeTool(key: "node", name: "Node.js", manager: .mise,
                    versions: versions(["26.15.1", "24.24.0", "22.20.0"], current: "24.24.0"), requested: "24"),
        RuntimeTool(key: "python", name: "Python", manager: .mise, versions: versions(["3.12.12"], current: "3.12.12"),
                    requested: "3.12"),
        RuntimeTool(key: "openjdk@17", name: "Java (OpenJDK) 17", manager: .formula("openjdk@17"),
                    versions: versions(["17.0.16"], current: "17.0.16")),
        RuntimeTool(key: "mysql", name: "MySQL", manager: .engine(.mysql), versions: versions(["9.5.0", "8.4.2"], current: nil)),
    ]
}
RuntimesTabController.loadUpdates = { _ in ["mise:node": "24.25.0", "brew:openjdk@17": "17.0.17"] }
func updateButtons(in root: NSView) -> [NSButton] {
    descendants(NSButton.self, in: root).filter { $0.title == "Update" && !$0.isHidden }
}
expect(updateButtons(in: container.services.view).count == 2, "only services with a newer version offer an update")
controller.showRuntimesPage(nil)
pump(0.8)
window.contentView?.layoutSubtreeIfNeeded()
let runtimeRows = descendants(RuntimeRowView.self, in: container.runtimes.view)
expect(runtimeRows.count == 7, "every runtime has a row")
expect(labels(in: container.runtimes.view).contains("24.25.0 available · mise · also 26.15.1, 22.20.0"), "other installed versions are named")
expect(descendants(NSPopUpButton.self, in: container.runtimes.view)
    .contains { !$0.isHidden && $0.accessibilityLabel() == "Default Node.js version" && $0.titleOfSelectedItem == "24.24.0" },
       "the default version is selected")
expect(updateButtons(in: container.runtimes.view).count == 2, "only runtimes with a newer version offer an update")
let runtimesShot = try capture(window, "runtimes-dark")

RuntimeVersionSheet.loadVersions = { _ in
    .success([.init("27.1.0"), .init("26.15.1", note: "LTS Lithium"), .init("26.15.0", note: "LTS Lithium"),
              .init("24.24.0", note: "LTS Krypton"), .init("24.23.0", note: "LTS Krypton"), .init("22.20.0", note: "LTS Jod")])
}
let nodeRow = runtimeRows.first { labels(in: $0).contains("Node.js") }!
descendants(NSButton.self, in: nodeRow).first { $0.toolTip == "Install another version" }!.performClick(nil)
pump(0.8)
guard let picker = window.attachedSheet, let pickerView = picker.contentView else { fatalError("Version picker did not open") }
let pickerTable = descendants(NSTableView.self, in: pickerView)[0]
for _ in 0..<50 where pickerTable.selectedRow < 0 { pump(0.1) }
expect(pickerTable.numberOfRows == 6, "available versions are listed")
expect(pickerTable.selectedRow == 2,
       "the newest LTS that is not installed is preselected (row \(pickerTable.selectedRow) in \(labels(in: pickerView).first ?? "no title"))")
expect(pickerTable.enclosingScrollView!.frame.height > 200, "the version list is visible")
let pickerShot = try capture(picker, "runtime-versions-dark")
window.endSheet(picker)
pump(0.5)
descendants(NSButton.self, in: window.contentView!).first { $0.title == "Add Runtime" }?.performClick(nil)
pump(0.8)
guard let adder = window.attachedSheet, let adderView = adder.contentView else { fatalError("Add Runtime did not open") }
expect(descendants(NSPopUpButton.self, in: adderView).contains { !$0.isHidden && $0.itemTitles.contains("Python") },
       "a new runtime can be chosen")
if ProcessInfo.processInfo.environment["DEVBOX_SCREENSHOT_EXTRA"] != nil { _ = try capture(adder, "add-runtime-dark") }
window.endSheet(adder)
pump(0.5)
controller.showServicesPage(nil)

AddServiceSheet.loadState = {
    .init(installed: ["postgresql": ["17.2", "16.4"], "mysql": ["8.4.1"], "php": ["8.4", "8.3", "8.2"], "mailpit": []],
          homebrew: true)
}
controller.addService(nil)
pump(0.8)
guard let sheet = window.attachedSheet, let sheetView = sheet.contentView else { fatalError("Add Service did not open") }
let actions = descendants(NSButton.self, in: sheetView)
expect(actions.contains { $0.accessibilityLabel() == "Install Redis" && $0.isEnabled }, "a missing service can be installed")
expect(actions.contains { $0.accessibilityLabel() == "Add Another MySQL" && $0.isEnabled }, "a second database can be added")
expect(actions.contains { $0.accessibilityLabel() == "Installed Mailpit" && !$0.isEnabled }, "an added service is marked")
let addServiceShot = try capture(sheet, "add-service-dark")

print("Screenshots written to \(output.path)")
for url in [databasesShot, sitesShot, servicesShot, runtimesShot, pickerShot, addServiceShot] {
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int ?? 0
    print("  \(url.lastPathComponent)  \(size / 1024) KB")
}
