import AppKit
import ApplicationServices
import UniformTypeIdentifiers

public struct HandError: Error, CustomStringConvertible {
    public let description: String
    init(_ s: String) { description = s }
}

/// Carries out single actions. Accessibility actions come first because they need neither the mouse nor the front window.
/// Real mouse and paste are the fallback, and only when `allowForeground` is true.
public final class Hands {
    public var allowForeground: Bool
    public init(allowForeground: Bool = true) { self.allowForeground = allowForeground }

    // MARK: Finding the element again

    /// Screens change while a plan runs. Make sure the element is still the thing the planner saw.
    func resolve(_ id: Int, in snap: Snapshot) throws -> Element {
        guard let e = snap.element(id) else { throw HandError("there is no element [\(id)]") }
        guard let now = AX.window(of: snap.pid) else { throw HandError("the window is gone") }
        if !Desk.same(now, snap.window) { throw HandError("a different window is in front now") }
        if !snap.hasSheet, AX.elements(now, kAXChildrenAttribute).contains(where: { AX.string($0, kAXRoleAttribute) == "AXSheet" }) {
            throw HandError("a dialog opened")
        }
        if AX.string(e.ref, kAXRoleAttribute) == e.role, let f = AX.frame(e.ref), f.width > 0 || e.kind == "menuitem" {
            let v = AX.many(e.ref, [kAXTitleAttribute, kAXDescriptionAttribute])
            let name = [v[0], v[1]].lazy.compactMap { $0 as? String }.first { !$0.isEmpty }
            // Only compare when the element carries its own name; gathered names are not stored on it.
            if name == nil || ScreenReader.clean(name!, 120) == e.name || e.isText { return e }
        }
        // Web pages often rebuild their controls. Accept a replacement only if it is unmistakable.
        if let fresh = ScreenReader.read(pid: snap.pid) {
            let same = fresh.elements.filter { $0.kind == e.kind && $0.name == e.name }
            if same.count == 1, e.name != "unnamed" { return same[0] }
        }
        throw HandError("\(e.label) is gone or has changed")
    }

    // MARK: Actions

    func click(_ e: Element, _ snap: Snapshot) throws {
        guard e.enabled else { throw HandError("\(e.label) is disabled") }
        if e.isText { try focus(e, snap); return }
        let actions = AX.actions(e.ref)
        let owner = e.kind == "menuitem" ? AX.element(e.ref, kAXParentAttribute).flatMap { AX.element($0, kAXParentAttribute) } : nil
        for action in [kAXPressAction, "AXPick", "AXOpen"] where actions.contains(action) {
            let r = AX.perform(e.ref, action)
            // Controls that open a menu or a modal dialog do not answer until it closes.
            if r == .success || r == .cannotComplete {
                if let owner { waitUntilClosed(owner) }
                return
            }
        }
        if e.kind == "row" || e.kind == "cell" {
            var target: AXUIElement? = e.ref
            for _ in 0..<3 {
                guard let t = target else { break }
                var settable = DarwinBoolean(false)
                if AXUIElementIsAttributeSettable(t, kAXSelectedAttribute as CFString, &settable) == .success, settable.boolValue,
                   AX.set(t, kAXSelectedAttribute, kCFBooleanTrue) == .success { return }
                target = AX.element(t, kAXParentAttribute)
                if let p = target, AX.string(p, kAXRoleAttribute) != "AXRow" { break }
            }
        }
        try mouse(e, snap)
    }

    /// A picked menu item flashes before it takes effect. Acting or looking sooner would see the old state.
    /// The closed menu itself stays readable, so ask its owner whether it still has one.
    func waitUntilClosed(_ owner: AXUIElement) {
        let end = Date().addingTimeInterval(1)
        while Date() < end, AX.elements(owner, kAXChildrenAttribute).contains(where: { AX.string($0, kAXRoleAttribute) == "AXMenu" }) { usleep(15000) }
        usleep(30000)
    }

