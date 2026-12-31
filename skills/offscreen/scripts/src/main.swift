/**
 * offscreen: test or record a desktop app on a hidden monitor, so the
 * person's own screen, pointer, keyboard and focus are never taken over.
 * SKILL.md says when and how; references/failures.md what went wrong before.
 *
 *   offscreen up [--size 1440x900] [--scale 2] [--wallpaper <png>] [--idle <minutes>] [--owner <pid>]
 *   offscreen down
 *   offscreen status
 *   offscreen launch <app or bundle path> [--profile <dir>] [--open <file>] [--frame x,y,w,h] [-- args…]
 *   offscreen adopt <pid|app>
 *   offscreen shot [--out file.png] [--window <app>]
 *   offscreen record start [--out file.mov] [--fps 60] [--with-main [--main-out file.mov]] | record stop
 *   offscreen tree <app>
 *   offscreen press <app> <name[>name…]>
 *   offscreen setvalue <app> <field> <text>
 *   offscreen menu <app> "File>Open…"
 *   offscreen click <x> <y> --app <app> [--hands-off] [--wait <s>]
 *   offscreen type <text> --app <app> [--hands-off] [--wait <s>]
 *   offscreen selftest
 *   offscreen notice --preview <folder>
 *
 * `up` starts the daemon (daemon.swift), which owns the monitor and the
 * notice; every other command reads ~/.offscreen/state.json and acts from
 * its own process: Accessibility, pid-targeted events, ScreenCaptureKit.
 * Only a `--hands-off` click or type goes through the daemon, which holds
 * the notice the real pointer and keyboard need. Points given to `click`,
 * `--frame` and printed frames are the hidden monitor's, from its top-left.
 * Build: ./build.sh (every Swift file in offscreen/, into bin/offscreen).
 */

import AppKit
import ApplicationServices
import Foundation

// -----------------------------------------------------------------------------
// Entry point
// -----------------------------------------------------------------------------

setvbuf(stdout, nil, _IOLBF, 0)
let argv = Array(CommandLine.arguments.dropFirst())
let command = argv.first ?? ""
let rest = Array(argv.dropFirst())

switch command {
case "up": up(rest)
case "down": down()
case "status": status()
case "launch": launch(rest)
case "adopt": adopt(rest)
case "shot": shot(rest)
case "record": record(rest)
case "tree", "press", "setvalue", "menu": accessibility(command, rest)
case "click", "type": event(command, rest)
case "selftest": selftest()
case "notice": noticePreview(rest)
case "_daemon": daemon(rest)
case "_record": recorder(rest)
case "_watch": watchdog(rest)
default:
    print("""
    usage: offscreen up [--size 1440x900] [--scale 2] [--wallpaper <png>] [--idle <minutes>]
           offscreen down | status | selftest
           offscreen launch <app or bundle path> [--profile <dir>] [--open <file>] [--frame x,y,w,h] [-- args…]
           offscreen adopt <pid|app>
           offscreen shot [--out file.png] [--window <app>]
           offscreen record start [--out file.mov] [--fps 60] | record stop
           offscreen tree <app> | press <app> <name[>name…]> | setvalue <app> <field> <text> | menu <app> "File>Open…"
           offscreen click <x> <y> --app <app> [--hands-off] [--wait <s>]
           offscreen type <text> --app <app> [--hands-off] [--wait <s>]
    """)
    exit(2)
}

// -----------------------------------------------------------------------------
// Helpers
// -----------------------------------------------------------------------------

/**
 * Makes the hidden monitor: refuses while another session holds the lock,
 * cleans up after a run whose daemon died, takes the lock, starts the daemon
 * and waits for it to report the monitor ready.
 */
