import Foundation

/// Requests simple enough to run with no model at all.
public enum Shortcuts {
    static let fixed: [String: Command] = [
        "scroll down": .scroll(down: true, nil), "scroll up": .scroll(down: false, nil), "page down": .scroll(down: true, nil), "page up": .scroll(down: false, nil),
        "new tab": .press("cmd+t"), "go back": .press("cmd+["), "go forward": .press("cmd+]"), "reload": .press("cmd+r"), "refresh": .press("cmd+r"),
        "undo": .press("cmd+z"), "redo": .press("cmd+shift+z"), "copy": .press("cmd+c"), "paste": .press("cmd+v"), "select all": .press("cmd+a"),
        "next tab": .press("ctrl+tab"), "previous tab": .press("ctrl+shift+tab"), "zoom in": .press("cmd++"), "zoom out": .press("cmd+-"), "save": .press("cmd+s"),
    ]

    public static func match(_ request: String) -> Command? {
        var s = request.lowercased().trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        for p in ["please ", "can you ", "could you "] where s.hasPrefix(p) { s = String(s.dropFirst(p.count)) }
        if s.hasSuffix(" please") { s = String(s.dropLast(7)) }
        if let c = fixed[s] { return c }
        for p in ["open ", "switch to ", "go to ", "launch "] where s.hasPrefix(p) {
            let name = String(s.dropFirst(p.count)).replacingOccurrences(of: "the ", with: "", options: .anchored)
            if Hands.installed[name] != nil { return .open(name) }
        }
        if s.hasPrefix("press ") {
            let k = s.dropFirst(6).replacingOccurrences(of: " plus ", with: "+").replacingOccurrences(of: " ", with: "+").replacingOccurrences(of: "command", with: "cmd")
            if KeyCombo(k) != nil { return .press(k) }
        }
        return nil
    }
}
