import SwiftUI
import MantosKit

struct MantosSettingsView: View {
    @ObservedObject var env: MantosEnvironment

    @State private var keyInput = ""
    @State private var urlMessage: String?
    @State private var keyMessage: String?
    @State private var keyMessageIsError = false
    @State private var confirmDeleteKey = false
    @State private var confirmDeleteChats = false

    var body: some View {
        NavigationView {
            Form {
                connectionSection
                statusSection
                if env.canChat { chatSection }
                dataSection
                aboutSection
            }
            .navigationTitle("Настройки")
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(.stack)
        .alert("Удалить API-ключ?", isPresented: $confirmDeleteKey) {
            Button("Удалить", role: .destructive) { env.deleteKey(); keyMessage = nil }
            Button("Отмена", role: .cancel) {}
        } message: { Text("Ключ будет стёрт из Keychain на этом устройстве.") }
        .alert("Удалить историю чатов?", isPresented: $confirmDeleteChats) {
            Button("Удалить", role: .destructive) { Task { try? await env.conversations.deleteAll() } }
            Button("Отмена", role: .cancel) {}
        } message: { Text("Все диалоги будут удалены с этого устройства.") }
    }

    private var connectionSection: some View {
        Section(header: Text("Сервер Mantos"),
                footer: Text("Адрес должен начинаться с https://. Ключ хранится только в Keychain этого устройства и никуда, кроме вашего сервера, не отправляется.")) {
            TextField("https://mantos.example.com/api", text: $env.baseURLText)
                .keyboardType(.URL)
                .textContentType(.URL)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .onSubmit { applyURL() }
            if let m = urlMessage { Text(m).font(.footnote).foregroundColor(MantosTheme.bad) }
            Button("Применить адрес") { applyURL() }

            HStack {
                SecureField(env.hasKey ? "Ключ сохранён (••••••••)" : "API-ключ", text: $keyInput)
                    .textContentType(.password)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
            }
            Button(env.hasKey ? "Заменить ключ" : "Сохранить ключ") { saveKey() }
                .disabled(keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if let m = keyMessage {
                Text(m).font(.footnote).foregroundColor(keyMessageIsError ? MantosTheme.bad : MantosTheme.ok)
            }
            if env.hasKey {
                Button("Удалить ключ", role: .destructive) { confirmDeleteKey = true }
            }
        }
    }

    private var statusSection: some View {
        Section("Состояние") {
            HStack {
                Text(env.status.title)
                Spacer()
                Circle().fill(env.status.isOnline && env.status.modelAvailable ? MantosTheme.ok : MantosTheme.bad).frame(width: 10, height: 10)
            }
            if let d = env.status.detail { Text(d).font(.footnote).foregroundColor(.secondary) }
            if let h = env.status.health {
                row("Версия API", h.apiVersion)
                row("Модель", h.model.name)
                if let a = h.work?.agent { row("Агент Work", a) }
                row("Доступ ключа", h.scopes.joined(separator: ", "))
                if let l = h.limits {
                    if let p = l.maxPromptChars { row("Лимит промпта", "\(p) символов") }
                    if let f = l.maxFileBytes { row("Лимит файла", formatBytes(f)) }
                }
            }
            Button("Проверить подключение") { env.refreshHealth() }
                .disabled(env.client == nil)
        }
    }

    private var chatSection: some View {
        Section("Чат") {
            if env.models.isEmpty {
                TextField("Модель", text: $env.selectedModel).autocapitalization(.none).disableAutocorrection(true)
            } else {
                Picker("Модель", selection: $env.selectedModel) {
                    ForEach(env.models) { Text($0.name ?? $0.id).tag($0.id) }
                }
            }
            VStack(alignment: .leading) {
                Text("Температура: \(String(format: "%.1f", env.temperature))").font(.subheadline)
                Slider(value: $env.temperature, in: 0...1.5, step: 0.1)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Системная инструкция").font(.subheadline)
                TextEditor(text: $env.systemPrompt).frame(minHeight: 90)
            }
        }
    }

    private var dataSection: some View {
        Section("Данные на устройстве") {
            Button("Удалить историю чатов", role: .destructive) { confirmDeleteChats = true }
        }
    }

    private var aboutSection: some View {
        Section("О разделе") {
            Text("Chat — обычный диалог с моделью. Work — задания по программированию, которые выполняет серверный агент в отдельной копии проекта; они продолжаются, даже если приложение закрыто.")
                .font(.footnote).foregroundColor(.secondary)
        }
    }

    private func row(_ t: String, _ v: String) -> some View {
        HStack { Text(t).foregroundColor(.secondary); Spacer(); Text(v).multilineTextAlignment(.trailing) }.font(.subheadline)
    }

    private func applyURL() {
        if let e = env.applyBaseURL() { urlMessage = e.userMessage } else { urlMessage = nil }
    }

    private func saveKey() {
        switch env.saveKey(keyInput) {
        case nil:
            keyInput = ""
            keyMessage = "Ключ сохранён в Keychain."
            keyMessageIsError = false
        case .empty?:
            keyMessage = "Введите ключ."; keyMessageIsError = true
        case .invalid?:
            keyMessage = "В ключе есть недопустимые символы (пробелы, переводы строк или не-ASCII)."; keyMessageIsError = true
        case .keychain?:
            keyMessage = "Не удалось сохранить ключ в Keychain. Ключ нигде не сохранён."; keyMessageIsError = true
        }
    }
}
