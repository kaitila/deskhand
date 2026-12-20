import AppKit
import Carbon.HIToolbox
import DeskhandCore
import SwiftUI

/// Can take typing and clicks without becoming the front app.
final class SmallPanel: NSPanel {
    override var canBecomeKey: Bool { wantsKeys }
    var wantsKeys = false
    init() {
        super.init(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        isOpaque = false; backgroundColor = .clear; hasShadow = true; hidesOnDeactivate = false; isReleasedWhenClosed = false
        level = .init(NSWindow.Level.screenSaver.rawValue - 1) // Under the blob, so you can see where you click.
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }
    func show<V: View>(_ view: V, near p: CGPoint, on screen: CGRect) {
        let c = NSHostingController(rootView: view)
        c.sizingOptions = .preferredContentSize
        contentViewController = c
        let size = c.view.fittingSize
        setContentSize(size)
        let x = min(max(screen.minX + 8, p.x + 18), screen.maxX - size.width - 8)
        let y = p.y - 34 - size.height > screen.minY ? p.y - 34 - size.height : p.y + 30
        setFrameOrigin(NSPoint(x: x, y: y))
        if wantsKeys { makeKeyAndOrderFront(nil) } else { orderFrontRegardless() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, Stage {
    let overlay: Overlay
    private(set) var conductor: Conductor!
    private var checker: Checker?, ear: Ear?, kill: KillSwitch?
    private var status: NSStatusItem!
    private let approval = SmallPanel(), typing = SmallPanel()
    private var keys: [EventHotKeyRef?] = []
    private var recent: [String] = []
    private var unload: Task<Void, Never>?, sleeper: Timer?, goHome: Task<Void, Never>?
    private var micOff: String?
    private var hearingNow = false

    init(overlay: Overlay) { self.overlay = overlay; super.init() }

    func applicationDidFinishLaunching(_: Notification) {
        _ = KeyCombo("cmd+a") // Reads the keyboard layout on the main thread.
        UserDefaults.standard.register(defaults: ["pace": 0.22])
        overlay.pace = UserDefaults.standard.double(forKey: "pace")
        conductor = Conductor(hands: Hands(), checker: nil) { try ClaudePlanner() }
        conductor.stage = self
        conductor.onSleep = { [weak self] in self?.sleep() }
        conductor.revive = { [weak self] in self?.checker = try? Checker(); return self?.checker }
        conductor.whereabouts = {
            let p = NSEvent.mouseLocation
            return (Desk.lookingAt, CGPoint(x: p.x, y: (NSScreen.screens.first?.frame.height ?? 0) - p.y))
        }
        conductor.obstacle = { [weak self] in AXIsProcessTrusted() ? nil : { self?.askForAccess(); return Self.noAccess }() }
        #if DEBUG
        if Rehearsal.start(self) { return }
        #endif
        // Two copies would both answer, and an old one still has its bar.
        for other in Bundle.main.bundleIdentifier.map(NSRunningApplication.runningApplications(withBundleIdentifier:)) ?? [] where other != .current { other.terminate() }
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu(); menu.delegate = self
        status.menu = menu
        registerKeys()
        sleeper = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                // Nobody has asked for anything in ten minutes, so stop listening.
                guard let self, self.overlay.isOn, !self.conductor.isWorking, Date().timeIntervalSince(self.conductor.lastActivity) > 600, Date().timeIntervalSince(self.woke) > 600 else { return }
                self.sleep()
            }
        }
        // A locked Mac must not take orders from whoever is standing next to it.
        DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.lockedWhileOn = self?.overlay.isOn ?? false; self?.sleep() } }
        DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { if self?.lockedWhileOn == true { self?.wake() } } }
        #if DEBUG
        if CommandLine.arguments.contains("--asleep") { return }
        #endif
        wake()
    }
    private var lockedWhileOn = false

    /// Opening an app that is already running only brings the old copy forward. If it has been rebuilt since, start the new one, which then quits this one.
    private let built = AppDelegate.stamp()
    private static func stamp() -> Date? { Bundle.main.executablePath.flatMap { try? FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date } }
    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        if let now = Self.stamp(), now != built, !conductor.isWorking {
            let c = NSWorkspace.OpenConfiguration(); c.createsNewApplicationInstance = true; c.arguments = Array(CommandLine.arguments.dropFirst())
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: c)
        } else if !overlay.isOn { toggle() }
        return false
    }

    // MARK: Permission

    private static let noAccess = "I can't use your apps until you turn on Deskhand in System Settings > Privacy & Security > Accessibility. I'll notice by myself."
    private var granted: Timer?
    /// macOS shows its own prompt once. After that we wait quietly until it is allowed, so nothing has to be restarted.
    private func askForAccess() {
        guard granted == nil else { return }
        // An entry made for a build with another signature never matches again, and switching it off and on does not update it.
        // We are not allowed now, so nothing is lost by removing our own entry and asking afresh.
        if let me = Bundle.main.bundleIdentifier, let p = try? Process.run(URL(fileURLWithPath: "/usr/bin/tccutil"), arguments: ["reset", "Accessibility", me]) { p.waitUntilExit() }
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        granted = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard AXIsProcessTrusted() else { return }
                t.invalidate()
                guard let self else { return }
                self.granted = nil
                self.listenForEscape()
                if self.overlay.isOn { self.overlay.hud.say("Thanks, I can use your apps now.", important: true) }
            }
        }
    }
    private func listenForEscape() {
        if kill == nil { kill = KillSwitch { [weak self] in DispatchQueue.main.async { self?.conductor.stopEverything() } } }
    }
    func applicationWillTerminate(_: Notification) { overlay.off(); conductor.close(); checker?.stop() }

    // MARK: On and off

    private var woke = Date()
    func toggle() { overlay.isOn ? sleep() : wake() }

    private(set) var recordingOver = false
    func wake(playing recording: URL? = nil) {
        guard !overlay.isOn, !Screen.isLocked else { return }
        woke = Date(); unload?.cancel()
        overlay.on(); drawIcon()
        if !AXIsProcessTrusted() { askForAccess(); overlay.hud.say(Self.noAccess, important: true) } else { listenForEscape() }
        if checker == nil { checker = try? Checker(); conductor.use(checker) }
        conductor.warmUp()
        listen(to: recording)
    }

    func sleep() {
        conductor.stopEverything()
        overlay.off(); drawIcon(); typing.orderOut(nil); approval.orderOut(nil)
        let e = ear; ear = nil
        Task { await e?.stop() }
        unload = Task { [weak self] in // The models take memory, so let them go after a while.
            try? await Task.sleep(for: .seconds(240))
            guard !Task.isCancelled, let self, !self.overlay.isOn else { return }
            self.checker?.stop(); self.checker = nil; self.conductor.use(nil); self.conductor.close()
        }
    }

    private func listen(to recording: URL? = nil) {
        let e = Ear(); ear = e
        conductor.advise(e)
        e.onLevel = { [weak self] l in DispatchQueue.main.async { self?.overlay.level = CGFloat(l) } }
        e.onPartial = { [weak self] s in DispatchQueue.main.async { guard let self else { return }; self.hearingNow = true; self.conductor.hearing(s); self.setTone() } }
        e.onUtterance = { [weak self] u in DispatchQueue.main.async { guard let self else { return }; self.hearingNow = false; self.setTone(); Task { await self.conductor.heard(u) } } }
        e.onTrouble = { [weak self] why in DispatchQueue.main.async { guard let self, self.ear === e else { return }; self.micOff = why; self.overlay.hud.say("I lost the microphone: \(why). Press ⌃⌥Space twice to try again.", important: true) } }
        e.expect(Array(Hands.installed.keys) + NSWorkspace.shared.runningApplications.compactMap(\.localizedName))
        Task {
            do {
                if let recording { _ = await checker?.waitUntilReady(seconds: 8); try await e.start(playing: recording); recordingOver = true; return }
                try await e.start(); micOff = nil
                if ear !== e { await e.stop() } else if !UserDefaults.standard.bool(forKey: "greeted") { UserDefaults.standard.set(true, forKey: "greeted"); overlay.hud.say("I'm listening. Just say what you need. ⌃⌥Space turns me off.", important: true) }
            } catch {
                guard ear === e else { return }
                micOff = "\(error)"; overlay.hud.say("I can't hear you: \(error). Press ⌃⌥T to type instead.", important: true)
            }
        }
    }

    // MARK: Stage

    private var shownMood = Mood.idle
    func changed(_ jobs: [Job], _ mood: Mood) {
        shownMood = mood
        overlay.hud.show(jobs)
        if jobs.contains(where: { $0.state == .waiting || $0.state == .doing }) { overlay.hud.filed() }
        setTone(); drawIcon()
        goHome?.cancel()
        if mood == .idle { goHome = Task { try? await Task.sleep(for: .milliseconds(350)); if !Task.isCancelled { overlay.goHome() } } }

        if case .confirming(let action) = mood {
            let at = overlay.cursorPoint ?? NSEvent.mouseLocation, screen = NSScreen.screens.first { $0.frame.contains(at) }?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
            approval.show(ApprovalView(question: "May I \(action.replacingOccurrences(of: "click button ", with: "press ").replacingOccurrences(of: "click menuitem ", with: "choose "))?") { [weak self] yes in self?.conductor.answer(yes ? .yes : .no) }, near: at, on: screen)
        } else { approval.orderOut(nil) }
        overlay.hud.holdReply = if case .asking = mood { true } else { false }
        if case .asking(let q) = mood { overlay.hud.say(micOff != nil ? q + " Press ⌃⌥T to answer." : Vocabulary.isAboutSpelling(q) ? q + " Say the letters, or press ⌃⌥T to type it." : q, important: true) }
    }
    private func setTone() {
        overlay.tone = switch shownMood {
        case .confirming, .asking: .needsYou
        case .paused: .paused
        case .working: hearingNow ? .hearing : .working
        case .idle: hearingNow ? .hearing : .listening
        }
    }
    func caption(_ text: String) { overlay.hud.hearing(text) }
    func bubble(_ text: String, important: Bool) {
        #if DEBUG
        Rehearsal.log("“\(text)”")
        #endif
        overlay.hud.say(text, important: important)
        if important { recent = ([text] + recent).prefix(8).map { $0 } }
    }
    func step(_ text: String) {
        #if DEBUG
        Rehearsal.log("  → " + text)
        #endif
        if text.hasPrefix("! ") { overlay.hud.say(String(text.dropFirst(2)), important: false) }
    }
    func detail(_ text: String) {
        #if DEBUG
        Rehearsal.log("    " + text)
        #endif
    }
    func aim(_ rect: CGRect?, _ label: String) async { goHome?.cancel(); await overlay.aim(rect, label) }
    func marks(_ marks: [Mark]) { overlay.show(marks) }
    func expect(_ words: [String]) { ear?.expect(words + Array(Hands.installed.keys)) }

    // MARK: Typing instead of talking

    func type() {
        if typing.isVisible { typing.orderOut(nil); return }
        if !overlay.isOn { wake() }
        let p = NSEvent.mouseLocation, screen = NSScreen.screens.first { $0.frame.contains(p) }?.visibleFrame ?? .zero
        typing.wantsKeys = true
        let opened = Date()
        var prompt = "What should I do?"
        if case .asking(let q) = conductor.mood { prompt = q }
        typing.show(TypeView(prompt: prompt, submit: { [weak self] s in
            guard let self else { return }
            self.typing.orderOut(nil)
            Task { await self.conductor.typed(s, since: opened) }
        }, close: { [weak self] in self?.typing.orderOut(nil) }), near: p, on: screen)
    }

    // MARK: Menu and keys

    private func drawIcon() {
        let name = !overlay.isOn ? "circle.dotted" : conductor.isWorking ? "circle.hexagongrid.circle.fill" : "circle.circle.fill"
        status?.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: overlay.isOn ? "Deskhand is listening" : "Deskhand is off")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func item(_ t: String, _ on: Bool? = nil, _ f: @escaping () -> Void) {
            let i = NSMenuItem(title: t, action: #selector(choose(_:)), keyEquivalent: ""); i.target = self; i.representedObject = f
            if let on { i.state = on ? .on : .off }
            menu.addItem(i)
        }
        item(overlay.isOn ? "Stop Listening   ⌃⌥Space" : "Start Listening   ⌃⌥Space") { [weak self] in self?.toggle() }
        item("Type Instead   ⌃⌥T") { [weak self] in self?.type() }
        if conductor.isWorking { item("Stop Everything   Esc Esc") { [weak self] in self?.conductor.stopEverything() } }
        let live = conductor.jobs.filter { $0.state == .doing || $0.state == .waiting }
        if !live.isEmpty { menu.addItem(.sectionHeader(title: "Tasks")); for j in live { menu.addItem(withTitle: (j.state == .doing ? "▸ " : "○ ") + j.text.prefix(60), action: nil, keyEquivalent: "") } }
        if !recent.isEmpty { menu.addItem(.sectionHeader(title: "Latest replies (click to copy)")); for r in recent.prefix(5) { item(String(r.prefix(80))) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(r, forType: .string) } } }
        menu.addItem(.separator())
        for (t, v) in [("Cursor Speed: Deliberate", 0.5), ("Cursor Speed: Balanced", 0.22), ("Cursor Speed: Fast", 0.06)] { item(t, abs(overlay.pace - v) < 0.01) { [weak self] in self?.overlay.pace = v; UserDefaults.standard.set(v, forKey: "pace") } }
        item("Turn My Pointer into the Blob", Pointer.enabled) { [weak self] in Pointer.enabled.toggle(); if self?.overlay.isOn != true { Pointer.show() } }
        item("Things to Remember…") { if !FileManager.default.fileExists(atPath: Notes.file.path) { Notes.create() }; NSWorkspace.shared.open(Notes.file) }
        item("Names and Terms…") { if !FileManager.default.fileExists(atPath: Vocabulary.file.path) { Vocabulary.create() }; NSWorkspace.shared.open(Vocabulary.file) }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Deskhand", action: #selector(NSApplication.terminate), keyEquivalent: "q")
    }
    @objc private func choose(_ i: NSMenuItem) { (i.representedObject as? () -> Void)?() }

    private func registerKeys() {
        var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, me in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let d = Unmanaged<AppDelegate>.fromOpaque(me!).takeUnretainedValue(), n = id.id
            DispatchQueue.main.async { n == 1 ? d.toggle() : d.type() }
            return noErr
        }, 1, &kind, Unmanaged.passUnretained(self).toOpaque(), nil)
        for (n, code) in [(1, kVK_Space), (2, kVK_ANSI_T)] {
            var ref: EventHotKeyRef?
            if RegisterEventHotKey(UInt32(code), UInt32(controlKey | optionKey), EventHotKeyID(signature: 0x4445_534B, id: UInt32(n)), GetApplicationEventTarget(), 0, &ref) != noErr { NSLog("a shortcut is taken by another app; use the menu bar icon") }
            keys.append(ref)
        }
    }
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate(overlay: Rehearsal.overlay ?? Overlay()) }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
