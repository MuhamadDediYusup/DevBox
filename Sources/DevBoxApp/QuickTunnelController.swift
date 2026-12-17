import AppKit
import DevBoxCore

private final class TunnelProbeDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// One temporary public tunnel owned by the application process.
final class QuickTunnelController {
    static let shared = QuickTunnelController()
    static let didChange = Notification.Name("DevBoxQuickTunnelDidChange")
    private var process: Process?
    private var stopping = false
    private var stopDeadline: DispatchWorkItem?
    private var onStopped: ((Bool) -> Void)?
    private var readinessTask: URLSessionDataTask?
    private var readinessRetry: DispatchWorkItem?
    private var pendingURL: String?
    private let binaryCandidates: [String]
    private let probeConfiguration: URLSessionConfiguration
    private let readinessTimeout: TimeInterval
    private let readinessInterval: TimeInterval
    private lazy var probeSession: URLSession = {
        let configuration = probeConfiguration
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: TunnelProbeDelegate(), delegateQueue: nil)
    }()
    private(set) var siteName: String?
    private(set) var url: String?
    private(set) var status = "Stopped"
    var isRunning: Bool { process != nil }

    init(binaryCandidates: [String] = ["/opt/homebrew/bin/cloudflared", "/usr/local/bin/cloudflared"],
         probeConfiguration: URLSessionConfiguration = .ephemeral,
         readinessTimeout: TimeInterval = 120, readinessInterval: TimeInterval = 3) {
        self.binaryCandidates = binaryCandidates
        self.probeConfiguration = probeConfiguration
        self.readinessTimeout = readinessTimeout
        self.readinessInterval = readinessInterval
    }

    private func changed() { NotificationCenter.default.post(name: Self.didChange, object: self) }

    func start(site: Site, settings: WebSettings) {
        start(target: QuickTunnel.Target(site: site), settings: settings)
    }

    func start(target: QuickTunnel.Target, settings: WebSettings) {
        guard process == nil, !ServiceOperations.isClosing else { return }
        guard let binary = binaryCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            status = "cloudflared not found. Install with: brew install cloudflared"
            changed()
            return
        }
        let child = Process()
        let pipe = Pipe()
        child.executableURL = URL(fileURLWithPath: binary)
        child.arguments = QuickTunnel.arguments(target: target, settings: settings)
        child.standardOutput = pipe
        child.standardError = pipe
        siteName = target.name
        url = nil
        status = "Connecting to Cloudflare…"
        stopping = false
        process = child
        let outputLock = NSLock()
        var output = ""
        var postURLOutput = ""
        var foundURL = false
        var lastWarning: String?
        func append(_ data: Data, to text: inout String) {
            guard !data.isEmpty else { return }
            text = String((text + String(decoding: data, as: UTF8.self)).suffix(65536))
        }
        pipe.fileHandleForReading.readabilityHandler = { [weak self, weak child] handle in
            outputLock.lock()
            defer { outputLock.unlock() }
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            append(data, to: &output)
            var newURL: String?
            var warning: String?
            if !foundURL, let url = QuickTunnel.publicURL(in: output) {
                foundURL = true
                postURLOutput = ""
                newURL = url
            } else if foundURL {
                append(data, to: &postURLOutput)
                warning = QuickTunnel.latestError(in: postURLOutput)
                if warning == lastWarning { warning = nil }
                else { lastWarning = warning }
            }
            guard newURL != nil || warning != nil else { return }
            DispatchQueue.main.async {
                guard let self, let child, self.process === child, !self.stopping else { return }
                if let newURL {
                    self.pendingURL = newURL
                    self.status = "Waiting for Cloudflare DNS and connection…"
                    self.checkReadiness(newURL, target: target.name, child: child,
                                        deadline: Date().addingTimeInterval(self.readinessTimeout))
                } else if let warning, self.url != nil {
                    self.status = "Tunnel warning: \(warning)"
                }
                self.changed()
            }
        }
        child.terminationHandler = { [weak self, weak child] finished in
            outputLock.lock()
            pipe.fileHandleForReading.readabilityHandler = nil
            append(pipe.fileHandleForReading.availableData, to: &output)
            let finalOutput = output
            outputLock.unlock()
            DispatchQueue.main.async {
                guard let self, let child, self.process === child else { return }
                let stopped = self.stopping
                self.stopDeadline?.cancel()
                self.stopDeadline = nil
                self.cancelReadiness()
                let onStopped = self.onStopped
                self.onStopped = nil
                self.process = nil
                self.url = nil
                self.siteName = nil
                self.status = stopped ? "Stopped" :
                    QuickTunnel.failureSummary(exitCode: finished.terminationStatus, output: finalOutput)
                self.changed()
                onStopped?(true)
            }
        }
        do { try child.run(); changed() }
        catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            process = nil
            siteName = nil
            status = "Could not start cloudflared: \(error.localizedDescription)"
            changed()
        }
    }

    private func cancelReadiness() {
        pendingURL = nil
        readinessTask?.cancel()
        readinessTask = nil
        readinessRetry?.cancel()
        readinessRetry = nil
    }

    private func checkReadiness(_ candidate: String, target: String, child: Process, deadline: Date) {
        guard process === child, !stopping, pendingURL == candidate,
              let url = URL(string: candidate) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 5
        let task = probeSession.dataTask(with: request) { [weak self, weak child] _, response, _ in
            DispatchQueue.main.async {
                guard let self, let child, self.process === child, !self.stopping,
                      self.pendingURL == candidate else { return }
                self.readinessTask = nil
                if QuickTunnel.isPublicResponseReady(statusCode: (response as? HTTPURLResponse)?.statusCode) {
                    self.cancelReadiness()
                    self.url = candidate
                    self.status = "Public link for \(target)"
                } else if Date() >= deadline {
                    self.cancelReadiness()
                    self.url = candidate
                    self.status = "Cloudflare is not reachable yet. Check DNS and the site, or restart the tunnel."
                } else {
                    self.status = "Waiting for Cloudflare DNS and connection…"
                    let retry = DispatchWorkItem { [weak self, weak child] in
                        guard let self, let child else { return }
                        self.checkReadiness(candidate, target: target, child: child, deadline: deadline)
                    }
                    self.readinessRetry = retry
                    DispatchQueue.main.asyncAfter(deadline: .now() + self.readinessInterval, execute: retry)
                }
                self.changed()
            }
        }
        readinessTask = task
        task.resume()
    }

    func stop(onExit: ((Bool) -> Void)? = nil) {
        guard let process else { onExit?(true); return }
        if let onExit { onStopped = onExit }
        guard stopDeadline == nil else { return }
        stopping = true
        cancelReadiness()
        status = "Stopping…"
        changed()
        if process.isRunning { process.terminate() }
        let deadline = DispatchWorkItem { [weak self, weak process] in
            guard let self, let process, self.process === process else { return }
            self.stopDeadline = nil
            let onStopped = self.onStopped
            self.onStopped = nil
            let stopped = !process.isRunning
            if !stopped {
                self.status = "Tunnel did not exit. Try Stop again."
                self.changed()
            }
            onStopped?(stopped)
        }
        stopDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: deadline)
    }
}
