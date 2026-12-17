import AppKit
import DevBoxCore

extension Bundle {
    static var module: Bundle {
        Bundle(path: ProcessInfo.processInfo.environment["DEVBOX_TEST_BUNDLE"]!)!
    }
}

final class MockTunnelProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var responses: [Int] = []
    private static var requests: [URLRequest] = []

    static func configure(_ codes: [Int]) {
        lock.lock()
        responses = codes
        requests = []
        lock.unlock()
    }

    static var capturedRequests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.requests.append(request)
        let code = Self.responses.count > 1 ? Self.responses.removeFirst() : (Self.responses.first ?? 530)
        Self.lock.unlock()
        let headers = code == 302 ? ["Location": "https://redirect.invalid/"] : nil
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1",
                                       headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
    print("PASS: \(message)")
}

func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
        _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }
    return condition()
}

let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["DEVBOX_TEST_ROOT"]!)
let fakeCloudflared = root.appendingPathComponent("cloudflared")
try! """
#!/bin/sh
printf '%s\\n' 'https://readiness-test.trycloudflare.com'
exec /bin/sleep 30
""".write(to: fakeCloudflared, atomically: true, encoding: .utf8)
try! FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCloudflared.path)

func controller(timeout: TimeInterval = 2, interval: TimeInterval = 0.3) -> QuickTunnelController {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [MockTunnelProtocol.self]
    return QuickTunnelController(binaryCandidates: [fakeCloudflared.path], probeConfiguration: configuration,
                                 readinessTimeout: timeout, readinessInterval: interval)
}

let settings = WebSettings(httpPort: 18080, httpsPort: 18443, dnsEnabled: false)
let site = Site(name: "fixture", path: "/tmp/fixture", docroot: "/tmp/fixture",
                framework: .staticSite, phpVersion: "", secured: false, tld: "test")

MockTunnelProtocol.configure([530, 200])
let ready = controller()
ready.start(site: site, settings: settings)
expect(waitUntil { MockTunnelProtocol.capturedRequests.count == 1 }, "probe starts after URL is issued")
expect(ready.url == nil && ready.status.contains("Waiting for Cloudflare"),
       "unready tunnel does not expose a copyable URL")
expect(waitUntil { ready.url != nil }, "tunnel URL appears after Cloudflare responds")
expect(ready.status == "Public link for fixture", "ready tunnel displays its selected site")
expect(MockTunnelProtocol.capturedRequests.allSatisfy {
    $0.httpMethod == "HEAD" && $0.httpBody == nil && $0.value(forHTTPHeaderField: "Cookie") == nil
}, "readiness uses unauthenticated HEAD requests")
ready.stop()
expect(waitUntil { !ready.isRunning }, "ready tunnel stops cleanly")

MockTunnelProtocol.configure([530])
let cancelled = controller(interval: 0.5)
cancelled.start(site: site, settings: settings)
expect(waitUntil { MockTunnelProtocol.capturedRequests.count == 1 }, "second tunnel starts probing")
cancelled.stop()
expect(waitUntil { !cancelled.isRunning }, "pending tunnel stops cleanly")
let countAfterStop = MockTunnelProtocol.capturedRequests.count
let pauseDeadline = Date().addingTimeInterval(0.7)
while Date() < pauseDeadline {
    _ = RunLoop.current.run(mode: .default, before: pauseDeadline)
}
expect(cancelled.url == nil && MockTunnelProtocol.capturedRequests.count == countAfterStop,
       "stopping cancels pending readiness retries")

MockTunnelProtocol.configure([530])
let timedOut = controller(timeout: 0.12, interval: 0.06)
timedOut.start(site: site, settings: settings)
expect(waitUntil { timedOut.url != nil }, "link remains available after the readiness deadline")
expect(timedOut.status.contains("not reachable yet"), "readiness deadline reports a useful warning")
timedOut.stop()
expect(waitUntil { !timedOut.isRunning }, "timed-out tunnel stops cleanly")

