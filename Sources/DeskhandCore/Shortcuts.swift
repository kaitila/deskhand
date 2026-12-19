import AppKit

/// Which app the user has chosen for a kind of thing.
public enum DefaultApp {
    private static func app(for address: String) -> (name: String, url: URL)? {
        guard let u = URL(string: address), let a = NSWorkspace.shared.urlForApplication(toOpen: u) else { return nil }
        return (a.deletingPathExtension().lastPathComponent, a)
    }
    public static var mail: (name: String, url: URL)? { app(for: "mailto:a@example.com") }
    public static var browser: (name: String, url: URL)? { app(for: "https://example.com") }
}

/// Requests simple enough to run with no model at all.
public enum Shortcuts {
    static let fixed: [String: Command] = [
        "scroll down": .scroll(down: true, nil), "scroll up": .scroll(down: false, nil), "page down": .scroll(down: true, nil), "page up": .scroll(down: false, nil),
        "scroll down a bit": .scroll(down: true, nil), "scroll up a bit": .scroll(down: false, nil), "keep scrolling": .scroll(down: true, nil), "scroll more": .scroll(down: true, nil),
        "new tab": .press("cmd+t"), "open a new tab": .press("cmd+t"), "go back": .press("cmd+["), "go forward": .press("cmd+]"), "reload": .press("cmd+r"), "refresh": .press("cmd+r"),
        "undo": .press("cmd+z"), "undo that": .press("cmd+z"), "redo": .press("cmd+shift+z"), "copy": .press("cmd+c"), "copy that": .press("cmd+c"), "paste": .press("cmd+v"), "select all": .press("cmd+a"),
        "next tab": .press("ctrl+tab"), "previous tab": .press("ctrl+shift+tab"), "zoom in": .press("cmd++"), "zoom out": .press("cmd+-"), "save": .press("cmd+s"),
    ]

    /// Lower case, no punctuation at the ends, and none of the words people put around a request.
    public static func plain(_ request: String) -> String {
        var s = request.lowercased().replacingOccurrences(of: "’", with: "'").trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        var again = true
        while again {
            again = false
            for p in ["hey", "hi", "ok", "okay", "so", "um", "uh", "well", "now", "then", "and", "and then", "also", "please", "can you", "could you", "just", "let's", "deskhand", "desk hand"] where s.hasPrefix(p) {
                let rest = s.dropFirst(p.count)
                guard let c = rest.first, !c.isLetter, c != "'" else { continue }
                s = String(rest.drop { !$0.isLetter && !$0.isNumber }); again = true
            }
            for p in [" please", " now", " for me", " thanks", " thank you"] where s.hasSuffix(p) {
                s = String(s.dropLast(p.count)).trimmingCharacters(in: CharacterSet.whitespaces.union(.punctuationCharacters)); again = true
            }
        }
        return s
    }

    public static func match(_ request: String) -> Command? {
        let s = plain(request)
        if let c = fixed[s] { return c }
        for p in ["open up ", "open ", "switch to ", "go to ", "launch ", "start ", "bring up "] where s.hasPrefix(p) {
            var name = String(s.dropFirst(p.count))
            for q in ["the ", "my ", "up "] where name.hasPrefix(q) { name = String(name.dropFirst(q.count)) }
            if name.hasSuffix(" app") { name = String(name.dropLast(4)) }
            if name.range(of: "^[a-z0-9-]+(\\.[a-z0-9-]+)*\\.(com|org|net|io|ai|app|dev|fi|eu|uk|de|se|fr|es|it|co|gov|edu)$", options: .regularExpression) != nil { return .open("https://" + name) }
            if let app = usual(name) { return .open(app) }
            if mailWords.contains(name) || browserWords.contains(name) { return nil } // Not the app called Mail, then. Claude knows the notes.
            if let app = Hands.app(called: name) { return .open(app) }
            return nil
        }
        if s.hasPrefix("press ") {
            let k = s.dropFirst(6).replacingOccurrences(of: " plus ", with: "+").replacingOccurrences(of: " ", with: "+").replacingOccurrences(of: "command", with: "cmd")
            if KeyCombo(k) != nil { return .press(k) }
        }
        return nil
    }

    private static let mailWords: Set<String> = ["email", "emails", "e-mail", "mail", "inbox", "email inbox", "mailbox"], browserWords: Set<String> = ["browser", "web browser", "internet"]
    /// "Email" means whichever app the user has chosen for it, unless their notes say something about it.
    private static func usual(_ name: String) -> String? {
        guard !Notes.text.lowercased().contains(name) else { return nil }
        if mailWords.contains(name) {
            guard let m = DefaultApp.mail, m.url != DefaultApp.browser?.url else { return nil } // Webmail: let Claude find it.
            return m.name
        }
        if browserWords.contains(name) { return DefaultApp.browser?.name }
        return nil
    }
}
