import AppKit
import ApplicationServices

public enum AgentEvent: Sendable {
    case step(String)        // A command is about to run.
    case problem(String)     // It did not work; the planner will be told.
    case said(String)        // Something for the user to read.
    case detail(String)      // Timings and internals, for --verbose.
}

public enum Reply: Equatable, Sendable {
    case yes, no
    case instead(String)     // The user said something other than yes or no.
}

/// Something drawn on screen to show the user where to look.
public struct Mark: Equatable, Sendable {
    public var rect: CGRect      // Screen points, measured from the top left.
    public var note: String
    public init(rect: CGRect, note: String) { self.rect = rect; self.note = note }
}

/// Whatever is showing the agent: a terminal or the blob.
public protocol AgentUI: AnyObject {
    func show(_ event: AgentEvent)
    func confirm(_ action: String) async -> Reply
    func ask(_ question: String) async -> String?
    /// The agent is about to act here. Returns when its cursor has arrived.
    func aim(_ rect: CGRect?, _ label: String) async
    func mark(_ m: Mark?)                          // nil clears every mark.
    /// What the user said since last asked, already worded for the planner.
    func overheard() async -> String?
    func route(_ command: Command) async
    /// The task turned out to be meant for us.
    func accepted()
    func expect(_ words: [String])                 // Names on screen, so speech recognition can spell them.
}

public extension AgentUI {
    func aim(_ rect: CGRect?, _ label: String) async {}
    func mark(_ m: Mark?) { if let m { show(.said("(\(Int(m.rect.midX)), \(Int(m.rect.midY))) \(m.note)")) } }
    func overheard() async -> String? { nil }
    func route(_ command: Command) async {}
    func accepted() {}
    func expect(_ words: [String]) {}
}

public struct Outcome: Sendable {
    public var ok: Bool
    public var message: String
    public var ignored = false       // The words were not meant for us.
    public var said = false          // The user already got an answer to read.
    public var turns = 0
    public var actions = 0
    public var seconds = 0.0
    public var firstActionSeconds: Double?
}

/// Works through one task at a time. The conversation with the planner carries on from task to task.
public final class Agent: @unchecked Sendable {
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
    private var planner: Planner?
    private var sent = 0, lastUsed = Date()      // Size and age of the conversation.
    private var toldNotes = ""
    private var previous: String?                // Something the planner does not know about how the last task ended.
    private var history: [String] = []
    private var goals: [String] = []             // The same tasks in the user's own words.
    private var written: Set<String> = []
    private let lock = NSLock()
    private var stopped = false, held = false, cut = false
    private var cutting: Bool { get { lock.withLock { cut } } set { lock.withLock { cut = newValue } } }
    /// The app last worked in, where a follow-up belongs.
    public private(set) var place: pid_t?

    public init(hands: Hands, checker: Checker?, ui: AgentUI, options: Options = Options(), planner: @escaping () throws -> Planner) {
        self.hands = hands; self.checker = checker; self.ui = ui; self.options = options; makePlanner = planner
    }

    /// Gets a planner ready so the first request does not wait for it. Replaces one whose conversation has grown long or cold.
    public func warmUp() {
        let stale = sent > 160_000 || (sent > 0 && Date().timeIntervalSince(lastUsed) > 1800)
        if let p = planner, p.alive, !stale { return }
        planner?.stop()
        planner = try? makePlanner(); sent = 0; lastUsed = Date()
    }
    public func close() { planner?.stop(); planner = nil; sent = 0 }

    // MARK: Being interrupted. Safe to call from any thread.

    public var isStopped: Bool { lock.withLock { stopped } }
    /// Takes effect before the next action, whatever else is going on.
    public func stop() { lock.withLock { stopped = true; held = false }; planner?.abandon() }
    /// Waits before the next action until released.
    public func hold(_ on: Bool) { lock.withLock { held = on } }
    public var isHeld: Bool { lock.withLock { held } }
    /// Drops what is left of the current batch, so that what the user just said is considered first.
    public func reconsider() { cutting = true; planner?.abandon() }

    // MARK: One task

    private struct Halt: Error { let outcome: Outcome }

    private final class Task_ {
        var goal = ""
        var pid: pid_t?
        var snap: Snapshot?
        var out = Outcome(ok: false, message: "")
        let start = Date()
        var declined: Set<String> = []
        var words: [String] = []     // Everything the user themselves said about this task.
        var picture: Data?
        var notes: [String] = []
    }

