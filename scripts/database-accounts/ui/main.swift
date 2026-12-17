import AppKit
import DevBoxCore

extension Bundle {
    static var module: Bundle {
        Bundle(path: ProcessInfo.processInfo.environment["DEVBOX_TEST_BUNDLE"]!)!
    }
}

func property<T>(_ name: String, of object: Any) -> T {
    guard let value = Mirror(reflecting: object).children.first(where: { $0.label == name })?.value as? T else {
        fatalError("Missing UI property \(name)")
    }
    return value
}

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
    print("PASS: \(message)")
}

func waitUntil(_ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline {
        if condition() { return true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    return condition()
}

func database(_ kind: EngineKind, _ source: ExternalSource = .devbox) -> ManagedDB {
    ManagedDB(id: "fixture-\(source.rawValue)", name: "Fixture", kind: kind, version: "test",
              port: 5432, source: source, binDir: nil, dataDir: URL(fileURLWithPath: "/tmp/fixture"),
              serviceName: nil, running: true)
}

final class State {
    let lock = NSLock()
    let gate = DispatchSemaphore(value: 0)
    var calls = 0
    var blocked = true
    var result = OperationResult.failure("Fixture administrator rejected")
    var lastAction: DatabaseAccountAction?
    var receivedExpectedInput = false
    func apply(_ request: DatabaseAccountRequest, _ db: ManagedDB) -> OperationResult {
        lock.lock()
        calls += 1
        lastAction = request.action
        receivedExpectedInput = request.username == "fixture_user" && request.password == "fixture-new"
            && request.administratorPassword == "fixture-admin"
        let shouldBlock = blocked
        let outcome = result
        lock.unlock()
        if shouldBlock { _ = gate.wait(timeout: .now() + 5) }
        return outcome
    }
    func snapshot() -> (Int, DatabaseAccountAction?, Bool) {
        lock.lock(); defer { lock.unlock() }
        return (calls, lastAction, receivedExpectedInput)
    }
    func succeed() {
        lock.lock()
        blocked = false
        result = .success("Account updated. PostgreSQL authentication depends on pg_hba.conf.")
        lock.unlock()
    }
}

_ = NSApplication.shared
NSApp.setActivationPolicy(.accessory)
let state = State()
var confirm = false
let sheet = DatabaseAccountSheet(database: database(.postgresql),
                                 apply: state.apply, confirmChange: { confirm })
let window = sheet.window!
window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
window.orderFront(nil)
let action: NSPopUpButton = property("actionPopup", of: sheet)
let admin: NSTextField = property("adminField", of: sheet)
let adminPassword: NSSecureTextField = property("adminPassword", of: sheet)
let username: NSTextField = property("usernameField", of: sheet)
let password: NSSecureTextField = property("passwordField", of: sheet)
let confirmation: NSSecureTextField = property("confirmField", of: sheet)
let maintenance: NSTextField = property("maintenanceField", of: sheet)
let status: NSTextField = property("statusField", of: sheet)
let save: NSButton = property("saveButton", of: sheet)
let cancel: NSButton = property("cancelButton", of: sheet)
expect(maintenance.stringValue == "postgres" && window.initialFirstResponder === admin,
       "PostgreSQL form provides administrator and maintenance defaults")
// AppKit promotes the Return equivalent into the window's default button
// cell when the sheet is ordered front and clears the raw string.
expect(window.defaultButtonCell === save.cell && cancel.keyEquivalent == "\u{1b}",
       "Account form supports Return and Escape")
expect(adminPassword.cell is NSSecureTextFieldCell && password.cell is NSSecureTextFieldCell
       && confirmation.cell is NSSecureTextFieldCell, "All password fields are masked")

admin.stringValue = "fixture_admin"
adminPassword.stringValue = "fixture-admin"
username.stringValue = "fixture_user"
password.stringValue = "fixture-new"
confirmation.stringValue = "different"
save.performClick(nil)
expect(status.stringValue.contains("do not match") && state.snapshot().0 == 0,
       "Mismatched passwords are rejected without changing a database")
expect(password.stringValue == "fixture-new" && confirmation.stringValue == "different",
       "Validation keeps the entered values")

confirmation.stringValue = "fixture-new"
action.selectItem(at: 1)
save.performClick(nil)
expect(state.snapshot().0 == 0, "Canceling the password confirmation makes no change")

confirm = true
save.performClick(nil)
expect(waitUntil { state.snapshot().0 == 1 }, "Account action starts on the background queue")
expect(!save.isEnabled && !cancel.isEnabled && !sheet.windowShouldClose(window),
       "Pending changes cannot be submitted twice or closed")
state.gate.signal()
expect(waitUntil { status.stringValue.contains("rejected") }, "Database errors appear in the form")
expect(password.stringValue == "fixture-new" && adminPassword.stringValue == "fixture-admin",
       "A failed change retains input for correction")

state.succeed()
save.performClick(nil)
expect(waitUntil { state.snapshot().0 == 2 && status.stringValue.contains("Account updated") },
       "A successful change appears in the form")
expect(state.snapshot().1 == .changePassword && state.snapshot().2,
       "The selected action and exact input reach the account manager")
expect(adminPassword.stringValue.isEmpty && password.stringValue.isEmpty && confirmation.stringValue.isEmpty,
       "Successful changes clear password fields")
window.contentView?.layoutSubtreeIfNeeded()
let statusRect = window.contentView!.convert(status.bounds, from: status)
let saveRect = window.contentView!.convert(save.bounds, from: save)
expect(!statusRect.intersects(saveRect) && window.contentView!.bounds.contains(saveRect),
       "Long status messages fit above the action buttons")
cancel.performClick(nil)

let databases = DatabasesViewController()
let parent = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 800, height: 600),
                      styleMask: [.titled], backing: .buffered, defer: false)
parent.contentView = databases.view
parent.orderFront(nil)
let table: DatabaseTableView = property("tableView", of: databases)
for source in [ExternalSource.devbox, .brew, .dbngin] {
    databases.updateInventory([database(.postgresql, source)])
    let menu = table.menuProvider?(0)
    expect(menu?.items.contains(where: { $0.title == "Manage Username & Password…" }) == true,
           "\(source.rawValue) database exposes account management")
}
databases.updateInventory([database(.redis)])
expect(table.menuProvider?(0)?.items.contains(where: { $0.title == "Manage Username & Password…" }) == false,
       "Redis does not expose SQL account management")
databases.updateInventory([database(.mysql, .brew)])
let menu = table.menuProvider!(0)!
let manage = menu.items.first { $0.title == "Manage Username & Password…" }!
expect(NSApp.sendAction(manage.action!, to: manage.target, from: manage),
       "Account management opens from the real database menu")
expect(waitUntil { parent.attachedSheet != nil }, "Account form is presented as a sheet")
let opened: DatabaseAccountSheet = property("accountSheet", of: databases)
let host: NSTextField = property("hostField", of: opened)
expect(host.stringValue == "localhost", "MySQL form defaults to a local account host")
let close: NSButton = property("cancelButton", of: opened)
close.performClick(nil)
expect(waitUntil { parent.attachedSheet == nil }, "Cancel closes the account sheet")
parent.orderOut(nil)
