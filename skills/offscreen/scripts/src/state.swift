/**
 * What a run of offscreen owns, kept in ~/.offscreen so every command (and
 * the next session) can see it: the lock that lets one session at a time use
 * offscreen, state.json with the daemon, the hidden monitor and every process
 * and window the run started or moved, and the clean-up that ends exactly
 * those processes and puts exactly those windows back.
 *
 * A process is known by its pid and its start time together, so a pid that
 * macOS has since given to another program is never signalled. Nothing is
 * ever killed by name.
 */

import AppKit
import ApplicationServices
import Darwin
import Foundation

// -----------------------------------------------------------------------------
// Types
// -----------------------------------------------------------------------------

/** One process the run started: the app itself, or the recorder. */
struct Proc: Codable {
    let pid: pid_t
    /// Its start time (seconds since 1970), from the kernel: with the pid, what makes it this process.
    let start: Double
    let name: String
    let path: String
    /// A private profile folder: every process whose command line holds it is the run's (helpers, crashpad, workers).
    var profile: String?
}

/** A window of an app that was already running, moved onto the hidden monitor, and where it goes back. */
struct Adopted: Codable {
    let pid: pid_t
    let start: Double
    let name: String
    let title: String
    /// Its frame before the move, in global points.
    let home: [Double]
    let wasHidden: Bool
    let wasMinimized: Bool
}

struct State: Codable {
    var daemon: pid_t
    var daemonStart: Double
    /// The session's long-lived process (the agent CLI that ran `up`); when it is gone, the run cleans up.
    var owner: pid_t
    var ownerStart: Double
    var ownerName: String
    var cwd: String
    var since: String
    var display: CGDirectDisplayID
    /// The hidden monitor in global points, top-left origin: [x, y, w, h].
    var frame: [Double]
    var scale: Int
    /// How many points of edge the monitor shares with a real display (0 at a corner): the fence is on when it is more.
    var sharedEdge: Double
    var notice: String
    /// When a command last used the run (seconds since 1970), and how long it may sit unused (0: forever).
    var lastUsed: Double
    var idleMinutes: Double
    var launched: [Proc] = []
    var adopted: [Adopted] = []
    var recorder: Proc?
    var recordFile: String?
}

// -----------------------------------------------------------------------------
// Main export
// -----------------------------------------------------------------------------

enum Store {
    static let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".offscreen")
    static let stateFile = dir.appendingPathComponent("state.json")
    static let lockDir = dir.appendingPathComponent("lock")
    static let holderFile = lockDir.appendingPathComponent("holder.json")
    static let requests = dir.appendingPathComponent("requests")
    static let daemonLog = dir.appendingPathComponent("daemon.log")
    static let recordLog = dir.appendingPathComponent("record.log")
    static let recordReport = dir.appendingPathComponent("record-report.json")
    static let last = dir.appendingPathComponent("last.json")

    static func read() -> State? {
        guard let data = try? Data(contentsOf: stateFile) else { return nil }
        return try? JSONDecoder().decode(State.self, from: data)
    }

    /** Reads, changes and writes state.json under an exclusive file lock, so the daemon and a command never lose each other's change. */
    @discardableResult
    static func update(_ change: (inout State) -> Void) -> State? {
        exclusively {
            guard var state = read() else { return nil }
            change(&state)
            write(state)
            return state
        }
    }

    static func write(_ state: State) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(state) else { return }
        try? data.write(to: stateFile, options: .atomic)
    }

    static func clear() {
        exclusively { try? FileManager.default.removeItem(at: stateFile) }
    }

    static func exclusively<T>(_ work: () -> T) -> T {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(dir.appendingPathComponent("state.lock").path, O_CREAT | O_RDWR, 0o600)
        defer { if fd >= 0 { flock(fd, LOCK_UN); close(fd) } }
        if fd >= 0 { flock(fd, LOCK_EX) }
        return work()
    }

    /** Why the last run ended, if it ended by itself: for a command that finds nothing up. */
    static func lastEnd() -> String? {
        guard let data = try? Data(contentsOf: last), let run = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let why = run["why"] as? String, why.hasPrefix(Unused.prefix) else { return nil }
        return why
    }

    /** Marks the run as used now, so it is not ended as idle. */
    static func touch() {
        update { $0.lastUsed = Date().timeIntervalSince1970 }
    }

    // MARK: The one-session lock

    /** Who holds the lock: its pid and start time (the daemon once it runs), its session and since when. */
    static func holder() -> [String: Any]? {
        guard let data = try? Data(contentsOf: holderFile) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /** Takes the lock (mkdir is atomic). False when someone has it. */
    static func takeLock(_ fields: [String: Any]) -> Bool {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard mkdir(lockDir.path, 0o755) == 0 else { return false }
        writeHolder(fields)
        return true
    }

    static func writeHolder(_ fields: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: fields, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: holderFile) }
    }

    static func releaseLock() {
        try? FileManager.default.removeItem(at: lockDir)
    }

    /** Whether the lock's holder is a live process (the same one: its pid with the same start time). */
    static func lockIsLive() -> Bool {
        guard let h = holder(), let pid = (h["pid"] as? NSNumber)?.int32Value, let start = h["start"] as? Double else {
            // A lock with no holder file was being taken a moment ago, or its taker died at once: live for 10 s.
            let made = (try? FileManager.default.attributesOfItem(atPath: lockDir.path)[.creationDate] as? Date) ?? .distantPast
            return FileManager.default.fileExists(atPath: lockDir.path) && Date().timeIntervalSince(made) < 10
        }
        return alive(pid, start)
    }
}

