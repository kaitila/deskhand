import AppKit
import ApplicationServices

public enum AgentEvent: Sendable {
    case step(String)        // A command is about to run.
    case problem(String)     // It did not work; the planner will be told.
    case said(String)        // Something for the user to read.
    case detail(String)      // Timings and internals, for --verbose.
}

/// Whatever is showing the agent: a terminal or the bar.
public protocol AgentUI: AnyObject {
    func show(_ event: AgentEvent)
    func confirm(_ action: String) async -> Bool
    func ask(_ question: String) async -> String?
}

public struct Outcome: Sendable {
    public var ok: Bool
    public var message: String
    public var turns = 0
    public var actions = 0
    public var seconds = 0.0
    public var firstActionSeconds: Double?
}

public final class Agent {
    public struct Options {
        public var maxTurns = 25
        public var dryRun = false
        public init() {}
    }

    let hands: Hands
    /// Set while loading finishes; the agent works without it.
    public var checker: Checker?
    let options: Options
    weak var ui: AgentUI?
    private let makePlanner: () throws -> Planner
    private var spare: Planner?
    private var running: Planner?
    private let lock = NSLock()
    private var stopped = false
    private var history: [String] = []

    public init(hands: Hands, checker: Checker?, ui: AgentUI, options: Options = Options(), planner: @escaping () throws -> Planner) {
        self.hands = hands; self.checker = checker; self.ui = ui; self.options = options; makePlanner = planner
    }

    /// Starts a planner ahead of time so the first request does not wait for it.
    public func warmUp() { if spare?.alive != true { spare = try? makePlanner() } }

    public var isStopped: Bool { lock.withLock { stopped } }

    /// Takes effect before the next action, whatever else is going on.
    public func stop() {
        lock.withLock { stopped = true; return running }?.stop()
    }

    // MARK: One request

    private struct Halt: Error { let outcome: Outcome }

    private final class Task_ {
        var pid: pid_t?
        var snap: Snapshot?
        var out = Outcome(ok: false, message: "")
        let start = Date()
        var declined: Set<String> = []
        var picture: Data?
        var notes: [String] = []
    }

    public func run(_ goal: String, in target: pid_t? = nil) async -> Outcome {
        lock.withLock { stopped = false }
        let t = Task_()
        t.pid = target
        var outcome: Outcome
        do { outcome = try await work(goal, t) }
        catch let h as Halt { outcome = h.outcome }
        catch { outcome = Outcome(ok: false, message: "\(error)") }
        if isStopped { outcome = Outcome(ok: false, message: "Stopped") }
        outcome.turns = t.out.turns; outcome.actions = t.out.actions; outcome.firstActionSeconds = t.out.firstActionSeconds
        outcome.seconds = Date().timeIntervalSince(t.start)
        lock.withLock { defer { running = nil }; return running }?.stop()
        history = (history + ["\"\(goal.prefix(200))\" -> \(outcome.ok ? "done" : "not done"): \(outcome.message.prefix(200))"]).suffix(3)
        return outcome
    }

