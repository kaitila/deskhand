import AppKit
import Carbon.HIToolbox
import DeskhandCore
import SwiftUI

/// What the bar shows, and the agent's way of talking to the user.
@MainActor
final class Bar: ObservableObject, @preconcurrency AgentUI {
    enum Phase: Equatable { case ready, listening, working, confirming(String), asking(String) }

    @Published var phase = Phase.ready
    @Published var text = ""
    @Published var steps: [String] = []
    @Published var answer = ""
    @Published var failed = false
    @Published var appName = ""

    private var target: pid_t?
    private var agent: Agent?
    private var checker: Checker?
    private var listener: Listener?
    private var quiet: Task<Void, Never>?
    private var unload: Task<Void, Never>?
    private var pendingConfirm: CheckedContinuation<Bool, Never>?
    private var pendingAnswer: CheckedContinuation<String?, Never>?
    private var kill: KillSwitch?

    var busy: Bool { phase != .ready && phase != .listening }

    // MARK: Opening

    func open(over app: NSRunningApplication?) {
        if busy { return }
        target = app?.processIdentifier
        appName = app?.localizedName ?? ""
        text = ""; steps = []; answer = ""; failed = false
        if !AXIsProcessTrusted() {
            AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            fail("Turn on Deskhand under System Settings > Privacy & Security > Accessibility, then try again."); return
        }
        load()
        listen()
    }

    /// Models load while the user is still talking and are dropped after five idle minutes, so an idle Deskhand costs almost no memory.
    private func load() {
        unload?.cancel()
        if kill == nil { kill = KillSwitch { [weak self] in DispatchQueue.main.async { self?.stop() } } }
        if checker == nil { checker = try? Checker() }
        if agent == nil { agent = Agent(hands: Hands(), checker: checker, ui: self, planner: { try ClaudePlanner() }) }
        agent?.checker = checker
        agent?.warmUp()
    }

    private func scheduleUnload() {
        unload?.cancel()
        unload = Task { [weak self] in
            try? await Task.sleep(for: .seconds(300))
            guard !Task.isCancelled, let self, !self.busy else { return }
            self.checker?.stop(); self.checker = nil; self.agent = nil
        }
    }

    // MARK: Listening

    func listen() {
        let l = Listener()
        listener = l; phase = .listening
        Task { [weak self] in
            guard let self else { return }
            do {
                try await l.start { [weak self] heard in DispatchQueue.main.async { self?.heard(heard, from: l) } }
                if self.listener !== l { await l.stop() }
            } catch {
                guard self.listener === l else { return }
                self.listener = nil; self.phase = .ready
                self.steps = ["\(error). You can type instead."]
            }
        }
    }

