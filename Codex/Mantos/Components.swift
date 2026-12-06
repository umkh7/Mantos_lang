import SwiftUI
import UIKit
import MantosKit

// Общие небольшие элементы раздела Mantos.

enum MantosTheme {
    static let accent = Color(red: 0.36, green: 0.45, blue: 0.98)
    static let ok = Color.green
    static let warn = Color.orange
    static let bad = Color.red
    static var card: Color { Color(UIColor.secondarySystemBackground) }
    static var background: Color { Color(AppConfig.background) }
}

/// Плашка состояния подключения. Показывается, пока сервер не отвечает или не настроен —
/// никаких демо-данных вместо этого.
struct ConnectionBanner: View {
    @ObservedObject var env: MantosEnvironment
    var openSettings: (() -> Void)?

    var body: some View {
        let s = env.status
        if s.isOnline && s.modelAvailable && s.health?.status != "degraded" {
            EmptyView()
        } else {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon(s)).foregroundColor(color(s)).font(.system(size: 18, weight: .semibold))
                VStack(alignment: .leading, spacing: 3) {
                    Text(s.title).font(.subheadline.weight(.semibold))
                    if let d = s.detail { Text(d).font(.footnote).foregroundColor(.secondary) }
                    if case .online(let h) = s, !h.model.available {
                        Text("Сервер доступен, но модель «\(h.model.name)» сейчас не отвечает.")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if s == .notConfigured || s == .unauthorized, let open = openSettings {
                    Button("Настройки", action: open).font(.footnote.weight(.semibold))
                } else if s != .checking {
                    Button("Повторить") { env.refreshHealth() }.font(.footnote.weight(.semibold))
                }
            }
            .padding(12)
            .glassSurface(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.top, 6)
        }
    }

    private func icon(_ s: ConnectionStatus) -> String {
        switch s {
        case .checking: return "arrow.triangle.2.circlepath"
        case .online: return "exclamationmark.triangle.fill"
        case .notConfigured: return "gearshape.fill"
        default: return "wifi.exclamationmark"
        }
    }

    private func color(_ s: ConnectionStatus) -> Color {
        switch s {
        case .checking: return .secondary
        case .online: return MantosTheme.warn
        default: return MantosTheme.bad
        }
    }
}

struct EmptyStateView: View {
    let icon: String
    let title: String
    var message: String?
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 40)).foregroundColor(.secondary)
            Text(title).font(.headline).multilineTextAlignment(.center)
            if let m = message {
                Text(m).font(.subheadline).foregroundColor(.secondary).multilineTextAlignment(.center)
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

/// Многострочное поле ввода: растёт по содержимому до maxHeight, без ограничений на длину текста.
struct GrowingTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    var placeholder: String
    var maxHeight: CGFloat = 160

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let v = UITextView()
        v.delegate = context.coordinator
        v.backgroundColor = .clear
        v.font = UIFont.preferredFont(forTextStyle: .body)
        v.adjustsFontForContentSizeCategory = true
        v.textContainerInset = UIEdgeInsets(top: 8, left: 4, bottom: 8, right: 4)
        v.autocorrectionType = .default
        v.isScrollEnabled = true
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let label = UILabel()
        label.text = placeholder
        label.font = v.font
        label.textColor = .placeholderText
        label.translatesAutoresizingMaskIntoConstraints = false
        label.tag = 7
        v.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 9),
            label.topAnchor.constraint(equalTo: v.topAnchor, constant: 8)
        ])
        return v
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if uiView.text != text { uiView.text = text }
        uiView.viewWithTag(7)?.isHidden = !text.isEmpty
        recalc(uiView)
    }

    fileprivate func recalc(_ v: UITextView) {
        let fit = v.sizeThatFits(CGSize(width: max(v.bounds.width, 100), height: .greatestFiniteMagnitude)).height
        let h = min(max(fit, 40), maxHeight)
        if abs(h - height) > 0.5 { DispatchQueue.main.async { self.height = h } }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: GrowingTextView
        init(_ p: GrowingTextView) { parent = p }
        func textViewDidChange(_ tv: UITextView) {
            parent.text = tv.text
            tv.viewWithTag(7)?.isHidden = !tv.text.isEmpty
            parent.recalc(tv)
        }
    }
}

func dismissKeyboard() {
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}

func formatBytes(_ n: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
}

extension Date {
    var shortTime: String {
        let f = DateFormatter(); f.dateStyle = .none; f.timeStyle = .medium
        return f.string(from: self)
    }
    var shortDateTime: String {
        let f = DateFormatter(); f.dateStyle = .short; f.timeStyle = .short
        return f.string(from: self)
    }
}
