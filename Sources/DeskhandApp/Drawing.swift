import AppKit

/// The soft shape that stands in for the pointer. The white dot is the exact spot that clicks.
@MainActor
final class Blob {
    let layer = CALayer()
    private let glow = CAGradientLayer(), body = CAGradientLayer(), shape = CAShapeLayer(), shine = CAGradientLayer(), dot = CAShapeLayer()
    private var radius: CGFloat = 4, wobble: CGFloat = 0, colors = Blob.palette(.listening), smooth: CGFloat = 0, quietFor = 0.0
    static let box: CGFloat = 160

    init() {
        let b = CGRect(x: 0, y: 0, width: Self.box, height: Self.box)
        layer.bounds = b
        for g in [glow, body, shine] { g.type = .radial; g.frame = b; g.startPoint = CGPoint(x: 0.5, y: 0.5); layer.addSublayer(g) }
        body.mask = shape
        shape.frame = b
        let d = CGRect(x: Self.box / 2 - 2.25, y: Self.box / 2 - 2.25, width: 4.5, height: 4.5)
        dot.path = CGPath(ellipseIn: d, transform: nil)
        dot.fillColor = .white; dot.strokeColor = CGColor(gray: 0, alpha: 0.35); dot.lineWidth = 0.75
        layer.addSublayer(dot)
    }
    func appear() { radius = 2; quietFor = 0 }

    typealias RGB = (CGFloat, CGFloat, CGFloat)
    static func palette(_ t: Overlay.Tone) -> (RGB, RGB) {
        switch t {
        case .listening: ((0.36, 0.72, 1.0), (0.16, 0.32, 0.98))
        case .hearing: ((0.48, 0.90, 1.0), (0.10, 0.45, 1.0))
        case .working: ((0.78, 0.62, 1.0), (0.42, 0.22, 0.95))
        case .needsYou: ((1.0, 0.80, 0.38), (0.98, 0.45, 0.10))
        case .paused: ((0.78, 0.80, 0.84), (0.45, 0.48, 0.54))
        }
    }

    func draw(time t: Double, dt: Double, velocity v: CGPoint, level: CGFloat, tone: Overlay.Tone) {
        let speed = hypot(v.x, v.y)
        smooth += (level - smooth) * (dt == 0 ? 1 : min(1, dt * (level > smooth ? 24 : 8)))
        quietFor = speed > 10 || smooth > 0.06 || tone != .listening ? 0 : quietFor + dt
        // Left alone, it shrinks out of the way of what is underneath.
        let resting = quietFor > 2.5
        let base: CGFloat = resting ? 8 : tone == .needsYou ? 17 + 1.5 * sin(t * 5) : tone == .working ? 13 : 14
        let want = base + smooth * 13, k = dt == 0 ? 1 : min(1, dt * 11)
        radius += (want - radius) * k
        wobble += ((resting ? 0.035 : 0.05 + smooth * 0.085) - wobble) * k

        let (a, b) = Self.palette(tone)
        func mix(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x + (y - x) * min(1, k * 0.7) }
        colors = ((mix(colors.0.0, a.0), mix(colors.0.1, a.1), mix(colors.0.2, a.2)), (mix(colors.1.0, b.0), mix(colors.1.1, b.1), mix(colors.1.2, b.2)))
        func cg(_ c: RGB, _ alpha: CGFloat) -> CGColor { CGColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: alpha) }

        // Moving fast, it leaves a tail like a drop of water.
        let back = atan2(-v.y, -v.x), tail = min(1.5, speed / 1500), c = Self.box / 2, spin = tone == .working ? 2.6 : 1.1
        let path = CGMutablePath(), n = 56
        var pts: [CGPoint] = []
        for i in 0..<n {
            let th = CGFloat(i) / CGFloat(n) * 2 * .pi
            var r = 1 + wobble * (sin(2 * th - t * spin * 1.3 + 1) + 0.75 * sin(3 * th + t * spin) + 0.3 * sin(4 * th - t * spin * 1.7 + 2))
            let along = cos(th - back)
            if along > 0 { r += tail * pow(along, 4) } else { r -= 0.12 * tail * -along }
            r *= 1 - 0.14 * tail * abs(sin(th - back))
            pts.append(CGPoint(x: c + cos(th) * radius * r, y: c + sin(th) * radius * r))
        }
        path.move(to: CGPoint(x: (pts[n - 1].x + pts[0].x) / 2, y: (pts[n - 1].y + pts[0].y) / 2))
        for i in 0..<n { let q = pts[(i + 1) % n]; path.addQuadCurve(to: CGPoint(x: (pts[i].x + q.x) / 2, y: (pts[i].y + q.y) / 2), control: pts[i]) }
        path.closeSubpath()
        shape.path = path

