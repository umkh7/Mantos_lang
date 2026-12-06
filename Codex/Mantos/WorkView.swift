import SwiftUI
import UIKit
import UniformTypeIdentifiers
import MantosKit

// MARK: - Список заданий

struct WorkView: View {
    @ObservedObject var env: MantosEnvironment
    @StateObject private var vm: WorkViewModel
    var openSettings: () -> Void

    @State private var showNew = false
    @State private var selected: Job?

    init(env: MantosEnvironment, openSettings: @escaping () -> Void) {
        self.env = env
        self.openSettings = openSettings
        _vm = StateObject(wrappedValue: WorkViewModel(env: env))
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                ConnectionBanner(env: env, openSettings: openSettings)
                if let e = vm.errorText, env.status.isOnline {
                    Text(e).font(.footnote).foregroundColor(MantosTheme.bad).padding(.horizontal, 14).padding(.top, 4)
                }
                content
            }
            .background(MantosTheme.background.ignoresSafeArea())
            .navigationTitle("Задания")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showNew = true } label: { Image(systemName: "plus.circle.fill") }
                        .disabled(!env.canWork)
                        .accessibilityLabel("Новое задание")
                }
            }
            .sheet(isPresented: $showNew) {
                NewJobView(env: env) { job in
                    showNew = false
                    vm.upsert(job)
                    selected = job
                    Task { await vm.refresh() }
                }
            }
            .background(
                NavigationLink(destination: destination, isActive: Binding(get: { selected != nil },
                                                                           set: { if !$0 { selected = nil } })) { EmptyView() }
                    .hidden()
            )
        }
        .navigationViewStyle(.stack)
        .onAppear { vm.startPolling() }
        .onDisappear { vm.stopPolling() }
    }

    @ViewBuilder
    private var destination: some View {
        if let job = selected {
            JobDetailView(env: env, job: job) { updated in vm.upsert(updated) }
        } else {
            EmptyView()
        }
    }

    @ViewBuilder
    private var content: some View {
        if vm.jobs.isEmpty {
            if vm.isLoading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !vm.loadedFromServer {
                EmptyStateView(icon: "server.rack", title: "Нет данных от сервера",
                               message: "Задания появятся здесь, когда сервер Mantos станет доступен. Уже запущенные задания продолжают работать на сервере.")
            } else {
                EmptyStateView(icon: "hammer", title: "Заданий пока нет",
                               message: "Нажмите «+», опишите задачу — сервер выполнит её сам, даже если приложение закрыто.")
            }
        } else {
            List {
                if !vm.loadedFromServer {
                    Label("Показано сохранённое на устройстве — сервер не отвечает", systemImage: "icloud.slash")
                        .font(.footnote).foregroundColor(.secondary)
                }
                if let q = vm.queue, q.queued > 0 || q.running > 0 {
                    Label("Выполняется: \(q.running) · В очереди: \(q.queued)", systemImage: "list.number")
                        .font(.footnote).foregroundColor(.secondary)
                }
                if !vm.active.isEmpty {
                    Section("В работе") { ForEach(vm.active) { row($0) } }
                }
                if !vm.finished.isEmpty {
                    Section("Завершённые") { ForEach(vm.finished) { row($0) } }
                }
            }
            .listStyle(.insetGrouped)
            .refreshable { await vm.refresh() }
        }
    }

    private func row(_ job: Job) -> some View {
        Button { selected = job } label: { JobRow(job: job) }
            .foregroundColor(.primary)
            .swipeActions(edge: .trailing) {
                if job.status.isStoppable {
                    Button(role: .destructive) { Task { await vm.cancel(job) } } label: { Label("Стоп", systemImage: "stop.fill") }
                }
            }
    }
}

struct StatusBadge: View {
    let status: JobStatus
    var queuePosition: Int?

