import Combine
import EventKit
import SwiftUI
import UIKit
import WebKit

/// The Hub itself, full screen, in a web view the app owns: no Safari bars, its
/// storage isn't evicted like a Home Screen web app's, and its audio keeps playing
/// in the background (the app has the audio background mode).
extension HubLink {
    /// Give up on a silent server after 12 s (the default is 60 s of black screen), show
    /// "Reaching the Hub…" and keep retrying.
    var request: URLRequest { URLRequest(url: web, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 12) }
}

struct HubWebView: UIViewRepresentable {
    let link: HubLink
    var onLinkRejected: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.websiteDataStore = .default()
        cfg.applicationNameForUserAgent = "HubApp/1.0"
        // Lets the page know it runs inside the app (for native features later).
        let mark = WKUserScript(source: "document.documentElement.dataset.app = 'ios';",
                                injectionTime: .atDocumentStart, forMainFrameOnly: true)
        cfg.userContentController.addUserScript(mark)
        cfg.userContentController.addScriptMessageHandler(NativeBridge(), contentWorld: .page, name: "hub")
        // Simulator tests: -hubAutoplay 1 opens the Brief tab and presses play a few seconds after load.
        if UserDefaults.standard.bool(forKey: "hubAutoplay") {
            let auto = WKUserScript(source: "setTimeout(() => { try { showTab('brief'); togglePlay(); } catch (e) { console.log(e); } }, 4000);",
                                    injectionTime: .atDocumentEnd, forMainFrameOnly: true)
            cfg.userContentController.addUserScript(auto)
        }
        // Simulator tests: -hubTestJS '<script>' runs at document start (saved positions, scripted seeks…).
        if let js = UserDefaults.standard.string(forKey: "hubTestJS"), !js.isEmpty {
            cfg.userContentController.addUserScript(WKUserScript(source: js, injectionTime: .atDocumentStart,
                                                                 forMainFrameOnly: true))
        }

        let web = WKWebView(frame: .zero, configuration: cfg)
        web.isOpaque = false
        let bg = UIColor(named: "LaunchBackground") ?? .black   // the page's background, light or dark
        web.backgroundColor = bg
        web.scrollView.backgroundColor = bg
        web.scrollView.contentInsetAdjustmentBehavior = .never  // the page handles safe areas itself
        web.scrollView.delaysContentTouches = false   // presses show on touch-down, not after a delay
        web.allowsBackForwardNavigationGestures = false
        web.allowsLinkPreview = false
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        if #available(iOS 16.4, *) { web.isInspectable = true }
        context.coordinator.web = web
        web.load(link.request)
        context.coordinator.observeForeground()
        context.coordinator.observeIntents()
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let parent: HubWebView
        weak var web: WKWebView?
        private var backgroundedAt: Date?
        private var observers: [NSObjectProtocol] = []
        private var intentSub: AnyCancellable?
        private var pageReady = false   // the Hub page (not the offline page) has finished loading

