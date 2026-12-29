/**
 * The daemon `offscreen up` starts: the one process that owns the hidden
 * monitor (a CGVirtualDisplay lives only as long as the process that made
 * it) and the notice, for the whole run.
 *
 * Its life, in order:
 *
 * 1. The notice, input-free, on the person's main screen, before anything
 *    else exists. Nothing goes on if it is not confirmed on screen.
 * 2. The hidden monitor, at one corner of the real displays. No monitor (the
 *    screen asleep or locked, or a macOS update that changed the private
 *    display API) means the run stops: nothing ever falls back to the
 *    person's own screen.
 * 3. Its desktop picture and the cover over its menu bar, once AppKit lists it.
 * 4. state.json, which `up` waits for.
 * 5. Until the end: the keeper (every window of an app the run launched stays
 *    on the monitor; an app whose window will not stay is quit), the fence
 *    (the person's pointer stays off the monitor when it shares an edge),
 *    requests from commands (`--hands-off` clicks and typing), and the watch
 *    on the session (its owner process gone, or the run idle too long).
 * 6. The end, however it comes (`down`, a signal, the session gone): the
 *    recorder and every launched process ended, the monitor removed (the
 *    pointer put back if macOS moved it), adopted windows put back, state
 *    cleared, then the notice says so and leaves, and the lock is released.
 *    A SIGKILL runs none of this: the watchdog (`_watch`) sees the daemon
 *    gone within 0.2 s and ends the processes and restores the windows.
 */

import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

// -----------------------------------------------------------------------------
// Types
// -----------------------------------------------------------------------------

struct DaemonOptions {
    let width: UInt32
    let height: UInt32
    let scale: UInt32
    let wallpaper: String?
    let owner: pid_t
    let ownerName: String
    let idleMinutes: Double
    let cwd: String
}

// -----------------------------------------------------------------------------
// Main export
// -----------------------------------------------------------------------------

final class Daemon {
    private let options: DaemonOptions
    private var cue: Cue?
    private var fake: FakeMonitor?
    private var cover: MenuBarCover?
    private var bounds = CGRect.null
    private var sharedEdge: CGFloat = 0
    private var ownerStart: Double = 0
    private var signals: [DispatchSourceSignal] = []
    private var timers: [Any] = []
    private let keeperQueue = DispatchQueue(label: "offscreen.keeper")
    private let requestQueue = DispatchQueue(label: "offscreen.requests")
    private let endQueue = DispatchQueue(label: "offscreen.end")
    private let lock = NSLock()
    private var ending = false
    /// A hands-off action is using the real pointer: the fence stands aside.
    private var acting = false
    /// Why the person's input stopped the hands-off action, once it has.
    private var takenBack: String?
    private var tap: CFMachPort?
    private var takeback = Takeback()
    private var lastEsc: TimeInterval = 0
    /// Since when each launched app has had a window off the monitor (the keeper quits it after 3 s).
    private var offSince: [pid_t: TimeInterval] = [:]
    private var fenced = 0
    private var thumbnail: Thumbnail?

    init(_ options: DaemonOptions) {
        self.options = options
    }