        let reach = radius * 2.6 / Self.box
        body.startPoint = CGPoint(x: 0.5 - radius * 0.3 / Self.box, y: 0.5 + radius * 0.35 / Self.box)
        body.endPoint = CGPoint(x: body.startPoint.x + reach * 0.72, y: body.startPoint.y + reach * 0.72)
        body.colors = [cg(colors.0, 0.95), cg(colors.1, 0.88), cg(colors.1, 0.72)]
        body.locations = [0, 0.6, 1]
        glow.endPoint = CGPoint(x: 0.5 + radius * 2.1 / Self.box, y: 0.5 + radius * 2.1 / Self.box)
        glow.colors = [cg(colors.1, 0.42 + smooth * 0.3), cg(colors.1, 0.14), cg(colors.1, 0)]
        glow.locations = [0.2, 0.55, 1]
        shine.startPoint = CGPoint(x: 0.5 - radius * 0.32 / Self.box, y: 0.5 + radius * 0.4 / Self.box)
        shine.endPoint = CGPoint(x: shine.startPoint.x + radius * 0.5 / Self.box, y: shine.startPoint.y + radius * 0.36 / Self.box)
        shine.colors = [CGColor(gray: 1, alpha: 0.7), CGColor(gray: 1, alpha: 0)]
    }
}

/// The agent's own pointer, with a word or two about what it is doing.
@MainActor
final class AgentCursor {
    let layer = CALayer()
    /// It has asked something. The last thing it did is no longer what it is doing.
    var waiting = false { didSet { if waiting != oldValue { tint(); say(waiting ? "waiting for you" : "") } } }
    private let arrow = CAShapeLayer(), pill = CALayer(), text = CATextLayer(), ring = CAShapeLayer()
    private static let violet = CGColor(srgbRed: 0.46, green: 0.26, blue: 0.98, alpha: 1), orange = CGColor(srgbRed: 0.96, green: 0.46, blue: 0.08, alpha: 1)

    init() {
        // Tip at the origin, pointing up and left.
        let p = CGMutablePath()
        p.move(to: .zero); p.addLine(to: CGPoint(x: 5.2, y: -19.5)); p.addLine(to: CGPoint(x: 9.6, y: -11.2)); p.addLine(to: CGPoint(x: 18.6, y: -8.2)); p.closeSubpath()
        arrow.path = p; arrow.lineJoin = .round; arrow.lineWidth = 2; arrow.strokeColor = .white
        arrow.shadowOpacity = 0.35; arrow.shadowRadius = 3; arrow.shadowOffset = CGSize(width: 0, height: -1)
        ring.path = CGPath(ellipseIn: CGRect(x: -13, y: -13, width: 26, height: 26), transform: nil)
        ring.fillColor = nil; ring.lineWidth = 2.5; ring.opacity = 0
        text.font = NSFont.systemFont(ofSize: 12, weight: .semibold); text.fontSize = 12; text.foregroundColor = .white
        text.contentsScale = 2; text.truncationMode = .end
        pill.cornerRadius = 10; pill.addSublayer(text); pill.isHidden = true
        for l in [ring, arrow, pill] { layer.addSublayer(l) }
        layer.opacity = 0
        tint()
    }
    private func tint() { let c = waiting ? Self.orange : Self.violet; arrow.fillColor = c; pill.backgroundColor = c; ring.strokeColor = c }

