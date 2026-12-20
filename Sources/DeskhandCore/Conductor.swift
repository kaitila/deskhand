import AppKit

/// One thing the user asked for.
public struct Job: Identifiable, Equatable, Sendable {
    public enum State: Sendable { case waiting, doing, done, failed, dropped }
    public let id: Int
    public var text: String
    public var state = State.waiting
    public var said = Date()
    public var ended: Date?
    var target: pid_t?
    var pointer: CGPoint?
    var follows = false      // Said while something was going on, so it belongs wherever that ended up.
    var mentioned = false    // The planner has been told about it.
    var sure = true          // Meant for us, as far as we can tell. Until then it is not shown.
    public init(id: Int, text: String) { self.id = id; self.text = text }
}

public enum Mood: Equatable, Sendable {
    case idle, working, paused
    case confirming(String)
    case asking(String)
}

/// The blob, or a terminal. Always called on the main thread.
@MainActor
public protocol Stage: AnyObject {
    /// What the user is saying, as they say it. Empty when it turned out not to be for us.
    func caption(_ text: String)
    func changed(_ jobs: [Job], _ mood: Mood)
    /// A short bubble. Important ones stay longer.
    func bubble(_ text: String, important: Bool)
    func step(_ text: String)
    func detail(_ text: String)
    func aim(_ rect: CGRect?, _ label: String) async
    func marks(_ marks: [Mark])
    func expect(_ words: [String])
}

/// Turns a running conversation into a stack of tasks, and keeps working through it while the user talks.
@MainActor
public final class Conductor: AgentUI {
    public private(set) var jobs: [Job] = [] { didSet { if jobs != oldValue { tell() } } }
    public private(set) var mood = Mood.idle { didSet { if mood != oldValue { tell() } } }
    /// Talk that may not be for us is worked out quietly.
    private func tell() { let quiet = mood == .working && current?.sure == false; stage?.changed(jobs.filter(\.sure), quiet ? .idle : mood) }
    public weak var stage: Stage?
    /// Where the user is, when they are not following up on something.
    /// Says why nothing can be done just now, such as a missing permission. Asked before every task.
    public var obstacle: () -> String? = { nil }
    public var whereabouts: () -> (app: pid_t?, pointer: CGPoint?) = { (nil, nil) }
    /// When we were last of use. Talk that turned out not to be for us does not count.
    public private(set) var lastActivity = Date.distantPast
    /// Set when the user asks us to stop listening.
    public var onSleep: () -> Void = {}
    /// Starts the local model again after it died.
    public var revive: () -> Checker? = { nil }

    private var agent: Agent!
    private var checker: Checker?
    private var runner: Task<Void, Never>?
    private var nextID = 1
    private var marks: [Mark] = []
    private var confirmation: (id: Int, action: String, shown: Date, reply: CheckedContinuation<Reply, Never>)?
    private var question: (id: Int, text: String, shown: Date, reply: CheckedContinuation<String?, Never>)?
    private var patience: Task<Void, Never>?, tail: Task<Void, Never>?
    private var latest = "", listening = false, weighing = false, weighed = 0, utterance = 0
    private var pausedByUser = false, lastAnswer = Date.distantPast, lastFiled = Date.distantPast, confidence = 1.0

    public init(hands: Hands, checker: Checker?, options: Agent.Options = .init(), planner: @escaping () throws -> Planner) {
        self.checker = checker
        agent = Agent(hands: hands, checker: checker, ui: self, options: options, planner: planner)
    }
    public func use(_ c: Checker?) { checker = c; agent.checker = c }
    public func warmUp() { let a = agent!; Task.detached { if await !self.isWorking { a.warmUp() } } }
    public func close() { stopEverything(); agent.close() }

    public var current: Job? { jobs.first { $0.state == .doing } }
    public var waiting: [Job] { jobs.filter { $0.state == .waiting } }
    public var isWorking: Bool { runner != nil }

    // MARK: Hearing

    /// Tells the ear which words need no more waiting.
    public func advise(_ ear: Ear) {
        ear.isComplete = { Shortcuts.match($0) != nil || Self.isControl($0) }
        ear.judge = { [weak self] s in guard let c = await self?.checker else { return false }; return await c.isFinished(s) }
    }

