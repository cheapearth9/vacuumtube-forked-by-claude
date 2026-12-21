import UIKit
import WebKit

/// Owns the web view that shows youtube.com/tv, and decides which screen it is on: an external display (HDMI or AirPlay) as
/// soon as there is one, otherwise the phone itself.
final class TVHost: NSObject {
    static let tvURL = URL(string: "https://www.youtube.com/tv")!

    let webView: WKWebView
    let config = Config()
    private(set) var externalWindow: UIWindow?

    /// called when the web view moves between the phone and an external display
    var onDisplayChange: (() -> Void)?
    /// where the web view sits when no external display is connected
    weak var phoneContainer: UIView?

    private let session: URLSession
    private let userAgent: String
    private let version: String
    private let bundleScript: String
    private var retryWork: DispatchWorkItem?
    private var injecting = false

    override init() {
        version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0"
        userAgent = UserAgent.build(appId: Bundle.main.bundleIdentifier ?? "io.github.cheapearth9.vacuumtube", version: version)

        if let url = Bundle.main.url(forResource: "vacuumtube", withExtension: "js"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            // the bundle goes inside a <script> tag, so it must not contain a closing tag
            bundleScript = text.replacingOccurrences(of: "</script", with: "<\\/script")
        } else {
            bundleScript = ""
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.httpShouldSetCookies = false // cookies are handed over by hand, to and from the web view's own store
        sessionConfig.httpCookieStorage = nil
        sessionConfig.timeoutIntervalForRequest = 20
        session = URLSession(configuration: sessionConfig)

        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.allowsAirPlayForMediaPlayback = false
        configuration.allowsPictureInPictureMediaPlayback = false

        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.customUserAgent = userAgent
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isUserInteractionEnabled = true // touch on the phone's own screen shows upstream's on-screen arrows / back / ok (touch-support.js)
        if #available(iOS 16.4, *) { webView.isInspectable = true }

        super.init()

        webView.navigationDelegate = self
        webView.uiDelegate = self
        configuration.userContentController.add(WeakScriptHandler(self), name: "vt")
    }

    func start() {
        // what ios offers for external displays, shown by the on-screen diagnostics when "Debug Info" is on
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(displayEvent(_:)), name: UIScene.willConnectNotification, object: nil)
        center.addObserver(self, selector: #selector(displayEvent(_:)), name: UIScene.didDisconnectNotification, object: nil)
        center.addObserver(self, selector: #selector(displayEvent(_:)), name: UIScreen.didConnectNotification, object: nil)
        center.addObserver(self, selector: #selector(displayEvent(_:)), name: UIScreen.didDisconnectNotification, object: nil)

        // Fallback for hosts that never call SceneDelegate for the monitor (for example when VacuumTube runs inside
        // LiveContainer, whose own Info.plist declares no external display scene). iOS still creates a UIWindowScene
        // for the monitor, so find it in connectedScenes, the way AirKit does.
        center.addObserver(self, selector: #selector(adoptExternalSceneSoon), name: UIScreen.didConnectNotification, object: nil)
        center.addObserver(self, selector: #selector(adoptExternalSceneSoon), name: UIScene.willConnectNotification, object: nil)
        center.addObserver(self, selector: #selector(adoptExternalSceneSoon), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(screenDidDisconnect(_:)), name: UIScreen.didDisconnectNotification, object: nil)
        loadTV()
    }

    /// waits a moment so the normal SceneDelegate path always goes first when it works
    @objc private func adoptExternalSceneSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.adoptExternalSceneIfNeeded() }
    }

    private func adoptExternalSceneIfNeeded() {
        guard externalScene == nil else { return }
        let main = UIScreen.main
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.screen !== main }) else { return }
        externalSceneConnected(scene)
    }

    @objc private func screenDidDisconnect(_ note: Notification) {
        guard let screen = note.object as? UIScreen, let scene = externalScene, scene.screen === screen else { return }
        externalSceneDisconnected(scene)
    }

    private var displayLog: [String] = []

    @objc private func displayEvent(_ note: Notification) {
        var detail = note.name.rawValue.replacingOccurrences(of: "Notification", with: "")
        if let scene = note.object as? UIScene { detail += " " + scene.session.role.rawValue }
        if let screen = note.object as? UIScreen { detail += " \(Int(screen.bounds.width))x\(Int(screen.bounds.height))" }
        report(detail)
    }

    /// writes a line about screens / scenes into the page's diagnostics (visible only with Debug Info on)
    func report(_ line: String) {
        let screens = UIScreen.screens.map { "\(Int($0.bounds.width))x\(Int($0.bounds.height))" + ($0.mirrored != nil ? " mirrored" : "") }
        let scenes = UIApplication.shared.connectedScenes.map { $0.session.role.rawValue.replacingOccurrences(of: "UIWindowSceneSessionRole", with: "") }
        let text = "display: \(line) | screens: \(screens.joined(separator: ", ")) | scenes: \(scenes.joined(separator: ", ")) | iOS \(UIDevice.current.systemVersion), \(UIDevice.current.model)"
        displayLog.append(text)
        webView.evaluateJavaScript("window.__vtDiag && window.__vtDiag(\(Self.literal(text)))", completionHandler: nil)
    }

    // MARK: external display

    /// the monitor's scene, kept while it is connected. Like AirBrowser, nothing is drawn on it until it is wanted.
    private var externalScene: UIWindowScene?

    func externalSceneConnected(_ scene: UIWindowScene) {
        externalScene = scene
        report("external scene connected")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.updatePresentation() }
    }

    func externalSceneDisconnected(_ scene: UIWindowScene) {
        if let current = externalScene, current !== scene { return } // a stale scene after a quick replug
        stopPresentation()
        externalScene = nil
        report("external scene disconnected")
    }

    /// shows the TV interface on the monitor when there is one and "AirPlay / HDMI Display" is on, otherwise on the phone
    func updatePresentation() {
        if config.airplayMode, externalScene != nil { startPresentation() } else { stopPresentation() }
    }

    private func startPresentation() {
        guard externalWindow == nil, let scene = externalScene else { return }

        scene.screen.overscanCompensation = .none // use every pixel of the monitor

        // iOS may pick a low resolution for the monitor (mirroring style): ask for the sharpest mode with the monitor's own shape
        if let best = Self.bestMode(for: scene.screen), scene.screen.currentMode != best { scene.screen.currentMode = best }

        let controller = UIViewController()
        controller.view.backgroundColor = .black

        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.isHidden = false // not makeKeyAndVisible: the phone keeps keyboard focus
        externalWindow = window

        place(webView, in: controller.view)
        webView.isUserInteractionEnabled = false // on the tv screen nobody can touch it; the phone becomes the remote
        nudgeLayout()
        onDisplayChange?()
    }

    private static func bestMode(for screen: UIScreen) -> UIScreenMode? {
        let modes = screen.availableModes
        guard !modes.isEmpty else { return nil }

        var candidates = modes
        if let preferred = screen.preferredMode, preferred.size.height > 0 {
            let shape = preferred.size.width / preferred.size.height
            let sameShape = modes.filter { $0.size.height > 0 && abs($0.size.width / $0.size.height - shape) < 0.02 }
            if !sameShape.isEmpty { candidates = sameShape }
        }

        let upTo4K = candidates.filter { $0.size.width <= 3840 }
        let pool = upTo4K.isEmpty ? candidates : upTo4K
        return pool.max { $0.size.width * $0.size.height < $1.size.width * $1.size.height }
    }

    private func stopPresentation() {
        guard let window = externalWindow else { return }

        window.isHidden = true
        window.rootViewController = nil
        externalWindow = nil
        externalScene?.screen.overscanCompensation = .scale

        if let container = phoneContainer { place(webView, in: container) }
        webView.isUserInteractionEnabled = true
        nudgeLayout()
        onDisplayChange?()
    }

    /// youtube TV only re-measures its layout when told the window changed size
    private func nudgeLayout() {
        for delay in [ 0.2, 0.8, 2.0 ] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.webView.evaluateJavaScript("window.dispatchEvent(new Event('resize'))", completionHandler: nil)
            }
        }
    }

    func showOnPhoneIfNeeded() {
        if externalWindow == nil, let container = phoneContainer, webView.superview !== container { place(webView, in: container) }
    }

    private func place(_ view: WKWebView, in container: UIView) {
        view.removeFromSuperview()
        view.frame = container.bounds
        view.autoresizingMask = [ .flexibleWidth, .flexibleHeight ]
        container.addSubview(view)
    }

    // MARK: keys

    /// hands a key press from the keyboard or the on-screen remote to the page
    func sendKey(down: Bool, key: String, code: String, keyCode: Int, ctrl: Bool = false, shift: Bool = false, alt: Bool = false) {
        let script = "window.__vtKey && window.__vtKey(\(down ? "'keydown'" : "'keyup'"), \(Self.literal(key)), \(Self.literal(code)), \(keyCode), \(ctrl), \(shift), \(alt), false)"
        webView.evaluateJavaScript(script, completionHandler: nil)
    }

    /// the player volume (volume.js); delta in percent
    func changeVolume(_ delta: Int) {
        webView.evaluateJavaScript("window.__vtVolumeStep && window.__vtVolumeStep(\(delta))", completionHandler: nil)
    }

    func setVolume(_ percent: Int) {
        webView.evaluateJavaScript("window.__vtVolumeSet && window.__vtVolumeSet(\(percent))", completionHandler: nil)
    }

    /// the player volume and whether Volume Boost is on, for the slider
    func readVolume(_ done: @escaping (Int, Bool) -> Void) {
        webView.evaluateJavaScript("window.__vtVolumeGet ? window.__vtVolumeGet() : null") { result, _ in
            guard let text = result as? String, let data = text.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let volume = json["volume"] as? Int else { return }
            done(volume, (json["boost"] as? Bool) ?? false)
        }
    }

    func toggleSettings() {
        webView.evaluateJavaScript("window.vtToggleSettingsOverlay && window.vtToggleSettingsOverlay()", completionHandler: nil)
    }

    private static func literal(_ text: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [ text ]), let json = String(data: data, encoding: .utf8) else { return "''" }
        return String(json.dropFirst().dropLast()) // ["x"] -> "x"
    }

    // MARK: loading

    /// Fetches youtube.com/tv itself, drops the content-security policy and puts VacuumTube's script first in <head>.
    /// That is what makes the scripts run before YouTube's own (the same trick as the android app), and the policy
    /// would otherwise block them (trusted types), sponsorblock's requests and the settings menu's styles.
    func loadTV() {
        retryWork?.cancel()

        var request = URLRequest(url: Self.tvURL)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(Locale.preferredLanguages.prefix(3).joined(separator: ","), forHTTPHeaderField: "Accept-Language")

        let store = webView.configuration.websiteDataStore.httpCookieStore
        store.getAllCookies { [weak self] cookies in
            guard let self = self else { return }

            let matching = cookies.filter { cookie in
                let domain = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
                guard let host = Self.tvURL.host, host == domain || host.hasSuffix("." + domain) else { return false }
                return cookie.path == "/" || "/tv".hasPrefix(cookie.path)
            }

            for (field, value) in HTTPCookie.requestHeaderFields(with: matching) { request.setValue(value, forHTTPHeaderField: field) }

            self.session.dataTask(with: request) { [weak self] data, response, error in
                DispatchQueue.main.async { self?.received(data: data, response: response, error: error) }
            }.resume()
        }
    }

    private func received(data: Data?, response: URLResponse?, error: Error?) {
        guard let data = data, let http = response as? HTTPURLResponse, http.statusCode == 200,
              var html = String(data: data, encoding: .utf8) else {
            showOffline()
            return
        }

        // keep the login alive: cookies the server sets go into the web view's store
        if let fields = http.allHeaderFields as? [String: String] {
            for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: http.url ?? Self.tvURL) {
                webView.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
            }
        }

        // youtube sent us somewhere else (a consent page, say): show that as it is
        if let finalURL = http.url, finalURL.host != Self.tvURL.host || !finalURL.path.hasPrefix("/tv") {
            webView.load(URLRequest(url: finalURL))
            return
        }

        html = html.replacingOccurrences(of: "<meta[^>]*http-equiv=[\"']?content-security-policy[^>]*>", with: "", options: [ .regularExpression, .caseInsensitive ])
        html = injecting(into: html)

        injecting = true
        webView.loadHTMLString(html, baseURL: Self.tvURL)
    }

    private func injecting(into html: String) -> String {
        let native: [String: Any] = [
            "config": config.json,
            "app": [
                "version": version,
                "arch": "arm64",
                "platform": "iOS",
                "device": UIDevice.current.model
            ]
        ]

        let nativeJSON = (try? JSONSerialization.data(withJSONObject: native)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let tag = "<script>window.__vtNative=\(nativeJSON.replacingOccurrences(of: "</", with: "<\\/"));\n\(bundleScript)</script>"

        if let range = html.range(of: "<head[^>]*>", options: [ .regularExpression, .caseInsensitive ]) {
            var result = html
            result.insert(contentsOf: tag, at: range.upperBound)
            return result
        }

        return tag + html
    }

    private func showOffline() {
        let page = "<body style='background:#000;color:#fff;font:28px -apple-system,sans-serif;display:flex;align-items:center;justify-content:center;height:100vh;margin:0'>Can't reach YouTube. Trying again…</body>"
        injecting = true
        webView.loadHTMLString(page, baseURL: nil)

        let work = DispatchWorkItem { [weak self] in self?.loadTV() }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }
}

