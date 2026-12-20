import Foundation

/// The whole vocabulary the planner can use. Anything else is rejected, never guessed at.
public enum Command: Equatable {
    case click(Int)
    case mouse(Int)
    case type(Int, String)
    case append(Int, String)
    case choose(Int, String)
    case edit(Int, String, String)   // Swap some words for others, leaving the rest and its formatting alone.
    case select(Int, String)
    case press(String)
    case scroll(down: Bool, Int?)
    case menu([String])
    case open(String)
    case find(String)
    case look
    case wait(Int)
    case say(String)
    case ask(String)
    case done(String)
    case fail(String)
    case show(Int, String)   // Circle a control and write next to it, instead of using it.
    case clear               // Remove everything drawn with show.
    case now(Int)            // What the user just said belongs to the current task.
    case drop(Int)           // A waiting task is cancelled, or was never meant for us.
    case ignore              // The whole task was not meant for us.
    case remember(String)
    case spell(String, heard: String) // How a name or term is written, and what speech recognition made of it.

    /// True when the command changes something on screen.
    var acts: Bool {
        switch self {
        case .click, .mouse, .type, .append, .choose, .edit, .select, .press, .scroll, .menu, .open, .find: true
        default: false
        }
    }
}

public struct ParsedLine: Equatable {
    public let command: Command
    /// The planner marked this step as hard to undo. It can only add caution, never remove it.
    public let flagged: Bool
}

public struct ParseError: Error, CustomStringConvertible {
    public let description: String
}

public enum CommandParser {
    /// Puts a comma between two quoted strings, so they can be read as a JSON list.
    private static func comma(_ s: String) -> String {
        var inside = false, escaped = false, quotes = 0, out = ""
        for c in s {
            out.append(c)
            if escaped { escaped = false; continue }
            if c == "\\" { escaped = true } else if c == "\"" { inside.toggle(); quotes += 1; if quotes == 2 { out.append(",") } }
        }
        return out
    }

    /// Returns nil for blank lines and code fences.
    public static func parse(_ raw: String) throws -> ParsedLine? {
        var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty || line.hasPrefix("```") { return nil }
        let flagged = line.hasPrefix("!")
        if flagged { line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces) }
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        let verb = parts[0].lowercased(), rest = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""

        func bad(_ why: String) -> ParseError { ParseError(description: "could not read \"\(line.prefix(120))\": \(why)") }
        func id(_ s: String) throws -> Int {
            guard let n = Int(s.trimmingCharacters(in: CharacterSet(charactersIn: "[]# "))), n >= 0 else { throw bad("expected an element number") }
            return n
        }
        func text(_ s: String) throws -> String {
            let t = s.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("\"") else { return t }
            guard t.count >= 2, t.hasSuffix("\""), let d = t.data(using: .utf8),
                  let v = try? JSONSerialization.jsonObject(with: d, options: .fragmentsAllowed) as? String
            else { throw bad("the quoted text is not a valid JSON string") }
            return v
        }
        func idAndText() throws -> (Int, String) {
            let p = rest.split(separator: " ", maxSplits: 1).map(String.init)
            guard p.count == 2, p[1].hasPrefix("\"") else { throw bad("expected a number and then quoted text") }
            return (try id(p[0]), try text(p[1]))
        }
        func required(_ s: String) throws -> String { if s.isEmpty { throw bad("something is missing after \(verb)") }; return s }

        let command: Command
        switch verb {
        case "click": command = .click(try id(rest))
        case "mouse": command = .mouse(try id(rest))
        case "type": let (n, t) = try idAndText(); command = .type(n, t)
        case "append": let (n, t) = try idAndText(); command = .append(n, t)
        case "choose": let (n, t) = try idAndText(); command = .choose(n, t)
        case "select": let (n, t) = try idAndText(); command = .select(n, t)
        case "edit":
            let p = rest.split(separator: " ", maxSplits: 1).map(String.init)
            guard p.count == 2, let d = "[\(Self.comma(p[1]))]".data(using: .utf8), let two = try? JSONSerialization.jsonObject(with: d) as? [String], two.count == 2, !two[0].isEmpty
            else { throw bad("expected a number, the exact words to change, and the new words, both in quotes") }
            command = .edit(try id(p[0]), two[0], two[1])
        case "press": command = .press(try required(text(rest)))
        case "scroll":
            let p = rest.split(separator: " ").map(String.init)
            guard let d = p.first?.lowercased(), d == "up" || d == "down" else { throw bad("say scroll up or scroll down") }
            command = .scroll(down: d == "down", p.count > 1 ? try id(p[1]) : nil)
        case "menu":
            let path = try text(rest).components(separatedBy: " > ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard path.count >= 2 else { throw bad("expected a path such as \"File > Save\"") }
            command = .menu(path)
        case "open": command = .open(try required(text(rest)))
        case "find": command = .find(try required(text(rest)))
        case "look": command = .look
        case "wait": command = .wait(min(max(Int(rest) ?? 500, 50), 5000))
        case "say": command = .say(try required(text(rest)))
        case "ask": command = .ask(try required(text(rest)))
        case "done": command = .done(try text(rest))
        case "fail": command = .fail(try text(rest))
        case "show": let (n, t) = try idAndText(); command = .show(n, t)
        case "clear": command = .clear
        case "now": command = .now(try id(rest))
        case "drop": command = .drop(try id(rest))
        case "ignore": command = .ignore
        case "remember": command = .remember(try required(text(rest)))
        case "spell":
            guard let d = "[\(Self.comma(rest))]".replacingOccurrences(of: ",]", with: "]").data(using: .utf8), let w = try? JSONSerialization.jsonObject(with: d) as? [String], (1...2).contains(w.count), !w[0].isEmpty
            else { throw bad("expected the right spelling, and then what was heard, both in quotes") }
            command = .spell(w[0], heard: w.count > 1 ? w[1] : "")
        default: throw bad("unknown command")
        }
        return ParsedLine(command: command, flagged: flagged)
    }
}