    func run() -> Never {
        // A new session, so the shell that ran `up` can exit (and its terminal close) without taking the monitor down.
        setsid()
        ownerStart = startTime(options.owner) ?? 0
        Store.writeHolder(["pid": getpid(), "start": startTime(getpid()) ?? 0, "owner": options.owner, "ownerName": options.ownerName, "cwd": options.cwd, "since": ISO8601DateFormatter().string(from: Date())])
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in self?.end("asked to stop (signal \(sig))") }
            source.resume()
            signals.append(source)
        }
        // A locked screen gives Accessibility no window frames.
        if ((CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true {
            fail("the screen is locked: unlock this Mac and run `offscreen up` again")
        }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        // 1. The notice first, made while AppKit knows only the person's screens, so it cannot be parked on the new one.
        let cue = Cue()
        self.cue = cue
        cue.say(CueContent(state: .inputFree, title: "Setting up a hidden monitor", subtitle: "Offscreen · your screen is untouched"))
        guard cue.waitUntilOnScreen() else { fail("the notice could not be shown on your screen, so nothing was made") }
        // 2. The monitor. FakeMonitor never makes it the main display.
        guard let fake = FakeMonitor(width: options.width, height: options.height, scale: options.scale) else {
            fail("could not make the hidden monitor: the screen may be asleep or locked, or a macOS update changed the private CGVirtualDisplay API. Stopped; nothing falls back to your screen")
        }
        self.fake = fake
        // With no other display awake the new one becomes the main display, and every window of the person's is on it.
        if CGMainDisplayID() == fake.id {
            fake.remove()
            fail("the hidden monitor became the main display (this Mac has no other screen awake right now); removed it. Wake the screen and run again")
        }
        bounds = CGDisplayBounds(fake.id)
        sharedEdge = FakeMonitor.sharedEdge(bounds, FakeMonitor.others(than: fake.id))
        // 3. Nothing makes a window for the new screen until AppKit lists it (AppKit would park it on the person's).
        whenScreenKnown(fake.id, failed: { [self] in
            fake.remove()
            fail("the hidden monitor never reached AppKit; removed it rather than put anything on your screen")
        }) { [self] in
            guard dress(fake) else {
                fake.remove()
                fail("could not cover the hidden monitor's menu bar (it shows the person's status items); removed it")
            }
            // 4. The state `up` is waiting for.
            let now = Date()
            Store.exclusively {
                Store.write(State(daemon: getpid(), daemonStart: startTime(getpid()) ?? 0, owner: options.owner, ownerStart: ownerStart, ownerName: options.ownerName,
                                  cwd: options.cwd, since: ISO8601DateFormatter().string(from: now), display: fake.id,
                                  frame: [bounds.minX, bounds.minY, bounds.width, bounds.height].map(Double.init), scale: Int(options.scale),
                                  sharedEdge: Double(sharedEdge), notice: "input-free", lastUsed: now.timeIntervalSince1970, idleMinutes: options.idleMinutes))
            }
            cue.say(look())
            thumbnail = Thumbnail(display: fake.id, only: [getpid()]) { [weak cue] image in cue?.thumbnail(image) }
            print("ready: display \(fake.id) at \(text(bounds)), shared edge \(Int(sharedEdge)) pt\(sharedEdge > 0 ? " (the fence keeps your pointer off it)" : "")")
            // 5. Until the end, with a watchdog that cleans up if this process is killed (a SIGKILL runs no code here).
            startWatchdog()
            startTimers()
        }
        NSApp.run()
        exit(1)
    }

    // -------------------------------------------------------------------------
    // Helpers
    // -------------------------------------------------------------------------

    /** Says why the run could not start, takes the notice away, frees the lock and exits. */
    private func fail(_ why: String) -> Never {
        print("failed: \(why)")
        cue?.say(CueContent(state: .inputFree, title: "Offscreen stopped", subtitle: why))
        Thread.sleep(forTimeInterval: 2)
        cue?.close()
        Store.releaseLock()
        exit(1)
    }

    /** The monitor's desktop picture (a plain #edebe7 unless `--wallpaper`) and that picture's top strip over its menu bar. */
    private func dress(_ fake: FakeMonitor) -> Bool {
        guard let screen = NSScreen.screens.first(where: { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == fake.id }) else { return false }
        var picture = options.wallpaper.map { URL(fileURLWithPath: $0) }
        if picture == nil {
            let w = Int(options.width * options.scale), h = Int(options.height * options.scale)
            // Named by colour and size: macOS keeps showing the picture it first loaded from a path.
            let file = Store.dir.appendingPathComponent("wallpaper-edebe7-\(w)x\(h).png")
            if !FileManager.default.fileExists(atPath: file.path), !solidPicture("#edebe7", width: w, height: h, to: file) { return false }
            picture = file
        }
        guard let picture else { return false }
        do {
            try NSWorkspace.shared.setDesktopImageURL(picture, for: screen, options: [.imageScaling: NSNumber(value: NSImageScaling.scaleAxesIndependently.rawValue)])
        } catch {
            print("desktop picture not set: \(error.localizedDescription)")
        }
        cover = MenuBarCover(picture: picture, on: screen)
        // The wallpaper takes a moment to draw on a new display.
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        return cover != nil
    }

    /** Starts `_watch`, which ends the run's apps the moment this daemon dies without ending (their windows would fall onto the person's screen). */
    private func startWatchdog() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        p.arguments = ["_watch", String(getpid()), String(startTime(getpid()) ?? 0)]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.standardOutput
        p.standardError = FileHandle.standardError
        try? p.run()
    }

    private func startTimers() {
        let keeper = DispatchSource.makeTimerSource(queue: keeperQueue)
        keeper.schedule(deadline: .now(), repeating: 0.1)
        keeper.setEventHandler { [weak self] in self?.keep() }
        keeper.resume()
        let requests = DispatchSource.makeTimerSource(queue: requestQueue)
        requests.schedule(deadline: .now(), repeating: 0.1)
        requests.setEventHandler { [weak self] in self?.serve() }
        requests.resume()
        let house = DispatchSource.makeTimerSource(queue: endQueue)
        house.schedule(deadline: .now() + 1, repeating: 1)
        house.setEventHandler { [weak self] in self?.housekeep() }
        house.resume()
        timers = [keeper, requests, house]
        if sharedEdge > 0 {
            NoticeLog.mark("the hidden monitor shares \(Int(sharedEdge)) pt of edge with your display (macOS would not move it to a corner): the fence is on")
            timers.append(Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.fence() })
        }
    }

    /**
     * Every window of every app the run launched stays on the monitor: one
     * found off it (an app re-centring its window, an onboarding window) is
     * moved back, centred. An app with a window off the monitor for 3 s in a
     * row will not stay, so it is quit (that pid only).
     */
    private func keep() {
        guard !isEnding, let state = Store.read() else { return }
        let now = uptime()
        for proc in state.launched where alive(proc.pid, proc.start) {
            let app = AX.app(proc.pid)
            var off = false
            for window in AX.windows(of: app) {
                guard let frame = AX.frame(window), frame.width > 0, frame.height > 0, !AX.on(bounds, frame) else { continue }
                if (AX.value(window, kAXMinimizedAttribute) as Bool?) == true { continue }
                off = true
                AX.set(window, AX.centred(frame.size, on: bounds))
            }
            if !off {
                offSince[proc.pid] = nil
                continue
            }
            let since = offSince[proc.pid] ?? now
            offSince[proc.pid] = since
            if now - since > 3 {
                NoticeLog.mark("\(proc.name)'s window would not stay on the hidden monitor: \(endProcess(proc))")
                offSince[proc.pid] = nil
            }
        }
    }

    /** Puts the person's pointer back on their own screen when it slides onto the hidden monitor (posts no event). */
    private func fence() {
        guard !acting, !isEnding, let p = CGEvent(source: nil)?.location, Fence.inside(p, bounds),
              let back = Fence.nearest(p, in: FakeMonitor.others(than: fake?.id ?? 0)) else { return }
        if InputGate.restorePointer(to: back) {
            fenced += 1
            if fenced == 1 || fenced % 50 == 0 { NoticeLog.mark("your pointer slid onto the hidden monitor at (\(Int(p.x)), \(Int(p.y))); put back at (\(Int(back.x)), \(Int(back.y))) (\(fenced) so far)") }
        }
    }

    /** Once a second: the owner still there, the run not idle too long, and the notice saying whether it records. */
    private func housekeep() {
        guard !isEnding else { return }
        guard let state = Store.read(), state.daemon == getpid() else { return end("its state file is gone or names another daemon") }
        if options.owner > 1, !alive(options.owner, ownerStart) { return end("the session that started it (\(options.ownerName), pid \(options.owner)) is gone") }
        let recorderUp = state.recorder.map { alive($0.pid, $0.start) } ?? false
        if options.idleMinutes > 0, !recorderUp, !acting, Date().timeIntervalSince1970 - state.lastUsed > options.idleMinutes * 60 {
            return end("unused for \(Int(options.idleMinutes)) minutes")
        }
        // What the notice says follows the run: which app, whether it records. It redraws only on a change.
        if !acting { cue?.say(look()) }
        thumbnail?.keepOut(Set(state.launched.filter { alive($0.pid, $0.start) }.map(\.pid) + state.adopted.map(\.pid) + [getpid()]))
    }

    /**
     * What the notice says now: the run's app in front on the hidden monitor
     * (its icon, "+1" for each other), and whether it is being tested,
     * recorded or driven with the real pointer (`handsOff`, line 2's words).
     */
    private func look(handsOff: String? = nil) -> CueContent {
        let state = Store.read()
        let apps: [(pid: pid_t, name: String, path: String?)] = (state?.launched.filter { alive($0.pid, $0.start) }.map { ($0.pid, $0.name, Optional($0.path)) } ?? [])
            + (state?.adopted.filter { alive($0.pid, $0.start) }.map { ($0.pid, $0.name, NSRunningApplication(processIdentifier: $0.pid)?.bundleURL?.path) } ?? [])
        // On-screen windows come front to back: the first of ours on the monitor is the app in front there.
        let windows = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        let frontPid = windows.first { w in
            (w[kCGWindowLayer as String] as? Int) == 0 && apps.contains { $0.pid == w[kCGWindowOwnerPID as String] as? pid_t }
                && (w[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }.map { bounds.intersects($0) } == true
        }?[kCGWindowOwnerPID as String] as? pid_t
        let app = apps.first { $0.pid == frontPid } ?? apps.last
        let since = state?.recorder.flatMap { alive($0.pid, $0.start) ? Date(timeIntervalSince1970: $0.start) : nil }
        let name = app?.name ?? "the hidden monitor"
        let title = handsOff != nil ? "Driving \(name)" : since != nil ? "Recording \(name)" : app != nil ? "Testing \(name)" : "Hidden monitor up"
        return CueContent(state: handsOff == nil ? .inputFree : .handsOff, title: title, subtitle: handsOff ?? "Offscreen · your screen is untouched",
                          app: app?.path, more: max(0, apps.count - 1), recordingSince: handsOff == nil ? since : nil)
    }

    /** Answers each request file a command left (`--hands-off` clicks and typing), one at a time. */
    private func serve() {
        guard !isEnding, let files = try? FileManager.default.contentsOfDirectory(at: Store.requests, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == "req" {
            guard let data = try? Data(contentsOf: file), let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            try? FileManager.default.removeItem(at: file)
            let (ok, said) = handsOff(request)
            let reply = file.deletingPathExtension().appendingPathExtension("res")
            if let out = try? JSONSerialization.data(withJSONObject: ["ok": ok, "said": said]) { try? out.write(to: reply, options: .atomic) }
        }
    }

    /**
     * A click or typing with the real pointer and keyboard, for an app that
     * pid-targeted events cannot reach. Asked for only with `--hands-off`,
     * after the person said go in chat.
     *
     * 1. The notice says hands off and waits until the person has touched
     *    nothing for 60 s (HIDIdleTime); until then nothing is sent, and if
     *    they keep working past `wait` seconds the request is dropped.
     * 2. From then on any key, click, scroll or move of theirs (or Esc Esc)
     *    stops it at once (`Takeback`).
     * 3. The pointer is put back where it was and the person's front app
     *    gets the keyboard back; the notice returns to input-free.
     */
    private func handsOff(_ request: [String: Any]) -> (Bool, String) {
        let op = request["op"] as? String ?? ""
        guard let pid = (request["pid"] as? NSNumber)?.int32Value, let state = Store.read(),
              let proc = state.launched.first(where: { $0.pid == pid }).map({ ($0.pid, $0.start) }) ?? state.adopted.first(where: { $0.pid == pid }).map({ ($0.pid, $0.start) }),
              alive(proc.0, proc.1) else { return (false, "that app is not one this run launched or adopted, or it quit") }
        let wait = (request["wait"] as? NSNumber)?.doubleValue ?? 600
        acting = true
        takenBack = nil
        defer {
            stopWatch()
            acting = false
            cue?.say(look())
            Store.update { $0.notice = "input-free" }
        }
        Store.update { $0.notice = "hands off" }
        cue?.say(look(handsOff: "Hands off soon · step away for 60 s"))
        let until = uptime() + wait
        while hidIdleSeconds() < 60 {
            if isEnding { return (false, "the run is ending: nothing sent") }
            if uptime() > until { return (false, "you kept working for \(Int(wait)) s, so nothing was sent") }
            Thread.sleep(forTimeInterval: 0.5)
        }
        cue?.say(look(handsOff: "Hands off · keep off the keyboard"))
        guard InputGate.waitUntilOpen() else { return (false, "the hands-off notice could not be shown: nothing sent") }
        guard startWatch() else { return (false, "cannot listen for your own input (Accessibility or Input Monitoring is missing): nothing sent") }
        let was = CGEvent(source: nil)?.location ?? .zero
        let front = NSWorkspace.shared.frontmostApplication
        let before = AX.signature(pid)
        var sent = true
        switch op {
        case "click":
            let p = CGPoint(x: (request["x"] as? NSNumber)?.doubleValue ?? 0, y: (request["y"] as? NSNumber)?.doubleValue ?? 0)
            for (type, rest) in [(CGEventType.mouseMoved, 0.15), (.leftMouseDown, 0.06), (.leftMouseUp, 0.2)] where takenBack == nil {
                let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)
                e?.setIntegerValueField(.mouseEventClickState, value: 1)
                sent = sent && (e?.send() ?? false)
                Thread.sleep(forTimeInterval: rest)
            }
        case "type":
            // Keys go to whichever app is in front, so the run's app must be, and only for as long as this takes.
            NSRunningApplication(processIdentifier: pid)?.activate(options: [])
            Thread.sleep(forTimeInterval: 0.4)
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                front?.activate(options: [])
                return (false, "the app would not come to the front: nothing typed")
            }
            for ch in (request["text"] as? String ?? "") where takenBack == nil {
                let units = Array(String(ch).utf16)
                for down in [true, false] {
                    let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
                    e?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                    sent = sent && (e?.send() ?? false)
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
        default:
            return (false, "unknown request \(op)")
        }
        // 3. Everything back, the pointer first (it goes through the gate, still open).
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: was, mouseButton: .left)?.send()
        if op == "type", NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { front?.activate(options: []) }
        Thread.sleep(forTimeInterval: 0.3)
        let landed = AX.signature(pid) != before
        if let takenBack { return (false, "stopped: you \(takenBack); the pointer is back") }
        return (sent, "\(sent ? "sent" : "refused by the gate"); the app \(landed ? "changed" : "shows no change"); pointer back at (\(Int(was.x)), \(Int(was.y)))")
    }

    /** Listens (never alters) for the person's own input while a hands-off action runs. False when it cannot listen: then nothing may be sent. */
    private func startWatch() -> Bool {
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            let me = Unmanaged<Daemon>.fromOpaque(refcon!).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = me.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            guard !Takeback.isOurs(event) else { return Unmanaged.passUnretained(event) }
            let now = uptime()
            if type == .keyDown, event.getIntegerValueField(.keyboardEventKeycode) == 53 {
                if now - me.lastEsc < 0.6 { me.takenBack = "pressed Esc twice" }
                me.lastEsc = now
            }
            if me.takenBack == nil, let did = me.takeback.persons(event, at: now) { me.takenBack = did }
            return Unmanaged.passUnretained(event)
        }
        let heard: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        let mask = heard.reduce(CGEventMask(0)) { $0 | CGEventMask(1) << CGEventMask($1.rawValue) }
        return DispatchQueue.main.sync {
            takeback = Takeback()
            guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: mask, callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
            self.tap = tap
            CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            return true
        }
    }

    private func stopWatch() {
        DispatchQueue.main.sync {
            if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
            tap = nil
        }
    }

    private var isEnding: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ending
    }

    /** Ends the run (once, whichever asks first) and exits. Step numbers match the file's docblock, step 6. */
    private func end(_ why: String) {
        lock.lock()
        let already = ending
        ending = true
        lock.unlock()
        guard !already else { return }
        endQueue.async { [self] in
            NoticeLog.mark("ending: \(why)")
            cue?.say(CueContent(state: .inputFree, title: "Putting things back", subtitle: "Offscreen · your screen is untouched"))
            thumbnail?.stop()
            thumbnail = nil
            // a. The recorder and every launched process, while the monitor is still there: an app's windows would land on the person's screen.
            let state = Store.read()
            var done = state.map(endProcesses) ?? []
            // b. The cover, then the monitor (FakeMonitor.remove puts the pointer back if macOS moved it).
            cover?.close()
            cover = nil
            fake?.remove()
            fake = nil
            // c. Adopted windows, now that macOS has moved them to a real display.
            if let state { done += restoreAdopted(state) }
            for line in done { print(line) }
            if let data = try? JSONSerialization.data(withJSONObject: ["why": why, "done": done, "fenced": fenced, "notice": NoticeLog.json], options: [.prettyPrinted]) {
                try? data.write(to: Store.last)
            }
            Store.clear()
            // d. The notice leaves last, then the lock.
            cue?.say(CueContent(state: .inputFree, title: "Offscreen is done", subtitle: "Your screen is back"))
            Thread.sleep(forTimeInterval: 2)
            cue?.close()
            Store.releaseLock()
            print("ended: \(why)")
            exit(0)
        }
    }
}
