import AppKit
import ApplicationServices

public struct Element {
    public let id: Int
    public let kind: String
    public let name: String
    public let value: String?
    public let valueLength: Int
    public let frame: CGRect
    public let enabled: Bool
    public let focused: Bool
    public let secure: Bool
    let role: String
    let ref: AXUIElement

    public var label: String { "\(kind) \"\(name)\"" }
    var isText: Bool { ["textfield", "textarea", "combobox", "searchfield"].contains(kind) }
}

/// One reading of one window: numbered controls plus the text around them, in reading order.
public struct Snapshot {
    enum Line { case control(Int), text(String) }

    public let pid: pid_t
    public let appName: String
    public let bundleID: String
    public let title: String
    public let elements: [Element]
    public let truncated: Bool
    public let milliseconds: Int
    let lines: [Line]
    let window: AXUIElement
    let hasSheet: Bool

    /// The smallest control under a point.
    public func element(at p: CGPoint) -> Element? {
        elements.filter { $0.frame.insetBy(dx: -3, dy: -3).contains(p) }.min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    public func element(_ id: Int) -> Element? { elements.indices.contains(id) ? elements[id] : nil }

    public func render() -> String {
        var out = ["App: \(appName)", "Window: \(title)"]
        for line in lines {
            switch line {
            case .text(let t): out.append("- \(t)")
            case .control(let id):
                let e = elements[id]
                var s = "[\(id)] \(e.label)"
                if e.secure { s += " (password, never readable)" }
                else if let v = e.value { s += " = \"\(v)\"" + (e.valueLength > v.count ? " (\(e.valueLength) characters in total)" : "") }
                if e.focused { s += " (focused)" }
                if !e.enabled { s += " (disabled)" }
                out.append(s)
            }
        }
        if truncated { out.append("- (more controls were left out; scroll or use a menu)") }
        return out.joined(separator: "\n")
    }
}

public enum ScreenReader {
    static let kinds: [String: String] = [
        "AXButton": "button", "AXLink": "link", "AXTextField": "textfield", "AXTextArea": "textarea",
        "AXComboBox": "combobox", "AXCheckBox": "checkbox", "AXRadioButton": "radio", "AXPopUpButton": "popup",
        "AXMenuButton": "menubutton", "AXSlider": "slider", "AXDisclosureTriangle": "disclosure", "AXMenuItem": "menuitem",
        "AXRow": "row", "AXCell": "cell", "AXIncrementor": "stepper", "AXColorWell": "colorwell", "AXDockItem": "dockitem",
    ]
    static let attrs = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
        kAXHelpAttribute, kAXPlaceholderValueAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute,
        kAXFocusedAttribute, kAXChildrenAttribute, kAXIdentifierAttribute, kAXSelectedAttribute,
    ]
    /// The window's own traffic lights. Closing and resizing have menu commands.
    static let chrome: Set<String> = ["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"]
    static let maxControls = 220, maxNodes = 6000, maxTexts = 120

    /// Screen text is untrusted. Strip anything that could imitate our own line format or close a tag.
    static func clean(_ s: String, _ limit: Int) -> String {
        let flat = s.unicodeScalars.map { u -> Character in
            switch u {
            case "\"": return "'"
            case "<": return "‹"
            case ">": return "›"
            default: return CharacterSet.controlCharacters.contains(u) || CharacterSet.newlines.contains(u) ? " " : Character(u)
            }
        }
        let t = String(flat).split(separator: " ").joined(separator: " ")
        return t.count > limit ? String(t.prefix(limit)) + "…" : t
    }