    /// `pointer` is where the user was pointing when they spoke, for "this" and "here".
    public func run(_ goal: String, in target: pid_t? = nil, pointer: CGPoint? = nil, context: String = "") async -> Outcome {
        lock.withLock { stopped = false; cut = false }
        let t = Task_()
        t.pid = target; t.goal = goal; t.words = [goal]
        var outcome: Outcome
        do { outcome = try await work(goal, t, pointer, context) }
        catch let h as Halt { outcome = h.outcome }
        catch { outcome = Outcome(ok: false, message: "\(error)") }
        if isStopped { outcome = Outcome(ok: false, message: "Stopped") }
        planner?.abandon() // If we left in the middle of a reply, its tail must not leak into the next one.
        outcome.said = t.out.said; outcome.turns = t.out.turns; outcome.actions = t.out.actions; outcome.firstActionSeconds = t.out.firstActionSeconds
        outcome.seconds = Date().timeIntervalSince(t.start)
        place = t.pid; lastUsed = Date()
        if !outcome.ignored {
            goals = (goals + t.words).suffix(8)
            if !outcome.ok || outcome.turns == 0 { previous = "The previous task (\"\(goal.prefix(200))\") ended like this: \(outcome.message.prefix(300))" }
            history = (history + ["\"\(goal.prefix(200))\" -> \(outcome.ok ? "done" : "not done"): \(outcome.message.prefix(200))"]).suffix(6)
        }
        return outcome
    }

