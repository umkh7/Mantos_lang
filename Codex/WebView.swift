import SwiftUI
import UIKit
import WebKit

/// Full-screen WKWebView with everything a plain wrapper usually gets wrong:
/// alert/confirm/prompt dialogs, file & photo uploads, microphone, file downloads,
/// window.open popups and external links.
struct WebView: UIViewRepresentable {
    @ObservedObject var model: WebModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()          // keeps the login between launches
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.applicationNameForUserAgent = "CodexApp/2.1 Mobile/15E148 Safari/604.1"
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.userContentController.add(HapticBridge(), name: "u7")   // page -> light vibration on send/copy/stop

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        webView.isOpaque = false
        webView.backgroundColor = AppConfig.background
        webView.scrollView.backgroundColor = AppConfig.background
        webView.underPageBackgroundColor = AppConfig.background
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        // App-like feel: the page never rubber-bands or zooms as a whole; chat lists scroll inside it.
        webView.scrollView.bounces = false
        webView.scrollView.alwaysBounceVertical = false
        webView.scrollView.alwaysBounceHorizontal = false
        webView.scrollView.pinchGestureRecognizer?.isEnabled = false
        webView.scrollView.showsHorizontalScrollIndicator = false
        if #available(iOS 16.4, *) { webView.isInspectable = true }

        webView.scrollView.contentInset = .zero
        webView.scrollView.automaticallyAdjustsScrollIndicatorInsets = false
        context.coordinator.pinScroll(of: webView)   // fixes the page jumping up when the keyboard opens/closes

        model.webView = webView
        webView.load(URLRequest(url: AppConfig.homeURL))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    // MARK: - Coordinator

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
        let model: WebModel
        private var downloadTargets: [ObjectIdentifier: URL] = [:]
        private weak var popupController: UIViewController?

        init(model: WebModel) { self.model = model }

        deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

        // MARK: Scroll pinning
        // The page is an app-like layout that scrolls only inside its own lists and already resizes itself to
        // the keyboard via visualViewport. WKWebView *also* scrolls its outer scroll view to reveal the focused
        // field, and sometimes never scrolls back — that is the "whole screen sits shifted up" bug. While the
        // keyboard is moving (and shortly after), the outer offset is forced back to zero.

        private var offsetObservation: NSKeyValueObservation?
        private var observers: [NSObjectProtocol] = []
        private var pinUntil = Date.distantPast
        private weak var pinned: WKWebView?

