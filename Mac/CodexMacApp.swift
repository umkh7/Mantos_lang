import SwiftUI
import AppKit
import WebKit

enum MacConfig {
    static let host = "gpt.umkh7.com"
    static let homeURL = URL(string: "https://\(host)/?skin=claude")!
    /// Page background (light / dark) — the title bar takes the same colour, so the window looks seamless.
    static let lightBG = NSColor(srgbRed: 0.980, green: 0.976, blue: 0.961, alpha: 1)   // #FAF9F5
    static let darkBG = NSColor(srgbRed: 0.149, green: 0.149, blue: 0.141, alpha: 1)    // #262624
}

/// One shared web view for the main window, so commands from the menu can reach it.
final class WebStore: ObservableObject {
    static let shared = WebStore()
    weak var webView: WKWebView?
    @Published var loaded = false
    @Published var error: String?

    func run(_ js: String) { webView?.evaluateJavaScript(js, completionHandler: nil) }
    func reload() {
        error = nil
        if let wv = webView {
            if wv.url == nil { wv.load(URLRequest(url: MacConfig.homeURL)) } else { wv.reload() }
        }
    }
    func goHome() { error = nil; webView?.load(URLRequest(url: MacConfig.homeURL)) }
    func zoom(_ delta: CGFloat?) {
        guard let wv = webView else { return }
        let z = delta == nil ? 1.0 : min(2.0, max(0.6, wv.pageZoom + delta!))
        wv.pageZoom = z
        UserDefaults.standard.set(Double(z), forKey: "pageZoom")
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct CodexMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @ObservedObject private var store = WebStore.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .frame(minWidth: 720, minHeight: 500)
        }
        .defaultSize(width: 1280, height: 840)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Новый чат") { store.run("document.getElementById('newChatBtn')?.click()") }
                    .keyboardShortcut("n", modifiers: .command)
            }
            CommandGroup(after: .sidebar) {
                Button("Обновить страницу") { store.reload() }.keyboardShortcut("r", modifiers: .command)
                Button("На главную") { store.goHome() }.keyboardShortcut("h", modifiers: [.command, .shift])
                Divider()
                Button("Увеличить") { store.zoom(0.1) }.keyboardShortcut("+", modifiers: .command)
                Button("Уменьшить") { store.zoom(-0.1) }.keyboardShortcut("-", modifiers: .command)
                Button("Обычный размер") { store.zoom(nil) }.keyboardShortcut("0", modifiers: .command)
            }
        }
    }
}

struct RootView: View {
    @ObservedObject private var store = WebStore.shared

    var body: some View {
        ZStack {
            MacWebView()
                .opacity(store.loaded ? 1 : 0)
                .animation(.easeOut(duration: 0.2), value: store.loaded)
            if !store.loaded && store.error == nil {
                ProgressView().controlSize(.large)
            }
            if let err = store.error {
                VStack(spacing: 14) {
                    Image(systemName: "wifi.exclamationmark").font(.system(size: 40)).foregroundColor(.secondary)
                    Text("Нет связи с панелью").font(.title3.weight(.semibold))
                    Text(err).font(.callout).foregroundColor(.secondary).multilineTextAlignment(.center)
                    Button("Повторить") { store.reload() }.keyboardShortcut(.defaultAction)
                }
                .padding(40)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .background(WindowStyler())
    }
}

/// Transparent title bar in the page colour: the window looks like one piece, as in the Claude desktop app.
struct WindowStyler: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async {
            guard let w = v.window else { return }
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.title = "Claude 2"
            w.tabbingMode = .disallowed
            w.backgroundColor = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? MacConfig.darkBG : MacConfig.lightBG
            w.setFrameAutosaveName("CodexMainWindow")
        }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct MacWebView: NSViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()                       // stays logged in between launches
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.applicationNameForUserAgent = "CodexMac/1.0 Version/18.0 Safari/605.1.15"
        let ucc = config.userContentController
        ucc.add(context.coordinator, name: "u7")
        // Tell the window which background colour the page uses (it changes with the theme).
        let js = """
        (function(){
          function send(){ try{ var c = getComputedStyle(document.documentElement).getPropertyValue('--bg').trim();
            if(c) window.webkit.messageHandlers.u7.postMessage({bg:c}); }catch(e){} }
          new MutationObserver(send).observe(document.documentElement,{attributes:true,attributeFilter:['data-theme','data-skin']});
          if (document.readyState !== 'loading') send(); else document.addEventListener('DOMContentLoaded', send);
          // name shown in the sidebar of this Mac app
          function brand(){ document.querySelectorAll('.brand').forEach(function(b){
            for (var n = b.lastChild; n; n = n.previousSibling) { if (n.nodeType === 3 && n.nodeValue.trim()) { if (n.nodeValue.trim() !== 'Claude') n.nodeValue = 'Claude'; return; } } }); }
          brand(); setTimeout(brand, 300);
        })();
        """
        ucc.addUserScript(WKUserScript(source: js, injectionTime: .atDocumentEnd, forMainFrameOnly: true))

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = context.coordinator
        wv.uiDelegate = context.coordinator
        wv.allowsBackForwardNavigationGestures = false
        wv.allowsMagnification = true
        wv.setValue(false, forKey: "drawsBackground")
        if #available(macOS 13.3, *) { wv.isInspectable = true }
        let z = UserDefaults.standard.double(forKey: "pageZoom")
        if z > 0 { wv.pageZoom = z }
        context.coordinator.mainWebView = wv
        WebStore.shared.webView = wv
        wv.load(URLRequest(url: MacConfig.homeURL))
        return wv
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, WKScriptMessageHandler {
        weak var mainWebView: WKWebView?
        private var popups: [NSWindow] = []
        private var downloadTargets: [ObjectIdentifier: URL] = [:]

        private func isMain(_ wv: WKWebView) -> Bool { wv === mainWebView }

        // MARK: page -> app messages
        func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }
            if let hex = body["bg"] as? String, let color = NSColor(hex: hex) {
                mainWebView?.window?.backgroundColor = color
            }
        }

