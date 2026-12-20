import AppKit
import DeskhandCore
import SwiftUI

/// Everything drawn on screen: the blob that stands in for your pointer, the agent's own cursor, its circles, and the bubbles.
/// One clear, click-through sheet per display. There is no window to manage and nothing here ever takes a click or a key.
@MainActor
final class Overlay: NSObject {
    final class Sheet {
        let panel: NSPanel, root = CALayer(), frame: CGRect
        init(_ frame: CGRect, onScreen: Bool) {
            self.frame = frame
            panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
            panel.ignoresMouseEvents = true; panel.hidesOnDeactivate = false; panel.isReleasedWhenClosed = false
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            let v = NSView(frame: CGRect(origin: .zero, size: frame.size))
            v.wantsLayer = true
            panel.contentView = v
            v.layer!.addSublayer(root)
            root.frame = v.bounds; root.zPosition = 1 // Above the bubbles.
            if onScreen { panel.setFrame(frame, display: true); panel.orderFrontRegardless() }
        }
    }

    enum Tone { case listening, hearing, working, needsYou, paused }
    var tone = Tone.listening
    var level: CGFloat = 0
    /// Seconds the agent's cursor takes to fly across the screen.
    var pace = 0.22
    let hud = HUD()
    /// Where the user points, in Cocoa screen coordinates. Replaceable for tests.
    var pointer: () -> CGPoint = { NSEvent.mouseLocation }
    /// On, even if there is no display to draw on just now.
    private(set) var isOn = false
    private var showing = false

    private var sheets: [Sheet] = []
    private var link: CADisplayLink?
    private var host: NSHostingView<HUDView>!
    private let blob = Blob(), cursor = AgentCursor()
    private var marksLayer: [CALayer] = []
    private var last = CACurrentMediaTime(), lastPoint = CGPoint.zero, velocity = CGPoint.zero, hudAt: CGPoint?, stillSince = CACurrentMediaTime()
    private var flight: (from: CGPoint, to: CGPoint, start: Double, length: Double, done: CheckedContinuation<Void, Never>?)?
    private var cursorAt: CGPoint?
    private var goingHome = false
    private let realScreens: Bool

