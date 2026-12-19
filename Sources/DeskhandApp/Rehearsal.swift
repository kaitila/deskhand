import AppKit
import DeskhandCore
import ScreenCaptureKit
import SwiftUI

/// Ways to look at and measure the overlay without taking over the screen. Debug builds only.
@MainActor
enum Rehearsal {
    static var overlay: Overlay? {
        #if DEBUG
        if CommandLine.arguments.contains("--render") { return Overlay(testScreen: CGRect(x: 0, y: 0, width: 900, height: 560)) }
        #endif
        return nil
    }

    #if DEBUG
    static func start(_ app: AppDelegate) -> Bool {
        let a = CommandLine.arguments
        if let i = a.firstIndex(of: "--live"), i + 1 < a.count {
            func option(_ n: String) -> String? { a.firstIndex(of: n).flatMap { $0 + 1 < a.count ? a[$0 + 1] : nil } }
            Task { await live(app, speech: a[i + 1], in: option("--app"), pictures: option("--pictures")); exit(0) }
            return true
        }
        guard let i = a.firstIndex(of: "--render"), i + 1 < a.count else { return false }
        Task { await render(app.overlay, a[i + 1]); exit(0) }
        return true
    }

    static let began = Date()
    private static let backdrop = CGColor(gray: 0.82, alpha: 1) // ScreenCaptureKit does not keep it alive.
    static func log(_ s: String) { print(String(format: "%6.2f  ", Date().timeIntervalSince(began)) + s.replacingOccurrences(of: "\n", with: " ⏎ ")); fflush(stdout) }

    /// The whole app on the real screen, hearing a recording instead of the microphone.
    private static func live(_ d: AppDelegate, speech: String, in name: String?, pictures: String?) async {
        _ = began
        if let name, let app = Hands.running(named: name) { d.conductor.whereabouts = { (app.processIdentifier, nil) } }
        d.wake(playing: URL(fileURLWithPath: speech))
        var cpu = rusage(), n = 0, ended: Date?
        getrusage(RUSAGE_SELF, &cpu)
        let t0 = Double(cpu.ru_utime.tv_sec + cpu.ru_stime.tv_sec) + Double(cpu.ru_utime.tv_usec + cpu.ru_stime.tv_usec) / 1e6
        while ended.map({ Date().timeIntervalSince($0) < 2 }) ?? true {
            try? await Task.sleep(for: .milliseconds(pictures == nil ? 200 : 330))
            if let pictures { await photograph(CommandLine.arguments.firstIndex(of: "--show").map { CommandLine.arguments[$0 + 1] } ?? name, pictures + String(format: "/%03d.png", n)); n += 1 }
            if d.recordingOver, !d.conductor.isWorking { if ended == nil { ended = Date() } } else { ended = nil }
            if Date().timeIntervalSince(began) > 150 { log("gave up waiting"); break }
        }
        getrusage(RUSAGE_SELF, &cpu)
        let t1 = Double(cpu.ru_utime.tv_sec + cpu.ru_stime.tv_sec) + Double(cpu.ru_utime.tv_usec + cpu.ru_stime.tv_usec) / 1e6
        log(String(format: "processor use: %.0f%% of one core, frames drawn: %d", (t1 - t0) / Date().timeIntervalSince(began) * 100, d.overlay.frames))
        d.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
    }