    /// Words as they are being said. Only used to get out of the way quickly.
    public func hearing(_ partial: String) {
        caption(partial)
        guard isWorking, !pausedByUser else { return }
        if partial.isEmpty { agent.hold(false); return } // It was a cough, not a "no".
        let first = Shortcuts.plain(partial).split(separator: " ").first.map(String.init) ?? partial.lowercased()
        if ["stop", "wait", "no", "hold", "pause", "actually", "cancel", "don't", "never"].contains(first) {
            agent.hold(true)
            // In case nothing follows.
            let turn = utterance
            Task { try? await Task.sleep(for: .seconds(6)); if turn == utterance, !pausedByUser { agent.hold(false) } }
        }
    }

    /// Shows the words only if they seem to be for us, so a conversation in the room does not get subtitles.
    private func caption(_ partial: String) {
        latest = partial
        let count = partial.split(separator: " ").count
        if checker?.isReady != true || confirmation != nil || question != nil || Self.isControl(partial) || Shortcuts.match(partial) != nil { listening = true }
        if listening { stage?.caption(Vocabulary.correct(partial)); return }
        guard !weighing, count >= 2, count > weighed, count < 16 else { return }
        weighing = true; weighed = count
        let turn = utterance
        Task {
            let p = await checker?.isRequest(partial) ?? 1
            weighing = false
            guard turn == utterance else { return }
            if p > -0.3 { listening = true; stage?.caption(Vocabulary.correct(latest)) } else if latest != partial { caption(latest) }
        }
    }

    /// The user's pointer or keyboard is busy, or not any more.
    public func yield(_ on: Bool) { if !pausedByUser { agent.hold(on) } }

    public func heard(_ u: Utterance) async {
        let words = u.text, plain = Shortcuts.plain(words)
        listening = false; weighed = 0; utterance += 1
        defer { if !pausedByUser { agent.hold(false) } }
        guard !plain.isEmpty || Self.isYes(words) else { return }
        stage?.detail("heard: \(words)")

        // 1. Words that control us. These never wait for a model.
        switch Self.control(plain) {
        case .stop: stopEverything(); stage?.bubble("Stopped", important: false); return
        case .skip:
            lastActivity = Date()
            if current != nil { skip() } else if let w = waiting.last { finish(w.id, .dropped) }
            return
        case .pause where confirmation != nil || question != nil: extend(); return // Already waiting. Give them more time.
        case .pause: if isWorking { pausedByUser = true; agent.hold(true); mood = .paused }; return
        case .resume where pausedByUser: resume(); return
        case .sleep: stopEverything(); onSleep(); return
        case .clear where !marks.isEmpty: clearMarks(); return
        default: break
        }

        // 2. An answer we are waiting for.
        if let c = confirmation {
            // Speech that started before the question appeared cannot be an answer to it.
            if Self.isYes(words) || Self.isNo(plain) {
                if u.began > c.shown { answer(Self.isYes(words) ? .yes : .no) } else { stage?.bubble("Say yes or no", important: true) }
                return
            }
            if Self.isFiller(words) { stage?.bubble("Say yes or no", important: true); return }
        }
        // The rest may wait for the local model, so it goes in the order it was said.
        let before = tail, mine = Task { await before?.value; await consider(u, plain) }
        tail = mine
        await mine.value
    }
    private func consider(_ u: Utterance, _ plain: String) async {
        let words = Vocabulary.correct(u.text) // Yes, no and stop were settled before this, on what was really said.
        if words != u.text { stage?.detail("put right: \(words)") }
        if let c = confirmation, u.began > c.shown {
            if await isForUs(words, strict: true), confirmation?.id == c.id { lastActivity = Date(); answer(.instead(words)) } else { stage?.caption("") }
            return
        }
        if let q = question, u.began > q.shown {
            if Self.isFiller(words), !Self.isYes(words), plain != "okay", plain != "ok" { return }
            if let checker, checker.isReady, await !checker.isAnswer(words, to: q.text) { stage?.detail("not an answer: \(words)"); stage?.caption(""); return }
            if question?.id == q.id { lastActivity = Date(); answerQuestion(words) }
            return
        }

        // A yes with nothing to approve: the tail of the last answer, or not for us.
        if Self.isYes(words), Date().timeIntervalSince(lastAnswer) < 4 || !plain.contains("it") { return }
        // "No, no, no" at what it is doing.
        if Self.isNo(plain) { if isWorking { skip(); stage?.bubble("Stopped", important: false) }; return }

        if Self.isFiller(words) { return }

        // 3. Talk that is not for us stays on this Mac.
        guard await isForUs(words, strict: false) else { stage?.detail("not for me: \(words)"); stage?.caption(""); return }
        // Going on with the same sentence after a pause counts as a correction too.
        let carriesOn = u.began.timeIntervalSince(lastFiled) < 2.5 && Self.soundsLikeMore(words)
        file(words, sure: confidence > 0)
        if isWorking, carriesOn || Self.soundsLikeCorrection(words) { agent.reconsider() }
    }

