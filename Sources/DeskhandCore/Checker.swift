import Foundation

/// The local model. Optional: without it, Claude does the final check and `find` is unavailable.
public final class Checker {
    private let child: LineProcess
    private let lock = NSLock()
    private var waiting: [Int: CheckedContinuation<[String: Any]?, Never>] = [:]
    private var next = 1
    private var readyFlag = false, dead = false
    public var isReady: Bool { lock.withLock { readyFlag && !dead } }
    /// False if it never got going, for example because the model was not downloaded.
    public var everReady: Bool { lock.withLock { readyFlag } }
    public var isDead: Bool { lock.withLock { dead } }

    static var script: String? {
        let inApp = Bundle.main.resourceURL?.appendingPathComponent("checker.py").path
        if let inApp, FileManager.default.fileExists(atPath: inApp) { return inApp }
        return Bundle.module.path(forResource: "checker", ofType: "py")
    }

    static func make(_ extra: [String]) throws -> LineProcess {
        guard let uv = Tools.find("uv") else { throw PlannerError(description: "uv is not installed (brew install uv)") }
        guard let script else { throw PlannerError(description: "checker.py is missing") }
        return LineProcess(uv, ["run", "--quiet", "--no-project", "--script", script] + extra, environment: ProcessInfo.processInfo.environment, folder: Tools.emptyFolder)
    }

    /// Starts loading in the background. Returns at once.
    public init() throws {
        child = try Self.make([])
        child.onLine = { [weak self] line in
            guard let self, let m = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { return }
            if m["ready"] != nil { self.lock.withLock { self.readyFlag = true }; return }
            if let id = m["id"] as? Int { self.lock.withLock { self.waiting.removeValue(forKey: id) }?.resume(returning: m) }
        }
        child.onExit = { [weak self] _ in
            guard let self else { return }
            let all = self.lock.withLock { () -> [CheckedContinuation<[String: Any]?, Never>] in
                self.dead = true
                defer { self.waiting = [:] }
                return Array(self.waiting.values)
            }
            all.forEach { $0.resume(returning: nil) }
        }
        try child.start()
    }

    public func waitUntilReady(seconds: Double) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if isReady { return true }
            if lock.withLock({ dead }) { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return isReady
    }

    private func request(_ q: [String: Any], timeout: Double) async -> [String: Any]? {
        guard isReady else { return nil }
        let id = lock.withLock { () -> Int in next += 1; return next }
        var q = q; q["id"] = id
        return await withCheckedContinuation { c in
            lock.withLock { waiting[id] = c }
            do { try child.send(q) } catch { lock.withLock { waiting.removeValue(forKey: id) }?.resume(returning: nil); return }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self else { return }
                self.lock.withLock { self.waiting.removeValue(forKey: id) }?.resume(returning: nil)
            }
        }
    }

    /// Probability of yes, or nil if the model is unavailable.
    public func yes(_ question: String, about state: String) async -> Double? {
        await request(["op": "yesno", "state": state, "question": question], timeout: 1.5)?["p"] as? Double
    }

    /// How much this sounds like something said to a computer, as log odds. Two questions together are far better than either alone.
    public func isRequest(_ words: String) async -> Double? {
        let said = "Someone says: \"\(words)\""
        guard let a = await yes("Is this an instruction or question for a computer assistant, rather than talk between people?", about: said),
              let b = await yes("Could this be done on a computer by clicking and typing?", about: said) else { return nil }
        return (odds(a) + odds(b)) / 2
    }

    /// Whether pressing something with this label does lasting harm, such as sending or paying. Two questions: one alone also stops Reply, Save and Print.
    public func isRisky(_ label: String) async -> Bool {
        guard let a = await yes("Would this action send, publish, buy, pay, submit or permanently delete something?", about: "Next action: click \"\(label)\""),
              let b = await yes("Would pressing this button by accident be a serious problem?", about: "The button says: \"\(label)\"") else { return false }
        return (odds(a) + odds(b)) / 2 > -0.25
    }

    private func odds(_ p: Double) -> Double { log(max(p, 1e-4) / max(1 - p, 1e-4)) }

    /// Whether these words could be the answer to a question we asked.
    public func isAnswer(_ words: String, to question: String) async -> Bool {
        let p = await yes("Is the last line an answer to the question?", about: "An assistant asks: \"\(question)\"\nReply: \"\(words)\"")
        if p ?? 1 > 0.15 { return true }
        return await isRequest(words) ?? 1 > -0.3
    }

    /// Whether the speaker seems to have said all of it, so there is no need to wait for more.
    public func isFinished(_ words: String) async -> Bool {
        await yes("Is this a complete instruction, with nothing missing at the end?", about: words.trimmingCharacters(in: .punctuationCharacters)) ?? 0 > 0.4
    }

    /// Where something is in a picture, as fractions of its size.
    public func locate(_ what: String, in image: URL) async -> CGRect? {
        guard let b = await request(["op": "locate", "image": image.path, "what": what], timeout: 8)?["box"] as? [Double], b.count == 4 else { return nil }
        return CGRect(x: b[0], y: b[1], width: b[2] - b[0], height: b[3] - b[1])
    }

    public func stop() { child.stop() }
    deinit { child.stop() }

    /// Downloads the model once. Blocks until finished.
    public static func download() throws -> Bool {
        let p = try make(["--download"]).process
        p.standardInput = nil; p.standardOutput = FileHandle.standardOutput; p.standardError = FileHandle.standardError
        try p.run(); p.waitUntilExit()
        return p.terminationStatus == 0
    }
}
