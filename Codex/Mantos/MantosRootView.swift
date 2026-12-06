import SwiftUI
import MantosKit

extension Notification.Name {
    /// Страница панели (или нативная ручка) просит открыть раздел Mantos.
    static let openMantos = Notification.Name("u7.openMantos")
}

/// Раздел Mantos Dev AI: Chat · Work · Сервер · Настройки. Открывается поверх панели.
struct MantosRootView: View {
    @StateObject private var env = MantosEnvironment()
    @Environment(\.scenePhase) private var scenePhase
    let close: () -> Void

    @State private var tab = 0
    @State private var lastTab = 0

    var body: some View {
        TabView(selection: $tab) {
            ChatView(env: env, openSettings: { tab = 3 })
                .tabItem { Label("Chat", systemImage: "bubble.left.and.bubble.right") }
                .tag(0)
            WorkView(env: env, openSettings: { tab = 3 })
                .tabItem { Label("Work", systemImage: "hammer") }
                .tag(1)
            ServerView(env: env, openSettings: { tab = 3 })
                .tabItem { Label("Сервер", systemImage: "server.rack") }
                .tag(2)
            MantosSettingsView(env: env)
                .tabItem { Label("Настройки", systemImage: "gearshape") }
                .tag(3)
            Color.clear
                .tabItem { Label("Панель", systemImage: "rectangle.portrait.and.arrow.right") }
                .tag(4)
        }
        .onChange(of: tab) { newTab in
            // Последняя вкладка — возврат к основной панели Codex.
            if newTab == 4 { tab = lastTab; close() } else { lastTab = newTab }
        }
        .onAppear { env.startPolling(); env.refreshHealth() }
        .onDisappear { env.stopPolling() }
        .onChange(of: scenePhase) { phase in
            if phase == .active { env.refreshHealth() }      // вернулись из фона — проверяем связь и догружаем состояние
        }
    }
}

/// Маленькая стеклянная ручка у края экрана — открывает Mantos, не меняя вид панели.
struct MantosHandle: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "cpu")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 30, height: 46)
                .glassSurface(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .opacity(0.9)
        }
        .foregroundColor(.primary)
        .accessibilityLabel("Открыть Mantos Dev AI")
    }
}