func up(_ args: [String]) -> Never {
    if FileManager.default.fileExists(atPath: Store.lockDir.path) || Store.read() != nil {
        if Store.lockIsLive() {
            let h = Store.holder() ?? [:]
            fatal("offscreen is in use by \(h["ownerName"] ?? "?") (pid \(h["owner"] ?? "?"), daemon \(h["pid"] ?? "?"), \(h["cwd"] ?? "?"), since \(h["since"] ?? "?")). One session at a time: wait for its `offscreen down`, or see `offscreen status`")
        }
        print("a run whose daemon is gone left this behind; cleaning up first:")
        for line in cleanUpAfterDaemon(Store.read()) { print("  \(line)") }
    }
    if FileManager.default.fileExists(atPath: "/tmp/director.lock") {
        fatal("another hidden-monitor tool holds /tmp/director.lock (\(((try? String(contentsOfFile: "/tmp/director.lock/why", encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines))): one hidden monitor at a time")
    }
    let size = (option(args, "size") ?? "1440x900").split(separator: "x").compactMap { UInt32($0) }
    guard size.count == 2, size[0] >= 640, size[1] >= 480, size[0] <= 3840, size[1] <= 2400 else { fatal("--size is WIDTHxHEIGHT in points, 640x480 to 3840x2400") }
    let scale = UInt32(option(args, "scale") ?? "2") ?? 0
    guard scale == 1 || scale == 2 else { fatal("--scale is 1 or 2") }
    let wallpaper = option(args, "wallpaper").map { URL(fileURLWithPath: $0, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).path }
    if let wallpaper, NSImage(contentsOfFile: wallpaper) == nil { fatal("--wallpaper \(wallpaper) is not an image") }
    let owner = option(args, "owner").flatMap { pid_t($0) }.map { ($0, parent(of: $0)?.name ?? "?") } ?? findOwner()
    let asked = option(args, "idle").flatMap { Double($0) }
    let idle = Unused.limit(asked)
    if let asked, asked != idle { print("--idle \(option(args, "idle") ?? ""): a run nobody uses ends after \(Unused.minutes(Unused.most)) at most, so the notice never stays up; using \(Unused.minutes(idle))") }
    let me = ["pid": getpid(), "start": startTime(getpid()) ?? 0, "owner": owner.0, "ownerName": owner.1, "cwd": FileManager.default.currentDirectoryPath, "since": ISO8601DateFormatter().string(from: Date())] as [String: Any]
    guard Store.takeLock(me) else { fatal("another session took the lock a moment ago; see `offscreen status`") }
    try? FileManager.default.createDirectory(at: Store.requests, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: Store.daemonLog.path, contents: nil)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    p.arguments = ["_daemon", String(size[0]), String(size[1]), String(scale), wallpaper ?? "-", String(owner.0), owner.1, String(idle), FileManager.default.currentDirectoryPath]
    p.standardInput = FileHandle.nullDevice
    let log = try? FileHandle(forWritingTo: Store.daemonLog)
    p.standardOutput = log
    p.standardError = log
    do { try p.run() } catch {
        Store.releaseLock()
        fatal("could not start the daemon: \(error.localizedDescription)")
    }
    let deadline = Date().addingTimeInterval(25)
    while Date() < deadline {
        if let s = Store.read(), s.daemon == p.processIdentifier {
            let f = rect(s.frame)
            print("hidden monitor up: display \(s.display), \(Int(f.width))x\(Int(f.height)) pt at \(Int(f.minX)), \(Int(f.minY)) (global), scale \(s.scale)")
            print(s.sharedEdge > 0 ? "macOS would not put it at a corner: it shares \(Int(s.sharedEdge)) pt of edge with your display, so the fence puts your pointer back if it slides over" : "it meets your displays at one corner only: your pointer cannot slide onto it")
            print("notice: input-free · owner: \(s.ownerName) pid \(s.owner) · ends after \(Unused.minutes(s.idleMinutes)) unused · state: \(Store.stateFile.path)")
            exit(0)
        }
        if !p.isRunning { break }
        Thread.sleep(forTimeInterval: 0.2)
    }
    print((try? String(contentsOf: Store.daemonLog, encoding: .utf8)) ?? "")
    if p.isRunning { kill(p.processIdentifier, SIGTERM) } else { Store.releaseLock() }
    fatal("the hidden monitor did not come up (log above, also in \(Store.daemonLog.path))")
}

/** Ends the run: the daemon does it while it lives; when it is gone, this does what is left. Safe to run twice. */
func down() -> Never {
    let state = Store.read()
    let holder = Store.holder()
    let daemon = state.map { ($0.daemon, $0.daemonStart) } ?? holder.flatMap { h in (h["pid"] as? NSNumber).map { ($0.int32Value, h["start"] as? Double ?? 0) } }
    guard state != nil || FileManager.default.fileExists(atPath: Store.lockDir.path) else {
        print("nothing is up")
        exit(0)
    }
    if let state { refuseOtherSession(state) }
    if let (pid, start) = daemon, alive(pid, start) {
        kill(pid, SIGTERM)
        for _ in 0..<900 where alive(pid, start) { Thread.sleep(forTimeInterval: 0.1) }
        if alive(pid, start) {
            print("the daemon did not end within 90 s; killing it and cleaning up after it")
            kill(pid, SIGKILL)
            Thread.sleep(forTimeInterval: 1)
        }
    }
    if Store.read() != nil || FileManager.default.fileExists(atPath: Store.lockDir.path) {
        print("the daemon was gone; cleaning up after it:")
        for line in cleanUpAfterDaemon(Store.read() ?? state) { print("  \(line)") }
    } else if let data = try? Data(contentsOf: Store.last), let last = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        for line in last["done"] as? [String] ?? [] { print("  \(line)") }
        print("down: \(last["why"] ?? "")\((last["fenced"] as? Int ?? 0) > 0 ? "; your pointer was fenced off it \(last["fenced"]!) times" : "")")
    }
    print("hidden monitor and notice gone; state cleared")
    exit(0)
}