    private func heard(_ s: String, from l: Listener) {
        guard listener === l, phase == .listening else { return }
        text = s.trimmingCharacters(in: .whitespaces)
        quiet?.cancel()
        guard !text.isEmpty else { return }
        quiet = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1300))
            if !Task.isCancelled { self?.submit() }
        }
    }

    func stopListening() {
        quiet?.cancel()
        if let l = listener { listener = nil; Task { await l.stop() } }
        if phase == .listening { phase = .ready }
    }

    // MARK: Running

    func submit() {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if case .asking = phase {
            guard !words.isEmpty else { return }
            text = ""; phase = .working
            pendingAnswer?.resume(returning: words); pendingAnswer = nil
            return
        }
        stopListening()
        guard !words.isEmpty, !busy else { return }
        if agent == nil { load() }
        guard let agent else { return }
        steps = []; answer = ""; failed = false; phase = .working
        let target = target
        Task.detached {
            let r = await agent.run(words, in: target)
            await self.finished(r)
        }
    }

    private func finished(_ r: Outcome) {
        phase = .ready; text = ""
        answer = r.message; failed = !r.ok
        agent?.warmUp()
        scheduleUnload()
    }

    private func fail(_ s: String) { answer = s; failed = true; phase = .ready }

    func stop() {
        stopListening()
        agent?.stop()
        resolve(false)
        pendingAnswer?.resume(returning: nil); pendingAnswer = nil
    }

    func resolve(_ yes: Bool) {
        guard let c = pendingConfirm else { return }
        pendingConfirm = nil; phase = .working
        c.resume(returning: yes)
    }

    #if DEBUG
    /// Runs a goal through the bar without showing it, and answers no to every approval.
    func rehearse(_ goal: String, in app: NSRunningApplication) async {
        target = app.processIdentifier
        load(); text = goal; submit()
        var last = Phase.ready
        repeat {
            if phase != last { last = phase; print("phase:", phase) }
            if case .confirming = phase { resolve(false) }
            if case .asking = phase { stop() }
            try? await Task.sleep(for: .milliseconds(10))
        } while phase != .ready
        print("steps:", steps, "\nanswer:", answer, "\nfailed:", failed, "ready for the next one:", agent != nil)
        checker?.stop()
    }
    #endif

    // MARK: AgentUI. Called from the agent's own thread.

    nonisolated func show(_ event: AgentEvent) {
        DispatchQueue.main.async {
            switch event {
            case .step(let s): self.steps = (self.steps + [s.replacingOccurrences(of: "\n", with: " ")]).suffix(4)
            case .problem(let s): self.steps = (self.steps + ["⚠︎ " + s]).suffix(4)
            case .said(let s): self.answer += (self.answer.isEmpty ? "" : "\n") + s
            case .detail: break
            }
        }
    }
    func confirm(_ action: String) async -> Bool {
        phase = .confirming(action)
        return await withCheckedContinuation { pendingConfirm = $0 }
    }
    func ask(_ question: String) async -> String? {
        phase = .asking(question); text = ""
        return await withCheckedContinuation { pendingAnswer = $0 }
    }
}

struct BarView: View {
    @ObservedObject var bar: Bar
    let close: () -> Void
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                icon.frame(width: 22)
                TextField(prompt, text: $bar.text)
                    .textFieldStyle(.plain).font(.system(size: 17)).focused($typing)
                    .disabled(bar.phase == .working || confirming)
                    .onSubmit { bar.submit() }
                    .onKeyPress { _ in if bar.phase == .listening { bar.stopListening() }; return .ignored }
                if bar.busy { Button("Stop", action: bar.stop).help("Esc Esc works from any app") }
                else if !bar.appName.isEmpty { Text(bar.appName).font(.callout).foregroundStyle(.secondary) }
            }
            if !bar.steps.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(bar.steps.enumerated()), id: \.offset) { i, s in
                        Text(s).lineLimit(1).truncationMode(.middle).foregroundStyle(i == bar.steps.count - 1 && bar.phase == .working ? .primary : .secondary)
                    }
                }.font(.callout)
            }
            switch bar.phase {
            case .confirming(let action):
                HStack {
                    Text("May I \(action)?").fontWeight(.medium).lineLimit(4)
                    Spacer()
                    Button("Don't") { bar.resolve(false) }
                    Button("Go ahead") { bar.resolve(true) }.buttonStyle(.borderedProminent)
                }
            case .asking(let q): Text(q).fontWeight(.medium)
            default:
                if !bar.answer.isEmpty {
                    Text(bar.answer).foregroundStyle(bar.failed ? .orange : .primary).textSelection(.enabled).lineLimit(12)
                }
            }
        }
        .padding(16).frame(width: 560, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.separator))
        .fixedSize(horizontal: false, vertical: true)
        .onExitCommand { if bar.busy { bar.stop() } else { bar.stopListening(); close() } }
        .onChange(of: bar.phase) { if case .asking = bar.phase { typing = true } }
        .onAppear { typing = true }
    }

    private var confirming: Bool { if case .confirming = bar.phase { true } else { false } }
    private var prompt: String {
        switch bar.phase {
        case .listening: "Listening… or type"
        case .working: "Working…"
        case .confirming: "Waiting for you"
        case .asking: "Your answer"
        case .ready: "What should I do?"
        }
    }
    @ViewBuilder private var icon: some View {
        switch bar.phase {
        case .listening: Image(systemName: "waveform").foregroundStyle(.red).symbolEffect(.variableColor.iterative)
        case .working: ProgressView().controlSize(.small)
        case .confirming: Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
        case .asking: Image(systemName: "questionmark.bubble.fill").foregroundStyle(.blue)
        case .ready: Image(systemName: bar.failed ? "exclamationmark.triangle.fill" : bar.answer.isEmpty ? "cursorarrow" : "checkmark.circle.fill")
                .foregroundStyle(bar.failed ? .orange : bar.answer.isEmpty ? .secondary : .green)
        }
    }
}

