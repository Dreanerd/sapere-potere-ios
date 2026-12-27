import UIKit
import WebKit

private final class BundledWebSchemeHandler: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url,
              url.scheme == "kip",
              let indexURL = Bundle.main.url(forResource: "index", withExtension: "html"),
              let data = try? Data(contentsOf: indexURL) else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let response = URLResponse(
            url: url,
            mimeType: "text/html",
            expectedContentLength: data.count,
            textEncodingName: "utf-8"
        )
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

final class ViewController: UIViewController, WKNavigationDelegate, WKUIDelegate {
    private let bridge = NativeBridge()
    private let schemeHandler = BundledWebSchemeHandler()
    private var webView: WKWebView!
    private var reloadAttempts = 0

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.16, green: 0.07, blue: 0.34, alpha: 1)
        UIApplication.shared.isIdleTimerDisabled = true

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.add(bridge, name: "kipNative")
        configuration.setURLSchemeHandler(schemeHandler, forURLScheme: "kip")

        if let storedUID = UserDefaults.standard.string(forKey: "kip.deviceUid"),
           !storedUID.isEmpty,
           let encoded = try? JSONSerialization.data(withJSONObject: [storedUID]),
           let encodedText = String(data: encoded, encoding: .utf8) {
            let literal = String(encodedText.dropFirst().dropLast())
            configuration.userContentController.addUserScript(
                WKUserScript(
                    source: "window.__kipDeviceUid = \(literal);",
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: true
                )
            )
        }

        let consoleScript = WKUserScript(
            source: """
            (function () {
              var originalError = console.error;
              console.error = function () {
                try {
                  window.webkit.messageHandlers.kipNative.postMessage(JSON.stringify({
                    op: 'consoleError',
                    message: Array.prototype.map.call(arguments, String).join(' ')
                  }));
                } catch (e) {}
                originalError.apply(console, arguments);
              };
            })();
            """,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        configuration.userContentController.addUserScript(consoleScript)

        webView = WKWebView(frame: view.bounds, configuration: configuration)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.backgroundColor = view.backgroundColor
        webView.isOpaque = false
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.allowsBackForwardNavigationGestures = false
        webView.navigationDelegate = self
        webView.uiDelegate = self
        view.addSubview(webView)
        bridge.webView = webView

        if let url = URL(string: "kip://app/") {
            webView.load(URLRequest(url: url))
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationWillResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
    }

    @objc private func applicationDidBecomeActive() {
        UIApplication.shared.isIdleTimerDisabled = true
        bridge.applicationDidBecomeActive()
    }

    @objc private func applicationWillResignActive() {
        bridge.applicationWillResignActive()
    }

    // MARK: - Navigation

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        bridge.pageWillReload()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        bridge.pageWillReload()
        reloadBundledPage(in: webView)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        bridge.pageWillReload()
        reloadBundledPage(in: webView)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        bridge.pageWillReload()
        reloadBundledPage(in: webView)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        reloadAttempts = 0
    }

    private func reloadBundledPage(in webView: WKWebView) {
        guard reloadAttempts < 3 else { return }
        reloadAttempts += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if let url = URL(string: "kip://app/") {
                webView.load(URLRequest(url: url))
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        if url.scheme == "kip" || url.absoluteString == "about:blank" {
            decisionHandler(.allow)
        } else {
            UIApplication.shared.open(url)
            decisionHandler(.cancel)
        }
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url, url.scheme != "kip" {
            UIApplication.shared.open(url)
        }
        return nil
    }
}