    /// Opens a pop-up list and picks an option from it.
    func choose(_ option: String, in e: Element, _ snap: Snapshot) throws {
        guard e.kind == "popup" || e.kind == "menubutton" || e.kind == "combobox" else { throw HandError("\(e.label) is not a list of options") }
        try click(e, snap)
        var titles: [String] = []
        for _ in 0..<25 {
            if let menu = AX.elements(e.ref, kAXChildrenAttribute).first(where: { AX.string($0, kAXRoleAttribute) == "AXMenu" }) {
                let items = AX.elements(menu, kAXChildrenAttribute)
                titles = items.map { AX.string($0, kAXTitleAttribute) ?? "" }
                if let i = titles.firstIndex(where: { Self.tidy($0) == Self.tidy(option) }) {
                    let before = AX.string(e.ref, kAXValueAttribute)
                    let r = AX.perform(items[i], kAXPressAction)
                    guard r == .success || r == .cannotComplete else { throw HandError("\"\(option)\" did not respond") }
                    waitUntilClosed(e.ref)
                    // A list that shows its choice must now show this one. Action menus show nothing, so they pass.
                    if e.kind == "popup", let now = AX.string(e.ref, kAXValueAttribute), now == before, Self.tidy(now) != Self.tidy(option) {
                        throw HandError("\(e.label) still says \"\(ScreenReader.clean(now, 60))\"")
                    }
                    return
                }
                if !titles.isEmpty { _ = AX.perform(menu, kAXCancelAction); break }
            }
            usleep(20000)
        }
        if titles.isEmpty { throw HandError("\(e.label) was opened but its options are not listed here; look at the new screen") }
        throw HandError("\(e.label) has no option \"\(option)\". There is: " + titles.filter { !$0.isEmpty }.prefix(40).map { ScreenReader.clean($0, 40) }.joined(separator: ", "))
    }

    func mouse(_ e: Element, _ snap: Snapshot) throws {
        _ = AX.perform(e.ref, "AXScrollToVisible")
        guard let f = AX.frame(e.ref), f.width > 0 else { throw HandError("\(e.label) has no position on screen") }
        try mouse(at: CGPoint(x: f.midX, y: f.midY), pid: snap.pid)
    }

