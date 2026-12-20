import AppKit
import ApplicationServices

/// Windows on every desktop. Accessibility alone only shows the desktop the user is looking at.
public enum Desk {
    struct Window { let id: CGWindowID, pid: pid_t, frame: CGRect }

    /// Ordinary windows, front to back.
    static func windows(onScreen: Bool, of pid: pid_t? = nil) -> [Window] {
        let list = CGWindowListCopyWindowInfo([onScreen ? .optionOnScreenOnly : .optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { w in
            guard w[kCGWindowLayer as String] as? Int == 0, let owner = w[kCGWindowOwnerPID as String] as? pid_t, pid == nil || owner == pid, owner != getpid(),
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.01, let n = w[kCGWindowNumber as String] as? CGWindowID,
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b), r.width > 80, r.height > 80 else { return nil }
            return Window(id: n, pid: owner, frame: r)
        }
    }

    /// The app in front of the user. After a swipe to another desktop macOS can go on naming an app they have left behind,
    /// so believe it only if it has a window here.
    public static var lookingAt: pid_t? {
        let here = windows(onScreen: true), front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if let front, front != getpid(), here.contains(where: { $0.pid == front }) { return front }
        let apps = here.filter { NSRunningApplication(processIdentifier: $0.pid)?.activationPolicy == .regular }
        return apps.first?.pid ?? (front == getpid() ? nil : front)
    }

    /// True if the user can see this window now, or at least one of the app's when none is given.
    static func isVisible(_ pid: pid_t, _ window: AXUIElement? = nil) -> Bool {
        let here = windows(onScreen: true, of: pid)
        guard let window, let n = number(window) else { return !here.isEmpty }
        return here.contains { $0.id == n }
    }

    // MARK: Reaching windows on other desktops

    // Both functions are undocumented. If Apple removes them, only windows on the current desktop can be used, as before.
    private typealias Make = @convention(c) (CFData) -> Unmanaged<AXUIElement>?
    private typealias Number = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static func symbol(_ n: String) -> UnsafeMutableRawPointer? { dlsym(UnsafeMutableRawPointer(bitPattern: -2), n) }
    private static let make = symbol("_AXUIElementCreateWithRemoteToken").map { unsafeBitCast($0, to: Make.self) }
    private static let numberOf = symbol("_AXUIElementGetWindow").map { unsafeBitCast($0, to: Number.self) }

    static func number(_ window: AXUIElement) -> CGWindowID? {
        var n: CGWindowID = 0
        return numberOf?(window, &n) == .success && n != 0 ? n : nil
    }
    static func same(_ a: AXUIElement, _ b: AXUIElement) -> Bool {
        if CFEqual(a, b) { return true }
        guard let x = number(a), let y = number(b) else { return false }
        return x == y
    }

    private static let lock = NSLock()
    private static var known: [pid_t: AXUIElement] = [:]

    /// An app's window on a desktop the user is not looking at.
    static func window(elsewhere pid: pid_t) -> AXUIElement? {
        guard let make else { return nil }
        var missing = Set(windows(onScreen: false, of: pid).map(\.id))
        guard !missing.isEmpty else { return nil }
        if let w = lock.withLock({ known[pid] }), let n = number(w), missing.contains(n), AX.string(w, kAXRoleAttribute) == kAXWindowRole { return w }

        // Elements are numbered as they are first asked for, so windows have low numbers. About 40 ms for an app.
        var found: [AXUIElement] = []
        let start = Date()
        for i in UInt64(0)..<6000 {
            if missing.isEmpty || i % 64 == 0 && Date().timeIntervalSince(start) > 0.3 { break }
            var token = Data(count: 20)
            token.withUnsafeMutableBytes { p in
                p.storeBytes(of: pid, toByteOffset: 0, as: Int32.self)
                p.storeBytes(of: 0x636f_636f, toByteOffset: 8, as: Int32.self)
                p.storeBytes(of: i, toByteOffset: 12, as: UInt64.self)
            }
            guard let e = make(token as CFData)?.takeRetainedValue() else { continue }
            AXUIElementSetMessagingTimeout(e, 0.25)
            guard AX.string(e, kAXRoleAttribute) == kAXWindowRole, let n = number(e), missing.remove(n) != nil else { continue }
            AXUIElementSetMessagingTimeout(e, 1.5)
            found.append(e)
        }
        func area(_ e: AXUIElement) -> CGFloat { AX.frame(e).map { $0.width * $0.height } ?? 0 }
        let proper = found.filter { [kAXStandardWindowSubrole, kAXDialogSubrole].contains(AX.string($0, kAXSubroleAttribute) ?? "") }
        let best = proper.first { AX.get($0, kAXMainAttribute) as? Bool == true } ?? proper.max { area($0) < area($1) }
        lock.withLock { known[pid] = best }
        return best
    }
}
