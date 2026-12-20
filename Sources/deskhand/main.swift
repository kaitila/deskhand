import AppKit
import DeskhandCore

let usage = """
deskhand "goal" [--app NAME]     do something, e.g. deskhand "make a note called Groceries" --app Notes
deskhand read --app NAME         print what the agent sees
deskhand do --app NAME 'click 3' run commands yourself, through the same safety gate
deskhand talk [FILE]             a conversation: type lines, or play a recording of speech
deskhand doctor                  check permissions and tools
deskhand setup                   download the local model (1.35 GB)
deskhand transcribe FILE         test speech recognition on an audio file

  --dry-run       plan and show, change nothing
  --background    never bring an app forward or touch the mouse
  --no-checker    do not use the local model
  --model NAME    default claude-opus-5-5      --effort LEVEL   default low
  --api-key       bill ANTHROPIC_API_KEY instead of your Claude plan
  --verbose       timings
"""

final class Terminal: AgentUI {
    let verbose: Bool
    init(verbose: Bool) { self.verbose = verbose }
    func show(_ event: AgentEvent) {
        switch event {
        case .step(let s): print("  → \(s)")
        case .problem(let s): print("  ! \(s)")
        case .said(let s): print(s)
        case .detail(let s): if verbose { FileHandle.standardError.write(Data("    \(s)\n".utf8)) }
        }
    }
    func confirm(_ action: String) async -> Reply {
        guard isatty(0) == 1 else { print("  ? \(action) — no one here to approve it, so no"); return .no }
        print("  ? May I \(action)? [y/N] ", terminator: ""); fflush(stdout)
        return ["y", "yes"].contains(readLine()?.lowercased() ?? "") ? .yes : .no
    }
    func ask(_ question: String) async -> String? {
        guard isatty(0) == 1 else { print("  ? \(question)"); return nil }
        print("  ? \(question)\n  > ", terminator: ""); fflush(stdout)
        return readLine()
    }
}

/// A conversation in the terminal. Lines typed in count as things said; a recording is heard as if spoken live.
@MainActor
final class Conversation: Stage {
    let verbose: Bool, start = Date(), ear: Ear?
    var shown: [Int: Job.State] = [:], last = Mood.idle
    init(verbose: Bool, ear: Ear?) { self.verbose = verbose; self.ear = ear }
    private func line(_ s: String) { print(String(format: "%6.2f  ", Date().timeIntervalSince(start)) + s) }
    func changed(_ jobs: [Job], _ mood: Mood) {
        for j in jobs where shown[j.id] != j.state { shown[j.id] = j.state; line("[\(j.id)] \(j.state): \(j.text)") }
        if mood != last { last = mood; if case .confirming(let s) = mood { line("? May I \(s)?") }; if case .asking(let s) = mood { line("? \(s)") }; if mood == .paused { line("paused") } }
    }
    func bubble(_ text: String, important: Bool) { line("“\(text)”") }
    func caption(_ text: String) { if verbose { line("    … \(text)") } }
    func step(_ text: String) { line("  → \(text.replacingOccurrences(of: "\n", with: " ⏎ "))") }
    func detail(_ text: String) { if verbose { line("    \(text)") } }
    func aim(_ rect: CGRect?, _ label: String) async { if verbose, let r = rect { line("    cursor to \(Int(r.midX)), \(Int(r.midY)) \(label)") } }
    func marks(_ marks: [Mark]) { for m in marks { line("  ○ \(m.note)") }; if marks.isEmpty { line("  ○ cleared") } }
    func expect(_ words: [String]) { ear?.expect(words) }
}

@MainActor
func talk(_ file: String?) async {
    let checker = noChecker ? nil : try? Checker(), ear = file == nil ? nil : Ear(), stage = Conversation(verbose: verbose, ear: ear)
    let c = Conductor(hands: Hands(allowForeground: !background), checker: checker, options: options) { try ClaudePlanner(model: model, effort: effort, useAPIKey: apiKey) }
    c.stage = stage
    let fixed = target()
    c.whereabouts = { (fixed ?? Desk.lookingAt, nil) }
    c.warmUp()
    let kill = KillSwitch { DispatchQueue.main.async { c.stopEverything() } }
    _ = await checker?.waitUntilReady(seconds: 8)
    if let file, let ear {
        c.advise(ear)
        ear.onPartial = { s in DispatchQueue.main.async { c.hearing(s) } }
        ear.onUtterance = { u in DispatchQueue.main.async { Task { await c.heard(u) } } }
        do { try await ear.start(playing: URL(fileURLWithPath: file)) } catch { quit("\(error)") }
    } else {
        let lines = AsyncStream<String> { s in Thread { while let l = readLine() { s.yield(l) }; s.finish() }.start() }
        for await l in lines { await c.heard(Utterance(l)) }
    }
    while c.isWorking { // Nobody is left to answer, so do not wait for them.
        if case .confirming = c.mood { c.answer(.no) }; if case .asking = c.mood { c.answerQuestion(nil) }
        try? await Task.sleep(for: .milliseconds(50))
    }
    c.close(); checker?.stop(); withExtendedLifetime(kill) {}
}

