import ApplicationServices
import Foundation

public enum Verdict: Equatable {
    case allow
    case ask(String)
    case refuse(String)
}

/// Fixed rules, checked in code before every action. The planner and the local model can add caution but never remove it.
/// Labels come from the real control on screen, not from what the planner calls it.
public enum Safety {
    /// English first, then the same handful of verbs in other common interface languages.
    static let risky = try! NSRegularExpression(pattern: "\\b(" + [
        "send", "submit", "post", "publish", "tweet", "share", "pay", "buy", "purchase", "place order", "order now", "checkout", "check out", "donate",
        "subscribe", "unsubscribe", "transfer", "withdraw", "confirm", "delete", "remove", "erase", "trash", "bin", "discard", "don.?t save", "empty",
        "reset", "restore", "overwrite", "replace", "replace all", "uninstall", "install", "allow", "grant", "authori[sz]e", "approve", "accept", "agree",
        "sign out", "log out", "sign and", "invite", "book now", "reserve", "apply now", "merge", "deploy", "revoke", "terminate", "destroy", "nuke", "wipe", "close account", "cancel (my )?(subscription|plan|membership|booking|order|reservation|appointment)", "go live", "shut down", "restart", "report spam",
        "deactivate", "close (my )?account", "close sale", "turn off account", "factory", "hand in", "turn in", "wire", "broadcast", "announce", "notify", "finali[sz]e", "complete (order|purchase|payment)", "release payment", "push to production", "place bid", "rsvp", "sign (document|contract)",
        "leave (channel|group|team|workspace|server|organi[sz]ation)", "book (a |the )?(table|room|flight|ticket|tickets|appointment|hotel|for)", "upgrade", "free trial", "start subscription", "renew", "refund",
        "clear (all|data|history|everything|browsing data)", "unfriend", "block (user|contact|sender|caller)", "force push", "drop (table|database)", "format (disk|drive)", "end meeting", "end call for all",
        "lähetä", "ajoita lähetys", "poista", "tyhjennä", "hylkää (luonnos|muutokset)", "älä tallenna", "maksa", "osta", "tilaa", "siirrä rahaa", "viimeistele", "julkaise", "vahvista", "hyväksy", "jaa",
        "allekirjoita", "palauta tehtävä", "kirjaudu ulos", "sulje tili", "irtisano", "peru (tilaus|varaus|jäsenyys)", "(tee|jätä) tilaus", "poistu (ryhmästä|kanavalta)", "estä käyttäjä", "asenna",
        "skicka", "ta bort", "radera", "töm", "betala", "köp", "publicera", "godkänn", "logga ut", "send nå", "sende nå", "slet", "slett", "tøm", "betal", "kjøp", "køb",
        "senden", "absenden", "löschen", "leeren", "kündigen", "abmelden", "kaufen", "bezahlen", "bestellen", "veröffentlichen", "bestätigen",
        "envoyer", "supprimer", "payer", "acheter", "commander", "publier", "confirmer",
        "enviar", "eliminar", "borrar", "pagar", "comprar", "publicar", "confirmar", "invia", "elimina", "paga", "acquista", "verstuur", "verzenden", "verwijderen", "betalen", "kopen",
    ].joined(separator: "|") + ")\\b", options: .caseInsensitive)

    /// Words that are only risky as the whole label: "Order" buys something, "Sort order" does not.
    static let riskyAlone: Set<String> = ["order", "book", "sign", "block", "report", "apply", "erase…", "format", "ok to delete", "varaa", "boka", "buchen",
                                          "call", "call now", "start call", "soita", "soita nyt", "leave", "leave page", "leave site", "poistu"]

    /// Return here turns what was typed into a name.
    static let addressees = try! NSRegularExpression(pattern: "^(to|cc|bcc)\\b|recipient|vastaanottaj|mottagare|empfänger|destinatai?r", options: .caseInsensitive)

    /// Return in one of these is a search, not a message.
    static let searchLike = try! NSRegularExpression(pattern: "search|address|url|find|filter|go to|location|look up|haku|sök|suche|recherche|buscar", options: .caseInsensitive)

