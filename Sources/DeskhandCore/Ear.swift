import AVFoundation
import Speech

/// One thing the user said, from when they started until they paused.
public struct Utterance: Sendable {
    public let text: String
    public let began: Date
    public init(_ text: String, began: Date = Date()) { self.text = text; self.began = began }
}

/// Listens without end and cuts speech into utterances at pauses. Apple's on-device recogniser; audio never leaves the Mac.
public final class Ear: @unchecked Sendable {
    /// Everything said so far in the current utterance, each time it changes.
    public var onPartial: @Sendable (String) -> Void = { _ in }
    public var onUtterance: @Sendable (Utterance) -> Void = { _ in }
    /// Loudness from 0 to 1, about twenty times a second.
    public var onLevel: @Sendable (Float) -> Void = { _ in }
    /// The microphone was lost and did not come back.
    public var onTrouble: @Sendable (String) -> Void = { _ in }
    /// True when the words so far are complete on their own ("scroll down", "stop"), so a shorter pause will do.
    public var isComplete: @Sendable (String) -> Bool = { _ in false }
    /// Asked once it goes quiet, about the words so far: is the thought finished?
    public var judge: @Sendable (String) async -> Bool = { _ in false }

    private let engine = AVAudioEngine()
    private let queue = DispatchQueue(label: "ear") // Guards everything below.
    private var analyzer: SpeechAnalyzer?
    private var feed: AsyncStream<AnalyzerInput>.Continuation?
    private var format: AVAudioFormat?
    private var reader: Task<Void, Never>?
    private var timer: DispatchSourceTimer?
    private var observer: NSObjectProtocol?

    private var settled = "", unsettled = ""
    private var began: Date?, changed = Date(), loud = Date(), spoke = false
    private var pushed = 0.0                 // Seconds of audio handed over so far.
    private var asked = -1.0, askedAt = Date.distantPast   // The last moment we asked to have finished.
    private var judged = "", finished = false
    private var reported = -1.0              // Where in the audio the last utterance sent early ended.
    private var floorLevel: Float = -50
    private var vocabulary: [String] = []

    public init() {}