    private func work(_ goal: String, _ t: Task_) async throws -> Outcome {
        if let c = Shortcuts.match(goal) {
            if let pid = t.pid { t.snap = ScreenReader.read(pid: pid) }
            do {
                try await perform(ParsedLine(command: c, flagged: false), t)
                return Outcome(ok: true, message: "Done: " + Safety.describe(c, nil))
            } catch let e as HandError { ui?.show(.detail("shortcut did not work (\(e)); asking Claude")) }
        }

        let planner = try spare.flatMap { $0.alive ? $0 : nil } ?? makePlanner()
        spare = nil
        lock.withLock { running = planner }
        let today = Date().formatted(date: .complete, time: .shortened)
        var text = "Goal from the user: \(goal)\nNow: \(today)\n"
        if !history.isEmpty { text += "Earlier requests, oldest first:\n" + history.joined(separator: "\n") + "\n" }
        t.snap = t.pid.flatMap { ScreenReader.read(pid: $0) }
        text += "\n" + screen(t)
        var lastScreen = t.snap?.render(), unchanged = 0

        for turn in 1...options.maxTurns {
            t.out.turns = turn
            let before = t.out.actions, asked = Date()
            var problem: String?, finish: Command?, replies: [String] = [], first: Double?
            let message = PlannerMessage(text, jpeg: t.picture)
            t.picture = nil

            for try await raw in planner.reply(to: message) {
                if first == nil { first = Date().timeIntervalSince(asked) }
                if isStopped { throw Halt(outcome: Outcome(ok: false, message: "Stopped")) }
                // After a problem or an ending, let Claude finish its sentence but do nothing more.
                if problem != nil || finish != nil { continue }
                do {
                    guard let line = try CommandParser.parse(raw) else { continue }
                    switch line.command {
                    case .done, .fail: finish = line.command
                    case .say(let s): ui?.show(.said(s))
                    case .ask(let q):
                        guard let a = await ui?.ask(q) else { throw Halt(outcome: Outcome(ok: false, message: "Needs an answer: \(q)")) }
                        replies.append("The user was asked \"\(q)\" and answered: \(a)")
                        problem = ""
                    default:
                        let app = t.pid
                        try await perform(line, t)
                        if case .look = line.command { problem = "" }
                        if case .find = line.command { problem = "" }
                        // A different app means the old numbers are meaningless.
                        if t.pid != app { problem = "" }
                    }
                } catch let e as ParseError { problem = e.description }
                catch let e as HandError { problem = e.description }
            }
            if isStopped { throw Halt(outcome: Outcome(ok: false, message: "Stopped")) }
            ui?.show(.detail(String(format: "turn %d: first command after %.2f s, finished after %.2f s", turn, first ?? 0, Date().timeIntervalSince(asked))))
            if let p = problem, !p.isEmpty { ui?.show(.problem(p.replacingOccurrences(of: Self.forClaude, with: "").replacingOccurrences(of: "the user said no to:", with: "you said no to:"))) }
            if case .fail(let why) = finish { return Outcome(ok: false, message: why) }

            let acted = t.out.actions > before
            if acted { t.snap = await settled(t) }
            if case .done(let summary) = finish {
                let message = summary.isEmpty ? "Done" : summary
                if !acted || options.dryRun { return Outcome(ok: true, message: message) }
                // Claude wrote "done" before seeing the result, so somebody has to look.
                if let p = await looksDone(goal, t) {
                    ui?.show(.detail(String(format: "local check: %.0f%% sure it is done", p * 100)))
                    if p > 0.9 { return Outcome(ok: true, message: message) }
                }
            }

            // Report back and go round again.
            let now = t.snap?.render()
            unchanged = acted && now == lastScreen ? unchanged + 1 : 0
            lastScreen = now
            text = ""
            if let p = problem, !p.isEmpty { text += "Problem: \(p). Commands after that one did not run.\n" }
            for n in t.notes + replies { text += n + "\n" }
            t.notes = []
            if finish != nil { text += "Your commands ran. Check this screen: if the goal is reached reply with done, otherwise continue.\n" }
            else if unchanged > 0 { text += "Nothing on screen changed after your last commands.\n" }
            if unchanged >= 3 { return Outcome(ok: false, message: "Stuck: the screen stopped responding to what was tried") }
            text += screen(t)
        }
        return Outcome(ok: false, message: "Gave up after \(options.maxTurns) rounds")
    }

    private static let forClaude = ". Do not try it another way; finish without it or stop"

    // MARK: One command

    private func perform(_ line: ParsedLine, _ t: Task_) async throws {
        if isStopped { throw Halt(outcome: Outcome(ok: false, message: "Stopped")) }
        var element: Element?
        switch line.command {
        case .click(let n), .mouse(let n), .type(let n, _), .append(let n, _), .choose(let n, _), .scroll(_, let n?):
            guard let s = t.snap else { throw HandError("no app is open yet; use open first") }
            element = try hands.resolve(n, in: s)
        default: break
        }

        // Safety comes first, on the real control, every time.
        let app = t.pid.flatMap { NSRunningApplication(processIdentifier: $0) }
        var focused: Element?
        if case .press = line.command, let pid = t.pid { focused = focusedElement(pid) }
        var verdict = Safety.judge(line, element: element, focused: focused, bundleID: app?.bundleIdentifier ?? "", appName: app?.localizedName ?? "this app")
        let description = Safety.describe(line.command, element)
        if verdict == .allow, let p = await secondOpinion(line.command, element), p > 0.5 { verdict = .ask(description) }
        switch verdict {
        case .refuse(let why):
            ui?.show(.problem(why))
            throw HandError("not allowed: \(why)")
        case .ask(let what):
            if t.declined.contains(what) { throw Halt(outcome: Outcome(ok: false, message: "Stopped, because you said no to: \(what)")) }
            if !options.dryRun {
                let yes = await ui?.confirm(what) ?? false
                if isStopped { throw Halt(outcome: Outcome(ok: false, message: "Stopped")) }
                guard yes else {
                    t.declined.insert(what)
                    throw HandError("the user said no to: \(what)" + Self.forClaude)
                }
                // The user may have taken a while. Look again before acting.
                if let e = element, let s = t.snap { element = try hands.resolve(e.id, in: s) }
            }
        case .allow: break
        }

        ui?.show(.step((options.dryRun ? "would " : "") + description))
        if options.dryRun { if line.command.acts { t.out.actions += 1 }; return }
        if line.command.acts, t.out.firstActionSeconds == nil { t.out.firstActionSeconds = Date().timeIntervalSince(t.start) }

        func snap() throws -> Snapshot { if let s = t.snap { return s }; throw HandError("no app is open yet; use open first") }
        switch line.command {
        case .click: try hands.click(element!, snap()); usleep(40000)
        case .mouse: try hands.mouse(element!, snap()); usleep(40000)
        case .type(_, let s): try hands.type(s, into: element!, snap(), append: false)
        case .append(_, let s): try hands.type(s, into: element!, snap(), append: true)
        case .choose(_, let o): try hands.choose(o, in: element!, snap()); usleep(40000)
        case .press(let s):
            guard let k = KeyCombo(s) else { throw HandError("unknown key \"\(s)\"") }
            guard let pid = t.pid else { throw HandError("no app is open yet; use open first") }
            try hands.press(k, pid: pid); usleep(40000)
        case .scroll(let down, _): try hands.scroll(down: down, at: element, snap())
        case .menu(let path):
            guard let pid = t.pid else { throw HandError("no app is open yet; use open first") }
            try hands.menu(path, pid: pid); usleep(40000)
        case .open(let what): t.pid = try await hands.open(what)
        case .wait(let ms): try await Task.sleep(for: .milliseconds(ms))
        case .look: t.picture = try await Camera.shoot(snap()).data(.jpeg)
        case .find(let what): try await find(what, snap())
        case .say, .ask, .done, .fail: break
        }
        if line.command.acts { t.out.actions += 1 }
    }