func status() -> Never {
    guard let s = Store.read() else {
        print(FileManager.default.fileExists(atPath: Store.lockDir.path) ? "no state, but a lock (\(Store.lockIsLive() ? "live: a run is starting" : "stale: the next `up` or `down` cleans it"))" : "nothing is up")
        exit(0)
    }
    let live = alive(s.daemon, s.daemonStart)
    let f = rect(s.frame)
    print("daemon pid \(s.daemon) \(live ? "running" : "GONE (run `offscreen down`)") since \(s.since)")
    print("owner \(s.ownerName) pid \(s.owner) \(alive(s.owner, s.ownerStart) ? "running" : "gone") · cwd \(s.cwd)")
    print("monitor display \(s.display) \(Int(f.width))x\(Int(f.height)) pt at \(Int(f.minX)), \(Int(f.minY)) · shared edge \(Int(s.sharedEdge)) pt · notice \(s.notice)")
    print("last used \(Int(Date().timeIntervalSince1970 - s.lastUsed)) s ago · ends after \(Unused.minutes(s.idleMinutes)) unused")
    for p in s.launched {
        let frames = alive(p.pid, p.start) ? AX.windows(of: AX.app(p.pid)).compactMap(AX.frame).map { text($0.offsetBy(dx: -f.minX, dy: -f.minY)) } : []
        print("launched \(p.name) pid \(p.pid) \(alive(p.pid, p.start) ? "running" : "gone")\(p.profile.map { " · profile \($0)" } ?? "")\(frames.isEmpty ? "" : " · windows " + frames.joined(separator: ", "))")
    }
    for a in s.adopted { print("adopted \(a.name) pid \(a.pid) \(alive(a.pid, a.start) ? "running" : "gone") · goes back to \(text(rect(a.home)))") }
    if let r = s.recorder { print("recording \(s.recordFile ?? "?") pid \(r.pid) \(alive(r.pid, r.start) ? "running" : "gone")") }
    exit(0)
}

/**
 * Opens an app on the hidden monitor without activating it.
 *
 * 1. A new instance, launched hidden (`open -g -j -n`), so its window exists
 *    before it is shown and it never takes the front. Cocoa apps are told
 *    not to restore their last windows; a Chromium or Electron app with
 *    `--profile` gets `--user-data-dir` there.
 * 2. Recorded in state at once, so the daemon's keeper watches it.
 * 3. Its windows placed while it is hidden, then shown, then held at the
 *    frame until they stay there 0.6 s (20 s at most: an app that will not
 *    stay is quit). Any moment a window of it showed on the person's screen
 *    is counted and said.
 * 4. The person's front app checked before and after.
 */
func launch(_ args: [String]) -> Never {
    let s = requireRun()
    let (mine, extra) = split(args)
    guard let name = mine.first(where: { !$0.hasPrefix("--") && !isValue($0, in: mine) }), let url = appURL(name) else { fatal("no app found for \(mine.first ?? "nothing"); give its name, bundle id or .app path") }
    let monitor = rect(s.frame)
    var arguments = extra
    let chromium = isChromium(url)
    let profile = option(mine, "profile").map { ($0 as NSString).standardizingPath }
    if let profile {
        if let why = profileRefusal(profile) { fatal(why) }
        try? FileManager.default.createDirectory(atPath: profile, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if chromium { arguments.insert("--user-data-dir=\(profile)", at: 0) } else { print("note: \(url.lastPathComponent) is not a Chromium or Electron app, so offscreen passes no profile flag; give the app's own after --. Processes under \(profile) still end at `down`") }
    }
    // Cocoa apps reopen their last windows otherwise (the person's own documents).
    if !chromium { arguments += ["-ApplePersistenceIgnoreState", "YES"] }
    let frame = option(mine, "frame").map { $0.split(separator: ",").compactMap { Double($0) } }
    if let frame, frame.count != 4 { fatal("--frame is x,y,w,h in the hidden monitor's points") }
    let files = values(mine, "open").map { URL(fileURLWithPath: $0, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)) }
    let front = NSWorkspace.shared.frontmostApplication
    let config = NSWorkspace.OpenConfiguration()
    config.activates = false
    config.hides = true
    config.createsNewApplicationInstance = true
    config.addsToRecentItems = false
    config.promptsUserIfNeeded = false
    config.arguments = arguments
    let wait = DispatchSemaphore(value: 0)
    var opened: NSRunningApplication?
    var failure: Error?
    let done: (NSRunningApplication?, Error?) -> Void = { app, error in
        opened = app
        failure = error
        wait.signal()
    }
    if files.isEmpty { NSWorkspace.shared.openApplication(at: url, configuration: config, completionHandler: done) } else { NSWorkspace.shared.open(files, withApplicationAt: url, configuration: config, completionHandler: done) }
    wait.wait()
    guard let app = opened, let start = startTime(app.processIdentifier) else { fatal("could not open \(url.path): \(failure?.localizedDescription ?? "no process")") }
    let proc = Proc(pid: app.processIdentifier, start: start, name: app.localizedName ?? url.deletingPathExtension().lastPathComponent, path: url.path, profile: profile)
    Store.update { $0.launched.append(proc) }
    // 3. Placed while hidden, shown, then held.
    var seen = 0.0
    let want = { (size: CGSize) -> CGRect in
        frame.map { CGRect(x: monitor.minX + $0[0], y: monitor.minY + $0[1], width: $0[2], height: $0[3]) } ?? AX.centred(size, on: monitor)
    }
    let element = AX.app(proc.pid)
    var target: CGRect?
    let hiddenUntil = uptime() + 8
    while uptime() < hiddenUntil, target == nil {
        seen += shownOutside(proc.pid, monitor) ? 0.05 : 0
        if let main = AX.mainWindow(of: element), let f = AX.frame(main), f.width > 0 {
            target = want(f.size)
            place(element, main: main, at: target!, on: monitor)
        } else {
            Thread.sleep(forTimeInterval: 0.05)
        }
    }
    let placedHidden = target != nil
    app.unhide()
    // Not placed while hidden: the window shows wherever the app puts it (the person's screen), so it is moved the moment it can be read.
    let shownBy = uptime() + 5
    while target == nil, uptime() < shownBy {
        if let main = AX.mainWindow(of: element), let f = AX.frame(main), f.width > 0 {
            target = want(f.size)
            place(element, main: main, at: target!, on: monitor)
        } else {
            seen += shownOutside(proc.pid, monitor) ? 0.01 : 0
            Thread.sleep(forTimeInterval: 0.01)
        }
    }
    var steady = 0
    let settleBy = uptime() + 20
    while steady < 6, uptime() < settleBy {
        Thread.sleep(forTimeInterval: 0.1)
        seen += shownOutside(proc.pid, monitor) ? 0.1 : 0
        guard let main = AX.mainWindow(of: element), let f = AX.frame(main), f.width > 0 else { continue }
        if target == nil { target = want(f.size) }
        let others = AX.windows(of: element).compactMap(AX.frame).filter { $0.width > 0 && !AX.on(monitor, $0) }
        if AX.near(f, target!), others.isEmpty {
            steady += 1
        } else {
            steady = 0
            place(element, main: main, at: target!, on: monitor)
        }
    }
    let after = NSWorkspace.shared.frontmostApplication
    var frontNote = "your front app: \(front?.localizedName ?? "?") before and \(after?.localizedName ?? "?") after"
    if after?.processIdentifier == proc.pid, let front {
        front.activate(options: [])
        frontNote += ", so \(front.localizedName ?? "it") was given the front back"
    }
    print(frontNote)
    guard steady >= 6, let target else {
        print("its window would not stay on the hidden monitor: \(endProcess(proc))")
        Store.update { $0.launched.removeAll { $0.pid == proc.pid } }
        exit(1)
    }
    print("launched \(proc.name) pid \(proc.pid) · window at \(text(target.offsetBy(dx: -monitor.minX, dy: -monitor.minY))) on the hidden monitor\(placedHidden ? " (placed while hidden)" : "")")
    print(seen > 0 ? "WARNING: a window of it showed on your screen for about \(Int(seen * 1000)) ms before it was moved" : "nothing of it showed on your screen")
    Store.touch()
    exit(0)
}

