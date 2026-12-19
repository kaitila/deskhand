import DeskhandCore
import SwiftUI

/// What the bubbles beside the blob say. They come when there is something to say and leave by themselves.
@MainActor
final class HUD: ObservableObject {
    struct Chip: Identifiable, Equatable { let id: Int; var text: String; var state: Job.State }
    @Published var words = ""          // What you are saying right now.
    @Published var reply = ""
    @Published var chips: [Chip] = []
    @Published var right = true
    @Published var below = true
    /// A question stays up while you answer it.
    var holdReply = false { didSet { if oldValue, !holdReply { hush() } } }
    private var hideWords: Task<Void, Never>?, hideReply: Task<Void, Never>?, hideChips: Task<Void, Never>?

    func hearing(_ s: String) {
        hideWords?.cancel()
        if s.isEmpty { set { self.words = "" }; return }
        if words.isEmpty, !holdReply { hideReply?.cancel(); set { self.reply = ""; self.words = s } } else { set { self.words = s } }
        hideWords = after(1.6) { $0.words = "" }
    }
    /// Once filed, the words live on as a task, so the caption can go.
    func filed() { hideWords = after(0.35) { $0.words = "" } }

    func say(_ s: String, important: Bool) {
        hideReply?.cancel()
        set { self.reply = s }
        // Long enough to read twice, so it neither vanishes too soon nor lingers.
        let reading = Double(s.split(separator: " ").count) * 0.42
        hideReply = after(important ? 3.5 + reading : 1.8 + reading * 0.6) { if !$0.holdReply { $0.reply = "" } }
    }
    func hush() { hideReply?.cancel(); set { self.reply = "" } }

    func show(_ jobs: [Job]) {
        let now = Date()
        let live = jobs.filter { $0.state == .doing || $0.state == .waiting || ($0.state != .dropped && $0.ended.map { now.timeIntervalSince($0) < 2.5 } ?? false) }.suffix(5)
        let next = live.map { Chip(id: $0.id, text: $0.text.replacingOccurrences(of: "\n", with: " "), state: $0.state) }
        guard next != chips else { return }
        set { self.chips = next }
        // Shown when something changes, then out of the way. The agent's own cursor says what it is doing.
        hideChips?.cancel()
        hideChips = after(live.contains { $0.state == .waiting } ? 4.5 : 2.6) { $0.chips = [] }
    }

    private func set(_ f: () -> Void) { withAnimation(.spring(duration: 0.28, bounce: 0.18), f) }
    private func after(_ s: Double, _ f: @escaping (HUD) -> Void) -> Task<Void, Never> {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(s))
            guard !Task.isCancelled, let self else { return }
            self.set { f(self) }
        }
    }
}

struct HUDView: View {
    static let size = CGSize(width: 380, height: 300)
    @ObservedObject var hud: HUD

    var body: some View {
        let side: HorizontalAlignment = hud.right ? .leading : .trailing
        VStack(alignment: side, spacing: 6) {
            if !hud.below { Spacer(minLength: 0) }
            if !hud.words.isEmpty { bubble(hud.words, .system(size: 15, weight: .medium), lines: 4, head: true).opacity(0.98).transition(.scale(scale: 0.9, anchor: anchor).combined(with: .opacity)) }
            if !hud.reply.isEmpty { bubble(hud.reply, .system(size: 14), lines: 8).transition(.scale(scale: 0.9, anchor: anchor).combined(with: .opacity)) }
            ForEach(hud.chips) { c in
                HStack(spacing: 7) {
                    icon(c.state).frame(width: 12)
                    Text(c.text).lineLimit(1).truncationMode(.tail).strikethrough(c.state == .done, color: .white.opacity(0.5))
                }
                .font(.system(size: 12.5, weight: c.state == .doing ? .semibold : .regular))
                .foregroundStyle(.white.opacity(c.state == .waiting || c.state == .done ? 0.72 : 1))
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().fill(c.state == .doing ? Color(red: 0.36, green: 0.2, blue: 0.86).opacity(0.94) : Color(white: 0.1).opacity(0.84)))
                .transition(.scale(scale: 0.92, anchor: anchor).combined(with: .opacity))
            }
            if hud.below { Spacer(minLength: 0) }
        }
        .frame(width: Self.size.width, height: Self.size.height, alignment: hud.right ? .leading : .trailing)
        .environment(\.colorScheme, .dark)
    }

    private var anchor: UnitPoint { hud.right ? (hud.below ? .topLeading : .bottomLeading) : (hud.below ? .topTrailing : .bottomTrailing) }
    private func bubble(_ s: String, _ font: Font, lines: Int, head: Bool = false) -> some View {
        Text(s).font(font).foregroundStyle(.white).lineLimit(lines).truncationMode(head ? .head : .tail)
            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color(white: 0.09).opacity(0.88)))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.12)))
    }
    @ViewBuilder private func icon(_ s: Job.State) -> some View {
        switch s {
        case .doing: Image(systemName: "circle.dotted").symbolEffect(.rotate)
        case .waiting: Image(systemName: "circle").foregroundStyle(.white.opacity(0.6))
        case .done: Image(systemName: "checkmark").foregroundStyle(.green)
        case .failed: Image(systemName: "exclamationmark").foregroundStyle(.orange)
        case .dropped: Image(systemName: "minus")
        }
    }
}

/// The one thing that takes a click: yes or no, right where the agent's cursor is waiting.
struct ApprovalView: View {
    let question: String
    let answer: (Bool) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(question).font(.system(size: 14, weight: .medium)).foregroundStyle(.white).lineLimit(7).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                button("Go ahead", Color(red: 0.96, green: 0.46, blue: 0.08), true)
                button("Don't", Color(white: 0.3), false)
                Text("or just say it").font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
            }
        }
        .padding(14).frame(width: 300, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(white: 0.09).opacity(0.95)))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color(red: 0.96, green: 0.46, blue: 0.08).opacity(0.7), lineWidth: 1.5))
        .environment(\.colorScheme, .dark)
    }
    private func button(_ t: String, _ c: Color, _ yes: Bool) -> some View {
        Button { answer(yes) } label: { Text(t).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white).padding(.horizontal, 12).padding(.vertical, 6).background(Capsule().fill(c)) }.buttonStyle(.plain)
    }
}

struct TypeView: View {
    let prompt: String
    let submit: (String) -> Void
    let close: () -> Void
    @State private var text = ""
    @FocusState private var focused: Bool
    var body: some View {
        TextField(prompt, text: $text)
            .textFieldStyle(.plain).font(.system(size: 15)).foregroundStyle(.white).focused($focused)
            .onSubmit { let t = text.trimmingCharacters(in: .whitespacesAndNewlines); text = ""; t.isEmpty ? close() : submit(t) }
            .onExitCommand(perform: close)
            .padding(.horizontal, 16).padding(.vertical, 11).frame(width: 380)
            .background(Capsule().fill(Color(white: 0.09).opacity(0.94))).overlay(Capsule().strokeBorder(.white.opacity(0.16)))
            .environment(\.colorScheme, .dark)
            .onAppear { focused = true }
    }
}