    private func find(_ what: String, _ snap: Snapshot) async throws {
        guard let checker, checker.isReady else { throw HandError("find needs the local model, which is not running") }
        let shot = try await Camera.shoot(snap)
        let file = Tools.emptyFolder.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        guard let png = shot.data(.png) else { throw HandError("could not save the screenshot") }
        try png.write(to: file, options: .atomic)
        guard let box = await checker.locate(what, in: file) else { throw HandError("could not see \"\(what)\" in the window") }
        let p = CGPoint(x: shot.frame.minX + box.midX * shot.frame.width, y: shot.frame.minY + box.midY * shot.frame.height)
        // If the spot turns out to be a labelled control, judge it by that label too.
        var hit: AXUIElement?
        if AXUIElementCopyElementAtPosition(AX.app(snap.pid), Float(p.x), Float(p.y), &hit) == .success, let hit,
           let name = AX.string(hit, kAXTitleAttribute) ?? AX.string(hit, kAXDescriptionAttribute), Safety.matches(Safety.risky, name) {
            let label = "click \"\(ScreenReader.clean(name, 80))\""
            guard await ui?.confirm(label) ?? false else { throw HandError("the user said no to: \(label)") }
        }
        try hands.mouse(at: p, pid: snap.pid)
    }

    private func focusedElement(_ pid: pid_t) -> Element? {
        guard let f = AX.element(AX.app(pid), kAXFocusedUIElementAttribute) else { return nil }
        let v = AX.many(f, [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute])
        let role = v[0] as? String ?? "", sub = v[1] as? String ?? ""
        let name = [v[2], v[3], v[4]].lazy.compactMap { $0 as? String }.first { !$0.isEmpty } ?? "unnamed"
        return Element(id: -1, kind: sub == "AXSearchField" ? "searchfield" : ScreenReader.kinds[role] ?? "control", name: ScreenReader.clean(name, 120), value: nil,
                       valueLength: 0, frame: .zero, enabled: true, focused: true, secure: sub == "AXSecureTextField", role: role, ref: f)
    }

    // MARK: The local model's two jobs

    /// Catches risky controls the word list misses. Only for things that get pressed.
    private func secondOpinion(_ c: Command, _ e: Element?) async -> Double? {
        guard let checker else { return nil }
        let label: String
        switch c {
        case .click, .mouse:
            guard let e, ["button", "menuitem", "menubutton"].contains(e.kind), e.name != "unnamed" else { return nil }
            label = e.name
        case .menu(let p): label = p.last ?? ""
        case .find(let d), .choose(_, let d): label = d
        default: return nil
        }
        return await checker.yes("Would this action send, publish, buy, pay, submit or permanently delete something?", about: "Next action: click \"\(label)\"")
    }

    private func looksDone(_ goal: String, _ t: Task_) async -> Double? {
        guard let checker, let s = t.snap else { return nil }
        return await checker.yes("Has the goal been achieved?", about: "Goal: \(goal)\nScreen now: \(s.render().prefix(6000))")
    }

    // MARK: Looking

    /// Reads until two readings agree, so we neither act on a half-drawn window nor sleep for a fixed time.
    private func settled(_ t: Task_) async -> Snapshot? {
        guard let pid = t.pid else { return nil }
        var last = ScreenReader.read(pid: pid), text = last?.render()
        let end = Date().addingTimeInterval(1.5)
        while Date() < end {
            try? await Task.sleep(for: .milliseconds(90))
            let now = ScreenReader.read(pid: pid), nowText = now?.render()
            if now != nil, nowText == text { return now }
            last = now; text = nowText
        }
        return last
    }

    private func screen(_ t: Task_) -> String {
        if let s = t.snap {
            ui?.show(.detail("read \(s.appName): \(s.elements.count) controls in \(s.milliseconds) ms"))
            return "<screen>\n\(s.render())\n</screen>"
        }
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName).joined(separator: ", ")
        return "No window is selected. Start with open. Running apps: \(apps)"
    }
}