/**
 * Moves an app that is already running onto the hidden monitor, remembering
 * where its main window was. For a window the session opened itself outside
 * offscreen; never the person's own (it shows their account and their work,
 * and what is typed into it runs there).
 */
func adopt(_ args: [String]) -> Never {
    let s = requireRun()
    guard let what = args.first else { fatal("usage: offscreen adopt <pid|app>") }
    let monitor = rect(s.frame)
    let tracked = Set(s.launched.map(\.pid) + s.adopted.map(\.pid) + [s.daemon])
    let matches = NSWorkspace.shared.runningApplications.filter { app in
        !tracked.contains(app.processIdentifier) && (pid_t(what) == app.processIdentifier || app.localizedName?.lowercased() == what.lowercased())
    }
    guard matches.count == 1, let app = matches.first, let start = startTime(app.processIdentifier) else {
        fatal(matches.isEmpty ? "no running app \(what) that this run does not already have" : "\(matches.count) apps match \(what) (pids \(matches.map { String($0.processIdentifier) }.joined(separator: ", "))): give the pid")
    }
    if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier { fatal("\(app.localizedName ?? what) is the app in front, the one the person is using: not adopted") }
    let element = AX.app(app.processIdentifier)
    guard let window = AX.mainWindow(of: element), let home = AX.frame(window) else { fatal("\(app.localizedName ?? what) has no window to adopt") }
    let minimized = (AX.value(window, kAXMinimizedAttribute) as Bool?) ?? false
    let adopted = Adopted(pid: app.processIdentifier, start: start, name: app.localizedName ?? what, title: AX.string(window, kAXTitleAttribute) ?? "",
                          home: [home.minX, home.minY, home.width, home.height].map(Double.init), wasHidden: app.isHidden, wasMinimized: minimized)
    Store.update { $0.adopted.append(adopted) }
    if minimized { AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse) }
    let target = AX.centred(home.size, on: monitor)
    AX.set(window, target)
    if app.isHidden { app.unhide() }
    Thread.sleep(forTimeInterval: 0.5)
    let now = AX.frame(window) ?? .null
    print("adopted \(adopted.name) pid \(adopted.pid): its window is at \(text(now.offsetBy(dx: -monitor.minX, dy: -monitor.minY))) on the hidden monitor\(AX.on(monitor, now) ? "" : " (NOT on it: the app moved it back)"); `down` puts it back at \(text(home))")
    Store.touch()
    exit(AX.on(monitor, now) ? 0 : 1)
}