    /// Typing needs no guessing about who it is for.
    public func typed(_ words: String, since: Date = Date()) async {
        switch Self.control(Shortcuts.plain(words)) {
        case .none: break
        default: await heard(Utterance(words)); return
        }
        if let c = confirmation, since > c.shown { answer(Self.isYes(words) ? .yes : Self.isNo(Shortcuts.plain(words)) ? .no : .instead(words)); return }
        if let q = question, since > q.shown { answerQuestion(words); return }
        file(words)
        if isWorking, Self.soundsLikeCorrection(words) { agent.reconsider() }
    }

    /// Spoken and checked: adds tasks and gets going.
    public func file(_ words: String, sure: Bool = true) {
        if sure { lastActivity = Date() }
        lastFiled = Date()
        let place = whereabouts(), busy = isWorking
        for (i, part) in Self.split(words).enumerated() {
            var j = Job(id: nextID, text: part)
            j.target = place.app; j.pointer = i == 0 ? place.pointer : nil; j.follows = busy || i > 0; j.sure = sure
            jobs.append(j)
            nextID += 1
        }
        if jobs.count > 60 { jobs.removeFirst(jobs.count - 60) }
        work()
    }

    private func isForUs(_ words: String, strict: Bool) async -> Bool {
        confidence = 1
        if Shortcuts.match(words) != nil || Self.callsUs(words) || Vocabulary.isLesson(words) { return true }
        guard let checker else { return true }
        // Without the local model there is nothing to ask, and everything goes to Claude. If it is only slow or has crashed, private talk must not slip through meanwhile.
        if !checker.isReady { _ = await checker.waitUntilReady(seconds: 12) }
        guard checker.everReady else { return true }
        var answer = await checker.isRequest(words)
        if answer == nil {
            if checker.isDead, let new = revive() { use(new); _ = await new.waitUntilReady(seconds: 12) }
            answer = await self.checker?.isRequest(words)
        }
        guard let p = answer else { stage?.detail("the local model did not answer"); return false }
        confidence = p
        stage?.detail(String(format: "for me? %+.1f", p))
        // Kept low on purpose: Claude sorts out the doubtful ones. In the middle of something, "Thursday, not Friday" has to get through.
        let engaged = isWorking || Date().timeIntervalSince(lastActivity) < 12
        return p > (strict ? -0.5 : engaged ? -1 : -0.6)
    }

    // MARK: Working

