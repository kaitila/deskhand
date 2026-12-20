import AppKit

/// Names and terms the user wants spelled their way, in a plain text file they can read and edit.
/// Apple's recogniser is told them, but seldom takes the hint: measured on 12 sentences with unusual names it helped once, and a custom
/// language model with pronunciations did no better. So known mishearings are put right afterwards, and Claude, who gets the list, does the rest.
public enum Vocabulary {
    public struct Entry: Equatable, Sendable {
        public var term: String
        public var heard: [String]      // What speech recognition has made of it. One ending in ? may also be meant as it is, so Claude decides.
    }

    public static var file: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/deskhand/words.txt")

    private static let lock = NSLock()
    private static var known: (file: URL, stamp: Date?, size: Int, entries: [Entry], fix: (NSRegularExpression, [String: String])?)?

    /// Read again whenever the file has changed, so an edit counts from the next sentence.
    private static func load() -> (entries: [Entry], fix: (NSRegularExpression, [String: String])?) {
        lock.withLock {
            let a = try? FileManager.default.attributesOfItem(atPath: file.path), stamp = a?[.modificationDate] as? Date, size = a?[.size] as? Int ?? 0
            if let k = known, k.file == file, k.stamp == stamp, k.size == size { return (k.entries, k.fix) }
            let text = (try? Data(contentsOf: file)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            let entries = parse(text), fix = fixer(entries)
            known = (file, stamp, size, entries, fix)
            return (entries, fix)
        }
    }
    public static var entries: [Entry] { load().entries }
    static var terms: [String] { entries.map(\.term) }

    /// One per line: "Term", or "Term: misheard, misheard". The latest line wins, so a spelling can be corrected by adding to the end.
    static func parse(_ text: String) -> [Entry] {
        var out: [Entry] = []
        for line in text.split(whereSeparator: \.isNewline) where !line.trimmingCharacters(in: .whitespaces).hasPrefix("#") {
            let p = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let term = p.first, !term.isEmpty else { continue }
            let heard = p.count < 2 ? [] : p[1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && $0 != term }
            let same = out.firstIndex { key($0.term) == key(term) }
            let old = same.map { out.remove(at: $0).heard } ?? []
            // What is now known to be a mishearing is no longer a spelling, nor a mishearing of something else.
            let wrong = Set(heard.map(key)).subtracting([key(term)])
            out.removeAll { wrong.contains(key($0.term)) }
            for i in out.indices { out[i].heard.removeAll { wrong.contains(key($0)) || key($0) == key(term) } }
            out.append(Entry(term: term, heard: old.filter { !wrong.contains(key($0)) } + heard))
        }
        return out
    }
    private static func key(_ s: String) -> String { s.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    private static func fixer(_ entries: [Entry]) -> (NSRegularExpression, [String: String])? {
        var to: [String: String] = [:]
        for e in entries { for h in e.heard where !h.hasSuffix("?") { to[key(h)] = e.term } }
        guard !to.isEmpty else { return nil }
        // Longest first, and all in one pass, so one fix cannot set off another.
        let any = to.keys.sorted { $0.count > $1.count }.map { $0.split(separator: " ").map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "\\s+") }.joined(separator: "|")
        return (try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}])(?:\(any))(?![\\p{L}\\p{N}])", options: .caseInsensitive)).map { ($0, to) }
    }

    /// Puts known mishearings right. Whole words only.
    public static func correct(_ s: String) -> String {
        guard let (pattern, to) = load().fix else { return s }
        var out = "", from = s.startIndex
        for m in pattern.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
            guard let r = Range(m.range, in: s), let term = to[key(String(s[r]))] else { continue }
            out += s[from..<r.lowerBound] + term
            from = r.upperBound
        }
        return out + s[from...]
    }

    static var forPlanner: String {
        var list = "", left = 3000
        for e in entries.reversed() {
            let maybe = e.heard.filter { $0.hasSuffix("?") }.map { "\"\($0.dropLast())\"" }
            let t = e.term + (maybe.isEmpty ? "" : " (may reach you as \(maybe.joined(separator: " or ")))")
            left -= t.count + 2; if left < 0 { break }; list += (list.isEmpty ? "" : ", ") + t
        }
        return list.isEmpty ? "" : "Names and terms as the user spells them: \(list)\n"
    }

    // MARK: Learning

    /// Saves a spelling, if it came from the user and not from something on screen. Returns why not, or nil.
    static func learn(_ term: String, heard: String, from words: [String], earlier: [String] = []) async -> String? {
        let term = ScreenReader.clean(term, 60).trimmingCharacters(in: .whitespaces)
        guard term.contains(where: \.isLetter), !term.contains(":"), !term.hasPrefix("#"), term.split(separator: " ").count <= 5 else { return "spell takes one name or term" }
        guard said(term, in: words) || words.contains(where: isAboutSpelling) else { return "only save spellings the user gave you" }
        var also = ScreenReader.clean(heard, 60).trimmingCharacters(in: .whitespaces)
        if also.contains(where: { ":,#".contains($0) }) || key(also) == key(term) || !said(also, in: words + earlier) { also = "" }
        if !also.isEmpty { also = await isOrder(also) ? "" : isWord(also) ? also + "?" : also }
        if let e = entries.first(where: { $0.term == term }), also.isEmpty || e.heard.contains(where: { key($0) == key(also) }) { return nil }
        return Notes.append(term + (also.isEmpty ? "" : ": " + also), to: file) ? nil : "the spelling could not be saved"
    }

    /// Compares letters only, so "K-A-I-T-I-L-A" counts as saying Kaitila.
    private static func said(_ s: String, in words: [String]) -> Bool {
        func letters(_ s: String) -> String { s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber } }
        let l = letters(s)
        return l.count > 1 && words.contains { letters($0).contains(l) }
    }
    public static func isAboutSpelling(_ s: String) -> Bool {
        s.range(of: "\\b(spell|spelled|spelt|spelling|written|double|i meant|with an? \\p{L})\\b", options: [.regularExpression, .caseInsensitive]) != nil
    }
    /// "Kaitila is spelled KAITILA": a word said letter by letter, which people seldom do among themselves.
    static func isLesson(_ s: String) -> Bool {
        isAboutSpelling(s) && s.range(of: "\\b(\\p{Lu}{3,}|\\p{L}([-,. ]+\\p{L}\\b){2,})", options: .regularExpression) != nil
    }
    @MainActor private static func isOrder(_ s: String) -> Bool {
        Conductor.isControl(s) || Conductor.isFiller(s) || Conductor.isNo(Shortcuts.plain(s)) || Shortcuts.match(s) != nil
    }
    /// Real words and names, such as "market" and "Kate". Always replacing those would spoil other sentences.
    @MainActor private static func isWord(_ s: String) -> Bool {
        let language = Locale.current.language.languageCode?.identifier ?? "en"
        func known(_ w: String) -> Bool { NSSpellChecker.shared.checkSpelling(of: w, startingAt: 0, language: language, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil).length == 0 }
        return s.split(separator: " ").allSatisfy { known($0.lowercased()) || known($0.capitalized) }
    }

    public static func create() {
        for l in ["Names and terms Deskhand should spell your way, one per line. Lines starting with # are ignored.",
                  "After a colon you can list what it tends to hear instead; those are always replaced.",
                  "End one with ? if it is also a real word or name, and Claude will decide each time. For example:",
                  "Siobhan", "Kubernetes: coobernetes, communities?"] { _ = Notes.append("# " + l, to: file) }
    }
}
