import AVFoundation
import Speech

/// Speech to text with Apple's on-device recogniser. Audio never leaves the Mac.
public final class Listener {
    private let engine = AVAudioEngine()
    private var feed: AsyncStream<AnalyzerInput>.Continuation?
    private var analyzer: SpeechAnalyzer?
    private var reader: Task<Void, Never>?

    public init() {}

    private static func makeTranscriber() async throws -> SpeechTranscriber {
        let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current) ?? Locale(identifier: "en_US")
        let t = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        // macOS fetches the language the first time it is used.
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [t]) { try await request.downloadAndInstall() }
        return t
    }

    /// Calls `onText` with everything heard so far, each time it changes.
    public func start(onText: @escaping @Sendable (String) -> Void) async throws {
        guard await AVCaptureDevice.requestAccess(for: .audio) else { throw HandError("the microphone is not allowed: System Settings > Privacy & Security > Microphone") }
        let transcriber = try await Self.makeTranscriber()
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.analyzer = analyzer
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else { throw HandError("speech recognition is not available") }
        let (stream, feed) = AsyncStream.makeStream(of: AnalyzerInput.self)
        self.feed = feed
        reader = Task {
            var settled = ""
            do {
                for try await r in transcriber.results {
                    let text = String(r.text.characters)
                    if r.isFinal { settled += text; onText(settled) } else { onText(settled + text) }
                }
            } catch {}
        }
        try await analyzer.start(inputSequence: stream)

        let mic = engine.inputNode, native = mic.outputFormat(forBus: 0)
        guard native.sampleRate > 0, let converter = AVAudioConverter(from: native, to: format) else { throw HandError("no microphone found") }
        mic.installTap(onBus: 0, bufferSize: 2048, format: native) { buffer, _ in
            let room = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / native.sampleRate) + 32
            guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: room) else { return }
            var used = false
            converter.convert(to: out, error: nil) { _, status in
                status.pointee = used ? .noDataNow : .haveData
                defer { used = true }
                return used ? nil : buffer
            }
            if out.frameLength > 0 { feed.yield(AnalyzerInput(buffer: out)) }
        }
        engine.prepare()
        try engine.start()
    }

    /// Stops the microphone and waits for the last words.
    public func stop() async {
        if engine.isRunning { engine.stop(); engine.inputNode.removeTap(onBus: 0) }
        feed?.finish(); feed = nil
        try? await analyzer?.finalizeAndFinishThroughEndOfInput()
        await reader?.value
        analyzer = nil; reader = nil
    }

    public static func transcribe(file: URL) async throws -> String {
        let transcriber = try await makeTranscriber()
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collect = Task { () -> String in
            var s = ""
            for try await r in transcriber.results where r.isFinal { s += String(r.text.characters) }
            return s
        }
        _ = try await analyzer.analyzeSequence(from: try AVAudioFile(forReading: file))
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        return try await collect.value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