    /// Only our own drawings and the test app; nothing else on the screen is captured.
    private static func photograph(_ name: String?, _ path: String) async {
        guard let c = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true), let display = c.displays.first else { return }
        let ours = c.windows.filter { $0.owningApplication?.processID == getpid() || (name != nil && $0.owningApplication?.applicationName == name) }
        let k = SCStreamConfiguration(); k.width = Int(display.width); k.height = Int(display.height); k.showsCursor = false
        k.backgroundColor = backdrop
        guard let i = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, including: ours), configuration: k) else { return }
        try? NSBitmapImageRep(cgImage: i).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    /// Draws each state into a picture.
    private static func render(_ o: Overlay, _ folder: String) async {
        var at = CGPoint(x: 250, y: 330)
        o.pointer = { at }
        o.on()
        func wait(_ s: Double, _ move: ((Double) -> CGPoint)? = nil) async {
            let start = CACurrentMediaTime(); var last = start
            while CACurrentMediaTime() - start < s {
                try? await Task.sleep(for: .milliseconds(8))
                let now = CACurrentMediaTime()
                if let move { at = move(now - start) }
                o.step(now - last); last = now
            }
        }
        func job(_ id: Int, _ t: String, _ s: Job.State) -> Job { var j = Job(id: id, text: t); j.state = s; j.ended = Date(); return j }
        func shoot(_ name: String) {
            let v = o.testView, s: CGFloat = 2
            let c = CGContext(data: nil, width: Int(v.bounds.width * s), height: Int(v.bounds.height * s), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            c.scaleBy(x: s, y: s)
            c.setFillColor(CGColor(srgbRed: 0.93, green: 0.94, blue: 0.96, alpha: 1)); c.fill(v.bounds)
            c.setFillColor(.white); c.fill(CGRect(x: 60, y: 60, width: 780, height: 440))
            c.setFillColor(CGColor(gray: 0.86, alpha: 1)); for y in stride(from: 100, to: 460, by: 34) { c.fill(CGRect(x: 100, y: CGFloat(y), width: 700, height: 9)) }
            c.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.95, alpha: 1)); c.addPath(CGPath(roundedRect: CGRect(x: 640, y: 100, width: 110, height: 34), cornerWidth: 8, cornerHeight: 8, transform: nil)); c.fillPath()
            v.layer!.render(in: c)
            for h in v.subviews { if let rep = h.bitmapImageRepForCachingDisplay(in: h.bounds) { h.cacheDisplay(in: h.bounds, to: rep); if let i = rep.cgImage { c.draw(i, in: h.frame) } } }
            let rep = NSBitmapImageRep(cgImage: c.makeImage()!)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder + "/\(name).png"))
        }
        func panel<V: View>(_ v: V, _ name: String) {
            let h = NSHostingView(rootView: v); h.frame = CGRect(origin: .zero, size: h.fittingSize)
            let w = NSWindow(contentRect: h.frame, styleMask: .borderless, backing: .buffered, defer: false); w.contentView = h; h.layoutSubtreeIfNeeded()
            guard let rep = h.bitmapImageRepForCachingDisplay(in: h.bounds) else { return }
            h.cacheDisplay(in: h.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder + "/\(name).png"))
        }
        panel(ApprovalView(question: "May I click button \"Send\"?") { _ in }, "p-approval")
        panel(ApprovalView(question: "May I replace 812 characters in textarea \"Notes\" with 64 new ones: \"Groceries: milk, oats, apples and a large bag of coffee beans\"?") { _ in }, "p-approval-long")
        panel(TypeView(prompt: "What should I do?", submit: { _ in }, close: {}), "p-type")
        await wait(0.6); shoot("1-listening")
        o.tone = .hearing; o.level = 0.7; o.hud.hearing("Hey, open email. Now write a message to Sam that lunch is at"); await wait(0.5); shoot("2-hearing")
        o.level = 0; o.tone = .working; o.hud.filed(); o.hud.show([job(1, "Open email", .done), job(2, "Write a message to Sam that lunch is at noon on Friday", .doing), job(3, "Then archive the newsletter", .waiting)])
        let button = CGRect(x: 640, y: 560 - 134, width: 110, height: 34)
        o.pace = 0.5
        async let flown: Void = o.aim(button, "Send")
        await wait(0.2); shoot("3-flying"); await wait(0.5); await flown; shoot("4-arrived")
        o.tone = .needsYou; o.hud.show([]); o.hud.say("Who is Sam? I see two in your contacts: Sam Lee and Sam Ortiz.", important: true); await wait(0.5); shoot("5-asking")
        o.hud.hush(); o.tone = .listening; o.goHome(); o.show([Mark(rect: button, note: "Click here to send it")]); await wait(0.7); shoot("6-showing")
        o.show([]); await wait(0.22) { CGPoint(x: 250 + $0 * 2200, y: 330 + $0 * 500) }; shoot("7-moving")
        o.hud.say("Near an edge the bubbles swap sides.", important: true); await wait(0.6) { _ in CGPoint(x: 860, y: 60) }; shoot("8-corner")
    }
    #endif
}