    var body: some View {
        HStack(spacing: 5) {
            if status == .running || status == .stopping { ProgressView().scaleEffect(0.7) }
            Text(text).font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(color.opacity(0.18), in: Capsule())
        .foregroundColor(color)
    }

    private var text: String {
        switch status {
        case .queued: return queuePosition.map { "В очереди · \($0)" } ?? "В очереди"
        case .running: return "Выполняется"
        case .stopping: return "Останавливается"
        case .succeeded: return "Готово"
        case .failed: return "Ошибка"
        case .cancelled: return "Остановлено"
        }
    }

    private var color: Color {
        switch status {
        case .queued: return .secondary
        case .running: return MantosTheme.accent
        case .stopping: return MantosTheme.warn
        case .succeeded: return MantosTheme.ok
        case .failed: return MantosTheme.bad
        case .cancelled: return MantosTheme.warn
        }
    }
}

struct JobRow: View {
    let job: Job
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(job.title ?? "Задание").font(.body.weight(.semibold)).lineLimit(2)
                Spacer(minLength: 8)
                StatusBadge(status: job.status, queuePosition: job.queuePosition)
            }
            HStack(spacing: 10) {
                Text(job.createdAt.shortDateTime)
                if let s = job.stats, (s.filesChanged ?? 0) > 0 {
                    Label("\(s.filesChanged ?? 0)", systemImage: "doc.text")
                    Text("+\(s.additions ?? 0)").foregroundColor(MantosTheme.ok)
                    Text("−\(s.deletions ?? 0)").foregroundColor(MantosTheme.bad)
                }
                if let t = job.stats?.tests, (t.failed ?? 0) > 0 {
                    Label("\(t.failed ?? 0)", systemImage: "xmark.octagon").foregroundColor(MantosTheme.bad)
                }
            }
            .font(.caption).foregroundColor(.secondary)
        }
        .padding(.vertical, 3)
    }
}

// MARK: - Новое задание

struct NewJobView: View {
    @ObservedObject var env: MantosEnvironment
    @StateObject private var vm: NewJobViewModel
    let onCreated: (Job) -> Void
    @Environment(\.presentationMode) private var presentation
    @State private var showImporter = false

    init(env: MantosEnvironment, onCreated: @escaping (Job) -> Void) {
        self.env = env
        self.onCreated = onCreated
        _vm = StateObject(wrappedValue: NewJobViewModel(env: env))
    }

    var body: some View {
        NavigationView {
            Form {
                Section("Задача") {
                    TextField("Название (необязательно)", text: $vm.title)
                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $vm.prompt).frame(minHeight: 160)
                        if vm.prompt.isEmpty {
                            Text("Опишите, что нужно сделать в проекте…")
                                .foregroundColor(Color(UIColor.placeholderText)).padding(.top, 8).padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                    }
                    if vm.prompt.count > env.maxPromptChars {
                        Text("Текст длиннее \(env.maxPromptChars) символов — он будет отправлен как файл.")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                }
                Section("Файлы") {
                    ForEach(vm.attachments) { a in
                        AttachmentChip(item: a) { vm.removeAttachment(a.id) }
                    }
                    Button { showImporter = true } label: { Label("Прикрепить файлы", systemImage: "paperclip") }
                }
                if !env.workspaces.isEmpty {
                    Section("Проект и проверка") {
                        if env.workspaces.count > 1 {
                            Picker("Проект", selection: $vm.workspaceID) {
                                ForEach(env.workspaces) { Text($0.name).tag($0.id) }
                            }
                        }
                        if let profiles = vm.workspace?.testProfiles, !profiles.isEmpty {
                            Picker("Запуск тестов", selection: $vm.testProfile) {
                                Text("Без тестов").tag("")
                                ForEach(profiles) { Text($0.title).tag($0.id) }
                            }
                        }
                    }
                }
                Section {
                    Text("Работа выполняется на сервере в отдельной копии проекта. Основная ветка не меняется — вы получите список изменений и patch.")
                        .font(.footnote).foregroundColor(.secondary)
                }
                if let e = vm.errorText {
                    Section { Text(e).foregroundColor(MantosTheme.bad).font(.footnote) }
                }
            }
            .navigationTitle("Новое задание")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { Button("Отмена") { presentation.wrappedValue.dismiss() } }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if vm.isSubmitting { ProgressView() } else {
                        Button("Запустить") {
                            Task { if let job = await vm.submit() { onCreated(job) } }
                        }
                        .disabled(!vm.canSubmit)
                    }
                }
            }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { r in
                if case .success(let urls) = r { vm.addFiles(urls) }
            }
        }
        .navigationViewStyle(.stack)
    }
}