        // MARK: navigation
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if action.shouldPerformDownload { decisionHandler(.download); return }
            guard let url = action.request.url else { decisionHandler(.allow); return }
            let scheme = url.scheme?.lowercased() ?? ""
            if ["mailto", "tel", "sms"].contains(scheme) { NSWorkspace.shared.open(url); decisionHandler(.cancel); return }
            if (scheme == "http" || scheme == "https"), url.host != MacConfig.host, action.navigationType == .linkActivated {
                NSWorkspace.shared.open(url); decisionHandler(.cancel); return       // other sites -> default browser
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            decisionHandler(response.canShowMIMEType ? .allow : .download)
        }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = self }
        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.delegate = self }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            guard isMain(webView) else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { WebStore.shared.loaded = true }
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard isMain(webView) else { return }
            WebStore.shared.loaded = true; WebStore.shared.error = nil
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail(error, webView) }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(error, webView) }
        private func fail(_ error: Error, _ wv: WKWebView) {
            guard isMain(wv) else { return }
            let ns = error as NSError
            if ns.code == NSURLErrorCancelled || (ns.domain == "WebKitErrorDomain" && ns.code == 102) { return }
            WebStore.shared.error = ns.localizedDescription
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }

        // MARK: downloads -> ~/Downloads, then shown in Finder
        func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                      suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
            let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let name = suggestedFilename.isEmpty ? "file" : suggestedFilename
            var url = dir.appendingPathComponent(name)
            let base = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
            var n = 2
            while FileManager.default.fileExists(atPath: url.path) {
                url = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"); n += 1
            }
            downloadTargets[ObjectIdentifier(download)] = url
            completionHandler(url)
        }
        func downloadDidFinish(_ download: WKDownload) {
            guard let url = downloadTargets.removeValue(forKey: ObjectIdentifier(download)) else { return }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
            downloadTargets.removeValue(forKey: ObjectIdentifier(download))
            alert("Не удалось скачать файл", error.localizedDescription)
        }

        // MARK: file picker for "+" (attach files / photos)
        func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = parameters.allowsMultipleSelection
            panel.canChooseDirectories = false
            panel.canChooseFiles = true
            if let w = webView.window {
                panel.beginSheetModal(for: w) { r in completionHandler(r == .OK ? panel.urls : nil) }
            } else {
                completionHandler(panel.runModal() == .OK ? panel.urls : nil)
            }
        }

        // MARK: JS dialogs
        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
            let a = NSAlert(); a.messageText = message; a.addButton(withTitle: "OK")
            a.runModal(); completionHandler()
        }
        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
            let a = NSAlert(); a.messageText = message
            a.addButton(withTitle: "OK"); a.addButton(withTitle: "Отмена")
            completionHandler(a.runModal() == .alertFirstButtonReturn)
        }
        func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
            let a = NSAlert(); a.messageText = prompt
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24)); field.stringValue = defaultText ?? ""
            a.accessoryView = field
            a.addButton(withTitle: "OK"); a.addButton(withTitle: "Отмена")
            a.window.initialFirstResponder = field
            completionHandler(a.runModal() == .alertFirstButtonReturn ? field.stringValue : nil)
        }

        // MARK: microphone (voice input)
        @available(macOS 12.0, *)
        func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                     decisionHandler: @escaping (WKPermissionDecision) -> Void) {
            decisionHandler(origin.host == MacConfig.host ? .grant : .prompt)
        }

        // MARK: window.open — other sites in the browser, own pages (HTML preview) in a new window
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = action.request.url, let s = url.scheme?.lowercased(), s == "http" || s == "https", url.host != MacConfig.host {
                NSWorkspace.shared.open(url); return nil
            }
            let popup = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 720), configuration: configuration)
            popup.navigationDelegate = self; popup.uiDelegate = self
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 720),
                             styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            w.contentView = popup; w.title = "Просмотр"; w.isReleasedWhenClosed = false; w.center()
            w.makeKeyAndOrderFront(nil)
            popups.append(w)
            return popup
        }
        func webViewDidClose(_ webView: WKWebView) {
            if let w = webView.window, !isMain(webView) { w.close(); popups.removeAll { $0 === w } }
        }

        private func alert(_ title: String, _ text: String) {
            let a = NSAlert(); a.messageText = title; a.informativeText = text; a.runModal()
        }
    }
}

extension NSColor {
    /// "#faf9f5" / "#fff" / "rgb(250, 249, 245)"
    convenience init?(hex raw: String) {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("rgb") {
            let nums = s.components(separatedBy: CharacterSet(charactersIn: "0123456789.").inverted).compactMap { Double($0) }
            guard nums.count >= 3 else { return nil }
            self.init(srgbRed: nums[0] / 255, green: nums[1] / 255, blue: nums[2] / 255, alpha: 1); return
        }
        var h = s.hasPrefix("#") ? String(s.dropFirst()) : s
        if h.count == 3 { h = h.map { "\($0)\($0)" }.joined() }
        guard h.count == 6, let v = UInt32(h, radix: 16) else { return nil }
        self.init(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255,
                  blue: CGFloat(v & 0xff) / 255, alpha: 1)
    }
}
