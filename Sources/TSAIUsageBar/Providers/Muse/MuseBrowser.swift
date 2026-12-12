import AppKit
import UsageCore
import WebKit

/// A separate browser profile for the personal Muse assistant. WebKit handles
/// authentication. The app never imports browser cookies or reads login fields.
@MainActor
final class MuseBrowser: NSObject, MuseReading, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate {
    typealias Reading = Result<ProviderSnapshot, ProviderError>

    private let profile: UUID
    private var view: WKWebView?
    private var window: NSWindow?
    private var renderHost: NSPanel?
    private var result: CheckedContinuation<Reading, Never>?
    private var timer: Task<Void, Never>?
    private var evaluating = false
    private var loginSince: Date?

    init(profile: UUID = UUID(uuidString: "95D92937-98AF-4134-A6DF-E068018E86C0")!) {
        self.profile = profile
    }

    func read(interactive: Bool) async -> Reading {
        guard result == nil, !Task.isCancelled else { return .failure(.failed(nil)) }
        // A new opt-in must never silently reuse an orphaned sign-in after
        // interrupted setup, a migration or a manual deletion of app files.
        if interactive {
            do { try await clear() } catch { return .failure(.failed(nil)) }
            guard !Task.isCancelled else { return .failure(.failed(nil)) }
        }
        return await withCheckedContinuation { continuation in
            result = continuation
            let config = WKWebViewConfiguration()
            config.websiteDataStore = WKWebsiteDataStore(forIdentifier: profile)
            config.mediaTypesRequiringUserActionForPlayback = .all
            // The signed-in site needs to finish rendering even during a short, windowless read.
            if !interactive { config.preferences.inactiveSchedulingPolicy = .none }
            let page = WKWebView(frame: NSRect(x: 0, y: 0, width: 1050, height: 740), configuration: config)
            page.navigationDelegate = self
            page.uiDelegate = self
            view = page
            if interactive { showLogin(page) } else { renderInBackground(page) }

            page.load(URLRequest(url: URL(string: "https://muse.ai/")!, cachePolicy: .reloadIgnoringLocalCacheData))
            let deadline = ContinuousClock.now.advanced(by: .seconds(interactive ? 600 : 35))
            timer = Task { [weak self, weak page] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self, let page, page === self.view else { return }
                    if ContinuousClock.now >= deadline {
                        self.finish(.failure(.timedOut))
                        return
                    }
                    self.inspect(page)
                }
            }
        }
    }

    /// A detached WebKit view leaves the signed-in site at its loading screen.
    /// Keep a desktop-sized layout attached only during a read. The transparent
    /// host neither draws the page nor receives input or takes keyboard focus.
    private func renderInBackground(_ page: WKWebView) {
        let host = NSPanel(contentRect: NSRect(x: 4, y: 4, width: 2, height: 2),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        host.ignoresMouseEvents = true
        host.hidesOnDeactivate = false
        host.hasShadow = false
        host.isOpaque = false
        host.backgroundColor = .clear
        host.level = .floating
        page.alphaValue = 0
        host.contentView?.addSubview(page)
        host.orderFrontRegardless()
        renderHost = host
    }

    private func showLogin(_ page: WKWebView) {
        let w = NSWindow(contentRect: page.frame, styleMask: [.titled, .closable, .resizable],
                         backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.contentView = page
        w.title = "TSAI UsageBar — muse.ai"
        if let screen = w.screen?.visibleFrame {
            w.setContentSize(NSSize(width: min(1050, screen.width - 40), height: min(740, screen.height - 64)))
        }
        w.center()
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        finish(.failure(.notSignedIn), closing: true)
    }

    func cancel() { finish(.failure(.failed(nil))) }

    private func finish(_ reading: Reading, closing: Bool = false) {
        guard let result else { return }
        self.result = nil
        timer?.cancel()
        timer = nil
        evaluating = false
        loginSince = nil
        view?.navigationDelegate = nil
        view?.uiDelegate = nil
        view?.stopLoading()
        view = nil
        renderHost?.close()
        renderHost = nil
        window?.delegate = nil
        window?.contentView = nil
        if !closing { window?.close() }
        window = nil
        result.resume(returning: reading)
    }

    func clear() async throws {
        cancel()
        // Initialize WebKit on the main thread before enumerating stores.
        // On a cold start, enumeration alone can dispatch to an uninitialized run loop.
        _ = WKWebsiteDataStore.nonPersistent()
        // WebKit cannot delete a profile while a view is still releasing it.
        for attempt in 0...3 {
            guard await WKWebsiteDataStore.allDataStoreIdentifiers.contains(profile) else { return }
            do {
                try await WKWebsiteDataStore.remove(forIdentifier: profile)
                return
            } catch {
                if attempt == 3 { throw error }
                try await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    /// Only the official app origin gets a settings reader. The other sites
    /// participate in Meta sign-in redirects, including a signed-out page load.
    static func permitted(_ url: URL?, settings: Bool = false) -> Bool {
        guard let url, url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return false }
        if host == "muse.ai" { return true }
        return !settings && ["auth.muse.ai", "www.muse.ai", "www.facebook.com", "accountscenter.facebook.com",
                              "www.instagram.com", "accountscenter.instagram.com", "www.meta.com", "auth.meta.com",
                              "accountscenter.meta.com", "accounts.meta.com", "meta.ai", "www.meta.ai"].contains(host)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard view === webView, !action.shouldPerformDownload else { return .cancel }
        if action.targetFrame?.isMainFrame == false { return .allow }
        guard Self.permitted(action.request.url) else { return .cancel }
        // Keep sign-in redirects in the same isolated profile and show the actual site.
        if action.targetFrame == nil {
            if window != nil, action.navigationType == .linkActivated { webView.load(action.request) }
            return .cancel
        }
        loginSince = nil
        return .allow
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard view === webView, let host = webView.url?.host else { return }
        window?.title = "TSAI UsageBar — " + host
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        webViewDidFail(webView, error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        webViewDidFail(webView, error)
    }

    private func webViewDidFail(_ page: WKWebView, _ error: Error) {
        guard page === view, (error as? URLError)?.code != .cancelled else { return }
        finish(.failure(.failed(nil)))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if view === webView { finish(.failure(.failed(nil))) }
    }

    private func inspect(_ page: WKWebView) {
        guard !evaluating, !page.isLoading else { return }
        if page.url?.host == "auth.muse.ai" {
            sawLogin()
            return
        }
        guard Self.permitted(page.url, settings: true) else { return }
        evaluating = true
        page.evaluateJavaScript(MusePage.script, in: nil, in: .defaultClient) { [weak self, weak page] response in
            guard let self, let page, page === self.view else { return }
            self.evaluating = false
            guard !page.isLoading, Self.permitted(page.url, settings: true),
                  case .success(let object) = response, let fields = object as? [String: Any] else { return }
            if fields["state"] as? String == "login" {
                self.sawLogin()
            } else {
                self.loginSince = nil
                if let snapshot = Self.snapshot(fields) { self.finish(.success(snapshot)) }
            }
        }
    }

    /// Ignore transient signed-out UI while the site restores its session.
    private func sawLogin() {
        guard window == nil else { return }
        if let loginSince {
            if Date().timeIntervalSince(loginSince) >= 5 { finish(.failure(.notSignedIn)) }
        } else {
            loginSince = Date()
        }
    }

    /// Accept only the small, typed set of display fields we can store.
    static func snapshot(_ fields: [String: Any], now: Date = Date()) -> ProviderSnapshot? {
        guard fields["state"] as? String == "usage", let plan = fields["plan"] as? String,
              ["Free", "Power", "Maximum"].contains(plan),
              let value = fields["usedPercent"] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              (0...100).contains(value.doubleValue) else { return nil }
        var reset: Date?
        if let seconds = fields["resetsAt"] as? Double {
            guard seconds.isFinite, seconds > now.timeIntervalSince1970,
                  seconds - now.timeIntervalSince1970 <= 8 * 86400 else { return nil }
            reset = Date(timeIntervalSince1970: seconds)
        }
        let weekly = UsageWindow(usedPercent: value.doubleValue, resetsAt: reset)
        var snapshot = ProviderSnapshot(windows: [.sevenDay: weekly], fetchedAt: now)
        snapshot.plan = plan
        if let label = fields["resetLabel"] as? String, label.utf8.count <= 16,
           label.wholeMatch(of: #/(?:[A-Z][a-z]{2} [0-9]{1,2}|[0-9]{1,2}月[0-9]{1,2}日)/#) != nil {
            snapshot.museResetLabel = label
        }
        if let tokens = fields["additionalTokens"] as? String, tokens.utf8.count <= 28,
           tokens.wholeMatch(of: #/[0-9][0-9,]*(?:\.[0-9]+)?[KMBTkmbt万億兆]?/#) != nil {
            snapshot.museAdditionalTokens = tokens
        }
        return snapshot
    }
}