    func mouse(at p: CGPoint, pid: pid_t) throws {
        try bringForward(pid)
        guard Self.owner(at: p) == pid else { throw HandError("something else covers that spot") }
        let back = CGEvent(source: nil)?.location
        let source = CGEventSource(stateID: .hidSystemState)
        for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: .left)
            ev?.setIntegerValueField(.eventSourceUserData, value: ownEventTag)
            ev?.post(tap: .cghidEventTap)
            usleep(12000)
        }
        if let back { CGWarpMouseCursorPosition(back) }
    }

    /// The app whose window a click at this point would reach. Our drawings, on the screen saver level, let clicks through, so they do not count.
    static func owner(at p: CGPoint) -> pid_t? {
        var hit: AXUIElement?, owner: pid_t = 0
        if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &hit) == .success, let hit,
           AXUIElementGetPid(hit, &owner) == .success, owner != getpid() { return owner }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in windows {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != getpid() || w[kCGWindowLayer as String] as? Int != NSWindow.Level.screenSaver.rawValue, (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b), r.contains(p) else { continue }
            return pid
        }
        return nil
    }

    func type(_ text: String, into e: Element, _ snap: Snapshot, append: Bool) throws {
        guard !e.secure else { throw HandError("that is a password field; only the user fills those in") }
        guard e.isText else { throw HandError("\(e.label) does not take text") }
        guard e.enabled else { throw HandError("\(e.label) is disabled") }
        let before = AX.string(e.ref, kAXValueAttribute) ?? ""
        let want = append ? before + text : text
        func landed() -> Bool {
            for _ in 0..<8 {
                if Self.same(AX.string(e.ref, kAXValueAttribute) ?? "", want) { return true }
                usleep(20000)
            }
            return false
        }

        // 1. Replace the selection, which apps treat like real typing.
        if AX.set(e.ref, kAXFocusedAttribute, kCFBooleanTrue) == .success {
            var range = append ? CFRange(location: before.utf16.count, length: 0) : CFRange(location: 0, length: before.utf16.count)
            if let r = AXValueCreate(.cfRange, &range), AX.set(e.ref, kAXSelectedTextRangeAttribute, r) == .success,
               AX.set(e.ref, kAXSelectedTextAttribute, text as CFString) == .success, landed() { return }
        }
        // 2. Set the value outright, unless step 1 half worked.
        if (AX.string(e.ref, kAXValueAttribute) ?? "") == before,
           AX.set(e.ref, kAXValueAttribute, want as CFString) == .success, landed() { return }
        // 3. Paste, as a person would.
        try paste(text, into: e, snap, replacing: !append)
        if !landed(), !(AX.string(e.ref, kAXValueAttribute) ?? text).contains(text.prefix(20)) {
            throw HandError("the text did not arrive in \(e.label)")
        }
    }

    /// Editors differ in trailing newlines, non-breaking spaces and curly quotes; that is not a failure.
    static func even(_ s: String) -> String {
        var t = s
        for (a, b) in [("\u{a0}", " "), ("\r", "\n"), ("\u{2028}", "\n"), ("’", "'"), ("‘", "'"), ("“", "\""), ("”", "\""), ("\u{200b}", ""), ("\u{fffc}", "")] { t = t.replacingOccurrences(of: a, with: b) }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func same(_ a: String, _ b: String) -> Bool { even(a) == even(b) }

    /// Finds words as the planner saw them, where line breaks, quotes and spaces may be written differently.
    static func find(_ words: String, in text: String) throws -> NSRange {
        var pattern = ""
        for part in words.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isWhitespace) {
            if !pattern.isEmpty { pattern += "\\s+" }
            pattern += NSRegularExpression.escapedPattern(for: String(part)).replacingOccurrences(of: "['\"’‘“”]", with: "['\"’‘“”]", options: .regularExpression).replacingOccurrences(of: "[‹<]", with: "[‹<]", options: .regularExpression).replacingOccurrences(of: "[›>]", with: "[›>]", options: .regularExpression)
        }
        // Spaces and line breaks quoted at either end belong to the words too.
        if !pattern.isEmpty {
            let lead = words.prefix { $0.isWhitespace }.count, trail = words.reversed().prefix { $0.isWhitespace }.count
            if lead > 0 { pattern = "\\s{\(lead)}" + pattern }; if trail > 0 { pattern += "\\s{\(trail)}" }
        }
        let found = (try? NSRegularExpression(pattern: pattern).matches(in: text, range: NSRange(text.startIndex..., in: text))) ?? []
        guard let first = found.first, !pattern.isEmpty else { throw HandError("the words \"\(words.prefix(60))\" are not in that field") }
        guard found.count == 1 else { throw HandError("\"\(words.prefix(60))\" appears \(found.count) times; quote more of the text around it") }
        return first.range
    }

    /// Selects words in a field. With no words, puts the cursor at the end.
    @discardableResult
    func select(_ words: String, in e: Element, _ snap: Snapshot) throws -> String {
        guard !e.secure, e.isText else { throw HandError("\(e.label) is not a text field") }
        let text = AX.string(e.ref, kAXValueAttribute) ?? "", r = words.isEmpty ? NSRange(location: text.utf16.count, length: 0) : try Self.find(words, in: text)
        try focus(e, snap)
        var range = CFRange(location: r.location, length: r.length)
        guard let v = AXValueCreate(.cfRange, &range), AX.set(e.ref, kAXSelectedTextRangeAttribute, v) == .success else { throw HandError("\(e.label) does not allow selecting text; use type instead") }
        usleep(20000)
        if r.length > 0, let now = AX.string(e.ref, kAXSelectedTextAttribute), !Self.same(now, (text as NSString).substring(with: r)) { throw HandError("could not select that text in \(e.label); use type instead") }
        return text
    }

    /// Swaps words for others, leaving everything around them alone.
    func edit(_ old: String, to new: String, in e: Element, _ snap: Snapshot) throws {
        let before = try select(old, in: e, snap)
        let want = (before as NSString).replacingCharacters(in: try Self.find(old, in: before), with: new)
        func landed() -> Bool {
            for _ in 0..<8 { if Self.same(AX.string(e.ref, kAXValueAttribute) ?? "", want) { return true }; usleep(20000) }
            return false
        }
        if AX.set(e.ref, kAXSelectedTextAttribute, new as CFString) == .success, landed() { return }
        guard AX.string(e.ref, kAXValueAttribute) ?? "" == before else { throw HandError("\(e.label) changed in an unexpected way; look at it before going on") }
        try select(old, in: e, snap)
        try paste(new, into: e, snap, replacing: false, selected: true)
        if !landed() { throw HandError("the change did not arrive in \(e.label)") }
    }

    private func paste(_ text: String, into e: Element, _ snap: Snapshot, replacing: Bool, selected: Bool = false) throws {
        try bringForward(snap.pid)
        if !selected { try focus(e, snap) }
        usleep(40000)
        guard let f = AX.element(AX.app(snap.pid), kAXFocusedUIElementAttribute), CFEqual(f, e.ref) || AX.string(f, kAXRoleAttribute) == e.role
        else { throw HandError("\(e.label) would not take focus") }
        let board = NSPasteboard.general
        let saved = (board.pasteboardItems ?? []).map { item -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for t in item.types { if let d = item.data(forType: t) { copy.setData(d, forType: t) } }
            return copy
        }
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setString("", forType: .init("org.nspasteboard.TransientType")) // Clipboard managers skip these.
        board.clearContents(); board.writeObjects([item])
        let ours = board.changeCount
        defer {
            usleep(250_000)
            if board.changeCount == ours { board.clearContents(); if !saved.isEmpty { board.writeObjects(saved) } }
        }
        if selected {} else if replacing { KeyCombo("cmd+a")?.post(to: snap.pid) } else { KeyCombo("cmd+down")?.post(to: snap.pid) }
        usleep(30000)
        KeyCombo("cmd+v")?.post(to: snap.pid)
        usleep(120_000)
    }

    private func focus(_ e: Element, _ snap: Snapshot) throws {
        if AX.set(e.ref, kAXFocusedAttribute, kCFBooleanTrue) == .success { return }
        try mouse(e, snap)
    }

    func press(_ combo: KeyCombo, pid: pid_t) throws {
        if allowForeground { try bringForward(pid) }
        combo.post(to: pid)
    }

    func scroll(down: Bool, at e: Element?, _ snap: Snapshot) throws {
        // Find the scroll area: around the given element, or the largest one in the window.
        var area: AXUIElement?
        if let e {
            var p: AXUIElement? = e.ref
            while let x = p, area == nil {
                if AX.string(x, kAXRoleAttribute) == "AXScrollArea" { area = x }
                p = AX.element(x, kAXParentAttribute)
            }
        } else {
            var queue = [snap.window], seen = 0, best: CGFloat = 0
            while !queue.isEmpty, seen < 400 {
                let x = queue.removeFirst(); seen += 1
                if AX.string(x, kAXRoleAttribute) == "AXScrollArea", let f = AX.frame(x) {
                    if f.width * f.height > best { best = f.width * f.height; area = x }
                    continue
                }
                queue += AX.elements(x, kAXChildrenAttribute)
            }
        }
        if let area, let bar = AX.element(area, kAXVerticalScrollBarAttribute), let old = AX.get(bar, kAXValueAttribute) as? NSNumber,
           let view = AX.frame(area) {
            let content = AX.elements(area, kAXChildrenAttribute).compactMap { AX.frame($0)?.height }.max() ?? view.height * 4
            let step = content > view.height ? Double(view.height * 0.85 / (content - view.height)) : 1
            let new = min(1, max(0, old.doubleValue + (down ? step : -step)))
            if new == old.doubleValue { throw HandError("already at the \(down ? "bottom" : "top")") }
            if AX.set(bar, kAXValueAttribute, NSNumber(value: new)) == .success {
                usleep(60000)
                if let now = AX.get(bar, kAXValueAttribute) as? NSNumber, abs(now.doubleValue - old.doubleValue) > 0.0001 { return }
            }
        }
        // Otherwise turn the wheel over the window.
        guard let f = area.flatMap({ AX.frame($0) }) ?? AX.frame(snap.window) else { throw HandError("nothing to scroll") }
        let ev = CGEvent(scrollWheelEvent2Source: CGEventSource(stateID: .privateState), units: .pixel, wheelCount: 1,
                         wheel1: Int32((down ? -0.8 : 0.8) * f.height), wheel2: 0, wheel3: 0)
        ev?.location = CGPoint(x: f.midX, y: f.midY)
        ev?.setIntegerValueField(.eventSourceUserData, value: ownEventTag)
        ev?.postToPid(snap.pid)
    }

    static func tidy(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "").trimmingCharacters(in: .whitespaces)
    }

    /// Menu commands run without opening the menu, so they work in the background.
    func menu(_ path: [String], pid: pid_t) throws {
        guard var node = AX.element(AX.app(pid), kAXMenuBarAttribute) else { throw HandError("this app has no menu bar") }
        for (i, want) in path.enumerated() {
            var items = AX.elements(node, kAXChildrenAttribute)
            if let m = items.first, items.count == 1, AX.string(m, kAXRoleAttribute) == "AXMenu" { items = AX.elements(m, kAXChildrenAttribute) }
            let titles = items.map { AX.string($0, kAXTitleAttribute) ?? "" }
            guard let k = titles.firstIndex(where: { Self.tidy($0) == Self.tidy(want) }) else {
                let list = titles.filter { !$0.isEmpty && $0 != "Apple" }.prefix(40).map { ScreenReader.clean($0, 40) }.joined(separator: ", ")
                throw HandError("no menu item \"\(want)\". There is: \(list)")
            }
            node = items[k]
            if i == path.count - 1 {
                if (AX.get(node, kAXEnabledAttribute) as? Bool) == false { throw HandError("the menu item \"\(want)\" is disabled") }
                let r = AX.perform(node, kAXPressAction)
                guard r == .success || r == .cannotComplete else { throw HandError("the menu item \"\(want)\" did not respond") }
            }
        }
    }

    func bringForward(_ pid: pid_t) throws {
        guard let app = NSRunningApplication(processIdentifier: pid) else { throw HandError("the app has quit") }
        let window = AX.window(of: pid), away = window.map { !Desk.isVisible(pid, $0) } ?? false
        func isHere() -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid && (window == nil || Desk.isVisible(pid, window)) }
        if isHere() { return }
        guard allowForeground else { throw HandError("this needs the app in front, and background-only mode is on") }
        // Raising the window is what makes macOS go to its desktop.
        if let window { _ = AX.perform(window, kAXRaiseAction) }
        AX.set(AX.app(pid), kAXFrontmostAttribute, kCFBooleanTrue)
        app.activate()
        for _ in 0..<(away ? 120 : 40) {
            if isHere() { usleep(away ? 300_000 : 40000); return }
            usleep(20000)
        }
        throw HandError("could not bring the app to the front")
    }

    // MARK: Opening things

    /// Every installed app by lowercased name, as shown in Finder and as named on disk.
    public static let installed: [String: URL] = {
        var map: [String: URL] = [:]
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var dirs = ["/System/Library/CoreServices/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications", "/Applications/Utilities", home + "/Applications"]
        dirs += (try? FileManager.default.contentsOfDirectory(atPath: "/Applications").filter { !$0.hasSuffix(".app") && !$0.hasPrefix(".") }.map { "/Applications/" + $0 }) ?? []
        for d in dirs {
            for f in (try? FileManager.default.contentsOfDirectory(atPath: d)) ?? [] where f.hasSuffix(".app") {
                let url = URL(fileURLWithPath: d + "/" + f)
                map[String(f.dropLast(4)).lowercased()] = url
                map[FileManager.default.displayName(atPath: url.path).lowercased()] = url
            }
        }
        map["finder"] = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        return map
    }()

    /// Finds an app by how its name sounds written down: "text edit", "What's App", "v s code".
    static func squash(_ s: String) -> String { String(s.lowercased().filter { $0.isLetter || $0.isNumber }) }
    private static let squashed: [String: String] = {
        var m: [String: String] = [:]
        for k in installed.keys { m[squash(k)] = k }
        for (short, full) in ["vscode": "visualstudiocode", "chrome": "googlechrome", "word": "microsoftword", "excel": "microsoftexcel", "powerpoint": "microsoftpowerpoint", "outlook": "microsoftoutlook", "teams": "microsoftteams", "settings": "systemsettings", "preferences": "systemsettings", "systempreferences": "systemsettings", "zoom": "zoomus"] where m[short] == nil { if let k = m[full] { m[short] = k } }
        return m
    }()
    public static func app(called name: String) -> String? { installed[name.lowercased()] != nil ? name.lowercased() : squashed[squash(name)] }

    public static func running(named name: String) -> NSRunningApplication? {
        let n = name.lowercased()
        return NSWorkspace.shared.runningApplications.first {
            $0.activationPolicy != .prohibited && ($0.localizedName?.lowercased() == n || $0.bundleURL?.deletingPathExtension().lastPathComponent.lowercased() == n)
        }
    }

    static func webURL(_ s: String) -> URL? {
        guard let u = URL(string: s), let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https", u.host != nil else { return nil }
        return u
    }

    /// Opens or switches to an app, or opens a web address in the default browser. Returns the process to work in.
    func open(_ what: String) async throws -> pid_t {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = allowForeground
        let app: NSRunningApplication
        let what = Self.webURL(what) == nil && Self.running(named: what) == nil ? Self.app(called: what) ?? what : what
        if let url = Self.webURL(what) {
            app = try await NSWorkspace.shared.open(url, configuration: config)
        } else if let r = Self.running(named: what), AX.window(of: r.processIdentifier) != nil {
            if allowForeground { try bringForward(r.processIdentifier) }
            return r.processIdentifier
        } else if let url = Self.installed[what.lowercased()] ?? Self.running(named: what)?.bundleURL {
            app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        } else {
            throw HandError("no app called \"\(what)\" is installed")
        }
        for _ in 0..<60 {
            if AX.window(of: app.processIdentifier) != nil { return app.processIdentifier }
            try await Task.sleep(for: .milliseconds(100))
        }
        // A window the user can see but we cannot is a different problem from no window.
        throw HandError("\(app.localizedName ?? what) " + (Desk.isVisible(app.processIdentifier) ? "is open, but macOS does not let Deskhand read its window" : "opened, but shows no window"))
    }
}