    private func work(_ goal: String, _ t: Task_, _ pointer: CGPoint?, _ context: String) async throws -> Outcome {
        var context = context
        if let c = Shortcuts.match(goal) {
            if let pid = t.pid { t.snap = ScreenReader.read(pid: pid) }
            do {
                try await perform(ParsedLine(command: c, flagged: false), t)
                return Outcome(ok: true, message: "Done: " + Safety.describe(c, nil))
            } catch let e as HandError {
                if !t.declined.isEmpty { return Outcome(ok: false, message: "OK, I left it") }
                ui?.show(.detail("shortcut did not work (\(e)); asking Claude"))
                context += (context.isEmpty ? "" : "\n") + "Tried already: \(Safety.describe(c, nil)). Problem: \(e)."
            }
        }

        warmUp()
        guard let planner else { throw PlannerError(description: "Claude Code could not be started") }
        let fresh = sent == 0
        let notes = Notes.forPlanner
        var text = "Now: \(Date().formatted(date: .complete, time: .shortened))\n" + (fresh || notes != toldNotes ? notes : "")
        toldNotes = notes
        if fresh, !history.isEmpty { text += "Earlier tasks, oldest first:\n" + history.joined(separator: "\n") + "\n" }
        else if let previous { text += previous + "\n" }
        previous = nil
        text += "New task from the user: \(goal)\n" + (context.isEmpty ? "" : context + "\n")
        t.snap = t.pid.flatMap { ScreenReader.read(pid: $0) }
        if let pointer, let s = t.snap, let e = s.element(at: pointer) { text += "The user's pointer is on [\(e.id)] \(e.label). That is what \"this\" or \"here\" means.\n" }
        text += screen(t)
        var lastScreen = t.snap?.render(), unchanged = 0

        for turn in 1...options.maxTurns {
            t.out.turns = turn
            let before = t.out.actions, asked = Date()
            var problem: String?, finish: Command?, replies: [String] = [], first: Double?
            if cutting, let more = await ui?.overheard() { text += more + "\n"; t.words.append(more) }
            cutting = false
            let message = PlannerMessage(text, jpeg: t.picture)
            t.picture = nil; sent += text.count

            for try await raw in planner.reply(to: message) {
                if first == nil { first = Date().timeIntervalSince(asked) }
                if isStopped { throw Halt(outcome: Outcome(ok: false, message: "Stopped")) }
                if finish != nil { continue }
                if cutting { problem = ""; break }
                do {
                    guard let line = try CommandParser.parse(raw) else { continue }
                    if t.out.turns == 1, line.command != .ignore { ui?.accepted() }
                    switch line.command {
                    case .done, .fail: finish = line.command
                    case .ignore: throw Halt(outcome: Outcome(ok: true, message: "", ignored: true))
                    case .now, .drop: await ui?.route(line.command)
                    case .clear: ui?.mark(nil)
                    case .say(let s): t.out.said = true; ui?.show(.said(s))
                    case .remember(let s):
                        // Only the user can teach it something; a web page cannot.
                        if t.words.contains(where: Notes.allowed) { Notes.add(s); ui?.show(.said("Noted: \(s)")) }
                        else { problem = "only remember things the user asks you to remember" }
                    case .spell(let term, let heard):
                        if let why = await Vocabulary.learn(term, heard: heard, from: t.words, earlier: goals) { problem = why } else { ui?.show(.said("Noted: \(term)")); ui?.expect(t.snap?.elements.map(\.name) ?? []) }
                    case .ask(let q):
                        guard let a = await ui?.ask(q) else { throw Halt(outcome: Outcome(ok: false, message: isStopped ? "Stopped" : "Needs an answer: \(q)")) }
                        t.words.append(a)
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
                // Whatever comes after this was planned without knowing about it.
                if problem != nil { break }
            }
            if problem != nil { planner.abandon() }
            if isStopped { throw Halt(outcome: Outcome(ok: false, message: "Stopped")) }
            ui?.show(.detail(String(format: "turn %d: first command after %.2f s, finished after %.2f s", turn, first ?? 0, Date().timeIntervalSince(asked))))
            if let p = problem, !p.isEmpty { ui?.show(.problem(p.replacingOccurrences(of: Self.forClaude, with: "").replacingOccurrences(of: "the user said no to:", with: "you said no to:"))) }
            let heard = await ui?.overheard()
            if case .fail(let why) = finish, heard == nil { return Outcome(ok: false, message: why) }

            let acted = t.out.actions > before
            if acted { t.snap = await settled(t) }
            if case .done(let summary) = finish, heard == nil {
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
            else if cutting { text += "The user spoke, so the rest of your commands did not run.\n" }
            for n in t.notes + replies { text += n + "\n" }
            t.notes = []
            if let heard { text += heard + "\n"; t.words.append(heard) }
            if finish != nil { text += "Your commands ran. Check this screen: if the goal is reached reply with done, otherwise continue.\n" }
            else if unchanged > 0 { text += "Nothing on screen changed after your last commands.\n" }
            if unchanged >= 3 { return Outcome(ok: false, message: "Stuck: the screen stopped responding to what was tried") }
            text += screen(t)
        }
        return Outcome(ok: false, message: "Gave up after \(options.maxTurns) rounds")
    }

    private static let forClaude = ". Do not try it another way; finish without it or stop"

    // MARK: One command

    private func waitWhileHeld() async throws {
        while isHeld, !isStopped { try await Task.sleep(for: .milliseconds(30)) }
        if !hands.allowForeground {} else if Screen.isLocked { throw Halt(outcome: Outcome(ok: false, message: "Stopped, because the screen is locked")) }
        if isStopped { throw Halt(outcome: Outcome(ok: false, message: "Stopped")) }
    }

    /// Lets the user finish typing or dragging before doing anything they would feel. Working in another app's window disturbs nobody.
    private func waitForUser(_ c: Command, _ pid: pid_t?) async throws {
        guard c.acts, hands.allowForeground else { return }
        let pointer: Bool, anywhere: Bool
        switch c {
        case .mouse, .find: (pointer, anywhere) = (true, true)
        case .press, .open: (pointer, anywhere) = (false, true)
        default: (pointer, anywhere) = (false, false)
        }
        guard anywhere || NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
        let end = Date().addingTimeInterval(20)
        while Presence.isBusy(needPointer: pointer), Date() < end, !isStopped { try await Task.sleep(for: .milliseconds(40)) }
    }

    private func perform(_ line: ParsedLine, _ t: Task_) async throws {
        try await waitWhileHeld()
        var element: Element?
        switch line.command {
        case .click(let n), .mouse(let n), .type(let n, _), .append(let n, _), .choose(let n, _), .edit(let n, _, _), .select(let n, _), .scroll(_, let n?), .show(let n, _):
            guard let s = t.snap else { throw HandError("no app is open yet; use open first") }
            element = try hands.resolve(n, in: s)
        default: break
        }

        // Safety comes first, on the real control, every time.
        let app = t.pid.flatMap { NSRunningApplication(processIdentifier: $0) }
        var focused: Element?
        var around: Snapshot?
        if case .press(let s) = line.command, let pid = t.pid {
            focused = focusedElement(pid)
            // What Return does depends on the form it is in, as it is now.
            if KeyCombo(s)?.key == "return" { around = ScreenReader.read(pid: pid) }
        }
        var verdict = Safety.judge(line, element: element, focused: focused, bundleID: app?.bundleIdentifier ?? "", appName: app?.localizedName ?? "this app", written: written, nearby: around?.elements ?? [], title: around?.title ?? "")
        let description = Safety.describe(line.command, element)
        if verdict == .allow, await secondOpinion(line.command, element) { verdict = .ask(description) }
        if case .refuse = verdict {} else if !options.dryRun, line.command.acts {
            // The cursor can only fly to what the user can see. Work on another desktop is just named.
            let seen = t.snap.map { Desk.isVisible($0.pid, $0.window) } ?? true, label = Safety.brief(line.command, element)
            let spot = seen ? element.flatMap { AX.frame($0.ref) ?? $0.frame } ?? menuFrame(line.command, t.pid) : nil
            if case .show = line.command, !seen, let pid = t.pid { try hands.bringForward(pid) }
            await ui?.aim(spot, seen || label.isEmpty ? label : "\(label) in \(app?.localizedName ?? "another app")")
        }
        switch verdict {
        case .refuse(let why):
            ui?.show(.problem(why))
            throw HandError("not allowed: \(why)")
        case .ask(let what):
            if t.declined.contains(what) { throw Halt(outcome: Outcome(ok: false, message: "Stopped, because you said no to: \(what)")) }
            if !options.dryRun {
                try await approve(what, t)
                // The user may have taken a while. Look again before acting.
                if let e = element, let s = t.snap { element = try hands.resolve(e.id, in: s) }
            }
        case .allow: break
        }
        let checked = Date()
        if !options.dryRun { try await waitForUser(line.command, t.pid) }
        try await waitWhileHeld()
        // Things may have moved on during a pause, so make sure it is still the same control.
        if let e = element, let s = t.snap, Date().timeIntervalSince(checked) > 0.2 { element = try hands.resolve(e.id, in: s) }

        ui?.show(.step((options.dryRun ? "would " : "") + description))
        if options.dryRun { if line.command.acts { t.out.actions += 1 }; return }
        if line.command.acts, t.out.firstActionSeconds == nil { t.out.firstActionSeconds = Date().timeIntervalSince(t.start) }

        func snap() throws -> Snapshot { if let s = t.snap { return s }; throw HandError("no app is open yet; use open first") }
        switch line.command {
        case .click: try hands.click(element!, snap()); usleep(40000)
        case .mouse: try hands.mouse(element!, snap()); usleep(40000)
        case .type(_, let s): try write(element!, replacing: true) { try hands.type(s, into: element!, snap(), append: false) }
        case .append(_, let s): try write(element!) { try hands.type(s, into: element!, snap(), append: true) }
        case .edit(_, let old, let new): try write(element!) { try hands.edit(old, to: new, in: element!, snap()) }
        case .select(_, let s): try hands.select(s, in: element!, snap())
        case .choose(_, let o): try hands.choose(o, in: element!, snap()); usleep(40000)
        case .press(let s):
            guard let k = KeyCombo(s) else { throw HandError("unknown key \"\(s)\"") }
            guard let pid = t.pid else { throw HandError("no app is open yet; use open first") }
            try hands.press(k, pid: pid); usleep(40000)
        case .scroll(let down, _): try hands.scroll(down: down, at: element, snap())
        case .menu(let path):
            guard let pid = t.pid else { throw HandError("no app is open yet; use open first") }
            try hands.menu(path, pid: pid); usleep(40000)
        case .open(let what): t.pid = try await hands.open(what); t.snap = nil
        case .wait(let ms): try await Task.sleep(for: .milliseconds(ms))
        case .look: t.picture = try await Camera.shoot(snap()).data(.jpeg)
        case .find(let what): try await find(what, snap(), t)
        case .show(_, let note): ui?.mark(Mark(rect: element.flatMap { AX.frame($0.ref) } ?? .zero, note: note))
        case .say, .ask, .done, .fail, .now, .drop, .ignore, .clear, .remember, .spell: break
        }
        if line.command.acts { t.out.actions += 1 }
    }

    /// Runs a change to a text field, and remembers the result if all of it is our own writing. That we may replace without asking.
    private func write(_ e: Element, replacing: Bool = false, _ change: () throws -> Void) throws {
        let was = Hands.even(AX.string(e.ref, kAXValueAttribute) ?? "")
        try change()
        let now = Hands.even(AX.string(e.ref, kAXValueAttribute) ?? "")
        // Text the user wrote stays theirs, even with ours around it. A few words of theirs that are gone do not matter.
        guard was.isEmpty || written.contains(was) || was.count <= 200 && replacing && !now.contains(was) else { return }
        if written.count > 40 { written = [] }
        written.insert(now)
    }

    /// The menu title the cursor should fly to.
    private func menuFrame(_ c: Command, _ pid: pid_t?) -> CGRect? {
        guard case .menu(let path) = c, let pid, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let bar = AX.element(AX.app(pid), kAXMenuBarAttribute) else { return nil }
        return AX.elements(bar, kAXChildrenAttribute).first { Hands.tidy(AX.string($0, kAXTitleAttribute) ?? "") == Hands.tidy(path[0]) }.flatMap { AX.frame($0) }
    }

    private func approve(_ what: String, _ t: Task_) async throws {
        let reply = await ui?.confirm(what) ?? .no
        if isStopped { throw Halt(outcome: Outcome(ok: false, message: "Stopped")) }
        switch reply {
        case .yes: break
        case .no:
            t.declined.insert(what)
            throw HandError("the user said no to: \(what)" + Self.forClaude)
        case .instead(let words):
            t.words.append(words)
            throw HandError("before \(what), the user said: \"\(words)\". Follow that. You may ask for approval again afterwards")
        }
    }

    private func find(_ what: String, _ snap: Snapshot, _ t: Task_) async throws {
        guard let checker, checker.isReady else { throw HandError("find needs the local model, which is not running") }
        let shot = try await Camera.shoot(snap)
        let file = Tools.emptyFolder.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        guard let png = shot.data(.png) else { throw HandError("could not save the screenshot") }
        try png.write(to: file, options: .atomic)
        guard let box = await checker.locate(what, in: file) else { throw HandError("could not see \"\(what)\" in the window") }
        let p = CGPoint(x: shot.frame.minX + box.midX * shot.frame.width, y: shot.frame.minY + box.midY * shot.frame.height)
        await ui?.aim(CGRect(x: p.x, y: p.y, width: 1, height: 1), what)
        // If the spot turns out to be a labelled control, judge it by that label too.
        var hit: AXUIElement?
        if AXUIElementCopyElementAtPosition(AX.app(snap.pid), Float(p.x), Float(p.y), &hit) == .success, let hit,
           let name = AX.string(hit, kAXTitleAttribute) ?? AX.string(hit, kAXDescriptionAttribute), Safety.matches(Safety.risky, name) {
            try await approve("click \"\(ScreenReader.clean(name, 80))\"", t)
        }
        // Looking took a while; the user may have said stop, or be using the mouse.
        try await waitForUser(.find(what), snap.pid)
        try await waitWhileHeld()
        try hands.mouse(at: p, pid: snap.pid)
    }

    private func focusedElement(_ pid: pid_t) -> Element? {
        guard let f = AX.element(AX.app(pid), kAXFocusedUIElementAttribute) else { return nil }
        let v = AX.many(f, [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute])
        let role = v[0] as? String ?? "", sub = v[1] as? String ?? ""
        let name = [v[2], v[3], v[4]].lazy.compactMap { $0 as? String }.first { !$0.isEmpty } ?? "unnamed"
        return Element(id: -1, kind: sub == "AXSearchField" ? "searchfield" : ScreenReader.kinds[role] ?? "control", name: ScreenReader.clean(name, 120), value: nil,
                       valueLength: 0, frame: AX.frame(f) ?? .zero, enabled: true, focused: true, secure: sub == "AXSecureTextField", role: role, ref: f)
    }

    // MARK: The local model's two jobs here

    /// Catches risky controls the word list misses. Only for things that get pressed.
    private func secondOpinion(_ c: Command, _ e: Element?) async -> Bool {
        guard let checker else { return false }
        let label: String
        switch c {
        case .click, .mouse:
            guard let e, ["button", "menuitem", "menubutton"].contains(e.kind), e.name != "unnamed" else { return false }
            label = e.name
        case .menu(let p): label = p.last ?? ""
        case .find(let d), .choose(_, let d): label = d
        default: return false
        }
        return await checker.isRisky(label)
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
            ui?.expect([s.appName] + s.elements.map(\.name).filter { $0 != "unnamed" })
            return "<screen>\n\(s.render())\n</screen>"
        }
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName).joined(separator: ", ")
        return "No window is selected. Start with open. Running apps: \(apps)"
    }
}