    /// A button that looks something up.
    static let searchButton = try! NSRegularExpression(pattern: "^(search|find|filter|look up|apply filters?|hae|haku|etsi|suodata|sök|filtrera|suche|suchen|filtern|rechercher|filtrer|buscar|cerca|zoek|zoeken)\\b", options: .caseInsensitive)
    /// Return in one of these sends what was written, whatever else is on the page.
    static let messageLike = try! NSRegularExpression(pattern: "message|comment|reply|chat|sms|caption|tweet|happening|on your mind|prompt|\\bask\\b|viesti|komment|vasta(a|us)|nachricht|antwort|meddeland|\\bsvar|mensaje|messaggio|bericht", options: .caseInsensitive)
    /// Places where Return starts a new line or goes to the next cell.
    static let documents: Set<String> = ["com.apple.TextEdit", "com.apple.Notes", "com.apple.iWork.Pages", "com.apple.iWork.Numbers", "com.apple.iWork.Keynote",
                                         "com.microsoft.Word", "com.microsoft.Excel", "com.microsoft.Powerpoint"]
    static let webDocument = try! NSRegularExpression(pattern: " [-–] Google (Docs|Sheets|Slides|Dokumentit|Taulukot|Dokument|Kalkylark)\\b", options: .caseInsensitive)

    /// Return does what the form's button does. This is true only when that is clearly a search: such a button close to the field, and nothing risky closer.
    static func returnSearches(_ field: Element, _ nearby: [Element]) -> Bool {
        guard ["textfield", "combobox"].contains(field.kind), !matches(messageLike, field.name), field.frame.width > 0 else { return false }
        func gap(_ e: Element) -> CGFloat {
            let a = field.frame, b = e.frame
            return hypot(max(0, a.minX - b.maxX, b.minX - a.maxX), max(0, a.minY - b.maxY, b.minY - a.maxY))
        }
        let pressable = nearby.filter { ["button", "menubutton", "link"].contains($0.kind) && $0.enabled }
        let search = pressable.filter { $0.kind == "button" && matches(searchButton, $0.name) && !soundsRisky($0) }.map(gap).min() ?? .infinity
        let risky = pressable.filter(soundsRisky).map(gap).min() ?? .infinity
        return search < (field.name == "unnamed" ? 120 : 250) && search < risky
    }