    func say(_ s: String) {
        let t = s.replacingOccurrences(of: "\n", with: " "), size = (t as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold)])
        CATransaction.begin(); CATransaction.setDisableActions(true); defer { CATransaction.commit() }
        pill.isHidden = t.isEmpty
        text.string = t
        pill.bounds = CGRect(x: 0, y: 0, width: min(240, ceil(size.width) + 16), height: 20)
        text.frame = CGRect(x: 8, y: 2, width: pill.bounds.width - 14, height: 16)
    }
    func place(_ p: CGPoint, in bounds: CGRect) {
        layer.position = p
        let left = p.x + 24 + pill.bounds.width > bounds.width
        pill.position = CGPoint(x: left ? -pill.bounds.width / 2 - 8 : 16 + pill.bounds.width / 2, y: p.y < 44 ? 18 : -28)
    }
    func appear() { fade(to: 1, 0.12) }
    func vanish() { fade(to: 0, 0.15) }
    private func fade(to v: Float, _ d: Double) {
        let a = CABasicAnimation(keyPath: "opacity"); a.fromValue = layer.presentation()?.opacity ?? layer.opacity; a.toValue = v; a.duration = d
        layer.opacity = v; layer.add(a, forKey: "fade")
    }
    /// A ripple where it clicked.
    func press() {
        let s = CABasicAnimation(keyPath: "transform.scale"); s.fromValue = 0.3; s.toValue = 1.5
        let o = CABasicAnimation(keyPath: "opacity"); o.fromValue = 0.9; o.toValue = 0
        let g = CAAnimationGroup(); g.animations = [s, o]; g.duration = 0.38; g.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.add(g, forKey: "press")
        let d = CAKeyframeAnimation(keyPath: "transform.scale"); d.values = [1, 0.84, 1]; d.duration = 0.16
        arrow.add(d, forKey: "dip")
    }
}

/// Circles and notes, as if drawn by hand.
@MainActor
enum Drawing {
    static func circle(around r: CGRect, note: String, in bounds: CGRect) -> CALayer {
        let l = CALayer(), color = CGColor(srgbRed: 1.0, green: 0.42, blue: 0.16, alpha: 1), box = r.insetBy(dx: -9 - r.width * 0.04, dy: -9)
        let ring = CAShapeLayer(), path = CGMutablePath(), n = 48
        for i in 0...n + 5 { // A little past the start, like a pen.
            let a = CGFloat(i) / CGFloat(n) * 2 * .pi + 2.2, drift = 1 + 0.035 * CGFloat(i) / CGFloat(n)
            // Between an ellipse and a rectangle, so it hugs wide fields.
            let c = cos(a), s = sin(a), e: CGFloat = 0.62
            let p = CGPoint(x: box.midX + box.width / 2 * drift * copysign(pow(abs(c), e), c), y: box.midY + box.height / 2 * drift * copysign(pow(abs(s), e), s))
            i == 0 ? path.move(to: p) : path.addLine(to: p)
        }
        ring.path = path; ring.fillColor = nil; ring.strokeColor = color; ring.lineWidth = 3.5; ring.lineCap = .round; ring.lineJoin = .round
        ring.shadowOpacity = 0.3; ring.shadowRadius = 3; ring.shadowOffset = .zero
        let draw = CABasicAnimation(keyPath: "strokeEnd"); draw.fromValue = 0; draw.toValue = 1; draw.duration = 0.45; draw.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        ring.add(draw, forKey: "draw")
        l.addSublayer(ring)
        guard !note.isEmpty else { return l }

        let font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        let size = (note as NSString).boundingRect(with: CGSize(width: 260, height: 200), options: [.usesLineFragmentOrigin], attributes: [.font: font]).size
        let w = ceil(size.width) + 22, h = ceil(size.height) + 14, above = box.maxY + h + 14 < bounds.height
        let pill = CALayer(), text = CATextLayer()
        pill.backgroundColor = color; pill.cornerRadius = 12
        pill.frame = CGRect(x: min(max(8, box.midX - w / 2), bounds.width - w - 8), y: above ? box.maxY + 10 : max(8, box.minY - h - 10), width: w, height: h)
        text.string = note; text.font = font; text.fontSize = 14; text.foregroundColor = .white; text.isWrapped = true; text.contentsScale = 2; text.alignmentMode = .center
        text.frame = CGRect(x: 10, y: 6, width: w - 20, height: h - 13)
        pill.addSublayer(text); l.addSublayer(pill)
        return l
    }
}