// MARK: - Экран задания

struct JobDetailView: View {
    @ObservedObject var env: MantosEnvironment
    @StateObject private var vm: JobDetailViewModel
    let onUpdate: (Job) -> Void

    enum Tab: String, CaseIterable, Identifiable {
        case log = "Журнал", files = "Файлы", tests = "Тесты", result = "Итог"
        var id: String { rawValue }
    }
    @State private var tab: Tab = .log
    @State private var confirmStop = false
    @State private var shareURL: URL?
    @State private var showShare = false

    init(env: MantosEnvironment, job: Job, onUpdate: @escaping (Job) -> Void) {
        self.env = env
        self.onUpdate = onUpdate
        _vm = StateObject(wrappedValue: JobDetailViewModel(env: env, job: job))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Picker("", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 12).padding(.vertical, 8)

            switch tab {
            case .log: JobLogView(vm: vm)
            case .files: JobFilesView(vm: vm)
            case .tests: JobTestsView(vm: vm)
            case .result: JobResultView(vm: vm, onShare: sharePatch)
            }
        }
        .background(MantosTheme.background.ignoresSafeArea())
        .navigationTitle(vm.job.title ?? "Задание")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                if vm.status.isStoppable {
                    Button(role: .destructive) { confirmStop = true } label: { Label("Стоп", systemImage: "stop.circle.fill") }
                }
            }
        }
        .alert("Остановить задание?", isPresented: $confirmStop) {
            Button("Остановить", role: .destructive) { Task { await vm.cancelJob(); onUpdate(vm.job) } }
            Button("Не останавливать", role: .cancel) {}
        } message: { Text("Сервер прервёт работу агента. Уже сделанные изменения останутся в копии проекта.") }
        .alert("Ошибка", isPresented: Binding(get: { vm.actionError != nil }, set: { if !$0 { vm.actionError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(vm.actionError ?? "") }
        .sheet(isPresented: $showShare) { if let u = shareURL { ShareSheet(items: [u]) } }
        .task { await vm.start() }
        .onDisappear { vm.stop(); onUpdate(vm.job) }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                StatusBadge(status: vm.status, queuePosition: vm.job.queuePosition)
                if let p = vm.projection.phase ?? vm.job.phase, !vm.status.isTerminal {
                    Text(phaseTitle(p)).font(.caption).foregroundColor(.secondary)
                }
                Spacer()
            }
            if !vm.status.isTerminal {
                HStack(spacing: 6) {
                    Circle().fill(dotColor).frame(width: 8, height: 8)
                    Text(vm.followDescription).font(.caption).foregroundColor(.secondary)
                }
            }
            if let n = vm.notice { Text(n).font(.caption).foregroundColor(MantosTheme.warn) }
        }
        .padding(.horizontal, 14).padding(.top, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var dotColor: Color {
        switch vm.followState {
        case .streaming: return MantosTheme.ok
        case .connecting, .polling: return MantosTheme.warn
        default: return MantosTheme.bad
        }
    }

    private func phaseTitle(_ p: String) -> String {
        switch p {
        case "planning": return "Планирование"
        case "editing": return "Правка кода"
        case "testing": return "Тесты"
        case "finalizing": return "Завершение"
        default: return p
        }
    }

    private func sharePatch() {
        Task {
            if let url = await vm.patchFileURL() { shareURL = url; showShare = true }
            else { vm.actionError = "Не удалось получить patch с сервера." }
        }
    }
}

// MARK: Журнал

struct JobLogView: View {
    @ObservedObject var vm: JobDetailViewModel
    @State private var follow = true

    var body: some View {
        let logs = vm.projection.logs
        VStack(spacing: 0) {
            if logs.isEmpty && vm.projection.messages.isEmpty {
                EmptyStateView(icon: "text.alignleft",
                               title: vm.status.isTerminal ? "Журнал пуст" : "Жду вывод агента…",
                               message: vm.status == .queued ? "Задание ждёт своей очереди на сервере." : nil)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(logs) { entry in
                                Text(entry.text.trimmingCharacters(in: .newlines))
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundColor(color(entry.stream))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                                    .id(entry.id)
                            }
                            Color.clear.frame(height: 1).id("end")
                        }
                        .padding(.horizontal, 12).padding(.vertical, 8)
                    }
                    .onChange(of: logs.count) { _ in
                        if follow { proxy.scrollTo("end", anchor: .bottom) }
                    }
                }
                HStack {
                    Toggle("Следить за концом", isOn: $follow).font(.footnote)
                    Button { UIPasteboard.general.string = vm.projection.logText } label: { Image(systemName: "doc.on.doc") }
                        .accessibilityLabel("Скопировать лог")
                }
                .padding(.horizontal, 14).padding(.vertical, 6)
            }
        }
    }

    private func color(_ stream: String) -> Color {
        switch stream {
        case "stderr": return MantosTheme.bad
        case "agent": return MantosTheme.accent
        case "system": return .secondary
        default: return .primary
        }
    }
}

