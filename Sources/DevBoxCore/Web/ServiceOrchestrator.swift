import Foundation

// MARK: - Whole-machine service orchestration
//
// One entry point for "start everything" / "stop everything", shared by the
// CLI (`devboxctl service start-all`) and the app's UI buttons. The web stack
// is handled first; then every discovered database — DevBox-native, DBngin and
// Homebrew — is toggled to match.

public enum ServiceOrchestrator {
    public static func startDefaults(_ preferences: ServicePreferences) -> OperationResult {
        guard preferences.startOnOpen else { return .success("Automatic service startup is disabled") }
        var notes: [String] = []
        var ok = true
        if preferences.nginx || preferences.dns || !preferences.phpVersions.isEmpty {
            let web = WebServer.startSelected(WebSettings.load(), nginx: preferences.nginx,
                                              dns: preferences.dns, phpVersions: preferences.phpVersions)
            notes.append(web.message)
            ok = web.ok
        }
        let databases = DBInventory.all(forceFresh: true)
        for id in preferences.databaseIDs.sorted() {
            guard let db = databases.first(where: { $0.id == id }) else {
                notes.append("Selected database \(id) is no longer available")
                ok = false
                continue
            }
            let result = DBInventory.toggle(db, on: true)
            notes.append(result.message)
            ok = result.ok && ok
        }
        for service in LocalServices.added() where preferences.localServiceIDs.contains(service.id) {
            let result = LocalServices.start(service)
            notes.append(result.message)
            ok = result.ok && ok
        }
        return OperationResult(ok: ok, message: notes.isEmpty ? "No default services selected" : notes.joined(separator: "\n"))
    }

    public static func startAll(progress: (String) -> Void = { _ in }) -> OperationResult {
        let settings = WebSettings.load()
        progress("starting web stack")
        let web = WebServer.start(settings)

        var notes = [web.message]
        var ok = web.ok
        for db in DBInventory.all(forceFresh: true) where !db.isRunning {
            if !db.engineAvailable {
                notes.append("\(db.name): engine missing, skipped")
                continue
            }
            progress("starting \(db.name)")
            let result = DBInventory.toggle(db, on: true)
            notes.append(result.message)
            if !result.ok { ok = false }
        }
        if !DBInventory.all().contains(where: { !$0.isRunning }) {
            notes.append("all databases running")
        }
        for service in LocalServices.added() {
            progress("starting \(service.name)")
            let result = LocalServices.start(service)
            notes.append(result.message)
            ok = result.ok && ok
        }
        return OperationResult(ok: ok, message: notes.joined(separator: "\n"))
    }

    public static func stopAll(progress: (String) -> Void = { _ in }) -> OperationResult {
        let settings = WebSettings.load()
        progress("stopping Node projects")
        let node = NodeProjectRunner.shared.stopAll()
        progress("stopping web stack")
        let web = WebServer.stop(settings)
        var notes = [node.message, web.message].filter { !$0.isEmpty }
        var ok = node.ok && web.ok
        for db in DBInventory.all(forceFresh: true) where db.isRunning {
            progress("stopping \(db.name)")
            let result = DBInventory.toggle(db, on: false)
            notes.append(result.message)
            if !result.ok { ok = false }
        }
        for service in LocalServices.added() where LocalServices.isRunning(service) {
            progress("stopping \(service.name)")
            let result = LocalServices.stop(service)
            notes.append(result.message)
            ok = result.ok && ok
        }
        let remaining = DBInventory.all(forceFresh: true).filter(\.isRunning)
        if !remaining.isEmpty {
            ok = false
            notes.append("Still running: " + remaining.map(\.name).joined(separator: ", "))
        }
        return OperationResult(ok: ok, message: notes.joined(separator: "\n"))
    }
}