        init(_ parent: HubWebView) { self.parent = parent }

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }

        func observeForeground() {
            let nc = NotificationCenter.default
            observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                            object: nil, queue: .main) { [weak self] _ in
                self?.backgroundedAt = Date()
            })
            observers.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                            object: nil, queue: .main) { [weak self] _ in
                guard let self, let web = self.web else { return }
                // Away for a while: tell the page so it refreshes its cards.
                if let t = self.backgroundedAt, Date().timeIntervalSince(t) > 300 {
                    web.evaluateJavaScript("window.dispatchEvent(new Event('focus')); document.dispatchEvent(new Event('visibilitychange'));")
                }
            })
            // Reminders changed on the phone (checked off in Reminders, added by Siri…): refresh the page's list.
            observers.append(nc.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in
                self?.web?.evaluateJavaScript("window.hubNativeChanged && window.hubNativeChanged()")
            })
            // Done pressed on an alert (Alerts.swift): the page's reminders and chores are out of date.
            observers.append(nc.addObserver(forName: Alerts.sent, object: nil, queue: .main) { [weak self] _ in
                self?.web?.evaluateJavaScript("window.hubAlertsDone && window.hubAlertsDone()")
            })
        }

        // Siri / Shortcuts / Action button: run the pending action once the Hub page is loaded
        // (cold launch: after didFinish; app already open: right away). Each action runs once.
        func observeIntents() {
            intentSub = IntentRouter.shared.$pending
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.runPendingIntent() }
        }

        private func runPendingIntent() {
            guard pageReady, let web, let action = IntentRouter.shared.pending else { return }
            IntentRouter.shared.pending = nil
            web.evaluateJavaScript(action.script, completionHandler: nil)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            pageReady = false
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            pageReady = webView.url?.host == parent.link.host
            runPendingIntent()
        }

        static let embedHosts: Set<String> = ["xfjobin.github.io"]

        // Pages of the Hub stay inside; anything else (news sources, maps…) opens in Safari.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url else { return decisionHandler(.cancel) }
            let inside = url.host == parent.link.host || url.scheme == "about" || url.scheme == "blob" || url.scheme == "data"
            // Apps the Hub shows inside itself in a frame (Settings > Apps > GTA VI Map): the frame may load them.
            let embedded = action.targetFrame.map { !$0.isMainFrame } == true && action.navigationType != .linkActivated
                && Self.embedHosts.contains(url.host?.lowercased() ?? "")
            if inside || embedded {
                decisionHandler(.allow)
            } else {
                if action.navigationType == .linkActivated || action.targetFrame == nil || action.targetFrame?.isMainFrame == true {
                    UIApplication.shared.open(url)
                }
                decisionHandler(.cancel)
            }
        }

        // A 404 on the Hub page itself means the link was rotated: ask for the new one.
        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            if response.isForMainFrame, let r = response.response as? HTTPURLResponse,
               r.statusCode == 404, r.url?.path.hasPrefix("/hub/") == true {
                decisionHandler(.cancel)
                DispatchQueue.main.async {
                    self.parent.onLinkRejected("That Hub link no longer works (it may have been changed). Paste the new one.")
                }
                return
            }
            decisionHandler(.allow)
        }

        // Offline or the server is waking up: try again shortly.
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let code = (error as NSError).code
            if code == NSURLErrorCancelled {   // the page that was there stays
                pageReady = !webView.isLoading && webView.url?.host == parent.link.host
                runPendingIntent()
                return
            }
            showOffline(webView)
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak webView, link = parent.link] in
                webView?.load(link.request)
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            pageReady = false
            webView.reload()
        }

        // target=_blank links: open in Safari rather than nowhere.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = action.request.url {
                if url.host == parent.link.host { webView.load(action.request) } else { UIApplication.shared.open(url) }
            }
            return nil
        }

        // confirm() and alert() from the page, as native alerts.
        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
            guard let vc = Self.top() else { return completionHandler(false) }
            let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(false) })
            a.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
            vc.present(a, animated: true)
        }

        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
            guard let vc = Self.top() else { return completionHandler() }
            let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
            vc.present(a, animated: true)
        }

        private func showOffline(_ web: WKWebView) {
            let html = """
            <html><head><meta name="viewport" content="width=device-width,initial-scale=1">
            <style>body{background:#000;color:#8e8e93;font:17px -apple-system;display:grid;place-items:center;height:90vh;margin:0}</style>
            </head><body><div style="text-align:center">Reaching the Hub…<br><span style="font-size:14px;color:#636366">PC Remote still works: hold the Hub icon</span></div></body></html>
            """
            web.loadHTMLString(html, baseURL: nil)
        }

        private static func top() -> UIViewController? {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            var vc = scenes.flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController
            while let p = vc?.presentedViewController { vc = p }
            return vc
        }
    }
}
