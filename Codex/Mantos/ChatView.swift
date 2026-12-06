import SwiftUI
import UIKit
import UniformTypeIdentifiers
import MantosKit

struct ChatView: View {
    @ObservedObject var env: MantosEnvironment
    @StateObject private var vm: ChatViewModel
    var openSettings: () -> Void

    @State private var showList = false
    @State private var showImporter = false
    @State private var inputHeight: CGFloat = 40
    @State private var confirmDelete = false

    init(env: MantosEnvironment, openSettings: @escaping () -> Void) {
        self.env = env
        self.openSettings = openSettings
        _vm = StateObject(wrappedValue: ChatViewModel(env: env))
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                ConnectionBanner(env: env, openSettings: openSettings)
                messages
                composer
            }
            .background(MantosTheme.background.ignoresSafeArea())
            .navigationTitle(vm.conversation.messages.isEmpty ? "Новый чат" : vm.conversation.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button { showList = true } label: { Image(systemName: "clock.arrow.circlepath") }
                        .accessibilityLabel("История чатов")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button { vm.startNew() } label: { Label("Новый чат", systemImage: "square.and.pencil") }
                        if !vm.conversation.messages.isEmpty {
                            Button { UIPasteboard.general.string = transcript() } label: {
                                Label("Скопировать диалог", systemImage: "doc.on.doc")
                            }
                            Button(role: .destructive) { confirmDelete = true } label: {
                                Label("Удалить этот чат", systemImage: "trash")
                            }
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
            .sheet(isPresented: $showList) {
                ConversationListView(env: env) { id in
                    showList = false
                    Task { await vm.open(id) }
                } onNew: {
                    showList = false
                    vm.startNew()
                }
            }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { vm.addFiles(urls) }
            }
            .alert("Удалить этот чат?", isPresented: $confirmDelete) {
                Button("Удалить", role: .destructive) { Task { await vm.deleteCurrent() } }
                Button("Отмена", role: .cancel) {}
            } message: { Text("История чата будет удалена с этого устройства.") }
        }
        .navigationViewStyle(.stack)
        .task {
            // Возвращаемся в последний открытый диалог.
            if vm.conversation.messages.isEmpty, let last = env.lastConversationID { await vm.open(last) }
        }
    }

    // MARK: Сообщения

    private var messages: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if vm.conversation.messages.isEmpty {
                    EmptyStateView(icon: "bubble.left.and.bubble.right",
                                   title: "Спросите что угодно",
                                   message: env.canChat ? "Ответы приходят по мере генерации. Длинные тексты и файлы поддерживаются."
                                                        : "Чат заработает, когда сервер Mantos будет доступен.")
                        .frame(minHeight: 320)
                } else {
                    LazyVStack(spacing: 12) {
                        ForEach(vm.conversation.messages) { m in
                            MessageRow(message: m, onRetry: m.id == vm.conversation.messages.last?.id ? { vm.regenerate() } : nil)
                                .id(m.id)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
            }
            .onTapGesture { dismissKeyboard() }
            .onChange(of: vm.scrollTick) { _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: vm.conversation.id) { _ in
                DispatchQueue.main.async { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }

    // MARK: Ввод

    private var composer: some View {
        VStack(spacing: 6) {
            if let e = vm.errorText {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill").foregroundColor(MantosTheme.bad)
                    Text(e).font(.footnote)
                    Spacer()
                    Button { vm.errorText = nil } label: { Image(systemName: "xmark") }
                }
                .padding(.horizontal, 14)
            }
            if let line = vm.statusLine {
                HStack(spacing: 8) { ProgressView(); Text(line).font(.footnote).foregroundColor(.secondary); Spacer() }
                    .padding(.horizontal, 14)
            }
            if !vm.attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(vm.attachments) { a in AttachmentChip(item: a) { vm.removeAttachment(a.id) } }
                    }
                    .padding(.horizontal, 12)
                }
            }
            HStack(alignment: .bottom, spacing: 8) {
                Button { showImporter = true } label: {
                    Image(systemName: "paperclip").font(.system(size: 19, weight: .semibold)).frame(width: 40, height: 40)
                }
                .disabled(!env.canChat || vm.isStreaming)
                .accessibilityLabel("Прикрепить файл")

                GrowingTextView(text: $vm.input, height: $inputHeight, placeholder: "Сообщение")
                    .frame(height: inputHeight)
                    .background(Color(UIColor.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                if vm.isStreaming {
                    Button { vm.stop() } label: {
                        Image(systemName: "stop.circle.fill").font(.system(size: 34)).foregroundColor(MantosTheme.bad)
                    }
                    .accessibilityLabel("Остановить генерацию")
                } else {
                    Button { vm.send() } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 34))
                            .foregroundColor(vm.canSend ? MantosTheme.accent : Color.secondary.opacity(0.5))
                    }
                    .disabled(!vm.canSend)
                    .accessibilityLabel("Отправить")
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
        }
        .padding(.top, 6)
        .background(.ultraThinMaterial)
    }

    private func transcript() -> String {
        vm.conversation.messages.map { ($0.role == .user ? "Вы" : "Mantos") + ":\n" + $0.content }.joined(separator: "\n\n")
    }
}

// MARK: - Сообщение

struct MessageRow: View {
    let message: StoredMessage
    var onRetry: (() -> Void)?