    private func work() {
        guard runner == nil else { return }
        runner = Task {
            while let i = jobs.firstIndex(where: { $0.state == .waiting }) {
                jobs[i].state = .doing; jobs[i].mentioned = true
                let job = jobs[i]
                if let why = obstacle() { finish(job.id, .failed); stage?.bubble(why, important: true); continue }
                mood = pausedByUser ? .paused : .working
                if !marks.isEmpty { clearMarks() }
                let target = job.follows ? agent.place ?? job.target : job.target
                var context = ""
                if let t = job.target, t != target, let name = NSRunningApplication(processIdentifier: t)?.localizedName { context += "The user is now looking at \(name). Use open if the task belongs there." }
                let others = waiting
                if !others.isEmpty { context += (context.isEmpty ? "" : "\n") + "Waiting after this, do not do them yet: " + others.map { "\($0.id) \"\($0.text)\"" }.joined(separator: ", ") }
                for o in others { if let k = jobs.firstIndex(where: { $0.id == o.id }) { jobs[k].mentioned = true } }
                let agent = agent!
                let r = await Task.detached { await agent.run(job.text, in: target, pointer: job.follows ? nil : job.pointer, context: context) }.value
                if let k = jobs.firstIndex(where: { $0.id == job.id }), jobs[k].state == .doing { finish(job.id, r.ignored ? .dropped : r.ok ? .done : .failed) }
                // A one-step shortcut speaks for itself, and an answer should not be replaced by "done".
                if !r.ignored, r.message != "Stopped", !(r.ok && (r.turns == 0 || r.said)) { stage?.bubble(r.message, important: !r.ok || r.actions == 0) }
                stage?.detail(String(format: "task %d: %d actions, %d turns, first action after %.2f s, %.2f s in total", job.id, r.actions, r.turns, r.firstActionSeconds ?? 0, r.seconds))
                if !r.ignored { lastActivity = Date() }
            }
            runner = nil; mood = .idle
            warmUp()
        }
    }