    static let shells: Set<String> = ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable", "net.kovidgoyal.kitty",
                                      "org.alacritty", "com.github.wez.wezterm", "com.apple.ScriptEditor2", "com.apple.Automator"]
    public static let ownBundleID = "dev.deskhand.app"
    static let vaults: Set<String> = ["com.1password.1password", "com.agilebits.onepassword7", "com.apple.Passwords", "com.apple.keychainaccess",
                                      "com.bitwarden.desktop", "com.dashlane.dashlanephonefinal", "com.lastpass.LastPass", "org.keepassxc.keepassxc"]

    static func matches(_ r: NSRegularExpression, _ s: String) -> Bool {
        r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// A long row or link is content ("Please delete the old file, Sam"). Opening it is navigation.
    static func soundsRisky(_ e: Element) -> Bool {
        let words = e.name.split(separator: " ").count
        switch e.kind {
        case "row", "cell": if words > 3 { return false }
        case "link": if words > 6 { return false }
        default: break
        }
        return matches(risky, e.name) || riskyAlone.contains(Hands.tidy(e.name))
    }

    public static func judge(_ line: ParsedLine, element: Element?, focused: Element?, bundleID: String, appName: String, written: Set<String> = [], nearby: [Element] = [], title: String = "") -> Verdict {
        let c = line.command
        guard c.acts else { return .allow }
        if bundleID == ownBundleID { return .refuse("Deskhand does not operate itself, so it can never approve its own actions") }
        if vaults.contains(bundleID) {
            if case .open = c { return .allow }
            return .refuse("\(appName) holds passwords, so it is off limits")
        }
        if let e = element, e.secure { return .refuse("password fields are for the user to fill in") }

        var reason: String?
        switch c {
        case .click, .mouse:
            if let e = element, soundsRisky(e) { reason = "click \(e.label)" }
            if let e = element, bundleID == "com.apple.systempreferences", ["checkbox", "switch", "button", "popup", "radio"].contains(e.kind) { reason = "use \(e.label) in System Settings" }
        case .find(let what):
            if matches(risky, what) { reason = "click \"\(what)\"" }
        case .choose(_, let option):
            if matches(risky, option) || element.map(soundsRisky) == true { reason = "choose \"\(option)\" in \(element?.label ?? "a list")" }
        case .menu(let path):
            if path.contains(where: { matches(risky, $0) }) { reason = "choose \(path.joined(separator: " > "))" }
        case .type(_, let t):
            // Not for our own writing, nor when what is there stays.
            if let e = element, e.valueLength > 200, case let old = Hands.even(AX.string(e.ref, kAXValueAttribute) ?? ""), !written.contains(old), old.isEmpty || !Hands.even(t).contains(old) { reason = "replace \(e.valueLength) characters in \(e.label) with \(t.count) new ones" }
        case .edit(_, let old, let new):
            if let e = element, old.count > 200, !Hands.even(new).contains(Hands.even(old)), !written.contains(Hands.even(AX.string(e.ref, kAXValueAttribute) ?? "")) { reason = "replace \(old.count) characters in \(e.label) with \(new.count) new ones" }
        case .press(let s):
            guard let k = KeyCombo(s) else { break }
            let inText = focused?.isText ?? false
            if k.key == "return" {
                let search = focused.map { $0.kind == "searchfield" || matches(searchLike, $0.name) || ["textfield", "combobox"].contains($0.kind) && matches(addressees, $0.name) } ?? false
                let newLine = inText && (documents.contains(bundleID) || matches(webDocument, title))
                if !search && !newLine && focused.map({ returnSearches($0, nearby) }) != true || k.flags.contains(.maskCommand) { reason = "press \(s)" + (focused.map { " in \($0.label)" } ?? "") + ", which may send or confirm something" }
            }
            if ["delete", "forwarddelete"].contains(k.key), !inText || k.flags.contains(.maskCommand) { reason = "press \(s), which may delete something" }
        case .open(let what):
            // A page that tricks the planner could try to smuggle data out in a long address.
            if what.contains("://"), let u = Hands.webURL(what), (u.query?.count ?? 0) + (u.fragment?.count ?? 0) > 120 { reason = "open a long web address on \(u.host ?? "?")" }
        default: break
        }
        if reason == nil, shells.contains(bundleID) {
            switch c {
            case .type, .append, .choose, .edit, .press, .click, .mouse, .menu: reason = "act in \(appName), where text can run as a program"
            default: break
            }
        }
        if reason == nil, line.flagged { reason = describe(c, element) }
        return reason.map { .ask($0) } ?? .allow
    }

    static func describe(_ c: Command, _ e: Element?) -> String {
        let kinds = ["textfield": "text field", "textarea": "text area", "searchfield": "search field", "menuitem": "menu item", "popup": "list", "menubutton": "menu"]
        let what = e.map { "\(kinds[$0.kind] ?? $0.kind) \"\($0.name)\"" } ?? "a control"
        // Say so when text is cut, or the user would approve something they have not seen.
        func short(_ t: String) -> String { t.count > 200 ? "\(t.prefix(200))… (\(t.count) characters)" : t }
        return switch c {
        case .click: "click \(what)"
        case .mouse: "click \(what) with the mouse"
        case .type(_, let t): "type \"\(short(t))\" into \(what)"
        case .append(_, let t): "add \"\(short(t))\" to \(what)"
        case .choose(_, let o): "choose \"\(o)\" in \(what)"
        case .edit(_, let a, let b): "change \"\(short(a))\" to \"\(short(b))\" in \(what)"
        case .select(_, let t): t.isEmpty ? "put the cursor in \(what)" : "select \"\(short(t))\" in \(what)"
        case .press(let k): "press \(k)"
        case .scroll(let d, _): "scroll \(d ? "down" : "up")"
        case .menu(let p): "choose \(p.joined(separator: " > "))"
        case .open(let a): "open \(a)"
        case .find(let d): "find and click \"\(d)\""
        case .look: "take a screenshot of the window"
        case .wait(let ms): "wait \(ms) ms"
        case .show(_, let t): "point at \(what): \(t)"
        case .say(let t), .ask(let t), .done(let t), .fail(let t), .remember(let t), .spell(let t, _): t
        case .clear: "clear the marks"
        case .now, .drop, .ignore: "sort out what was said"
        }
    }

    /// A few words to carry next to the agent's cursor.
    static func brief(_ c: Command, _ e: Element?) -> String {
        let name = e.map { $0.name == "unnamed" ? $0.kind : $0.name } ?? ""
        let s = switch c {
        case .click, .mouse: name
        case .type, .append: "typing"
        case .edit: "editing"
        case .select: "selecting"
        case .choose(_, let o): o
        case .press(let k): k.replacingOccurrences(of: "cmd", with: "⌘").replacingOccurrences(of: "shift", with: "⇧").replacingOccurrences(of: "opt", with: "⌥").replacingOccurrences(of: "ctrl", with: "⌃").replacingOccurrences(of: "+", with: "")
        case .scroll: "scrolling"
        case .menu(let p): p.last ?? "menu"
        case .open(let a): "opening \(Hands.webURL(a)?.host ?? a)"
        case .find(let d): "looking for \(d)"
        default: ""
        }
        return s.count > 32 ? s.prefix(31) + "…" : s
    }
}