/** A picture of the hidden monitor alone, with every window that is not the run's left out; or of one app's window. */
func shot(_ args: [String]) -> Never {
    let s = requireRun()
    let file = URL(fileURLWithPath: option(args, "out") ?? "offscreen-\(stamp()).png", relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
    var window: CGWindowID?
    if let app = option(args, "window") {
        let pid = resolve(app, in: s)
        guard let w = largestWindow(of: pid, on: rect(s.frame)) else { fatal("\(app) has no window on the hidden monitor") }
        window = w
    }
    guard screenshot(of: s.display, to: file, only: ours(s), window: window) else { fatal("no picture of display \(s.display) (is Screen Recording allowed for this app?)") }
    let size = NSImage(contentsOf: file).flatMap { $0.representations.first }.map { "\($0.pixelsWide)x\($0.pixelsHigh) px" } ?? "?"
    print("shot: \(file.path) (\(size))")
    Store.touch()
    exit(0)
}

/** `record start` starts the recorder process (`_record`) and waits for frame 0; `record stop` ends it and reports how it kept time. */
func record(_ args: [String]) -> Never {
    switch args.first {
    case "start":
        let s = requireRun()
        if let r = s.recorder, alive(r.pid, r.start) { fatal("already recording \(s.recordFile ?? "") (pid \(r.pid)): `offscreen record stop` first") }
        let file = URL(fileURLWithPath: option(args, "out") ?? "offscreen-\(stamp()).mov", relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).path
        let fps = Int(option(args, "fps") ?? "60") ?? 60
        guard (1...120).contains(fps) else { fatal("--fps is 1 to 120") }
        // The person's own main display too, only when asked: it shows their windows (SKILL.md: their go, every time).
        let main = args.contains("--with-main") ? URL(fileURLWithPath: option(args, "main-out") ?? (file as NSString).deletingPathExtension + "-main.mov", relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).path : nil
        if option(args, "main-out") != nil, main == nil { fatal("--main-out goes with --with-main") }
        try? FileManager.default.removeItem(at: Store.recordReport)
        FileManager.default.createFile(atPath: Store.recordLog.path, contents: nil)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        p.arguments = ["_record", file, String(fps)] + (main.map { [$0] } ?? [])
        p.standardInput = FileHandle.nullDevice
        let log = try? FileHandle(forWritingTo: Store.recordLog)
        p.standardOutput = log
        p.standardError = log
        do { try p.run() } catch { fatal("could not start the recorder: \(error.localizedDescription)") }
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, p.isRunning, !((try? String(contentsOf: Store.recordLog, encoding: .utf8)) ?? "").contains("frame 0") { Thread.sleep(forTimeInterval: 0.1) }
        guard p.isRunning, let start = startTime(p.processIdentifier) else { fatal("the recorder stopped: \((try? String(contentsOf: Store.recordLog, encoding: .utf8)) ?? "")") }
        Store.update {
            $0.recorder = Proc(pid: p.processIdentifier, start: start, name: "recorder", path: CommandLine.arguments[0], profile: nil)
            $0.recordFile = file
            $0.lastUsed = Date().timeIntervalSince1970
        }
        print("recording the hidden monitor at \(fps) fps to \(file)\(main.map { ", and your main display to \($0)" } ?? "") (pid \(p.processIdentifier)); `offscreen record stop` ends it")
        exit(0)
    case "stop":
        guard let s = Store.read(), let r = s.recorder else { fatal("no recording is running") }
        if alive(r.pid, r.start) {
            kill(r.pid, SIGINT)
            for _ in 0..<200 where alive(r.pid, r.start) { Thread.sleep(forTimeInterval: 0.1) }
        }
        Store.update {
            $0.recorder = nil
            $0.recordFile = nil
            $0.lastUsed = Date().timeIntervalSince1970
        }
        guard let data = try? Data(contentsOf: Store.recordReport), let report = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            fatal("the recorder left no report: \((try? String(contentsOf: Store.recordLog, encoding: .utf8)) ?? "")")
        }
        func line(_ r: [String: Any]) -> String {
            "\(r["file"] ?? "?"): \(r["frames"] ?? 0) frames (\(r["seconds"] ?? 0) s at \(r["fps"] ?? 0) fps), \(r["dropped"] ?? 0) dropped, \(r["late"] ?? 0) late, worst gap \(r["worstGapMs"] ?? 0) ms, \(r["codec"] ?? "?")\((r["ok"] as? Bool) == true ? "" : ", NOT OK")"
        }
        print("recorded \(line(report))")
        var ok = (report["ok"] as? Bool) == true
        if let main = report["main"] as? [String: Any] {
            print("recorded \(line(main))")
            if let m = main["frame0"] as? Double, let h = report["frame0"] as? Double {
                print("frame 0: hidden monitor at uptime \(h) s, main display at \(m) s (\(String(format: "%+.4f", m - h)) s)")
            }
            ok = ok && (main["ok"] as? Bool) == true
        }
        exit(ok ? 0 : 1)
    default:
        fatal("usage: offscreen record start [--out file.mov] [--fps 60] [--with-main [--main-out file.mov]] | record stop")
    }
}