// MARK: - web view delegates

extension TVHost: WKNavigationDelegate, WKUIDelegate {
    private func isGoogleHost(_ host: String) -> Bool {
        let domains = [ "youtube.com", "google.com", "googlevideo.com", "gstatic.com", "ytimg.com", "ggpht.com", "youtube-nocookie.com" ]
        return domains.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    private func withoutFragment(_ url: URL?) -> String {
        guard let url = url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "" }
        parts.fragment = nil
        return parts.string ?? ""
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url, navigationAction.targetFrame?.isMainFrame ?? true else {
            decisionHandler(.allow)
            return
        }

        if injecting { // our own loadHTMLString
            decisionHandler(.allow)
            return
        }

        if url.scheme == "about" {
            decisionHandler(.allow)
            return
        }

        // moving around inside the page (leanback's #/ routes) is the same document
        if navigationAction.navigationType != .reload, withoutFragment(url) == withoutFragment(webView.url) {
            decisionHandler(.allow)
            return
        }

        if url.host == Self.tvURL.host, url.path.hasPrefix("/tv") { // a real (re)load of the tv page: go through the injection again
            decisionHandler(.cancel)
            loadTV()
            return
        }

        if let host = url.host, isGoogleHost(host) {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
            openExternal(url)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        injecting = false

        // the page's diagnostics aren't up for a moment: report the current state then
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in self?.report("status") }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        injecting = false
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        injecting = false
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        loadTV() // ios killed the page to free memory
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        return nil // no popups
    }

    @available(iOS 15.0, *)
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(isGoogleHost(origin.host) ? .grant : .deny) // voice search
    }

    fileprivate func openExternal(_ url: URL) {
        guard url.scheme == "https" else { return }
        UIApplication.shared.open(url)
    }
}

// MARK: - messages from the page

extension TVHost: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let action = body["a"] as? String else { return }

        switch action {
        case "setConfig":
            if let text = body["config"] as? String {
                let wasOn = config.airplayMode
                config.replace(withJSON: text)
                if config.airplayMode != wasOn { updatePresentation() } // the settings toggle
            }
        case "reload":
            loadTV()
        case "open":
            if let text = body["url"] as? String, let url = URL(string: text) { openExternal(url) }
        default:
            break
        }
    }
}

/// WKUserContentController keeps a strong reference to its handlers; this avoids a retain cycle with the host
private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    private weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}