    /// Dictation rather than transcription: measured on 24 spoken commands in three voices it got 1% of words wrong
    /// with a vocabulary, against 24 to 46% for SpeechTranscriber, which drops short phrases such as "yes".
    private static func makeTranscriber() async throws -> DictationTranscriber {
        let locale = await DictationTranscriber.supportedLocale(equivalentTo: .current) ?? Locale(identifier: "en_US")
        let t = DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [.punctuation], reportingOptions: [.volatileResults, .frequentFinalization], attributeOptions: [])
        // macOS fetches the language the first time it is used.
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [t]) { try await request.downloadAndInstall() }
        return t
    }

    static let commonWords = ["Deskhand", "open email", "mark it urgent", "scroll down", "scroll up", "stop", "skip this", "go ahead", "send it", "yes", "never mind", "new tab", "reply", "draft", "undo", "calendar", "archive"]

    /// Words likely to come up: app names, people, and what is on screen. This is what makes names come out right.
    public func expect(_ words: [String]) {
        var seen = Set<String>()
        let all = (Self.commonWords + Vocabulary.terms + words).filter { $0.count > 2 && $0.count < 50 && seen.insert($0.lowercased()).inserted }.prefix(300)
        queue.async {
            guard Array(all) != self.vocabulary else { return }
            self.vocabulary = Array(all)
            self.applyVocabulary()
        }
    }
    private func applyVocabulary() {
        let context = AnalysisContext()
        context.contextualStrings[.general] = vocabulary.isEmpty ? Self.commonWords + Vocabulary.terms : vocabulary
        Task { [analyzer] in try? await analyzer?.setContext(context) }
    }

    // MARK: Starting and stopping

    public func start() async throws {
        guard await AVCaptureDevice.requestAccess(for: .audio) else { throw HandError("the microphone is not allowed: System Settings > Privacy & Security > Microphone") }
        try await open()
        try tapMicrophone()
        // Plugging in headphones changes the microphone and stops the engine.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            self?.reconnect(tries: 12)
        }
    }

    /// A new microphone can take a few seconds to be ready.
    private func reconnect(tries: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.observer != nil, !self.engine.isRunning else { return }
            self.engine.inputNode.removeTap(onBus: 0)
            do { try self.tapMicrophone() } catch { tries > 1 ? self.reconnect(tries: tries - 1) : self.onTrouble("\(error)") }
        }
    }

    /// Plays a recording in at normal speed, as if it were being said now.
    public func start(playing file: URL) async throws {
        try await open()
        let f = try AVAudioFile(forReading: file), format = f.processingFormat, step = AVAudioFrameCount(format.sampleRate / 20)
        let converter = AVAudioConverter(from: format, to: self.format!)!
        let start = Date()
        var n = 0.0
        while f.framePosition < f.length, let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: step) {
            try f.read(into: b, frameCount: step)
            push(b, converter)
            n += 0.05
            let ahead = n - Date().timeIntervalSince(start)
            if ahead > 0 { try await Task.sleep(for: .seconds(ahead)) }
        }
        for i in 0..<100 { // Silence, until the last utterance has ended.
            if i > 30, queue.sync(execute: { Self.trim(settled + unsettled).isEmpty }) { break }
            let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: step)!
            b.frameLength = step
            push(b, converter)
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func open() async throws {
        let transcriber = try await Self.makeTranscriber()
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else { throw HandError("speech recognition is not available") }
        try await analyzer.prepareToAnalyze(in: format)
        let (stream, feed) = AsyncStream.makeStream(of: AnalyzerInput.self)
        try await analyzer.start(inputSequence: stream)
        queue.sync { self.analyzer = analyzer; self.feed = feed; self.format = format; pushed = 0; asked = -1; reported = -1; spoke = false; applyVocabulary() }
        reader = Task { [weak self] in
            do {
                for try await r in transcriber.results {
                    let text = String(r.text.characters), final = r.isFinal, end = r.range.end.seconds
                    self?.queue.async { self?.received(text, final, end) }
                }
            } catch {}
        }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(40))
        t.setEventHandler { [weak self] in self?.checkForPause() }
        t.resume()
        timer = t
    }

    private func tapMicrophone() throws {
        guard let format else { return }
        let mic = engine.inputNode, native = mic.outputFormat(forBus: 0)
        guard native.sampleRate > 0, let converter = AVAudioConverter(from: native, to: format) else { throw HandError("no microphone found") }
        mic.installTap(onBus: 0, bufferSize: AVAudioFrameCount(native.sampleRate / 20), format: native) { [weak self] b, _ in self?.push(b, converter) }
        engine.prepare()
        try engine.start()
    }

    public func stop() async {
        if let o = observer { observer = nil; NotificationCenter.default.removeObserver(o) }
        if engine.isRunning { engine.stop(); engine.inputNode.removeTap(onBus: 0) }
        timer?.cancel(); timer = nil
        feed?.finish()
        await analyzer?.cancelAndFinishNow()
        reader?.cancel(); reader = nil
        queue.sync { analyzer = nil; feed = nil; settled = ""; unsettled = "" }
    }

    // MARK: Sound in

    private func push(_ buffer: AVAudioPCMBuffer, _ converter: AVAudioConverter) {
        guard let format, let feed else { return }
        let room = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: room) else { return }
        var used = false
        converter.convert(to: out, error: nil) { _, status in
            status.pointee = used ? .noDataNow : .haveData
            defer { used = true }
            return used ? nil : buffer
        }
        guard out.frameLength > 0 else { return }
        feed.yield(AnalyzerInput(buffer: out))

        var sum: Float = 0
        if let s = buffer.floatChannelData?[0] { for i in 0..<Int(buffer.frameLength) { sum += s[i] * s[i] } }
        let db = 10 * log10(max(sum / Float(max(buffer.frameLength, 1)), 1e-9)), seconds = Double(out.frameLength) / format.sampleRate
        queue.async {
            self.pushed += seconds
            // The background level drops quickly and rises slowly, so it settles on the room rather than the voice.
            self.floorLevel = db < self.floorLevel ? db : min(self.floorLevel + 0.15, -35)
            if db > max(self.floorLevel + 10, -55) { self.loud = Date(); self.spoke = true }
            self.onLevel(min(1, max(0, (db - max(self.floorLevel, -60) - 6) / 30)))
        }
    }

    // MARK: Words out

    private func received(_ text: String, _ final: Bool, _ end: Double) {
        // Late wording for something already reported; taking it again would do it twice.
        if end <= reported { return }
        let before = settled + unsettled
        if final { settled += text; unsettled = "" } else { unsettled = text }
        let now = settled + unsettled
        guard now != before else { return }
        changed = Date()
        if began == nil, !Self.trim(now).isEmpty { began = Date().addingTimeInterval(-0.6) }
        onPartial(Self.trim(now))
    }

    static func trim(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(t.drop { ",.;:!? ".contains($0) })
    }

    private func checkForPause() {
        let now = Date(), quiet = now.timeIntervalSince(loud), still = now.timeIntervalSince(changed)
        // The moment it goes quiet, ask for the finished wording. It comes back in about 20 ms; waiting for it unasked takes a second.
        if spoke, quiet > 0.3 || (!unsettled.isEmpty && still > 1.5) {
            spoke = false
            asked = pushed; askedAt = now
            let end = CMTime(seconds: asked, preferredTimescale: 48000)
            Task { [analyzer] in try? await analyzer?.finalize(through: end) }
            return
        }
        let text = Self.trim(settled + unsettled)
        guard !text.isEmpty, unsettled.isEmpty || now.timeIntervalSince(askedAt) > 0.3 else { return }
        // Half a thought ("write to Sam and…") earns a longer pause than a finished one.
        let wait = isComplete(text) ? 0.32 : Self.soundsUnfinished(text) ? 1.6 : judged == text && finished ? 0.45 : 0.8
        if quiet > 0.3, judged != text, wait == 0.8 {
            judged = text; finished = false
            Task { [weak self, judge] in let yes = await judge(text); self?.queue.async { if self?.judged == text { self?.finished = yes } } }
        }
        guard quiet > wait || still > wait + 1.4 else { return }
        let start = began ?? now
        if !unsettled.isEmpty { reported = pushed }
        settled = ""; unsettled = ""; began = nil; judged = ""
        onUtterance(Utterance(text, began: start))
    }

    static func soundsUnfinished(_ s: String) -> Bool {
        let last = s.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "'" }).last.map(String.init) ?? ""
        return ["and", "or", "to", "the", "a", "an", "that", "with", "for", "of", "in", "on", "at", "but", "then", "my", "is", "so", "um", "uh", "like", "from", "about", "saying", "because", "it's", "i'm"].contains(last)
    }
}