        func pinScroll(of webView: WKWebView) {
            pinned = webView
            offsetObservation = webView.scrollView.observe(\.contentOffset, options: [.new]) { [weak self] sv, _ in
                guard let self = self, Date() < self.pinUntil, sv.contentOffset != .zero else { return }
                sv.setContentOffset(.zero, animated: false)
            }
            let nc = NotificationCenter.default
            let names: [Notification.Name] = [UIResponder.keyboardWillShowNotification,
                                              UIResponder.keyboardWillChangeFrameNotification,
                                              UIResponder.keyboardWillHideNotification,
                                              UIResponder.keyboardDidHideNotification,
                                              UIApplication.didBecomeActiveNotification,
                                              UIDevice.orientationDidChangeNotification]
            observers = names.map { name in
                nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.pinNow() }
            }
        }

        private func pinNow() {
            pinUntil = Date().addingTimeInterval(0.8)
            resetScroll()
            // keyboard animation lasts ~0.25–0.5 s; reset again once it has settled
            for delay in [0.1, 0.35, 0.7] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.resetScroll() }
            }
        }

        private func resetScroll() {
            guard let sv = pinned?.scrollView, sv.contentOffset != .zero else { return }
            sv.setContentOffset(.zero, animated: false)
        }

        private func isMain(_ webView: WKWebView) -> Bool { webView === model.webView }

        // MARK: Navigation

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.shouldPerformDownload {
                decisionHandler(.download); return
            }
            guard let url = navigationAction.request.url else { decisionHandler(.allow); return }
            let scheme = url.scheme?.lowercased() ?? ""
            if ["tel", "mailto", "sms", "itms-apps", "itms-services"].contains(scheme) {
                UIApplication.shared.open(url); decisionHandler(.cancel); return
            }
            // Links to other sites open in Safari, the panel stays in the app.
            if (scheme == "http" || scheme == "https"), url.host != AppConfig.host,
               navigationAction.navigationType == .linkActivated {
                UIApplication.shared.open(url); decisionHandler(.cancel); return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            decisionHandler(navigationResponse.canShowMIMEType ? .allow : .download)
        }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            download.delegate = self
        }

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            download.delegate = self
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            guard isMain(webView) else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.model.didLoadOnce = true }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard isMain(webView) else { return }
            DispatchQueue.main.async {
                self.model.didLoadOnce = true
                self.model.error = nil
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            handle(error, in: webView)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            handle(error, in: webView)
        }

        private func handle(_ error: Error, in webView: WKWebView) {
            guard isMain(webView) else { return }
            let ns = error as NSError
            // -999 = cancelled, 102 = "frame load interrupted" (happens for downloads) — not real errors.
            if ns.code == NSURLErrorCancelled || (ns.domain == "WebKitErrorDomain" && ns.code == 102) { return }
            DispatchQueue.main.async { self.model.error = ns.localizedDescription }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            webView.reload()
        }

        // MARK: Downloads (export chat, "download code", generated files)

        func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                      suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let name = suggestedFilename.isEmpty ? "file" : suggestedFilename
            let url = dir.appendingPathComponent(name)
            downloadTargets[ObjectIdentifier(download)] = url
            completionHandler(url)
        }

        func downloadDidFinish(_ download: WKDownload) {
            guard let url = downloadTargets.removeValue(forKey: ObjectIdentifier(download)) else { return }
            DispatchQueue.main.async { self.share(url) }
        }

        func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
            downloadTargets.removeValue(forKey: ObjectIdentifier(download))
            DispatchQueue.main.async {
                self.present(alert: UIAlertController(title: "Не удалось скачать файл",
                                                      message: error.localizedDescription, preferredStyle: .alert),
                             actions: [UIAlertAction(title: "OK", style: .default)])
            }
        }

        private func share(_ url: URL) {
            guard let top = Self.topViewController() else { return }
            let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            if let pop = sheet.popoverPresentationController {
                pop.sourceView = top.view
                pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
                pop.permittedArrowDirections = []
            }
            top.present(sheet, animated: true)
        }

        // MARK: JavaScript dialogs (confirm "Delete chat?", prompt "Rename", alerts)

        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            present(alert: alert, actions: [UIAlertAction(title: "OK", style: .default) { _ in completionHandler() }],
                    fallback: completionHandler)
        }

        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            present(alert: alert, actions: [
                UIAlertAction(title: "Отмена", style: .cancel) { _ in completionHandler(false) },
                UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) }
            ], fallback: { completionHandler(false) })
        }

        func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                     defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping (String?) -> Void) {
            let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
            alert.addTextField { $0.text = defaultText; $0.clearButtonMode = .whileEditing }
            present(alert: alert, actions: [
                UIAlertAction(title: "Отмена", style: .cancel) { _ in completionHandler(nil) },
                UIAlertAction(title: "OK", style: .default) { _ in completionHandler(alert.textFields?.first?.text) }
            ], fallback: { completionHandler(nil) })
        }

        private func present(alert: UIAlertController, actions: [UIAlertAction], fallback: (() -> Void)? = nil) {
            actions.forEach { alert.addAction($0) }
            guard let top = Self.topViewController() else { fallback?(); return }
            top.present(alert, animated: true)
        }

        // MARK: Microphone (voice input)

        func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                     decisionHandler: @escaping (WKPermissionDecision) -> Void) {
            decisionHandler(origin.host == AppConfig.host ? .grant : .prompt)
        }

        // MARK: window.open (HTML preview "open in new tab")

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = navigationAction.request.url, let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https", url.host != AppConfig.host {
                UIApplication.shared.open(url)
                return nil
            }
            let popup = WKWebView(frame: .zero, configuration: configuration)
            popup.uiDelegate = self
            popup.navigationDelegate = self
            let controller = PopupController(webView: popup)
            let nav = UINavigationController(rootViewController: controller)
            popupController = nav
            Self.topViewController()?.present(nav, animated: true)
            return popup
        }

        func webViewDidClose(_ webView: WKWebView) {
            if !isMain(webView) { popupController?.dismiss(animated: true) }
        }

        // MARK: Helpers

        static func topViewController() -> UIViewController? {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
            let window = scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first
            var top = window?.rootViewController
            while let presented = top?.presentedViewController { top = presented }
            return top
        }
    }
}

/// Receives {haptic: "light" | "medium" | "selection"} from the page.
final class HapticBridge: NSObject, WKScriptMessageHandler {
    private let light = UIImpactFeedbackGenerator(style: .light)
    private let medium = UIImpactFeedbackGenerator(style: .medium)
    private let selection = UISelectionFeedbackGenerator()

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        // Страница может открыть раздел Mantos: webkit.messageHandlers.u7.postMessage({open: "mantos"})
        if (body["open"] as? String) == "mantos" {
            DispatchQueue.main.async { NotificationCenter.default.post(name: .openMantos, object: nil) }
            return
        }
        guard let kind = body["haptic"] as? String else { return }
        DispatchQueue.main.async {
            switch kind {
            case "medium": self.medium.impactOccurred()
            case "selection": self.selection.selectionChanged()
            default: self.light.impactOccurred()
            }
        }
    }
}

/// Simple full-screen container for pages opened with window.open (e.g. HTML preview).
final class PopupController: UIViewController {
    private let webView: WKWebView

    init(webView: WKWebView) {
        self.webView = webView
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func loadView() { view = webView }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(close))
    }

    @objc private func close() { dismiss(animated: true) }
}