    var body: some View {
        HStack(alignment: .top) {
            if message.role == .user { Spacer(minLength: 36) }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(message.attachments.enumerated()), id: \.offset) { _, a in
                    Label("\(a.name) · \(formatBytes(a.bytes))", systemImage: "doc")
                        .font(.footnote).foregroundColor(.secondary)
                }
                if message.role == .assistant {
                    AssistantContent(text: message.content, streaming: message.state == .streaming)
                } else {
                    Text(message.content).textSelection(.enabled)
                }
                if message.state == .interrupted {
                    footer("Ответ прерван", color: MantosTheme.warn)
                }
                if message.state == .failed || message.errorText != nil {
                    footer(message.errorText ?? "Ошибка", color: MantosTheme.bad)
                }
            }
            .padding(12)
            .background(bubbleBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            if message.role != .user { Spacer(minLength: 12) }
        }
    }

    private var bubbleBackground: Color {
        message.role == .user ? MantosTheme.accent.opacity(0.22) : Color(UIColor.secondarySystemBackground)
    }

    @ViewBuilder
    private func footer(_ text: String, color: Color) -> some View {
        HStack(spacing: 8) {
            Text(text).font(.footnote).foregroundColor(color)
            if let retry = onRetry {
                Button("Повторить", action: retry).font(.footnote.weight(.semibold))
            }
        }
    }
}

struct AssistantContent: View {
    let text: String
    let streaming: Bool

    var body: some View {
        let segments = MessageSegments.parse(text)
        VStack(alignment: .leading, spacing: 8) {
            if segments.isEmpty && streaming {
                HStack(spacing: 6) { ProgressView(); Text("Думаю…").font(.footnote).foregroundColor(.secondary) }
            }
            ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                switch seg {
                case .text(let t):
                    markdown(t)
                case .code(let lang, let body, let open):
                    CodeBlock(language: lang, code: body, isOpen: open && streaming)
                case .think(let t, let open):
                    ThinkBlock(text: t, isOpen: open && streaming)
                }
            }
        }
    }

    @ViewBuilder
    private func markdown(_ t: String) -> some View {
        if let attr = try? AttributedString(markdown: t, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            Text(attr).textSelection(.enabled)
        } else {
            Text(t).textSelection(.enabled)
        }
    }
}

struct CodeBlock: View {
    let language: String?
    let code: String
    let isOpen: Bool
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language ?? "код").font(.caption.weight(.semibold)).foregroundColor(.secondary)
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Label(copied ? "Скопировано" : "Копировать", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color.black.opacity(0.12))
            ScrollView(.horizontal, showsIndicators: true) {
                Text(code.isEmpty ? " " : code)
                    .font(.system(size: 13, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(10)
            }
        }
        .background(Color.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

struct ThinkBlock: View {
    let text: String
    let isOpen: Bool
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: Binding(get: { expanded || isOpen }, set: { expanded = $0 })) {
            Text(text).font(.footnote).foregroundColor(.secondary).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label(isOpen ? "Размышляю…" : "Рассуждения", systemImage: "brain").font(.footnote.weight(.semibold))
        }
    }
}

struct AttachmentChip: View {
    let item: PendingAttachment
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            switch item.state {
            case .uploading(let p): ProgressView(value: p).frame(width: 36)
            case .ready: Image(systemName: "checkmark.circle.fill").foregroundColor(MantosTheme.ok)
            case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundColor(MantosTheme.bad)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(item.name).font(.footnote).lineLimit(1)
                if case .failed(let m) = item.state { Text(m).font(.caption2).foregroundColor(MantosTheme.bad).lineLimit(1) }
                else { Text(formatBytes(item.bytes)).font(.caption2).foregroundColor(.secondary) }
            }
            Button(action: remove) { Image(systemName: "xmark.circle.fill").foregroundColor(.secondary) }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Color(UIColor.secondarySystemBackground), in: Capsule())
    }
}

// MARK: - История диалогов

struct ConversationListView: View {
    @ObservedObject var env: MantosEnvironment
    let onOpen: (UUID) -> Void
    let onNew: () -> Void

    @State private var items: [ConversationSummary] = []
    @State private var query = ""
    @State private var confirmAll = false

    var body: some View {
        NavigationView {
            Group {
                if items.isEmpty {
                    EmptyStateView(icon: "tray", title: query.isEmpty ? "Истории пока нет" : "Ничего не найдено",
                                   message: query.isEmpty ? "Чаты сохраняются на этом устройстве." : nil)
                } else {
                    List {
                        ForEach(items) { c in
                            Button { onOpen(c.id) } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(c.title).font(.body.weight(.semibold)).lineLimit(1)
                                    if !c.preview.isEmpty { Text(c.preview).font(.footnote).foregroundColor(.secondary).lineLimit(2) }
                                    Text(c.updatedAt.shortDateTime).font(.caption2).foregroundColor(.secondary)
                                }
                            }
                            .foregroundColor(.primary)
                        }
                        .onDelete { idx in
                            let ids = idx.map { items[$0].id }
                            Task {
                                for id in ids { try? await env.conversations.delete(id) }
                                await reload()
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("История")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Поиск по чатам")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { Button("Новый чат", action: onNew) }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if !items.isEmpty { Button("Очистить") { confirmAll = true } }
                }
            }
            .alert("Удалить всю историю?", isPresented: $confirmAll) {
                Button("Удалить", role: .destructive) { Task { try? await env.conversations.deleteAll(); await reload() } }
                Button("Отмена", role: .cancel) {}
            } message: { Text("Все чаты будут удалены с этого устройства.") }
        }
        .navigationViewStyle(.stack)
        .task { await reload() }
        .onChange(of: query) { _ in Task { await reload() } }
    }

    private func reload() async {
        items = await env.conversations.search(query)
    }
}
