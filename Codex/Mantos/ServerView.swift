import SwiftUI
import UIKit
import MantosKit

@MainActor
final class ServerViewModel: ObservableObject {
    @Published private(set) var stats: Stats?
    @Published private(set) var errorText: String?
    @Published private(set) var updatedAt: Date?
    private let env: MantosEnvironment
    private var task: Task<Void, Never>?

    init(env: MantosEnvironment) { self.env = env }

    func start() {
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.load()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    func stop() { task?.cancel(); task = nil }

    func load() async {
        guard let client = env.client else { stats = nil; errorText = nil; return }
        do {
            stats = try await client.stats()
            updatedAt = Date()
            errorText = nil
        } catch {
            // Старые показания не выдаём за актуальные: при ошибке значений нет.
            stats = nil
            errorText = (error as? MantosError)?.userMessage ?? "Не удалось получить статистику."
        }
    }
}

struct ServerView: View {
    @ObservedObject var env: MantosEnvironment
    @StateObject private var vm: ServerViewModel
    var openSettings: () -> Void

    init(env: MantosEnvironment, openSettings: @escaping () -> Void) {
        self.env = env
        self.openSettings = openSettings
        _vm = StateObject(wrappedValue: ServerViewModel(env: env))
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                ConnectionBanner(env: env, openSettings: openSettings)
                if let s = vm.stats {
                    ScrollView {
                        VStack(spacing: 12) {
                            modelCard(s)
                            gpuCard(s)
                            resourceCard(title: "Процессор", icon: "cpu", rows: cpuRows(s))
                            resourceCard(title: "Память (RAM)", icon: "memorychip", rows: ramRows(s))
                            resourceCard(title: "Диск", icon: "internaldrive", rows: diskRows(s))
                            if let q = s.queue {
                                infoCard(title: "Очередь заданий", icon: "list.number",
                                         text: "Выполняется: \(q.running ?? 0) · Ждут: \(q.queued ?? 0)")
                            }
                            if let t = vm.updatedAt {
                                Text("Обновлено в \(t.shortTime)").font(.caption).foregroundColor(.secondary)
                            }
                        }
                        .padding(12)
                    }
                } else if !env.canStats && env.status.isOnline {
                    EmptyStateView(icon: "lock", title: "Нет доступа к статистике",
                                   message: "У этого API-ключа нет права stats.")
                } else {
                    EmptyStateView(icon: "chart.bar", title: "Нет данных от сервера",
                                   message: vm.errorText ?? "Показатели GPU, RAM и диска появятся, когда сервер Mantos станет доступен.")
                }
            }
            .background(MantosTheme.background.ignoresSafeArea())
            .navigationTitle("Сервер")
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(.stack)
        .onAppear { vm.start() }
        .onDisappear { vm.stop() }
    }

    // MARK: Карточки

    private func modelCard(_ s: Stats) -> some View {
        let m = s.model ?? env.status.health?.model
        return card(title: "Модель", icon: "brain") {
            if let m = m {
                row("Название", m.name)
                HStack {
                    Text("Доступность").foregroundColor(.secondary)
                    Spacer()
                    Label(m.available ? "Доступна" : "Недоступна", systemImage: m.available ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundColor(m.available ? MantosTheme.ok : MantosTheme.bad)
                }.font(.subheadline)
                if let loaded = m.loaded { row("Загружена в память", loaded ? "да" : "нет") }
                if let l = m.latencyMs { row("Отклик", "\(l) мс") }
            } else {
                Text("—").foregroundColor(.secondary)
            }
            if let t = s.ollamaTunnel {
                row("Связь с GPU-сервером", t.reachable ? "есть" : "нет")
            }
        }
    }

    private func gpuCard(_ s: Stats) -> some View {
        card(title: s.gpu?.name ?? "Видеокарта", icon: "bolt.fill") {
            if let g = s.gpu {
                bar("Загрузка", g.utilizationPct, max: 100, text: g.utilizationPct.map { "\(Int($0.rounded())) %" })
                bar("Видеопамять", g.memoryUsedMb, max: g.memoryTotalMb,
                    text: mbText(g.memoryUsedMb, g.memoryTotalMb))
                if let t = g.temperatureC { row("Температура", "\(Int(t.rounded())) °C") }
                if let p = g.powerW { row("Мощность", "\(Int(p.rounded())) Вт") }
            } else {
                Text("Данные GPU недоступны").foregroundColor(.secondary).font(.subheadline)
            }
        }
    }

    private func cpuRows(_ s: Stats) -> [AnyView] {
        guard let c = s.cpu else { return [AnyView(Text("—").foregroundColor(.secondary))] }
        var rows: [AnyView] = [AnyView(bar("Загрузка", c.utilizationPct, max: 100, text: c.utilizationPct.map { "\(Int($0.rounded())) %" }))]
        if let l = c.load1 { rows.append(AnyView(row("Load (1 мин)", String(format: "%.2f", l)))) }
        return rows
    }

    private func ramRows(_ s: Stats) -> [AnyView] {
        guard let r = s.ram else { return [AnyView(Text("—").foregroundColor(.secondary))] }
        return [AnyView(bar("Использовано", r.usedMb, max: r.totalMb, text: mbText(r.usedMb, r.totalMb)))]
    }

    private func diskRows(_ s: Stats) -> [AnyView] {
        guard let d = s.disk else { return [AnyView(Text("—").foregroundColor(.secondary))] }
        var text: String?
        if let u = d.usedGb, let t = d.totalGb { text = String(format: "%.1f из %.1f ГБ", u, t) }
        return [AnyView(bar(d.label ?? "Занято", d.usedGb, max: d.totalGb, text: text))]
    }

    private func resourceCard(title: String, icon: String, rows: [AnyView]) -> some View {
        card(title: title, icon: icon) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, r in r }
        }
    }

    private func infoCard(title: String, icon: String, text: String) -> some View {
        card(title: title, icon: icon) { Text(text).font(.subheadline) }
    }

    private func card<Content: View>(title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: icon).font(.subheadline.weight(.semibold))
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MantosTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack { Text(title).foregroundColor(.secondary); Spacer(); Text(value) }.font(.subheadline)
    }

    /// Полоса показателя. Нет значения → «—», а не 0 и не выдуманное число.
    private func bar(_ title: String, _ value: Double?, max: Double?, text: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack { Text(title).foregroundColor(.secondary); Spacer(); Text(text ?? "—") }.font(.subheadline)
            if let v = value, let m = max, m > 0 {
                let f = min(Swift.max(v / m, 0), 1)
                ProgressView(value: f).tint(f > 0.9 ? MantosTheme.bad : f > 0.75 ? MantosTheme.warn : MantosTheme.accent)
            } else {
                ProgressView(value: 0).opacity(0.25)
            }
        }
    }

    private func mbText(_ used: Double?, _ total: Double?) -> String? {
        guard let u = used, let t = total else { return nil }
        return String(format: "%.1f из %.1f ГБ", u / 1024, t / 1024)
    }
}
