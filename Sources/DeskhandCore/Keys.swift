import AppKit
import Carbon.HIToolbox

/// Marks our own events so the Esc-Esc watcher ignores them.
let ownEventTag: Int64 = 0x4445_534B

public struct KeyCombo: Equatable {
    public var key: String
    public var flags: CGEventFlags
    public var code: CGKeyCode

    static let named: [String: Int] = [
        "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "space": kVK_Space, "escape": kVK_Escape, "esc": kVK_Escape,
        "delete": kVK_Delete, "backspace": kVK_Delete, "forwarddelete": kVK_ForwardDelete, "up": kVK_UpArrow, "down": kVK_DownArrow,
        "left": kVK_LeftArrow, "right": kVK_RightArrow, "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
        "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6,
    ]
    static let modifiers: [String: CGEventFlags] = [
        "cmd": .maskCommand, "command": .maskCommand, "shift": .maskShift, "alt": .maskAlternate, "option": .maskAlternate,
        "opt": .maskAlternate, "ctrl": .maskControl, "control": .maskControl,
    ]

    public init?(_ s: String) {
        var parts = s.lowercased().replacingOccurrences(of: " ", with: "").components(separatedBy: "+")
        if s.hasSuffix("++") { parts = parts.filter { !$0.isEmpty } + ["+"] } // cmd++
        guard let last = parts.popLast(), !last.isEmpty else { return nil }
        flags = []
        for p in parts { guard let m = Self.modifiers[p] else { return nil }; flags.insert(m) }
        key = last == "enter" ? "return" : last == "esc" ? "escape" : last == "backspace" ? "delete" : last
        if let c = Self.named[last] { code = CGKeyCode(c) }
        else if last.count == 1, let c = Self.layout[last] { code = c }
        else { return nil }
    }

    /// Character to key code for the keyboard layout in use, so cmd+z is right on QWERTZ and AZERTY too.
    /// The keyboard API insists on the main thread.
    /// No lock is held while waiting for it, or the main thread could end up waiting for us.
    static var layout: [String: CGKeyCode] {
        if let l = layoutLock.withLock({ layoutRead }) { return l }
        let l = Thread.isMainThread ? readLayout() : DispatchQueue.main.sync { readLayout() }
        layoutLock.withLock { layoutRead = l }
        return l
    }
    private static let layoutLock = NSLock()
    private static var layoutRead: [String: CGKeyCode]?

    private static func readLayout() -> [String: CGKeyCode] {
        var map: [String: CGKeyCode] = [:]
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return map }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        data.withUnsafeBytes { buf in
            guard let layout = buf.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return }
            for code in 0..<UInt16(128) {
                var dead: UInt32 = 0, n = 0, chars = [UniChar](repeating: 0, count: 4)
                UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, 4, &n, &chars)
                let s = String(utf16CodeUnits: chars, count: n).lowercased()
                if n > 0, map[s] == nil { map[s] = code }
            }
        }
        return map
    }

    func post(to pid: pid_t) {
        let source = CGEventSource(stateID: .privateState)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { continue }
            e.flags = flags
            e.setIntegerValueField(.eventSourceUserData, value: ownEventTag)
            e.postToPid(pid)
            usleep(8000)
        }
    }
}