/**
 * Ends what a run left behind when its daemon is gone (killed, crashed, or
 * the Mac slept through it): the hidden monitor and the notice went with the
 * daemon's process, so what is left is processes and windows. Each line of
 * the result says what was done. Leaves the pointer alone: macOS already put
 * it on a real display when the monitor vanished.
 */
func cleanUpAfterDaemon(_ state: State?) -> [String] {
    var done: [String] = []
    if let state {
        done += endProcesses(state)
        done += restoreAdopted(state)
    }
    // Only this dead run's state and lock: another session may have started a new run meanwhile.
    Store.exclusively {
        if let now = Store.read(), !alive(now.daemon, now.daemonStart) { try? FileManager.default.removeItem(at: Store.stateFile) }
    }
    if !Store.lockIsLive() { Store.releaseLock() }
    done.append("state cleared and lock released")
    return done
}

/**
 * Ends the recorder, then every app the run launched, then anything still
 * running under one of their private profiles. Only processes whose pid and
 * start time both match what was recorded.
 */
func endProcesses(_ state: State) -> [String] {
    var done: [String] = []
    if let recorder = state.recorder, alive(recorder.pid, recorder.start) {
        // SIGINT lets it finish the file.
        kill(recorder.pid, SIGINT)
        for _ in 0..<100 where alive(recorder.pid, recorder.start) { Thread.sleep(forTimeInterval: 0.1) }
        done.append(endProcess(recorder))
    }
    for proc in state.launched { done.append(endProcess(proc)) }
    for profile in Set(state.launched.compactMap(\.profile)) {
        for pid in pids(under: profile) where pid != getpid() {
            guard let start = startTime(pid) else { continue }
            done.append(endProcess(Proc(pid: pid, start: start, name: "process under \(profile)", path: "", profile: nil)))
        }
    }
    return done
}

/** Asks a process to quit, waits 5 s, forces it, then kills it; says what it took. Never touches a pid whose start time changed. */
func endProcess(_ proc: Proc) -> String {
    guard alive(proc.pid, proc.start) else { return "\(proc.name) (pid \(proc.pid)) had already quit" }
    let app = NSRunningApplication(processIdentifier: proc.pid)
    if let app { app.terminate() } else { kill(proc.pid, SIGTERM) }
    for _ in 0..<50 where alive(proc.pid, proc.start) { Thread.sleep(forTimeInterval: 0.1) }
    if !alive(proc.pid, proc.start) { return "quit \(proc.name) (pid \(proc.pid))" }
    // An app can refuse a quit and a forced quit (an editor with an agent still running): it is killed.
    app?.forceTerminate()
    for _ in 0..<20 where alive(proc.pid, proc.start) { Thread.sleep(forTimeInterval: 0.1) }
    if alive(proc.pid, proc.start) { kill(proc.pid, SIGKILL) }
    for _ in 0..<20 where alive(proc.pid, proc.start) { Thread.sleep(forTimeInterval: 0.1) }
    return alive(proc.pid, proc.start) ? "\(proc.name) (pid \(proc.pid)) is still running after SIGKILL: quit it by hand" : "killed \(proc.name) (pid \(proc.pid)) after it refused to quit"
}

/**
 * Puts each adopted window back where it was and as it was. Run after the
 * hidden monitor is gone: macOS has moved the window to a real display by
 * then, and a frame set while the monitor was still there left the window
 * gone.
 */
func restoreAdopted(_ state: State) -> [String] {
    state.adopted.compactMap { a in
        guard alive(a.pid, a.start), a.home.count == 4 else { return "\(a.name) (pid \(a.pid)) is gone; nothing to put back" }
        let app = AXUIElementCreateApplication(a.pid)
        AXUIElementSetMessagingTimeout(app, 1)
        let windows = AX.windows(of: app)
        guard let window = windows.first(where: { AX.string($0, kAXTitleAttribute) == a.title }) ?? AX.mainWindow(of: app) else {
            return "\(a.name) has no window to put back (it was at \(a.home))"
        }
        let home = CGRect(x: a.home[0], y: a.home[1], width: a.home[2], height: a.home[3])
        AX.set(window, home)
        if a.wasMinimized { AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue) }
        if a.wasHidden { NSRunningApplication(processIdentifier: a.pid)?.hide() }
        return "\(a.name)'s window is back at \(AX.frame(window).map(text) ?? "?") (it was at \(text(home)))"
    }
}