/// Plays back fixed commands, for `deskhand do`.
final class Script: Planner {
    var lines: [String]
    init(_ l: [String]) { lines = l }
    func reply(to message: PlannerMessage) -> AsyncThrowingStream<String, Error> {
        let failed = message.text.hasPrefix("Problem: ")
        let now = failed ? ["fail \"Stopped there\""] : lines.isEmpty ? ["done \"\""] : lines
        lines = []
        return AsyncThrowingStream { c in now.forEach { c.yield($0) }; c.finish() }
    }
    func stop() {}
}

setvbuf(stdout, nil, _IOLBF, 0)
var args = Array(CommandLine.arguments.dropFirst())
func flag(_ n: String) -> Bool { if let i = args.firstIndex(of: n) { args.remove(at: i); return true }; return false }
func option(_ n: String) -> String? {
    guard let i = args.firstIndex(of: n), i + 1 < args.count else { return nil }
    defer { args.removeSubrange(i...i + 1) }
    return args[i + 1]
}
func quit(_ s: String, _ code: Int32 = 1) -> Never { FileHandle.standardError.write(Data((s + "\n").utf8)); exit(code) }

let verbose = flag("--verbose"), background = flag("--background"), noChecker = flag("--no-checker"), apiKey = flag("--api-key")
var options = Agent.Options()
options.dryRun = flag("--dry-run")
let model = option("--model") ?? "claude-opus-5-5", effort = option("--effort") ?? "low", appName = option("--app")
if args.isEmpty || flag("--help") || flag("-h") { print(usage); exit(0) }

func target() -> pid_t? {
    guard let appName else { return nil }
    guard let a = Hands.running(named: appName) else { quit("\(appName) is not running") }
    return a.processIdentifier
}
func needAccessibility() {
    if !AXIsProcessTrusted() { quit("Deskhand needs the Accessibility permission: System Settings > Privacy & Security > Accessibility, then turn on the terminal you are using.") }
}

let terminal = Terminal(verbose: verbose)
_ = KeyCombo("cmd+a") // Reads the keyboard layout while we are on the main thread.

func execute(_ goal: String, planner: @escaping () throws -> Planner) async -> Int32 {
    let checker = noChecker ? nil : try? Checker()
    let agent = Agent(hands: Hands(allowForeground: !background), checker: checker, ui: terminal, options: options, planner: planner)
    let kill = KillSwitch { print("\n  Esc Esc"); agent.stop() }
    if kill == nil { print("  (Esc Esc will not work here; use Ctrl-C)") }
    agent.warmUp()
    if let checker, verbose { let ok = await checker.waitUntilReady(seconds: 8); terminal.show(.detail("local model \(ok ? "ready" : "not available")")) }
    let r = await agent.run(goal, in: target())
    checker?.stop()
    print("\(r.ok ? "✓" : "✗") \(r.message)")
    terminal.show(.detail(String(format: "%d actions, %d turns, first action after %.2f s, %.2f s in total", r.actions, r.turns, r.firstActionSeconds ?? 0, r.seconds)))
    withExtendedLifetime(kill) {}
    return r.ok ? 0 : 1
}

Task {
    switch args.first {
    case "read":
        needAccessibility()
        guard let pid = target() else { quit("say which app: deskhand read --app Notes") }
        guard let s = ScreenReader.read(pid: pid) else { quit("\(appName!) has no window that can be read. If it is minimised, open it first.") }
        print(s.render())
        print("\n\(s.elements.count) controls in \(s.milliseconds) ms")
        exit(0)
    case "do":
        needAccessibility()
        let lines = Array(args.dropFirst())
        exit(await execute("(manual)", planner: { Script(lines) }))
    case "talk":
        needAccessibility()
        await talk(args.dropFirst().first)
        exit(0)
    case "doctor":
        for (name, ok, fix) in Doctor.report() { print("\(ok ? "✓" : "✗") \(name)\(ok ? "" : " — \(fix)")") }
        exit(0)
    case "setup":
        do { exit(try Checker.download() ? 0 : 1) } catch { quit("\(error)") }
    case "transcribe":
        guard args.count == 2 else { quit("deskhand transcribe FILE") }
        do {
            let ear = Ear(), start = Date()
            let at: @Sendable () -> String = { String(format: "%5.2f s  ", Date().timeIntervalSince(start)) }
            if verbose { ear.onPartial = { print(at() + "… " + $0) } }
            ear.onUtterance = { print(at() + Vocabulary.correct($0.text)) }
            let checker = noChecker ? nil : try? Checker()
            _ = await checker?.waitUntilReady(seconds: 8)
            let c = await Conductor(hands: Hands(allowForeground: false), checker: checker) { try ClaudePlanner() }
            await c.advise(ear)
            try await ear.start(playing: URL(fileURLWithPath: args[1]))
            exit(0)
        } catch { quit("\(error)") }
    case let word? where args.count == 1 && word.range(of: "^[a-z]+$", options: .regularExpression) != nil && Shortcuts.match(word) == nil:
        quit("\"\(word)\" is not a command. If it is something to do, say it in a few words: deskhand \"\(word) the window\"\n\n\(usage)")
    default:
        needAccessibility()
        exit(await execute(args.joined(separator: " "), planner: { try ClaudePlanner(model: model, effort: effort, useAPIKey: apiKey) }))
    }
}
RunLoop.main.run()