    public static func read(pid: pid_t) -> Snapshot? {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return nil }
        guard let first = walk(app) else { return nil }
        // Electron apps build their tree only when asked, so ask once and look again.
        if first.elements.count < 12, AX.set(AX.app(pid), "AXManualAccessibility", kCFBooleanTrue) == .success {
            for _ in 0..<6 {
                Thread.sleep(forTimeInterval: 0.15)
                if let again = walk(app), again.elements.count > first.elements.count + 5 { return again }
            }
        }
        return first
    }

    private static func walk(_ app: NSRunningApplication) -> Snapshot? {
        let start = Date(), pid = app.processIdentifier
        guard let window = AX.window(of: pid) else { return nil }
        let bounds = AX.frame(window) ?? .infinite
        let focus = AX.element(AX.app(pid), kAXFocusedUIElementAttribute)
        var elements: [Element] = [], lines: [Snapshot.Line] = [], nodes = 0, texts = 0, truncated = false, hasSheet = false

        func visit(_ e: AXUIElement, depth: Int, quiet: Bool, row: String? = nil) {
            nodes += 1
            if nodes > maxNodes || depth > 60 || Date().timeIntervalSince(start) > 2 { truncated = true; return }
            let v = AX.many(e, attrs)
            let role = v[0] as? String ?? "", subrole = v[1] as? String ?? ""
            if role == "AXSheet" { hasSheet = true }
            if chrome.contains(subrole) { return }
            let frame = AX.rect(v[7], v[8])
            let children = v[11] as? [AXUIElement] ?? []
            let visible = frame.map { $0.width > 2 && $0.height > 2 && $0.intersects(bounds) } ?? false
            var quietBelow = quiet, rowBelow = row

            if role == "AXStaticText" || role == "AXHeading" {
                let t = clean((v[4] as? String) ?? (v[2] as? String) ?? (v[3] as? String) ?? "", 240)
                if visible, !quiet, !t.isEmpty, texts < maxTexts { lines.append(.text(t)); texts += 1 }
                if role == "AXStaticText" { return }
                quietBelow = true
            } else if var kind = kinds[role], visible || role == "AXMenuItem" {
                let secure = subrole == "AXSecureTextField"
                if subrole == "AXSearchField" { kind = "searchfield" }
                if subrole == "AXTabButton" { kind = "tab" }
                if subrole == "AXSwitch" || subrole == "AXToggle" { kind = "switch" }
                var name = [v[2], v[3]].lazy.compactMap { $0 as? String }.first { !$0.isEmpty } ?? ""
                if name.isEmpty, let t = AX.element(e, kAXTitleUIElementAttribute) { name = AX.string(t, kAXValueAttribute) ?? AX.string(t, kAXTitleAttribute) ?? "" }
                if name.isEmpty { name = (v[6] as? String) ?? "" }
                let isContainer = ["row", "cell", "link", "button", "menubutton", "tab"].contains(kind)
                if name.isEmpty, isContainer {
                    name = gather(children)
                    if !name.isEmpty { quietBelow = true; if kind == "row" { rowBelow = name } }
                }
                if name.isEmpty { name = [v[5], v[12]].lazy.compactMap { $0 as? String }.first { !$0.isEmpty } ?? "" }

                var value: String?, length = 0
                if !secure {
                    switch kind {
                    case "checkbox", "switch", "radio", "tab":
                        if let n = v[4] as? NSNumber { value = n.intValue == 0 ? "off" : "on" }
                    case "row", "cell":
                        if (v[13] as? Bool) == true { value = "selected" }
                    default:
                        if let s = v[4] as? String {
                            length = s.count
                            // Writing in progress is shown in full, line by line, so it can be edited. Line breaks are spelled out and cannot forge ours.
                            let room = role == "AXTextArea" ? 4000 : 300
                            value = kind == "textarea" ? clean(s.prefix(room).split(separator: "\n", omittingEmptySubsequences: false).map { clean(String($0), room) }.joined(separator: "\\n"), room) : clean(s, room)
                        }
                        else if let n = v[4] as? NSNumber { value = n.stringValue }
                    }
                }
                // Rows and cells that say nothing are layout, not something to act on.
                // Nor does a cell that only repeats its row.
                let empty = name.isEmpty && (kind == "row" || kind == "cell" || kind == "menuitem") || kind == "cell" && row?.contains(name) == true
                if !empty {
                    if elements.count >= maxControls { truncated = true; return }
                    let id = elements.count
                    elements.append(Element(id: id, kind: kind, name: name.isEmpty ? "unnamed" : clean(name, 120), value: value,
                                            valueLength: length, frame: frame ?? .zero, enabled: (v[9] as? Bool) ?? true,
                                            focused: (v[10] as? Bool) == true && focus.map { CFEqual($0, e) } ?? false, secure: secure, role: role, ref: e))
                    lines.append(.control(id))
                }
                if ["textfield", "textarea", "searchfield", "slider", "checkbox", "radio"].contains(kind) { return }
            } else if let f = frame, f.width > 2, f.height > 2, !f.intersects(bounds), role != "AXMenu" {
                return // Scrolled out of view.
            }

            var next = children
            if ["AXTable", "AXOutline", "AXList"].contains(role) {
                // Long tables list every row as a child. Only the visible ones matter.
                let rows = AX.elements(e, kAXVisibleRowsAttribute)
                let shown = rows.isEmpty ? AX.elements(e, kAXVisibleChildrenAttribute) : rows
                if !shown.isEmpty { next = shown }
            }
            for c in next { visit(c, depth: depth + 1, quiet: quietBelow, row: rowBelow) }
        }

        for c in AX.elements(window, kAXChildrenAttribute) { visit(c, depth: 0, quiet: false) }
        return Snapshot(pid: pid, appName: app.localizedName ?? "?", bundleID: app.bundleIdentifier ?? "",
                        title: clean(AX.string(window, kAXTitleAttribute) ?? "", 160), elements: elements, truncated: truncated,
                        milliseconds: Int(Date().timeIntervalSince(start) * 1000), lines: lines, window: window, hasSheet: hasSheet)
    }

    /// The text inside a row or an unlabelled button, so it can be named.
    private static func gather(_ children: [AXUIElement]) -> String {
        var found: [String] = [], queue = Array(children.prefix(20)), seen = 0
        while !queue.isEmpty, found.count < 6, seen < 60 {
            let e = queue.removeFirst(); seen += 1
            let v = AX.many(e, [kAXRoleAttribute, kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXChildrenAttribute, kAXSubroleAttribute])
            if v[5] as? String == "AXSecureTextField" { continue }
            if let s = [v[1], v[2], v[3]].lazy.compactMap({ $0 as? String }).first(where: { !$0.isEmpty }) { found.append(s) }
            else { queue = Array((v[4] as? [AXUIElement] ?? []).prefix(20)) + queue }
        }
        return found.joined(separator: ", ")
    }
}