MockTunnelProtocol.configure([302])
let redirected = controller()
redirected.start(site: site, settings: settings)
expect(waitUntil { redirected.url != nil }, "a redirect still counts as a reachable tunnel")
expect(MockTunnelProtocol.capturedRequests.count == 1
       && MockTunnelProtocol.capturedRequests.first?.url?.host == "readiness-test.trycloudflare.com",
       "readiness never follows a project redirect")
redirected.stop()
expect(waitUntil { !redirected.isRunning }, "redirecting tunnel stops cleanly")

func property<T>(_ name: String, of object: Any) -> T {
    guard let value = Mirror(reflecting: object).children.first(where: { $0.label == name })?.value as? T else {
        fatalError("Missing UI property \(name)")
    }
    return value
}

_ = NSApplication.shared
MockTunnelProtocol.configure([530, 200])
let uiTunnel = controller(interval: 0.5)
let sites = SitesTabController(tunnelController: uiTunnel)
_ = sites.view
let popover: NSPopover = property("tunnelPopover", of: sites)
let statusField: NSTextField = property("tunnelStatus", of: sites)
let urlField: NSTextField = property("tunnelURL", of: sites)
let copyButton: NSButton = property("tunnelCopy", of: sites)
let panel = popover.contentViewController!.view
let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 320, height: 220),
                      styleMask: [.borderless], backing: .buffered, defer: false)
window.contentView = panel
window.orderFront(nil)

uiTunnel.start(site: site, settings: settings)
expect(waitUntil { MockTunnelProtocol.capturedRequests.count == 1 }, "Sites panel begins readiness checks")
expect(statusField.stringValue.contains("Waiting for Cloudflare") && urlField.isHidden && !copyButton.isEnabled,
       "Sites panel shows waiting state and disables Copy URL")
expect(waitUntil { uiTunnel.url != nil }, "Sites panel receives a reachable link")
panel.setFrameSize(panel.fittingSize)
panel.layoutSubtreeIfNeeded()
expect(statusField.stringValue == "Public link for fixture" && !urlField.isHidden && copyButton.isEnabled,
       "Sites panel shows the ready link and enables Copy URL")
expect(!urlField.frame.intersects(copyButton.frame) && statusField.frame.width >= 250,
       "Sites panel keeps its status and link controls readable")
uiTunnel.stop()
expect(waitUntil { !uiTunnel.isRunning }, "Sites panel tunnel stops cleanly")
expect(statusField.stringValue == "Stopped" && urlField.isHidden && !copyButton.isEnabled,
       "Sites panel clears the link after stopping")

MockTunnelProtocol.configure([530])
let warningTunnel = controller(timeout: 0.12, interval: 0.04)
let warningSites = SitesTabController(tunnelController: warningTunnel)
_ = warningSites.view
let warningPopover: NSPopover = property("tunnelPopover", of: warningSites)
let warningStatus: NSTextField = property("tunnelStatus", of: warningSites)
let warningURL: NSTextField = property("tunnelURL", of: warningSites)
let warningCopy: NSButton = property("tunnelCopy", of: warningSites)
let warningPanel = warningPopover.contentViewController!.view
window.contentView = warningPanel
warningTunnel.start(site: site, settings: settings)
expect(waitUntil { warningTunnel.url != nil }, "Sites panel receives the readiness deadline")
warningPanel.setFrameSize(warningPanel.fittingSize)
warningPanel.layoutSubtreeIfNeeded()
expect(warningStatus.stringValue.contains("not reachable yet") && warningCopy.isEnabled && !warningURL.isHidden,
       "Sites panel shows the deadline warning and permits copying")
expect(warningStatus.frame.height > statusField.font!.pointSize * 1.5 &&
       !warningStatus.frame.intersects(warningURL.frame),
       "Sites panel wraps its warning without overlapping the link")
warningTunnel.stop()
expect(waitUntil { !warningTunnel.isRunning }, "Warning panel tunnel stops cleanly")
window.orderOut(nil)