// MARK: Файлы

struct JobFilesView: View {
    @ObservedObject var vm: JobDetailViewModel

    private struct Row: Identifiable {
        var id: String { path }
        let path: String, change: String, additions: Int, deletions: Int
    }

    private var rows: [Row] {
        if let c = vm.changes {
            return c.files.map { Row(path: $0.path, change: $0.change, additions: $0.additions ?? 0, deletions: $0.deletions ?? 0) }
        }
        return vm.projection.files.map { Row(path: $0.path, change: $0.change, additions: $0.additions, deletions: $0.deletions) }
    }

    var body: some View {
        if rows.isEmpty {
            EmptyStateView(icon: "doc.text.magnifyingglass",
                           title: vm.status.isTerminal ? "Файлы не менялись" : "Изменений пока нет",
                           message: "Здесь появятся файлы, которые изменил агент.")
        } else {
            List(rows) { r in
                NavigationLink(destination: DiffView(vm: vm, path: r.path)) {
                    HStack {
                        Image(systemName: icon(r.change)).foregroundColor(color(r.change))
                        Text(r.path).font(.system(size: 13, design: .monospaced)).lineLimit(2)
                        Spacer()
                        Text("+\(r.additions)").foregroundColor(MantosTheme.ok).font(.caption)
                        Text("−\(r.deletions)").foregroundColor(MantosTheme.bad).font(.caption)
                    }
                }
            }
            .listStyle(.plain)
            .refreshable { await vm.loadResults(force: true) }
        }
    }

    private func icon(_ c: String) -> String {
        switch c {
        case "added": return "plus.square.fill"
        case "deleted": return "minus.square.fill"
        case "renamed": return "arrow.right.square.fill"
        default: return "pencil.circle.fill"
        }
    }
    private func color(_ c: String) -> Color {
        switch c {
        case "added": return MantosTheme.ok
        case "deleted": return MantosTheme.bad
        default: return MantosTheme.accent
        }
    }
}

struct DiffView: View {
    @ObservedObject var vm: JobDetailViewModel
    let path: String
    @State private var text: String?
    @State private var failed = false

    var body: some View {
        Group {
            if let t = text {
                ScrollView([.vertical, .horizontal]) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(t.split(separator: "\n", omittingEmptySubsequences: false).enumerated()), id: \.offset) { _, line in
                            Text(String(line).isEmpty ? " " : String(line))
                                .font(.system(size: 12, design: .monospaced))
                                .padding(.horizontal, 8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(background(String(line)))
                        }
                    }
                    .textSelection(.enabled)
                    .padding(.vertical, 6)
                }
            } else if failed {
                EmptyStateView(icon: "wifi.exclamationmark", title: "Не удалось загрузить diff")
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle((path as NSString).lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if let d = await vm.diff(for: path) { text = d } else { failed = true }
        }
    }

    private func background(_ line: String) -> Color {
        if line.hasPrefix("@@") { return MantosTheme.accent.opacity(0.18) }
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return MantosTheme.ok.opacity(0.18) }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return MantosTheme.bad.opacity(0.18) }
        return .clear
    }
}

// MARK: Тесты

