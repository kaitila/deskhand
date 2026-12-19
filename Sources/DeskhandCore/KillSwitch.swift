import CoreGraphics
import Foundation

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
            else if type == .keyDown, event.getIntegerValueField(.eventSourceUserData) != ownEventTag { me.key(event.getIntegerValueField(.keyboardEventKeycode)) }
            return Unmanaged.passUnretained(event)
        }
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                eventsOfInterest: CGEventMask(1 << CGEventType.keyDown.rawValue), callback: callback,
                                userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap else { return nil }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        let thread = Thread { CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes); CFRunLoopRun() }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func key(_ code: Int64) {
        guard code == 53 else { lastEscape = .distantPast; return }
        if Date().timeIntervalSince(lastEscape) < 0.6 { lastEscape = .distantPast; onTrip() } else { lastEscape = Date() }
    }
}