/** `tree`, `press`, `setvalue`, `menu`: Accessibility on a run's own app only, with the person's front app checked around it. */
func accessibility(_ command: String, _ args: [String]) -> Never {
    let s = requireRun()
    guard let app = args.first else { fatal("usage: offscreen \(command) <app> …") }
    let pid = resolve(app, in: s)
    let monitor = rect(s.frame)
    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
    var ok = true
    switch command {
    case "tree":
        for item in AX.named(in: pid) {
            let at = item.frame.map { "[\(round1($0.midX - monitor.minX)), \(round1($0.midY - monitor.minY))] \(Int($0.width))x\(Int($0.height))" } ?? "no frame"
            print("\(item.role) \"\(AX.plain(item.name).prefix(70))\" centre \(at)")
        }
    case "press":
        guard args.count == 2 else { fatal("usage: offscreen press <app> <name[>name…]>") }
        let result = AX.press(pid, path: args[1])
        result.said.forEach { print($0) }
        ok = result.ok
    case "setvalue":
        guard args.count == 3 else { fatal("usage: offscreen setvalue <app> <field> <text>") }
        let result = AX.setValue(pid, field: args[1], to: args[2])
        print(result.said)
        ok = result.ok
    default:
        guard args.count == 2 else { fatal("usage: offscreen menu <app> \"File>Open…\"") }
        let result = AX.menu(pid, path: args[1])
        print(result.said)
        ok = result.ok
    }
    checkFront(front, ours: pid)
    Store.touch()
    exit(ok ? 0 : 1)
}

/**
 * `click` and `type`: to the app's process first (no pointer, no keyboard),
 * checked by whether the app changed. When it did not, only `--hands-off`
 * goes on, through the daemon: the person said go in chat, and the daemon
 * waits for them to be away 60 s and stops on their first input.
 */
func event(_ command: String, _ args: [String]) -> Never {
    let s = requireRun()
    guard let app = option(args, "app") else { fatal("usage: offscreen \(command) … --app <app> [--hands-off]") }
    let pid = resolve(app, in: s)
    let monitor = rect(s.frame)
    let handsOff = args.contains("--hands-off")
    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
    var request: [String: Any] = ["pid": pid, "wait": Double(option(args, "wait") ?? "600") ?? 600]
    if command == "click" {
        guard args.count >= 2, let x = Double(args[0]), let y = Double(args[1]) else { fatal("usage: offscreen click <x> <y> --app <app>") }
        let p = CGPoint(x: monitor.minX + x, y: monitor.minY + y)
        guard Fence.inside(p, monitor) else { fatal("(\(x), \(y)) is not on the hidden monitor (\(Int(monitor.width))x\(Int(monitor.height)))") }
        guard let window = frontWindow(of: pid, at: p) else { fatal("no window of \(app) is in front at (\(x), \(y)) on the hidden monitor") }
        let landed = clickByPid(pid, at: p, window: window)
        checkFront(front, ours: pid)
        if let at = CGEvent(source: nil)?.location, Fence.inside(at, monitor) || hypot(at.x - p.x, at.y - p.y) < 2 { print("WARNING: the person's pointer is on the hidden monitor after the pid-targeted click") }
        if landed {
            print("clicked (\(x), \(y)) in \(app) by pid: the app changed")
            Store.touch()
            exit(0)
        }
        request["op"] = "click"
        request["x"] = p.x
        request["y"] = p.y
    } else {
        guard let text = args.first(where: { !$0.hasPrefix("--") && !isValue($0, in: args) }) else { fatal("usage: offscreen type <text> --app <app>") }
        let landed = typeByPid(pid, text)
        checkFront(front, ours: pid)
        if landed {
            print("typed \(text.count) characters into \(app) by pid: the app changed")
            Store.touch()
            exit(0)
        }
        request["op"] = "type"
        request["text"] = text
    }
    guard handsOff else {
        fatal("the pid-targeted \(command) shows no change in \(app), so it may need the real \(command == "click" ? "pointer" : "keyboard"). Try Accessibility first (`offscreen tree`, `press`, `setvalue`). Use --hands-off only after the person says go in chat")
    }
    print("asking the daemon for a hands-off \(command): it waits until you have left the Mac for 60 s, and your first input stops it")
    let id = UUID().uuidString
    let file = Store.requests.appendingPathComponent("\(id).req")
    let reply = Store.requests.appendingPathComponent("\(id).res")
    guard let data = try? JSONSerialization.data(withJSONObject: request) else { fatal("could not write the request") }
    try? data.write(to: Store.requests.appendingPathComponent("\(id).tmp"))
    try? FileManager.default.moveItem(at: Store.requests.appendingPathComponent("\(id).tmp"), to: file)
    let deadline = Date().addingTimeInterval((request["wait"] as? Double ?? 600) + 120)
    while Date() < deadline {
        if let data = try? Data(contentsOf: reply), let answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            try? FileManager.default.removeItem(at: reply)
            print(answer["said"] as? String ?? "")
            Store.touch()
            exit((answer["ok"] as? Bool) == true ? 0 : 1)
        }
        if !alive(s.daemon, s.daemonStart) { fatal("the daemon is gone") }
        Thread.sleep(forTimeInterval: 0.2)
    }
    try? FileManager.default.removeItem(at: file)
    fatal("no answer from the daemon")
}

/** `_daemon <w> <h> <scale> <wallpaper|-> <owner> <owner name> <idle minutes> <cwd>`, started by `up`. */
func daemon(_ args: [String]) -> Never {
    guard args.count == 8, let w = UInt32(args[0]), let h = UInt32(args[1]), let scale = UInt32(args[2]), let owner = pid_t(args[4]), let idle = Double(args[6]) else { fatal("_daemon is started by `offscreen up`") }
    Daemon(DaemonOptions(width: w, height: h, scale: scale, wallpaper: args[3] == "-" ? nil : args[3], owner: owner, ownerName: args[5], idleMinutes: idle, cwd: args[7])).run()
}