struct JobTestsView: View {
    @ObservedObject var vm: JobDetailViewModel

    var body: some View {
        let runs = vm.testRuns
        let live = vm.projection.tests
        let sums = vm.projection.testSummaries
        if runs.isEmpty && live.isEmpty && sums.isEmpty {
            EmptyStateView(icon: "checkmark.seal", title: "Результатов тестов пока нет",
                           message: vm.status.isTerminal ? "Для этого задания тесты не запускались." : "Они появятся, когда агент дойдёт до проверки.")
        } else {
            List {
                if !runs.isEmpty {
                    ForEach(runs) { run in
                        Section(header: Text("Запуск: \(run.profile)")) {
                            HStack {
                                Image(systemName: run.status == "passed" ? "checkmark.circle.fill" : "xmark.octagon.fill")
                                    .foregroundColor(run.status == "passed" ? MantosTheme.ok : MantosTheme.bad)
                                Text("Прошло \(run.passed ?? 0) · Упало \(run.failed ?? 0) · Пропущено \(run.skipped ?? 0)")
                                    .font(.subheadline)
                            }
                            ForEach(run.cases ?? []) { c in caseRow(name: c.name, outcome: c.outcome, message: c.message) }
                            if let tail = run.outputTail, !tail.isEmpty {
                                DisclosureGroup("Вывод тестов") {
                                    Text(tail).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                                }
                            }
                        }
                    }
                } else {
                    ForEach(sums) { s in
                        Section(header: Text("Запуск: \(s.profile ?? "тесты")")) {
                            Text("Прошло \(s.passed) · Упало \(s.failed) · Пропущено \(s.skipped)").font(.subheadline)
                        }
                    }
                    if !live.isEmpty {
                        Section("Тесты") { ForEach(live) { t in caseRow(name: t.name, outcome: t.outcome, message: t.message) } }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .refreshable { await vm.loadResults(force: true) }
        }
    }

    private func caseRow(name: String, outcome: String, message: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: outcome == "passed" ? "checkmark.circle" : outcome == "skipped" ? "minus.circle" : "xmark.circle.fill")
                    .foregroundColor(outcome == "passed" ? MantosTheme.ok : outcome == "skipped" ? .secondary : MantosTheme.bad)
                Text(name).font(.system(size: 12, design: .monospaced))
            }
            if let m = message, !m.isEmpty { Text(m).font(.caption).foregroundColor(MantosTheme.bad) }
        }
    }
}

// MARK: Итог

struct JobResultView: View {
    @ObservedObject var vm: JobDetailViewModel
    let onShare: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if vm.status.isTerminal {
                    if let s = vm.job.summary ?? vm.projection.summary {
                        Text(s).textSelection(.enabled)
                    } else if vm.status == .succeeded {
                        Text("Задание выполнено.").foregroundColor(.secondary)
                    }
                    if let e = vm.job.error?.message ?? vm.projection.errorMessage {
                        Label(e, systemImage: "exclamationmark.triangle.fill").foregroundColor(MantosTheme.bad).font(.subheadline)
                    }
                } else {
                    Text("Итог появится после завершения задания. Оно выполняется на сервере — приложение можно закрыть.")
                        .foregroundColor(.secondary)
                }
                if let s = vm.job.stats {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Изменения: файлов \(s.filesChanged ?? 0), +\(s.additions ?? 0) / −\(s.deletions ?? 0)")
                        if let t = s.tests { Text("Тесты: прошло \(t.passed ?? 0), упало \(t.failed ?? 0), пропущено \(t.skipped ?? 0)") }
                    }
                    .font(.footnote).foregroundColor(.secondary)
                }
                if let b = vm.job.branch {
                    Label(b, systemImage: "arrow.triangle.branch").font(.system(size: 12, design: .monospaced)).foregroundColor(.secondary)
                    Text("Это отдельная копия на сервере. Основная ветка проекта не изменялась.").font(.footnote).foregroundColor(.secondary)
                }
                if vm.status.isTerminal, (vm.job.stats?.filesChanged ?? vm.projection.files.count) > 0 {
                    Button(action: onShare) { Label("Поделиться patch", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.bordered)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