    init(testScreen: CGRect? = nil) {
        realScreens = testScreen == nil
        super.init()
        if let f = testScreen { sheets = [Sheet(f, onScreen: false)] }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { guard let self, self.isOn, self.realScreens else { return }; self.off(); self.on() }
        }
    }

    // MARK: On and off

    func on() {
        guard !isOn else { return }
        isOn = true
        if realScreens { sheets = NSScreen.screens.map { Sheet($0.frame, onScreen: true) } }
        guard !sheets.isEmpty else { return } // No display just now. We come back with the next one.
        showing = true
        host = NSHostingView(rootView: HUDView(hud: hud))
        host.frame = CGRect(x: 0, y: 0, width: HUDView.size.width, height: HUDView.size.height)
        lastPoint = pointer(); hudAt = nil; blob.appear()
        if realScreens {
            Pointer.hide()
            link = sheets[0].panel.contentView!.displayLink(target: self, selector: #selector(frame))
            link?.add(to: .main, forMode: .common)
        }
        step(0)
    }

    func off() {
        isOn = false
        guard showing else { return }
        showing = false
        link?.invalidate(); link = nil
        flight?.done?.resume(); flight = nil; cursorAt = nil
        Pointer.show()
        for s in sheets { s.panel.orderOut(nil); s.panel.close() }
        if realScreens { sheets = [] }
        cursor.layer.removeFromSuperlayer(); blob.layer.removeFromSuperlayer(); host.removeFromSuperview()
        marksLayer.forEach { $0.removeFromSuperlayer() }; marksLayer = []
    }

    private func sheet(at p: CGPoint) -> Sheet? { sheets.first { $0.frame.insetBy(dx: -1, dy: -1).contains(p) } ?? sheets.first }
    private var primaryHeight: CGFloat { realScreens ? (NSScreen.screens.first?.frame.height ?? 0) : sheets[0].frame.height }
    /// Accessibility measures from the top left; Cocoa from the bottom left.
    func flip(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height) }

    // MARK: The agent's cursor

    /// Flies to a control and returns on arrival. Leaves from the blob the first time.
    func aim(_ rect: CGRect?, _ label: String) async {
        guard showing else { return }
        flight?.done?.resume(); flight = nil; goingHome = false
        cursor.say(label)
        let from = cursorAt ?? pointer(), first = cursorAt == nil
        if first { cursor.appear() }
        cursorAt = from
        guard let rect, rect.width > 0 else {
            // Nothing to point at. Stand on the far side of the blob from the bubbles, so the label covers neither.
            if first { cursorAt = CGPoint(x: from.x + 8, y: from.y + (hud.below ? 62 : -34)) }
            cursor.press(); return
        }
        let r = flip(rect)
        // Text and rows are long; aim near the start, where a person would click.
        let to = CGPoint(x: r.minX + min(r.width / 2, 60), y: r.midY), far = hypot(to.x - from.x, to.y - from.y)
        let length = pace * min(1, 0.45 + Double(far) / 1400)
        if length < 0.03 || far < 2 { cursorAt = to; cursor.press(); return }
        await withCheckedContinuation { flight = (from, to, CACurrentMediaTime(), length, $0) }
        cursor.press()
    }
    var cursorPoint: CGPoint? { cursorAt }

    /// Back into the blob.
    func goHome() {
        guard let c = cursorAt, !goingHome else { return }
        flight?.done?.resume()
        goingHome = true
        cursor.say("")
        flight = (c, pointer(), CACurrentMediaTime(), 0.3, nil)
    }

    func show(_ marks: [Mark]) {
        marksLayer.forEach { $0.removeFromSuperlayer() }
        marksLayer = marks.compactMap { m in
            let r = flip(m.rect)
            guard m.rect.width > 0, let s = sheet(at: CGPoint(x: r.midX, y: r.midY)) else { return nil }
            let l = Drawing.circle(around: r.offsetBy(dx: -s.frame.minX, dy: -s.frame.minY), note: m.note, in: s.root.bounds)
            s.root.addSublayer(l)
            return l
        }
    }

    // MARK: Every frame

    private(set) var frames = 0
    @objc private func frame() {
        frames += 1
        let now = CACurrentMediaTime(), dt = min(0.05, now - last)
        last = now
        step(dt)
        // Full speed only while something moves, so an idle blob costs almost nothing.
        let moving = hypot(velocity.x, velocity.y) > 4 || flight != nil || level > 0.05
        if moving { stillSince = now }
        let calm = now - stillSince > 0.6
        link?.preferredFrameRateRange = calm ? CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30) : CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        Pointer.keepHidden(now)
    }

    func step(_ dt: Double) {
        guard showing, !sheets.isEmpty else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true); defer { CATransaction.commit() }
        let p = pointer(), now = CACurrentMediaTime()
        if dt > 0 {
            let v = CGPoint(x: (p.x - lastPoint.x) / dt, y: (p.y - lastPoint.y) / dt), k = min(1, dt * 18)
            velocity.x += (v.x - velocity.x) * k; velocity.y += (v.y - velocity.y) * k
        }
        lastPoint = p

        guard let s = sheet(at: p) else { return }
        if blob.layer.superlayer !== s.root { s.root.addSublayer(blob.layer) }
        blob.layer.position = CGPoint(x: p.x - s.frame.minX, y: p.y - s.frame.minY)
        blob.draw(time: now, dt: dt, velocity: velocity, level: level, tone: tone)

        // Bubbles trail the blob a little, and swap sides near an edge.
        if host.superview !== s.panel.contentView { s.panel.contentView!.addSubview(host); hudAt = nil }
        let size = HUDView.size, local = blob.layer.position
        let right = local.x + 26 + size.width < s.frame.width, below = local.y - 20 - size.height > 0
        if hud.right != right { hud.right = right }; if hud.below != below { hud.below = below }
        let want = CGPoint(x: right ? local.x + 24 : local.x - 24 - size.width, y: below ? local.y - 16 - size.height : local.y + 16)
        let at = hudAt ?? want, k = dt == 0 ? 1 : min(1, dt * 14)
        hudAt = CGPoint(x: at.x + (want.x - at.x) * k, y: at.y + (want.y - at.y) * k)
        host.setFrameOrigin(hudAt!)

        if let f = flight {
            let x = min(1, (now - f.start) / f.length), e = x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2
            let to = goingHome ? p : f.to
            // A slight arc reads as a hand moving rather than a slide.
            let bend = min(60, hypot(to.x - f.from.x, to.y - f.from.y) * 0.12) * sin(.pi * e)
            let dx = to.x - f.from.x, dy = to.y - f.from.y, len = max(1, hypot(dx, dy))
            cursorAt = CGPoint(x: f.from.x + dx * e - dy / len * bend, y: f.from.y + dy * e + dx / len * bend)
            if x >= 1 {
                flight = nil
                if goingHome { goingHome = false; cursorAt = nil; cursor.vanish() } else { cursorAt = f.to }
                f.done?.resume()
            }
        }
        if let c = cursorAt, let cs = sheet(at: c) {
            if cursor.layer.superlayer !== cs.root { cs.root.addSublayer(cursor.layer) }
            cursor.place(CGPoint(x: c.x - cs.frame.minX, y: c.y - cs.frame.minY), in: cs.root.bounds)
        }
        cursor.waiting = tone == .needsYou
    }

    var testView: NSView { sheets[0].panel.contentView! }
}

