import Foundation

/// What the user wants remembered, in a plain text file they can read and edit.
public enum Notes {
    public static var file: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/deskhand/notes.txt")
    private static var raw: String { (try? Data(contentsOf: file)).map { String(decoding: $0, as: UTF8.self) } ?? "" }
    /// Lines starting with # are comments.
    public static var text: String { raw.split(separator: "\n").filter { !$0.hasPrefix("#") }.joined(separator: "\n") }

    static var forPlanner: String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return "Default email app: \(DefaultApp.mail?.name ?? "unknown"). Default browser: \(DefaultApp.browser?.name ?? "unknown").\n"
            + (t.isEmpty ? "" : "The user's own standing notes:\n\(t.prefix(4000))\n")
            + Vocabulary.forPlanner
    }

    /// True when the user's own words ask for something to be remembered.
    static func allowed(by words: String) -> Bool {
        words.range(of: "remember|from now on|always|never|when i say|note that|by default", options: [.regularExpression, .caseInsensitive]) != nil
    }

    public static func create() {
        for l in ["Write anything Deskhand should know, one thing per line. Lines starting with # are ignored. For example:",
                  "When I say email, open https://mail.google.com in Chrome.", "Sign my messages with my first name."] { add("# " + l) }
    }
    public static func add(_ line: String) { _ = append(ScreenReader.clean(line, 300), to: file) }
    static func append(_ line: String, to file: URL) -> Bool {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
        // Adds to the end and never rewrites, whatever the file holds.
        guard let h = try? FileHandle(forWritingTo: file), let end = try? h.seekToEnd() else { return false }
        defer { try? h.close() }
        let old = (try? Data(contentsOf: file)) ?? Data()
        return (try? h.write(contentsOf: Data(((end == 0 || old.last == 0x0A ? "" : "\n") + line + "\n").utf8))) != nil
    }
}
