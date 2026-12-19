import CoreGraphics
import Foundation

/// When the user last touched the keyboard or mouse themselves. Our own events do not count.
public enum Presence {
    private static let lock = NSLock()
    private static var key = Date.distantPast, button = Date.distantPast, move = Date.distantPast
    static func note(_ type: CGEventType) {
        lock.withLock {
            switch type {
            case .keyDown: key = Date()
            case .mouseMoved: move = Date()
            default: button = Date()
            }
        }
    }
    /// True while acting would get in the user's way: they are typing, dragging or scrolling, or moving the pointer we need.
    static func isBusy(needPointer: Bool) -> Bool {
        lock.withLock { -key.timeIntervalSinceNow < 0.7 || -button.timeIntervalSinceNow < 0.4 || needPointer && -move.timeIntervalSinceNow < 0.3 }
    }
}

/// Calls back when Esc is pressed twice quickly, in any app. Listens only; it never swallows a key.
public final class KillSwitch {
    private let onTrip: () -> Void
    private var lastEscape = Date.distantPast
    private var tap: CFMachPort?

    /// Returns nil if macOS will not let us listen (no Accessibility or Input Monitoring permission).
    public init?(_ onTrip: @escaping () -> Void) {
        self.onTrip = onTrip
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<KillSwitch>.fromOpaque(info).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { if let t = me.tap { CGEvent.tapEnable(tap: t, enable: true) } }
            else if event.getIntegerValueField(.eventSourceUserData) != ownEventTag {
                Presence.note(type)
                if type == .keyDown { me.key(event.getIntegerValueField(.keyboardEventKeycode)) }
            }
            return Unmanaged.passUnretained(event)
        }
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                eventsOfInterest: [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .leftMouseDragged, .scrollWheel, .mouseMoved].reduce(0) { $0 | CGEventMask(1 << $1.rawValue) }, callback: callback,
                                userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap else { return nil }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        let thread = Thread { CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes); CFRunLoopRun() }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func key(_ code: Int64) {
        guard code == 53 else { lastEscape = .distantPast; return }
        if Date().timeIntervalSince(lastEscape) < 1 { lastEscape = .distantPast; onTrip() } else { lastEscape = Date() }
    }
}