/**
 * `_record <file> <fps>`, started by `record start`: records the hidden
 * monitor with every window that is not the run's left out (the list is
 * read again twice a second, for apps launched mid-recording), until SIGINT
 * or SIGTERM; then writes the report and exits.
 */
func recorder(_ args: [String]) -> Never {
    setsid()
    guard (2...3).contains(args.count), let fps = Int(args[1]), let s = Store.read() else { fatal("_record is started by `offscreen record start`") }
    guard let capture = Capture(display: s.display, file: URL(fileURLWithPath: args[0]), cursor: false, only: ours(s), fps: fps) else { fatal("could not start recording display \(s.display) (is Screen Recording allowed?)") }
    // With --with-main, the person's main display in this same process, every window included (the notice is the point),
    // so both files' frame 0 are on one clock (uptime) and the report says how far apart they are.
    let mainFile = args.count == 3 ? args[2] : nil
    let main = mainFile.flatMap { Capture(display: CGMainDisplayID(), file: URL(fileURLWithPath: $0), cursor: true, fps: fps) }
    if mainFile != nil, main == nil {
        _ = capture.stop()
        fatal("could not start recording your main display (is Screen Recording allowed?)")
    }
    guard let zero = capture.waitForFirstFrame(timeout: 10) else { fatal("no picture came from display \(s.display) in 10 s") }
    let mainZero = main?.waitForFirstFrame(timeout: 10)
    if main != nil, mainZero == nil { fatal("no picture came from your main display in 10 s") }
    print("frame 0 written")
    let queue = DispatchQueue(label: "offscreen.record")
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
    timer.setEventHandler { if let now = Store.read() { capture.keepOut(only: ours(now)) } }
    timer.resume()
    var sources: [DispatchSourceSignal] = []
    for sig in [SIGINT, SIGTERM, SIGHUP] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
        source.setEventHandler {
            timer.cancel()
            // Both streams end together, the hidden monitor's first.
            let report = capture.stop()
            let mainReport = main?.stop()
            print("recording: \(report.summary)")
            var json = report.json.merging(["fps": report.fps, "file": args[0], "frame0": round4(zero)]) { a, _ in a }
            if let mainReport, let mainFile, let mainZero {
                print("main display: \(mainReport.summary)")
                json["main"] = mainReport.json.merging(["fps": mainReport.fps, "file": mainFile, "frame0": round4(mainZero)]) { a, _ in a }
            }
            if let data = try? JSONSerialization.data(withJSONObject: json) { try? data.write(to: Store.recordReport, options: .atomic) }
            exit(report.ok && mainReport?.ok != false ? 0 : 1)
        }
        source.resume()
        sources.append(source)
    }
    _ = sources
    dispatchMain()
}

/** Rounds to a tenth of a millisecond, for frame-0 times. */
func round4(_ x: Double) -> Double { (x * 10000).rounded() / 10000 }

/**
 * `_watch <daemon pid> <start>`, started by the daemon: checks five times a
 * second that the daemon lives. When it is gone and its state is still
 * there, it did not end cleanly (killed, crashed): the run's apps are ended
 * at once, adopted windows put back, the state and lock cleared.
 */
func watchdog(_ args: [String]) -> Never {
    setsid()
    guard args.count == 2, let pid = pid_t(args[0]), let start = Double(args[1]) else { fatal("_watch is started by the daemon") }
    while alive(pid, start) { Thread.sleep(forTimeInterval: 0.2) }
    guard let s = Store.read(), s.daemon == pid else { exit(0) }
    print("watchdog: the daemon (pid \(pid)) died without ending the run; cleaning up")
    for line in cleanUpAfterDaemon(s) { print("watchdog: \(line)") }
    exit(0)
}

/**
 * The run, checked before any command acts on it: its daemon alive, and the
 * hidden monitor still the display it made, active, not the main display,
 * where it was. Anything else stops the command, so no command can ever act
 * on the person's own screen (a macOS update that changes the private
 * display API shows up here first).
 */
func requireRun() -> State {
    guard let s = Store.read() else { fatal("nothing is up\(Store.lastEnd().map { " (the last run ended by itself, \($0))" } ?? ""): run `offscreen up` first") }
    guard alive(s.daemon, s.daemonStart) else { fatal("the daemon is gone (killed, or the session ended): run `offscreen down`, then `up`") }
    refuseOtherSession(s)
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    CGGetActiveDisplayList(16, &ids, &count)
    guard ids.prefix(Int(count)).contains(s.display), CGMainDisplayID() != s.display, CGDisplayBounds(s.display) == rect(s.frame) else {
        fatal("display \(s.display) is no longer the hidden monitor offscreen made (gone, moved, or the main display): stopping rather than touch your screen. Run `offscreen down`")
    }
    return s
}

/**
 * Stops here when the run belongs to another session that is still alive:
 * only the session that started a run may use or end it. Once that session
 * is gone, any session may clean up after it.
 */
func refuseOtherSession(_ s: State) {
    guard alive(s.owner, s.ownerStart) else { return }
    // Ours when the owner is this process or one of its ancestors (the agent CLI, or whatever `up --owner` named).
    var pid = getpid()
    while pid > 1 {
        if pid == s.owner { return }
        guard let up = parent(of: pid) else { break }
        pid = up.ppid
    }
    fatal("this run belongs to another session (\(s.ownerName) pid \(s.owner), \(s.cwd)): only it may use or end the run. Wait for its `offscreen down`")
}

