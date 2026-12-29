import AppKit
import DevBoxCore

extension Notification.Name {
    static let devboxWebStateDidChange = Notification.Name("devboxWebStateDidChange")
}

/// One background web probe feeds the tray, sidebar and service list. Views
/// render immutable results without waking PHP workers.
final class WebStateMonitor {
    struct Snapshot: Equatable {
        let settings: WebSettings
        let status: WebServerStatus
        let sites: [Site]
        let php: [PHPVersion]
        let nginxVersion: String
        let localServices: [LocalServices.Status]
        let brewServices: [BrewService]
        /// Newer versions by Services row, from the stored check.
        let updates: [String: String]
    }

    static let shared = WebStateMonitor()
    private let queue = DispatchQueue(label: "devbox.web-status", qos: .utility)
    private var inFlight = false
    private var forceAgain = false
    private(set) var current: Snapshot?
    private var lastSiteScan = Date.distantPast

    func refresh(force: Bool = false) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !ServiceOperations.isClosing else { return }
        if inFlight {
            forceAgain = forceAgain || force
            return
        }
        inFlight = true
        let previous = current
        let refreshSites = force || Date().timeIntervalSince(lastSiteScan) >= 15
        queue.async {
            // A forced refresh bypasses the nginx candidate cache.
            let maxAge: TimeInterval = force ? 0 : 60
            let settings = WebSettings.load()
            let php = PHPManager.installed()
            let scanSites = refreshSites || previous?.settings != settings
            let sites = scanSites ? SiteManager.all(settings) : (previous?.sites ?? [])
            let status = WebServer.status(settings, phpVersions: php, siteCount: sites.count, probePHP: false)
            let nginx = NginxManager.candidatesCached(maxAge: maxAge).first?.version ?? "-"
            // Not DevBox's own services, so they are checked as rarely as sites.
            let brew = scanSites ? BrewServices.statuses() : previous?.brewServices ?? []
            let local = LocalServices.statuses()
            let snapshot = Snapshot(settings: settings, status: status, sites: sites,
                                    php: php, nginxVersion: nginx,
                                    localServices: local, brewServices: brew,
                                    updates: UpdateChecker.updates(nginx: nginx, php: php, local: local, brew: brew))
            DispatchQueue.main.async {
                self.inFlight = false
                if scanSites { self.lastSiteScan = Date() }
                if self.current != snapshot {
                    self.current = snapshot
                    NotificationCenter.default.post(name: .devboxWebStateDidChange, object: nil)
                }
                if self.forceAgain {
                    self.forceAgain = false
                    self.refresh(force: true)
                }
            }
        }
    }
}