/// Takes typing without taking the front spot away from the app being worked on.
final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    /// Grows downwards, so the text field stays where it is.
    override func setFrame(_ r: NSRect, display: Bool) {
        var r = r
        if r.height != frame.height { r.origin.y = frame.maxY - r.height }
        super.setFrame(r, display: display)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let bar = Bar()
    private var panel: FloatingPanel!
    private var status: NSStatusItem!
    private var hotKey: EventHotKeyRef?

    func applicationDidFinishLaunching(_: Notification) {
        _ = KeyCombo("cmd+a") // Reads the keyboard layout on the main thread.
        let host = NSHostingController(rootView: BarView(bar: bar, close: { [weak self] in self?.panel.orderOut(nil) }))
        host.sizingOptions = .preferredContentSize
        panel = FloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 60), styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.contentViewController = host
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.level = .floating; panel.hidesOnDeactivate = false; panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.image = NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: "Deskhand")
        let menu = NSMenu()
        menu.addItem(withTitle: "Open (⌃⌥Space)", action: #selector(toggle), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Deskhand", action: #selector(NSApplication.terminate), keyEquivalent: "q")
        status.menu = menu

        #if DEBUG
        let args = CommandLine.arguments
        if args.count == 4, args[1] == "--try", let app = Hands.running(named: args[2]) { Task { await bar.rehearse(args[3], in: app); exit(0) }; return }
        if let i = CommandLine.arguments.firstIndex(of: "--render"), i + 1 < CommandLine.arguments.count { render(to: CommandLine.arguments[i + 1]); return }
        #endif

        var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, me in
            let d = Unmanaged<AppDelegate>.fromOpaque(me!).takeUnretainedValue()
            DispatchQueue.main.async { d.toggle() }
            return noErr
        }, 1, &kind, Unmanaged.passUnretained(self).toOpaque(), nil)
        let r = RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey | optionKey), EventHotKeyID(signature: 0x4445_534B, id: 1), GetApplicationEventTarget(), 0, &hotKey)
        if r != noErr { NSLog("Control-Option-Space is taken by another app; use the menu bar icon.") }
    }

    @objc func toggle() {
        if panel.isVisible, !bar.busy { bar.stopListening(); panel.orderOut(nil); return }
        let front = NSWorkspace.shared.frontmostApplication
        bar.open(over: front?.processIdentifier == getpid() ? nil : front)
        if let s = NSScreen.main?.visibleFrame { panel.setFrameTopLeftPoint(NSPoint(x: s.midX - 280, y: s.maxY - 80)) }
        panel.makeKeyAndOrderFront(nil)
    }

    #if DEBUG
    /// Draws each state to a PNG without showing anything, to check the design.
    private func render(to folder: String) {
        let states: [(String, () -> Void)] = [
            ("1-listening", { self.bar.phase = .listening; self.bar.text = "draft an email to Sam about"; self.bar.appName = "Mail" }),
            ("2-working", { self.bar.phase = .working; self.bar.text = "draft an email to Sam about lunch"; self.bar.steps = ["type \"sam@example.com\" into textfield \"To\"", "type \"Lunch\" into textfield \"Subject\""] }),
            ("3-confirm", { self.bar.phase = .confirming("click button \"Send\"") }),
            ("4-done", { self.bar.phase = .ready; self.bar.text = ""; self.bar.answer = "Saved a draft to sam@example.com. It has not been sent." }),
        ]
        Task {
            for (name, set) in states {
                set(); try? await Task.sleep(for: .milliseconds(200))
                let v = panel.contentView!
                v.layoutSubtreeIfNeeded()
                print(name, "window", panel.frame)
                if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                    v.cacheDisplay(in: v.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder + "/\(name).png"))
                }
            }
            exit(0)
        }
    }
    #endif
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