/** The pid of a run's own app (launched or adopted) by pid, name or bundle path; never any other process. */
func resolve(_ what: String, in s: State) -> pid_t {
    let launched = s.launched.filter { alive($0.pid, $0.start) }.map { ($0.pid, $0.name, $0.path) }
    let adopted = s.adopted.filter { alive($0.pid, $0.start) }.map { ($0.pid, $0.name, "") }
    let all = launched + adopted
    let lower = what.lowercased()
    if let hit = all.first(where: { String($0.0) == what || $0.1.lowercased() == lower || $0.2 == what || ($0.2 as NSString).lastPathComponent.lowercased() == lower + ".app" }) { return hit.0 }
    fatal("\(what) is not an app this run launched or adopted (it has: \(all.map { "\($0.1) \($0.0)" }.joined(separator: ", ")))")
}

/** Every process whose windows belong in a picture: the run's apps and the daemon (its menu bar cover). */
func ours(_ s: State) -> Set<pid_t> {
    Set(s.launched.filter { alive($0.pid, $0.start) }.map(\.pid) + s.adopted.map(\.pid) + [s.daemon])
}

/** Says, and undoes, an app of the run taking the front from the person. */
func checkFront(_ before: pid_t?, ours pid: pid_t) {
    let after = NSWorkspace.shared.frontmostApplication
    guard after?.processIdentifier != before else { return }
    if after?.processIdentifier == pid, let before, let app = NSRunningApplication(processIdentifier: before) {
        app.activate(options: [])
        print("WARNING: the app took the front from \(app.localizedName ?? "your app"); it was given back")
    } else {
        print("note: the front app changed to \(after?.localizedName ?? "?") (not by this run's app)")
    }
}

/** Places the main window at `target` and moves every other window of the app that is off the monitor onto it. */
func place(_ app: AXUIElement, main: AXUIElement, at target: CGRect, on monitor: CGRect) {
    AX.set(main, target)
    for window in AX.windows(of: app) where !CFEqual(window, main) {
        if let f = AX.frame(window), f.width > 0, !AX.on(monitor, f) { AX.set(window, AX.centred(f.size, on: monitor)) }
    }
}

/** Whether any window of `pid` is on screen outside the hidden monitor right now (on the person's screen). */
func shownOutside(_ pid: pid_t, _ monitor: CGRect) -> Bool {
    let all = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
    return all.contains { w in
        guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid, let b = (w[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }), b.width > 1 else { return false }
        return !monitor.contains(b.insetBy(dx: 1, dy: 1))
    }
}

/** The biggest ordinary window of `pid` on the monitor, by window ID. */
func largestWindow(of pid: pid_t, on monitor: CGRect) -> CGWindowID? {
    let all = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
    return all.compactMap { w -> (CGWindowID, CGFloat)? in
        guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid, (w[kCGWindowLayer as String] as? Int) == 0,
              let b = (w[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }), monitor.intersects(b),
              let id = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { return nil }
        return (id, b.width * b.height)
    }.max { $0.1 < $1.1 }?.0
}

/** An app by .app path, bundle id or name (in /Applications, /System/Applications and their Utilities, ~/Applications). */
func appURL(_ what: String) -> URL? {
    let fm = FileManager.default
    if what.hasSuffix(".app"), fm.fileExists(atPath: what) { return URL(fileURLWithPath: what).standardizedFileURL }
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: what) { return url }
    let name = what.hasSuffix(".app") ? what : what + ".app"
    for dir in ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities", fm.homeDirectoryForCurrentUser.path + "/Applications"] {
        let path = dir + "/" + name
        if fm.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
    }
    return nil
}

/** Whether the app is Chromium underneath (Chrome, Electron apps), which takes --user-data-dir. */
func isChromium(_ app: URL) -> Bool {
    let frameworks = (try? FileManager.default.contentsOfDirectory(atPath: app.appendingPathComponent("Contents/Frameworks").path)) ?? []
    return frameworks.contains { $0.hasPrefix("Electron Framework") || $0.contains("Chromium Framework") || $0.contains("Chrome Framework") }
}

/** The value after `--name`, before any bare `--`. */
func option(_ args: [String], _ name: String) -> String? { values(args, name).last }

func values(_ args: [String], _ name: String) -> [String] {
    let mine = split(args).0
    return mine.indices.compactMap { i in mine[i] == "--\(name)" && i + 1 < mine.count ? mine[i + 1] : nil }
}

/** Whether `arg` is the value of some `--option` (so not a positional argument). */
func isValue(_ arg: String, in args: [String]) -> Bool {
    args.indices.contains { i in i > 0 && args[i] == arg && args[i - 1].hasPrefix("--") && !["--hands-off"].contains(args[i - 1]) }
}

/** offscreen's own arguments, and what follows a bare `--` (the app's). */
func split(_ args: [String]) -> ([String], [String]) {
    guard let i = args.firstIndex(of: "--") else { return (args, []) }
    return (Array(args[..<i]), Array(args[(i + 1)...]))
}

func stamp() -> String { ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-") }

func fatal(_ why: String) -> Never {
    print(why)
    exit(1)
}