/// Hides the arrow while the blob stands in for it. macOS gives it back by itself if this app ever quits or crashes.
@MainActor
enum Pointer {
    static var enabled: Bool {
        get { !UserDefaults.standard.bool(forKey: "keepArrow") }
        set { UserDefaults.standard.set(!newValue, forKey: "keepArrow"); newValue ? hide() : show() }
    }
    private static var count = 0, active = false, checked = 0.0
    private typealias Connection = @convention(c) () -> Int32
    private typealias SetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
    private typealias Visible = @convention(c) () -> Int32
    private static func symbol(_ n: String) -> UnsafeMutableRawPointer? { dlsym(UnsafeMutableRawPointer(bitPattern: -2), n) }

    /// Apps in the background may not hide the pointer unless this undocumented switch is on. Without it the arrow simply stays.
    private static let allowed: Bool = {
        guard let c = symbol("CGSMainConnectionID"), let s = symbol("CGSSetConnectionProperty") else { return false }
        let id = unsafeBitCast(c, to: Connection.self)()
        return unsafeBitCast(s, to: SetProperty.self)(id, id, "SetsCursorInBackground" as CFString, kCFBooleanTrue) == 0
    }()
    private static var isVisible: Bool { symbol("CGCursorIsVisible").map { unsafeBitCast($0, to: Visible.self)() != 0 } ?? false }

    static func hide() {
        active = true
        guard enabled, allowed, count == 0 else { return }
        if CGDisplayHideCursor(CGMainDisplayID()) == .success { count += 1 }
    }
    static func show() {
        active = false
        while count > 0 { CGDisplayShowCursor(CGMainDisplayID()); count -= 1 }
    }
    /// Some apps bring the arrow back when they change its shape.
    static func keepHidden(_ now: Double) {
        guard active, enabled, count > 0, now - checked > 0.25 else { return }
        checked = now
        if isVisible, CGDisplayHideCursor(CGMainDisplayID()) == .success { count += 1 }
    }
}
