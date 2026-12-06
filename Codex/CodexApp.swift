import SwiftUI
import UIKit
import WebKit

enum AppConfig {
    static let host = "gpt.umkh7.com"
    /// "gpt" or "claude" — set per app in Info.plist (key U7Skin); the page switches its whole look by it.
    static let skin = (Bundle.main.object(forInfoDictionaryKey: "U7Skin") as? String) ?? "gpt"
    static let homeURL = URL(string: "https://\(host)/?skin=\(skin)")!
    /// Same colors as the page background, so there is never a white/black flash around it.
    static let background = UIColor { traits in
        let dark = traits.userInterfaceStyle == .dark
        switch (skin, dark) {
        case ("claude", false): return UIColor(red: 0.980, green: 0.976, blue: 0.961, alpha: 1)   // #FAF9F5
        case ("claude", true):  return UIColor(red: 0.149, green: 0.149, blue: 0.141, alpha: 1)   // #262624
        case (_, false):        return .white
        default:                return UIColor(red: 0.129, green: 0.129, blue: 0.129, alpha: 1)   // #212121
        }
    }
}

@main
struct CodexApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}

/// Holds the single web view and the loading / offline state shown around it.
final class WebModel: ObservableObject {
    @Published var didLoadOnce = false
    @Published var error: String?
    weak var webView: WKWebView?

    func reload() {
        error = nil
        guard let webView = webView else { return }
        if webView.url == nil {
            webView.load(URLRequest(url: AppConfig.homeURL))
        } else {
            webView.reload()
        }
    }
}

struct RootView: View {
    @StateObject private var model = WebModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var showMantos = false

    var body: some View {
        ZStack {
            Color(AppConfig.background).ignoresSafeArea()

            // The page itself fits above the keyboard (visualViewport), so SwiftUI must not resize the
            // web view as well — that double re-layout was the main cause of jank when typing.
            WebView(model: model)
                .ignoresSafeArea(.container, edges: .bottom)
                .ignoresSafeArea(.keyboard)
                .opacity(model.didLoadOnce ? 1 : 0)
                .animation(.easeOut(duration: 0.2), value: model.didLoadOnce)

            if !model.didLoadOnce && model.error == nil {
                ProgressView()
                    .scaleEffect(1.2)
                    .padding(26)
                    .glassSurface(in: Circle())
            }

            if let message = model.error {
                OfflineView(message: message) { model.reload() }
                    .background(Color(AppConfig.background).ignoresSafeArea())
            }

            // Mantos Dev AI: маленькая ручка у правого края. Вид и работа панели не меняются.
            if model.didLoadOnce && model.error == nil {
                HStack {
                    Spacer()
                    MantosHandle { showMantos = true }
                        .padding(.trailing, 2)
                }
                .offset(y: 40)
            }
        }
        .fullScreenCover(isPresented: $showMantos) {
            MantosRootView(close: { showMantos = false })
        }
        .onReceive(NotificationCenter.default.publisher(for: .openMantos)) { _ in showMantos = true }
        .onChange(of: scenePhase) { phase in
            // Back from the background: if iOS threw the page away, bring it back.
            if phase == .active, let wv = model.webView, wv.url == nil || model.error != nil {
                model.reload()
            }
        }
    }
}

struct OfflineView: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 44))
                .foregroundColor(.secondary)
            Text("Нет связи с панелью")
                .font(.title3.weight(.semibold))
            Text(message)
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            GlassRetryButton(action: retry)
        }
        .padding(28)
        .glassSurface(in: RoundedRectangle(cornerRadius: 32, style: .continuous))
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Liquid Glass (iOS 26+, built with Xcode 26). Older iOS gets a frosted-material fallback.

extension View {
    @ViewBuilder
    func glassSurface<S: Shape>(in shape: S) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
        }
        #else
        self.background(.ultraThinMaterial, in: shape)
        #endif
    }
}

struct GlassRetryButton: View {
    let action: () -> Void

    var body: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            Button(action: action) { label }
                .buttonStyle(.glassProminent)
        } else {
            legacy
        }
        #else
        legacy
        #endif
    }

    private var label: some View {
        Text("Повторить")
            .fontWeight(.semibold)
            .padding(.horizontal, 20)
            .padding(.vertical, 4)
    }

    private var legacy: some View {
        Button(action: action) {
            label
                .padding(.vertical, 8)
                .background(Color.accentColor)
                .foregroundColor(.white)
                .clipShape(Capsule())
        }
    }
}
