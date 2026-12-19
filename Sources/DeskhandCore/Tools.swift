import Foundation

/// Finds command-line tools. Apps started from Finder do not get the shell's PATH.
enum Tools {
    static func find(_ name: String) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        return (path + [home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", home + "/.claude/local", home + "/.cargo/bin"])
            .map { $0 + "/" + name }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// An empty folder, so the planner never picks up project files from wherever we were started.
    static let emptyFolder: URL = {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("deskhand-\(getuid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
}

/// A child process that talks in lines.
final class LineProcess {
    let process = Process()
    private let input = Pipe(), output = Pipe(), errors = Pipe()
    private let lock = NSLock(), writing = NSLock()
    private var buffer = Data(), errorText = ""
    var onLine: ((String) -> Void)?
    var onExit: ((String) -> Void)?

    init(_ path: String, _ arguments: [String], environment: [String: String], folder: URL) {
        signal(SIGPIPE, SIG_IGN)
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = folder
        process.standardInput = input; process.standardOutput = output; process.standardError = errors
    }

    func start() throws {
        errors.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            guard let self else { return }
            self.lock.withLock { self.errorText = String((self.errorText + String(decoding: d, as: UTF8.self)).suffix(2000)) }
        }
        output.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard let self else { return }
            if d.isEmpty {
                h.readabilityHandler = nil
                self.onExit?(self.lock.withLock { self.errorText })
                return
            }
            self.buffer.append(d)
            while let nl = self.buffer.firstIndex(of: 10) {
                let line = String(decoding: self.buffer[self.buffer.startIndex..<nl], as: UTF8.self)
                self.buffer.removeSubrange(self.buffer.startIndex...nl)
                if !line.isEmpty { self.onLine?(line) }
            }
        }
        try process.run()
    }

    func send(_ object: [String: Any]) throws {
        var d = try JSONSerialization.data(withJSONObject: object)
        d.append(10)
        try writing.withLock { try input.fileHandleForWriting.write(contentsOf: d) }
    }

    func stop() {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }
}
