import AppKit
import ApplicationServices

/// Thin helpers over the C accessibility API.
enum AX {
    static func get(_ e: AXUIElement, _ attr: String) -> AnyObject? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success ? v : nil
    }

    static func string(_ e: AXUIElement, _ attr: String) -> String? { get(e, attr) as? String }

    static func element(_ e: AXUIElement, _ attr: String) -> AXUIElement? {
        guard let v = get(e, attr), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func elements(_ e: AXUIElement, _ attr: String) -> [AXUIElement] {
        get(e, attr) as? [AXUIElement] ?? []
    }

    @discardableResult
    static func set(_ e: AXUIElement, _ attr: String, _ value: CFTypeRef) -> AXError {
        AXUIElementSetAttributeValue(e, attr as CFString, value)
    }

    static func actions(_ e: AXUIElement) -> [String] {
        var names: CFArray?
        return AXUIElementCopyActionNames(e, &names) == .success ? (names as? [String] ?? []) : []
    }

    static func perform(_ e: AXUIElement, _ action: String) -> AXError {
        AXUIElementPerformAction(e, action as CFString)
    }

    /// Several attributes in one round trip. This is what makes reading a whole window fast.
    static func many(_ e: AXUIElement, _ attrs: [String]) -> [AnyObject?] {
        var out: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(e, attrs as CFArray, AXCopyMultipleAttributeOptions(), &out) == .success,
              let values = out as? [AnyObject], values.count == attrs.count
        else { return Array(repeating: nil, count: attrs.count) }
        // Missing attributes come back as AXValues of type .axError.
        return values.map { v in
            if CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetType(v as! AXValue) == .axError { return nil }
            return v is NSNull ? nil : v
        }
    }

    static func rect(_ position: AnyObject?, _ size: AnyObject?) -> CGRect? {
        guard let position, let size,
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &p), AXValueGetValue(size as! AXValue, .cgSize, &s) else { return nil }
        return CGRect(origin: p, size: s)
    }

    static func frame(_ e: AXUIElement) -> CGRect? {
        let v = many(e, [kAXPositionAttribute, kAXSizeAttribute])
        return rect(v[0], v[1])
    }

    static func app(_ pid: pid_t) -> AXUIElement {
        let e = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(e, 1.5)
        return e
    }

    /// The window the user would be typing into, on whichever desktop it is.
    static func window(of pid: pid_t) -> AXUIElement? {
        let a = app(pid)
        // Some apps answer with themselves when they have no window; that would list their menus as if they were on screen.
        func real(_ e: AXUIElement?) -> AXUIElement? { e.flatMap { string($0, kAXRoleAttribute) == "AXApplication" ? nil : $0 } }
        return real(element(a, kAXFocusedWindowAttribute)) ?? real(element(a, kAXMainWindowAttribute)) ?? elements(a, kAXWindowsAttribute).lazy.compactMap(real).first ?? Desk.window(elsewhere: pid)
    }
}