// -----------------------------------------------------------------------------
// Helpers
// -----------------------------------------------------------------------------

/** The kernel's start time of a process (seconds since 1970), nil when there is no such process. */
func startTime(_ pid: pid_t) -> Double? {
    guard pid > 0 else { return nil }
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.stride, info.kp_proc.p_pid == pid else { return nil }
    let t = info.kp_proc.p_un.__p_starttime
    return Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000
}

/** Whether `pid` is still the process that started at `start`. */
func alive(_ pid: pid_t, _ start: Double) -> Bool {
    guard let now = startTime(pid) else { return false }
    return abs(now - start) < 0.01
}

/** A process's parent and its short name (the kernel's 16-character p_comm). */
func parent(of pid: pid_t) -> (ppid: pid_t, name: String)? {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.stride else { return nil }
    let name = withUnsafeBytes(of: info.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    return (info.kp_eproc.e_ppid, name)
}

/**
 * The session's long-lived process: the nearest ancestor that is an agent
 * CLI (claude, codex), else the parent of the shell that ran this command.
 * The shell itself exits after every command, so it cannot be the owner.
 */
func findOwner() -> (pid: pid_t, name: String) {
    var pid = getppid()
    var chain: [(pid_t, String)] = []
    while pid > 1, let p = parent(of: pid) {
        chain.append((pid, p.name))
        if ["claude", "codex"].contains(p.name.lowercased()) { return (pid, p.name) }
        pid = p.ppid
    }
    return chain.count > 1 ? chain[1] : chain.first ?? (getppid(), "?")
}

/**
 * Why a folder may not be a private profile, or nil when it may. A run kills
 * every process whose command line holds its profile's path, so the path must
 * be one only the run's own processes use: never the home folder, never a
 * real app's own profile under ~/Library.
 */
func profileRefusal(_ path: String) -> String? {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    guard path.hasPrefix("/") else { return "give the profile as an absolute path" }
    let clean = (path as NSString).standardizingPath
    let allowed = [home + "/.offscreen/profiles/", "/tmp/", "/private/tmp/", "/private/var/folders/"]
    // Strictly inside one of them: the root itself is shared.
    guard allowed.contains(where: { clean.hasPrefix($0) && clean.count > $0.count }) else {
        return "a private profile lives under ~/.offscreen/profiles/ or /tmp/ (offscreen kills every process whose command line holds it, so it must be the run's alone)"
    }
    return nil
}

/** Every process whose command line contains `folder` (pgrep -f, the path matched literally). */
func pids(under folder: String) -> [pid_t] {
    let escaped = NSRegularExpression.escapedPattern(for: folder)
    let p = Process()
    let pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    p.arguments = ["-f", escaped]
    p.standardOutput = pipe
    try? p.run()
    let out = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: out, as: UTF8.self).split(separator: "\n").compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
}

func text(_ r: CGRect) -> String { "(\(Int(r.minX)), \(Int(r.minY))) \(Int(r.width))x\(Int(r.height))" }

func rect(_ a: [Double]) -> CGRect { a.count == 4 ? CGRect(x: a[0], y: a[1], width: a[2], height: a[3]) : .null }

/**
 * When a run nobody is using ends by itself. A session that stays open after
 * its test would otherwise leave the notice on the person's screen, so there
 * is always a limit: `--idle` can move it, never past `most`, never off.
 */
enum Unused {
    static let usual = 5.0
    static let most = 15.0
    /** A recording counts as use for this long; past it, it was forgotten. */
    static let recording = 30.0
    static let prefix = "unused"

    /** The limit a run gets for what `--idle` asked (nil: not given, or not a number). */
    static func limit(_ asked: Double?) -> Double {
        guard let asked, asked.isFinite else { return usual }
        return asked > 0 ? min(asked, most) : most
    }

    /** Why the run ends now, or nil while it is in use. Times are seconds since 1970. */
    static func reason(now: Double, lastUsed: Double, limit: Double, recordingSince: Double?) -> String? {
        if let since = recordingSince {
            return now - since > recording * 60 ? "\(prefix): still recording after \(minutes(recording))" : nil
        }
        return now - lastUsed > limit * 60 ? "\(prefix) for \(minutes(limit))" : nil
    }

    static func minutes(_ m: Double) -> String { String(format: "%g min", m) }
}