    private func finish(_ id: Int, _ state: Job.State) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[i].state = state; jobs[i].ended = Date()
    }

    // MARK: Controls

    public func stopEverything() {
        for w in waiting { finish(w.id, .dropped) }
        skip()
        clearMarks()
    }
    public func skip() {
        pausedByUser = false
        if current != nil { agent.stop() }
        if confirmation != nil { answer(.no) }
        if question != nil { answerQuestion(nil) }
    }
    public func resume() { pausedByUser = false; agent.hold(false); mood = isWorking ? .working : .idle }
    private func extend() { if let c = confirmation { expire(c.id) }; if let q = question { expire(q.id) } }
    public func clearMarks() { if !marks.isEmpty { marks = []; stage?.marks([]) } }

    public func answer(_ r: Reply) {
        guard let c = confirmation else { return }
        confirmation = nil; lastAnswer = Date(); mood = pausedByUser ? .paused : .working
        c.reply.resume(returning: r)
    }
    public func answerQuestion(_ s: String?) {
        guard let q = question else { return }
        question = nil; mood = pausedByUser ? .paused : .working
        q.reply.resume(returning: s)
    }

    // MARK: AgentUI

    nonisolated public func accepted() {
        DispatchQueue.main.async { if let i = self.jobs.firstIndex(where: { $0.state == .doing && !$0.sure }) { self.jobs[i].sure = true } }
    }
    nonisolated public func show(_ event: AgentEvent) {
        DispatchQueue.main.async {
            switch event {
            case .step(let s): self.stage?.step(s)
            case .problem(let s): self.stage?.step("! " + s)
            case .said(let s): self.stage?.bubble(s, important: true)
            case .detail(let s): self.stage?.detail(s)
            }
        }
    }
    public func confirm(_ action: String) async -> Reply {
        if agent.isStopped { return .no }
        nextID += 1
        let id = nextID
        expire(id)
        return await withCheckedContinuation { confirmation = (id, action, Date(), $0); mood = .confirming(action) }
    }
    /// Nobody answering means no. Saying "hold on" starts the wait again.
    private func expire(_ id: Int) {
        patience?.cancel()
        patience = Task { [weak self] in
            try? await Task.sleep(for: .seconds(90))
            guard !Task.isCancelled, let self else { return }
            if confirmation?.id == id { answer(.no) }
            if question?.id == id { answerQuestion(nil) }
        }
    }
    public func ask(_ q: String) async -> String? {
        if agent.isStopped { return nil }
        nextID += 1
        let id = nextID
        expire(id)
        return await withCheckedContinuation { question = (id, q, Date(), $0); mood = .asking(q) }
    }
    public func aim(_ rect: CGRect?, _ label: String) async { await stage?.aim(rect, label) }
    nonisolated public func mark(_ m: Mark?) {
        DispatchQueue.main.async { self.marks = m.map { self.marks + [$0] } ?? []; self.stage?.marks(self.marks) }
    }
    nonisolated public func expect(_ words: [String]) { DispatchQueue.main.async { self.stage?.expect(words) } }

    public func overheard() async -> String? {
        let new = jobs.filter { $0.state == .waiting && !$0.mentioned }
        guard !new.isEmpty else { return nil }
        for n in new { if let i = jobs.firstIndex(where: { $0.id == n.id }) { jobs[i].mentioned = true } }
        return "Meanwhile the user said, as new waiting tasks: " + new.map { "\($0.id) \"\($0.text)\"" }.joined(separator: ", ")
            + ". Write now N for one that changes, corrects or adds to the task in hand, and act on it; drop N for one that is not for you or cancels a waiting task."
    }
    public func route(_ command: Command) async {
        switch command {
        case .now(let n), .drop(let n):
            guard let i = jobs.firstIndex(where: { $0.id == n }), jobs[i].state == .waiting else { return }
            if case .now = command, let c = jobs.firstIndex(where: { $0.state == .doing }) { jobs[c].text += " — " + jobs[i].text }
            jobs[i].state = .dropped; jobs[i].ended = Date()
        default: break
        }
    }

    // MARK: Understanding words without a model

    enum Control { case stop, skip, pause, resume, sleep, clear, none }
    nonisolated static func control(_ plain: String) -> Control {
        switch plain {
        case "stop", "stop it", "stop that", "stop everything", "stop stop", "stop stop stop", "cancel everything", "cancel all", "abort", "stop working", "clear the list", "forget everything": .stop
        case "skip", "skip it", "skip this", "skip that", "skip this one", "never mind", "nevermind", "never mind that", "never mind skip it", "cancel", "cancel that", "cancel it", "cancel this", "forget it", "forget that", "forget about it", "next task": .skip
        case "pause", "wait", "wait wait", "hold on", "wait a second", "wait a minute", "one second", "one moment", "hang on": .pause
        case "continue", "go on", "resume", "carry on", "keep going", "go ahead", "yes", "unpause": .resume
        case "stop listening", "stop listening to me", "go to sleep", "turn yourself off": .sleep
        case "clear", "clear that", "clear the screen", "clear the marks", "remove that", "got it", "done": .clear
        default: .none
        }
    }

    /// Short words that need no more waiting to see if a sentence follows.
    nonisolated public static func isControl(_ s: String) -> Bool {
        let p = Shortcuts.plain(s)
        return control(p) != .none && !["wait", "cancel", "clear", "done", "continue"].contains(p) || isYes(s) || ["nope", "don't send it", "don't do it", "dismiss"].contains(p)
    }

    /// Only a short, whole, unmistakable yes counts. "Okay" does not; people say it all day.
    nonisolated static func isYes(_ s: String) -> Bool {
        let w = words(s)
        guard (1...6).contains(w.count), w.allSatisfy({ yesWords.contains($0) }) else { return false }
        let t = " " + w.joined(separator: " ") + " "
        return [" yes ", " yeah ", " yep ", " yup ", " sure ", " go ahead ", " do it ", " send it ", " confirm ", " confirmed ", " approve ", " approved "].contains { t.contains($0) }
    }
    nonisolated private static let yesWords: Set<String> = ["yes", "yeah", "yep", "yup", "sure", "ok", "okay", "please", "go", "ahead", "do", "it", "send", "that", "confirm", "confirmed", "approve", "approved", "correct", "looks", "good", "and", "now", "thanks"]
    nonisolated static func callsUs(_ s: String) -> Bool { s.lowercased().prefix(20).contains("deskhand") || s.lowercased().prefix(20).contains("desk hand") }
    /// Sounds people make that ask for nothing.
    nonisolated static func isFiller(_ s: String) -> Bool { words(s).allSatisfy { yesWords.contains($0) || fillers.contains($0) } && !["do", "go", "send"].contains { words(s).contains($0) } }
    nonisolated private static let fillers: Set<String> = ["um", "uh", "uhm", "hmm", "hm", "mm", "mhm", "ah", "oh", "er", "hey", "hi", "hello", "right", "well", "so", "great", "nice", "cool", "perfect", "wow", "thank", "you", "alright", "all", "then", "the", "a", "i", "but"]
    nonisolated static func isNo(_ plain: String) -> Bool {
        ["no", "nope", "nah", "don't", "do not", "no don't", "don't do it", "don't do that", "don't send it", "don't send", "no thanks", "no no", "no no no", "not yet", "decline", "deny", "dismiss"].contains(plain)
    }
    nonisolated private static func words(_ s: String) -> [String] {
        s.lowercased().replacingOccurrences(of: "’", with: "'").split { !$0.isLetter && $0 != "'" }.map(String.init)
    }
    nonisolated static func soundsLikeCorrection(_ s: String) -> Bool {
        let w = words(s)
        guard let f = w.first(where: { !["hey", "oh", "um", "uh", "so", "okay", "ok", "well"].contains($0) }) else { return false }
        return ["no", "wait", "actually", "not", "don't", "instead", "sorry", "make", "change", "and", "also", "with", "but", "use"].contains(f) || w.last == "instead" || s.lowercased().contains(" instead of ") || s.lowercased().contains("i meant")
    }

    /// "Write to Sam" … "saying lunch is at noon".
    nonisolated static func soundsLikeMore(_ s: String) -> Bool {
        words(s).first.map { ["saying", "that", "about", "to", "for", "in", "on", "at", "from", "because", "which", "who", "where", "asking", "telling", "or", "if", "so"].contains($0) } ?? false
    }

    nonisolated private static let verbs = "open|write|send|reply|respond|go|click|press|scroll|find|search|look|close|save|add|make|create|copy|paste|move|delete|check|show|put|set|select|read|switch|mark|archive|schedule|book|summari[sz]e|start|play|rename|draft|tell me|give me|fill|turn|change|download|upload|type|take|get|compose|email|message"
    nonisolated private static let breaks = try! NSRegularExpression(
        pattern: "(?:[.!?;,]\\s+|(?<!\\band)\\s+)(?=(?:and then|then|after that|and after that|next|finally|and finally|and now)[, ]+(?:please )?(?:\(verbs))\\b)|[.!?;]\\s+(?=(?:now|also|and also|and)[, ]+(?:please )?(?:\(verbs))\\b)", options: .caseInsensitive)

    /// "Open email. Now write to Sam, then scroll down" is three tasks. When in doubt it stays one; Claude can do several things in one task.
    nonisolated static func split(_ s: String) -> [String] {
        var parts: [String] = [], from = s.startIndex
        for m in breaks.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
            guard let r = Range(m.range, in: s) else { continue }
            // "Write to Sam that he should sign it and then send it back" is one message, not two tasks.
            let sentence = s[from..<r.lowerBound]
            if !".!?;".contains(s[r.lowerBound]), sentence.range(of: "\\b(that|saying|says?|tell|telling|ask|asking|type|dictate)\\b", options: [.regularExpression, .caseInsensitive]) != nil { continue }
            parts.append(String(s[from..<r.lowerBound])); from = r.upperBound
        }
        parts.append(String(s[from...]))
        // "Open email. Write to Sam": the first part is instant on its own, so let it be.
        if let first = parts.first, let stop = first.indices.first(where: { ".!?".contains(first[$0]) && first[first.index(after: $0)...].first?.isWhitespace == true }), Shortcuts.match(String(first[..<stop])) != nil {
            let rest = String(first[first.index(after: stop)...])
            parts.replaceSubrange(0...0, with: [String(first[..<stop]), rest])
        }
        // Likewise "open email and write to Sam".
        if let first = parts.first, let r = first.range(of: " and ", options: .caseInsensitive), case .open = Shortcuts.match(String(first[..<r.lowerBound])) {
            parts.replaceSubrange(0...0, with: [String(first[..<r.lowerBound]), String(first[r.upperBound...])])
        }
        return parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { $0.contains(where: \.isLetter) }
    }
}
