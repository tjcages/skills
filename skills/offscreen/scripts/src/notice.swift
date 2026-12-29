/**
 * The notice (class `Cue`): a black quarter-pill at macOS's own HUD scale
 * that grows out of the bottom-left corner of the person's main screen, as
 * a notch grows out of the top, and blends into the bezel. It shows the app
 * running off screen (its icon, what is being done to it) and a live
 * thumbnail of the hidden monitor, and the gate ties real input to it.
 *
 * The notice is up for the whole life of the hidden monitor: the daemon
 * shows it before the display exists and takes it away after the display is
 * gone and everything is back. Input-free while nothing is sent and the
 * person keeps working; hands off only while a `--hands-off` click or type
 * is waiting for, or using, the real pointer and keyboard.
 *
 * `InputGate` makes the notice a promise: `CGEvent.send` (input.swift), the
 * one place a real pointer or key event leaves the process, asks it first,
 * and it says no unless the window server lists the notice on the main
 * display in its hands-off state. `Takeback` is the other half: while it
 * says hands off, the person's own key, click, scroll or pointer move stops
 * the action at once.
 *
 *   offscreen selftest                    proves the gate, the takeback and the monitor's corner from numbers; sends no input
 *   offscreen notice --preview <folder>   every look drawn off screen on a light and a dark desktop, cropped to the corner at 2x
 */

import AppKit
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import QuartzCore

// -----------------------------------------------------------------------------
// Types
// -----------------------------------------------------------------------------

/** What the notice tells the person about their own hands. */
enum CueState: Equatable {
    /// Real pointer and key events are being sent, or are about to be.
    case handsOff
    /// Nothing is sent. The person keeps working.
    case inputFree
}

/**
 * Everything the notice says: its state, what is being done (line 1), how
 * it touches the person (line 2), the app's icon (its bundle path) with how
 * many more apps run off screen, and when a recording began (line 2 then
 * counts up).
 */
struct CueContent: Equatable {
    let state: CueState
    let title: String
    let subtitle: String
    var app: String? = nil
    var more = 0
    var recordingSince: Date? = nil

    /// Line 2 as drawn now: a recording's time counts up.
    var line2: String {
        guard let since = recordingSince else { return subtitle }
        let s = max(0, Int(Date().timeIntervalSince(since)))
        return "Recording · \(s / 60):\(String(format: "%02d", s % 60))"
    }
}

// -----------------------------------------------------------------------------
// Main export
// -----------------------------------------------------------------------------

/** The notice's window: made first and closed last by every run, told what to show with `say`. */
final class Cue {
    private let window: Pane
    private let root = CALayer()
    /// The black quarter-pill (a nine-slice image, so its width can animate), and the content on it: the
    /// app's icon, the two lines and the live thumbnail, each its own layer so they can come in one after another.
    private let pill = CALayer()
    /// Holds the content and clips it to the shape's reach while the shape grows or shrinks (same spring, same corner).
    private let stage = CALayer()
    private let icon = CALayer()
    private let text = CALayer()
    private let thumb = CALayer()
    private var parts: [CALayer] { [icon, text, thumb] }
    private let scale: CGFloat
    private var said: CueContent?
    /// What the content layer shows now (line 2 with its time), so a tick that changes nothing draws nothing.
    private var drawn: String?
    private var shown: (state: CueState, since: TimeInterval)?
    private var timer: Timer?
    private var screens: NSObjectProtocol?

    private var still: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// Made on the main thread, before the hidden monitor: AppKit then knows only the person's
    /// screens, so the window cannot be parked on the new one. Nothing shows until `say`.
    init() {
        scale = NSScreen.screens.first?.backingScaleFactor ?? 2
        window = Pane(contentRect: NSRect(x: 0, y: 0, width: CueArt.windowWidth, height: CueArt.height), styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        // No shadow: on the bezel side there is nothing for one to fall on.
        window.hasShadow = false
        window.animationBehavior = .none
        // Above the Dock and the menu bar, so it is never covered where it sits.
        window.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        window.ignoresMouseEvents = true
        // On every Space, beside a full-screen window, still while Spaces slide, never in Cmd-Tab or Mission Control.
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let view = NSView(frame: window.contentLayoutRect)
        view.layer = root
        view.wantsLayer = true
        view.layerUsesCoreImageFilters = true
        view.autoresizingMask = [.width, .height]
        // All grow from the bottom-left, the screen's corner.
        for layer in [pill, stage, icon, text, thumb] {
            layer.contentsScale = scale
            layer.anchorPoint = .zero
        }
        root.addSublayer(pill)
        root.addSublayer(stage)
        stage.masksToBounds = true
        for layer in parts { stage.addSublayer(layer) }
        thumb.cornerRadius = CueArt.thumbRadius
        thumb.masksToBounds = true
        thumb.borderWidth = 0.5
        thumb.borderColor = CGColor(gray: 1, alpha: 0.12)
        thumb.backgroundColor = CGColor(gray: 0.93, alpha: 1)
        thumb.contentsGravity = .resizeAspectFill
        window.contentView = view
        // Four times a second keeps the gate's view of the window fresh and a recording's time current.
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        // A display that comes or goes makes AppKit lay windows out again: the notice goes straight back to its corner.
        screens = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in self?.tick() }
    }

    /**
     * Shows what the notice says. Safe from any thread, and done when it
     * returns: the window is in front and the gate has been told what it
     * shows.
     */
    func say(_ c: CueContent) {
        onMain {
            let first = self.said == nil
            self.said = c
            self.draw(changing: !first)
            if first { self.appear() }
            self.publish()
        }
    }

    /** The newest picture of the hidden monitor for the thumbnail (about twice a second). Safe from any thread; never waits. */
    func thumbnail(_ image: CGImage) {
        DispatchQueue.main.async {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.thumb.contents = image
            CATransaction.commit()
        }
    }

    /**
     * Waits on the main thread, with its run loop turning, until the notice
     * is confirmed on the person's screen (see `publish`). False if it is not
     * within `seconds`, with what was missing printed: nothing may start then.
     */
    func waitUntilOnScreen(_ seconds: Double = 2) -> Bool {
        // AppKit's own events are taken, not only the run loop turned: a window learns that it is
        // visible (its occlusion state) from one, and `NSApp.run()` has not started yet.
        func turn(_ seconds: Double) {
            let until = Date().addingTimeInterval(seconds)
            while let event = NSApp.nextEvent(matching: .any, until: until, inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
        }
        let until = Date().addingTimeInterval(seconds)
        // At least the 0.2 s it takes to come in, so it is there before anything else happens.
        turn(0.25)
        while true {
            publish()
            if shown != nil { return true }
            if Date() >= until { break }
            turn(0.05)
        }
        print("the notice is not on your screen: \(missing().joined(separator: ", "))")
        return false
    }

    /**
     * Takes the notice away: the gate shuts at once, then the reverse of the
     * way in (the content fades and blurs out over 0.12 s, then the shape
     * shrinks back into the corner over 0.2 s), and the window is gone when
     * this returns. Safe from any thread.
     */
    func close() {
        let seconds: Double = onMain {
            guard self.said != nil else { return 0 }
            self.said = nil
            self.drawn = nil
            self.publish()
            return self.leave()
        }
        if seconds > 0 {
            if Thread.isMainThread { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) } else { Thread.sleep(forTimeInterval: seconds) }
        }
        onMain {
            self.window.orderOut(nil)
            for layer in [self.pill, self.stage] + self.parts {
                layer.removeAllAnimations()
                layer.filters = nil
            }
            NoticeLog.mark("notice left the screen")
        }
    }

    // -------------------------------------------------------------------------
    // Helpers
    // -------------------------------------------------------------------------

    private static func curve(_ c: (Double, Double, Double, Double)) -> CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: Float(c.0), Float(c.1), Float(c.2), Float(c.3))
    }

    /// Every quarter second and on a screen change: the corner, a recording's time, and what the gate may believe.
    private func tick() {
        guard said != nil else { return }
        draw(changing: true)
        place()
        publish()
    }

    /** Keeps the window flush in the bottom-left corner of the main screen (AppKit's first), touching both edges. */
    private func place() {
        let screen = NSScreen.screens.first?.frame ?? .zero
        let frame = NSRect(x: screen.minX, y: screen.minY, width: CueArt.windowWidth, height: CueArt.height)
        if window.frame != frame { window.setFrame(frame, display: true) }
    }

    /**
     * Draws what `said` says, if that changed. A change resizes the shape to
     * its new width on the shape's spring (the thumbnail rides its right
     * edge) and cross-fades the content with a 2 pt blur. Never a re-grow.
     */
    private func draw(changing: Bool) {
        guard let said else { return }
        let key = "\(said.state) \(said.title) \(said.line2) \(said.app ?? "") \(said.more)"
        guard key != drawn, let iconImage = CueArt.icon(said, scale: scale), let textImage = CueArt.text(said, scale: scale) else { return }
        drawn = key
        let width = CueArt.width(of: said)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if pill.name != "\(CueArt.outer)", let body = CueArt.pill(width: CueArt.sliceWidth, outer: CueArt.outer, scale: scale) {
            pill.contents = body
            pill.name = "\(CueArt.outer)"
            // Only a middle column stretches: both rounded corners and the inner edges' line keep their shape.
            pill.contentsCenter = CGRect(x: 0.5, y: 0, width: 0.5 / CueArt.sliceWidth, height: 1)
        }
        let wasWidth = pill.bounds.width
        let wasThumb = thumb.position
        pill.frame = CGRect(x: 0, y: 0, width: width, height: CueArt.height)
        stage.frame = pill.frame
        icon.frame = CueArt.iconFrame
        text.frame = CueArt.textFrame(width: width)
        thumb.frame = CueArt.thumbFrame(width: width)
        let moving = changing && !still
        if moving, abs(wasWidth - width) > 0.5 {
            let grow = Cue.spring("bounds.size.width", from: wasWidth, to: width)
            let ride = Cue.spring("position", from: NSValue(point: wasThumb), to: NSValue(point: thumb.position))
            pill.add(grow, forKey: "width")
            stage.add(Cue.spring("bounds.size.width", from: wasWidth, to: width), forKey: "width")
            thumb.add(ride, forKey: "ride")
        }
        // Only a change of what it says cross-fades; a recording's clock ticking over does not.
        let words = said.title + said.subtitle + (said.app ?? "")
        if moving, text.name != words {
            for layer in [icon, text] {
                let fade = CATransition()
                fade.type = .fade
                fade.duration = CueArt.Motion.contentIn
                fade.timingFunction = Cue.curve(CueArt.Motion.smooth)
                layer.add(fade, forKey: "contents")
                if let blur = CIFilter(name: "CIGaussianBlur", parameters: [kCIInputRadiusKey: 0]) {
                    blur.name = "blur"
                    layer.filters = [blur]
                    let soften = CAKeyframeAnimation(keyPath: "filters.blur.inputRadius")
                    soften.values = [0, 2, 0]
                    soften.duration = CueArt.Motion.contentIn
                    layer.add(soften, forKey: "soften")
                }
            }
        }
        text.name = words
        icon.contents = iconImage
        text.contents = textImage
        CATransaction.commit()
        place()
    }

    /**
     * Brings the notice in, in two layers: the shape grows from the corner,
     * then the content fades and blurs in.
     *
     * 1. The shape grows out of the screen's corner on a spring (response
     *    0.32 s, damping 0.82): width and height together, so its inner
     *    corner grows with it. It never fades; it is solid from its first
     *    frame, the bezel extending. Its outer corner stays the display's
     *    (the display's own rounded corner covers anything smaller).
     * 2. The icon, the text and the thumbnail follow 0.08 s after it starts,
     *    0.03 s apart: opacity 0 to 1, a 3 pt blur clearing, a scale of 0.96
     *    to 1 from each one's bottom-left, over 0.22 s.
     *
     * With Reduce Motion the shape is simply there and the content fades in over 0.15 s.
     */
    private func appear() {
        window.orderFrontRegardless()
        let now = CACurrentMediaTime()
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in self?.parts.forEach { $0.filters = nil } }
        if still {
            for layer in parts { layer.add(Cue.basic("opacity", from: 0, to: 1, CueArt.Motion.stillFade, CueArt.Motion.smooth), forKey: "in") }
        } else {
            pill.add(Cue.spring("transform.scale", from: CueArt.Motion.seed, to: 1), forKey: "grow")
            let full = stage.bounds.size
            stage.add(Cue.spring("bounds.size", from: NSValue(size: NSSize(width: full.width * CueArt.Motion.seed, height: full.height * CueArt.Motion.seed)), to: NSValue(size: full)), forKey: "grow")
            for (n, layer) in parts.enumerated() {
                let begin = now + CueArt.Motion.contentDelay + Double(n) * CueArt.Motion.stagger
                for animation in Cue.content(in: true, begin: begin, duration: CueArt.Motion.contentIn, on: layer) { layer.add(animation, forKey: animation.keyPath) }
            }
        }
        CATransaction.commit()
    }

    /** The way out; returns how long it takes. */
    private func leave() -> Double {
        let now = CACurrentMediaTime()
        CATransaction.begin()
        if still {
            for layer in parts { layer.add(Cue.basic("opacity", from: 1, to: 0, CueArt.Motion.stillFade, CueArt.Motion.smooth, hold: true), forKey: "out") }
            CATransaction.commit()
            return CueArt.Motion.stillFade + 0.02
        }
        for layer in parts {
            for animation in Cue.content(in: false, begin: now, duration: CueArt.Motion.contentOut, on: layer) { layer.add(animation, forKey: animation.keyPath) }
        }
        let shrink = Cue.basic("transform.scale", from: 1, to: CueArt.Motion.seed, CueArt.Motion.shrink, CueArt.Motion.inOut, hold: true)
        shrink.beginTime = now + CueArt.Motion.contentOut
        shrink.fillMode = .both
        pill.add(shrink, forKey: "shrink")
        let full = stage.bounds.size
        let close = Cue.basic("bounds.size", from: NSValue(size: full), to: NSValue(size: NSSize(width: full.width * CueArt.Motion.seed, height: full.height * CueArt.Motion.seed)), CueArt.Motion.shrink, CueArt.Motion.inOut, hold: true)
        close.beginTime = shrink.beginTime
        close.fillMode = .both
        stage.add(close, forKey: "shrink")
        CATransaction.commit()
        return CueArt.Motion.contentOut + CueArt.Motion.shrink + 0.02
    }

    /** The shape's spring (CueArt.Motion), as Core Animation's mass-spring-damper. */
    private static func spring(_ key: String, from: Any, to: Any) -> CASpringAnimation {
        let a = CASpringAnimation(keyPath: key)
        a.fromValue = from
        a.toValue = to
        a.mass = 1
        a.stiffness = CueArt.Motion.stiffness
        a.damping = CueArt.Motion.damping
        a.duration = a.settlingDuration
        return a
    }

    private static func basic(_ key: String, from: Any, to: Any, _ duration: Double, _ c: (Double, Double, Double, Double), hold: Bool = false) -> CABasicAnimation {
        let a = CABasicAnimation(keyPath: key)
        a.fromValue = from
        a.toValue = to
        a.duration = duration
        a.timingFunction = curve(c)
        if hold {
            a.fillMode = .forwards
            a.isRemovedOnCompletion = false
        }
        return a
    }

    /** One content layer's way in (or out): opacity, blur and scale together, from `begin`, held before it starts (in) or after it ends (out). */
    private static func content(in entering: Bool, begin: CFTimeInterval, duration: Double, on layer: CALayer) -> [CABasicAnimation] {
        if let blur = CIFilter(name: "CIGaussianBlur", parameters: [kCIInputRadiusKey: 0]) {
            blur.name = "blur"
            layer.filters = [blur]
        }
        let ends: [(String, Any, Any)] = [("opacity", 0, 1), ("filters.blur.inputRadius", CueArt.Motion.blur, 0), ("transform.scale", CueArt.Motion.contentScale, 1)]
        return ends.map { key, hidden, shown in
            let a = basic(key, from: entering ? hidden : shown, to: entering ? shown : hidden, duration, CueArt.Motion.smooth, hold: !entering)
            a.beginTime = begin
            a.fillMode = entering ? .backwards : .both
            return a
        }
    }

    /**
     * Tells the gate what the person can see: the window ordered in, at
     * full opacity, on the Space that is showing, not covered or asleep,
     * and (asked of the window server, not of AppKit's own idea of the
     * window) listed on screen on the main display.
     */
    private func publish() {
        let now = uptime()
        guard let said, isListedOnMainDisplay() else {
            shown = nil
            return InputGate.publish(nil)
        }
        if shown == nil { NoticeLog.mark("notice on screen") }
        if shown?.state != said.state {
            shown = (said.state, now)
            NoticeLog.mark(said.state == .handsOff ? "notice shows hands off" : "notice shows input-free")
        }
        InputGate.publish(InputGate.Shown(state: said.state, since: shown?.since ?? now, checked: now))
    }

    private func isListedOnMainDisplay() -> Bool { missing().isEmpty }

    /** Each thing that keeps the notice from counting as visible right now; empty when the person can see it. */
    private func missing() -> [String] {
        var out: [String] = []
        if !window.isVisible { out.append("its window is not ordered in") }
        if window.alphaValue != 1 || root.opacity != 1 { out.append("it is not at full opacity") }
        if !window.isOnActiveSpace { out.append("it is not on the Space that is showing") }
        if !window.occlusionState.contains(.visible) { out.append("it is covered, or the screen is asleep or locked") }
        let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(window.windowNumber)) as? [[String: Any]])?.first
        if info?[kCGWindowIsOnscreen as String] as? Bool != true { out.append("the window server does not list it on screen") }
        let bounds = (info?[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } ?? .null
        if !CGDisplayBounds(CGMainDisplayID()).insetBy(dx: -1, dy: -1).contains(bounds) { out.append("it is not on the main display") }
        return out
    }
}

/** Runs `work` on the main thread and waits for it, from any thread. */
@discardableResult
private func onMain<T>(_ work: () -> T) -> T {
    Thread.isMainThread ? work() : DispatchQueue.main.sync(execute: work)
}

/**
 * The one decision behind every real pointer and key event: it may go only
 * while the hands-off notice is on the person's screen. `Cue` publishes what
 * the window server shows four times a second; `CGEvent.send` asks `pass`.
 */
enum InputGate {
    /** What the notice was last confirmed to show: its state, since when, and when that was checked. */
    struct Shown {
        let state: CueState
        let since: TimeInterval
        let checked: TimeInterval
    }

    /// The notice takes 0.28 s to come into focus; input waits until the person can read it.
    static let settle = 0.3
    /// A main thread that has not looked at the window for this long cannot vouch for it (nor hear Esc Esc).
    static let stale = 2.0

    private static let lock = NSLock()
    private static var shown: Shown?
    private static var firstRefusal: String?
    private static var passed = false

    /** Why a pointer or key event may not be posted at `now`; nil when it may. No state: the selftest proves the rule on this. */
    static func refusal(for shown: Shown?, at now: TimeInterval) -> String? {
        guard let shown, now - shown.checked <= stale else { return "no notice on screen: no input sent" }
        guard shown.state == .handsOff else { return "the notice on screen does not say hands off: no input sent" }
        guard now - shown.since >= settle else { return "the hands-off notice has only just appeared: no input sent" }
        return nil
    }

    /** Why the pointer may not be put back where a display change took it from; nil when it may. Any notice on screen allows it. */
    static func restoreRefusal(for shown: Shown?, at now: TimeInterval) -> String? {
        guard let shown, now - shown.checked <= stale else { return "no notice on screen" }
        return nil
    }

    static func publish(_ now: Shown?) {
        lock.lock()
        shown = now
        lock.unlock()
    }

    /** Whether an event may be posted now. The first refusal is printed and kept: it stops the action. */
    static func pass() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let why = refusal(for: shown, at: uptime()) {
            if firstRefusal == nil {
                firstRefusal = why
                print(why)
            }
            return false
        }
        passed = true
        return true
    }

    /// Why the gate first refused an event in this run, if it has.
    static var refused: String? {
        lock.lock()
        defer { lock.unlock() }
        return firstRefusal
    }

    /// Whether the notice on screen says hands off right now (fading in or not): the person's own input then stops the action.
    static var saysHandsOff: Bool {
        lock.lock()
        defer { lock.unlock() }
        return shown.map { $0.state == .handsOff && uptime() - $0.checked <= stale } ?? false
    }

    /// Whether any event has gone out in this run (a stop lets go only of what an action could have held).
    static var sentAny: Bool {
        lock.lock()
        defer { lock.unlock() }
        return passed
    }

    /** Waits up to `seconds` for the hands-off notice to be up and readable; false if it is not by then. */
    static func waitUntilOpen(_ seconds: Double = 1.5) -> Bool {
        let until = uptime() + seconds
        while true {
            lock.lock()
            let open = refusal(for: shown, at: uptime()) == nil
            lock.unlock()
            if open || uptime() >= until { return open }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    /**
     * Puts the pointer back at `p` after macOS moved it for a display that
     * came or went. This is the only pointer move an input-free mode ever
     * makes, it posts no event, and it happens only with a notice on screen.
     */
    static func restorePointer(to p: CGPoint) -> Bool {
        lock.lock()
        let why = restoreRefusal(for: shown, at: uptime())
        lock.unlock()
        if let why {
            print("pointer not put back: \(why)")
            return false
        }
        CGWarpMouseCursorPosition(p)
        // A warp holds the real mouse still for a quarter of a second unless the two are joined again.
        CGAssociateMouseAndMouseCursorPosition(1)
        return true
    }
}

/**
 * Tells the person's own input from offscreen's, for the event tap that
 * watches a hands-off action (`Daemon.watch`). Offscreen's events carry its tag
 * and this process's id; anything else is the person's. While the notice
 * says hands off, a key down, a mouse button down, a scroll or more than
 * 12 pt of pointer movement from the person takes the Mac back: the action
 * stops, everything is put back, and the notice says so.
 */
struct Takeback {
    static let reason = "you took the Mac back"
    /// Pointer movement up to this many points is a bumped desk, not a hand.
    static let slack: CGFloat = 12
    /// How far the person has moved the pointer in one go, and when its last move was (a pause of half a second starts over).
    private var strayed: CGFloat = 0
    private var lastMove: TimeInterval = 0

    /** Whether offscreen posted this event: it carries offscreen's tag, or this process's id (every event made here does, from the moment it is made). */
    static func isOurs(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == marker || event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid())
    }

    /** What the person did, when this event is theirs and enough to take the Mac back; nil otherwise. */
    mutating func persons(_ event: CGEvent, at now: TimeInterval) -> String? {
        guard !Takeback.isOurs(event) else { return nil }
        switch event.type {
        case .keyDown:
            // Esc keeps its own rule (twice within 0.6 s): something on this Mac sends a stray Esc now and then.
            return event.getIntegerValueField(.keyboardEventKeycode) == 53 ? nil : "pressed a key"
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            return "pressed a mouse button"
        case .scrollWheel:
            // A flick's momentum goes on after the fingers lift: only a scroll with a hand on it counts.
            return event.getIntegerValueField(.scrollWheelEventMomentumPhase) == 0 ? "scrolled" : nil
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if now - lastMove > 0.5 { strayed = 0 }
            lastMove = now
            strayed += hypot(CGFloat(event.getIntegerValueField(.mouseEventDeltaX)), CGFloat(event.getIntegerValueField(.mouseEventDeltaY)))
            return strayed > Takeback.slack ? "moved the pointer" : nil
        default:
            return nil
        }
    }
}

/**
 * Where the real pointer is at one moment, to compare after a display comes
 * or goes. macOS may move the pointer then; the person's own hand shows as
 * hardware mouse events, so a move with none in between was macOS's.
 */
struct PointerMark {
    let at = CGEvent(source: nil)?.location ?? .zero
    let when = uptime()

    /** After the change `what` names: says in the output whether macOS moved the pointer, puts it back if it did, and returns the record. */
    func after(_ what: String) -> [String: Any] {
        let now = CGEvent(source: nil)?.location ?? at
        let moved = hypot(now.x - at.x, now.y - at.y) > 0.5
        let sinceHand = [CGEventType.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
            .map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? 0
        let byMacOS = moved && sinceHand > uptime() - when
        let restored = byMacOS && InputGate.restorePointer(to: at)
        func text(_ p: CGPoint) -> String { "(\(round1(p.x)), \(round1(p.y)))" }
        if !moved {
            print("pointer: at \(text(at)) before and after \(what); macOS did not move it")
        } else if byMacOS {
            print("pointer: macOS moved it from \(text(at)) to \(text(now)) when \(what); \(restored ? "put back at \(text(at))" : "not put back")")
        } else {
            print("pointer: at \(text(at)) before and \(text(now)) after \(what); your own hand moved it, macOS did not")
        }
        return ["before": [round1(at.x), round1(at.y)], "after": [round1(now.x), round1(now.y)], "movedByMacOS": byMacOS, "putBack": restored]
    }
}

/**
 * The order of what the person could see in a run, on the wall clock: each
 * mark is printed as it happens and kept, with the pointer records and the
 * fake monitor's place, for the run's JSON (`json`).
 */
enum NoticeLog {
    private static let lock = NSLock()
    private static var marks: [[String: Any]] = []
    private static var notes: [String: Any] = [:]
    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static func mark(_ what: String) {
        lock.lock()
        let at = clock.string(from: Date())
        marks.append(["at": at, "uptime": round3(uptime()), "what": what])
        lock.unlock()
        print("[\(at)] \(what)")
    }

    static func note(_ key: String, _ value: Any) {
        lock.lock()
        notes[key] = value
        lock.unlock()
    }

    static var json: [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        var out = notes
        out["sequence"] = marks
        return out
    }
}

/**
 * The notice's drawing, in points with the origin bottom-left. The window
 * and `offscreen notice --preview` both show these images, so what is
 * reviewed is what goes on screen.
 */
enum CueArt {
    /**
     * The notice's motion, shared by the window (Core Animation) and the
     * preview renderer (`Motion.at`), so the frames reviewed are the ones shown.
     */
    enum Motion {
        /// The shape's spring: response 0.32 s, damping ratio 0.82, as mass 1, stiffness (2π/response)², damping 2ζ·√stiffness.
        static let response = 0.32
        static let ratio = 0.82
        static var stiffness: CGFloat { CGFloat(pow(2 * .pi / response, 2)) }
        static var damping: CGFloat { CGFloat(2 * ratio * 2 * .pi / response) }
        /// The shape starts here, not at 0 (a zero scale has no inverse).
        static let seed = 0.001
        static let contentDelay = 0.08
        static let stagger = 0.03
        static let contentIn = 0.22
        static let contentOut = 0.12
        static let shrink = 0.2
        static let stillFade = 0.15
        static let blur = 3.0
        static let contentScale = 0.96
        static let smooth = (0.22, 1.0, 0.36, 1.0)
        static let inOut = (0.66, 0.0, 0.34, 1.0)

        /** The spring's progress at `t` seconds (0 to 1, passing 1 slightly before it settles). */
        static func spring(_ t: Double) -> Double {
            guard t > 0 else { return 0 }
            let w0 = 2 * .pi / response, wd = w0 * (1 - ratio * ratio).squareRoot()
            return 1 - exp(-ratio * w0 * t) * (cos(wd * t) + ratio * w0 / wd * sin(wd * t))
        }

        /** A CSS cubic-bezier's value at progress `x` (0 to 1), solved by bisection. */
        static func bezier(_ c: (Double, Double, Double, Double), _ x: Double) -> Double {
            let x = min(max(x, 0), 1)
            func at(_ u: Double, _ p1: Double, _ p2: Double) -> Double { 3 * (1 - u) * (1 - u) * u * p1 + 3 * (1 - u) * u * u * p2 + u * u * u }
            var lo = 0.0, hi = 1.0
            for _ in 0..<40 {
                let mid = (lo + hi) / 2
                if at(mid, c.0, c.2) < x { lo = mid } else { hi = mid }
            }
            return at((lo + hi) / 2, c.1, c.3)
        }

        /**
         * The notice at `t` seconds into its way in (or out): the shape's
         * scale, and each content layer's opacity, blur and scale (icon,
         * text, thumbnail).
         */
        static func at(_ t: Double, entering: Bool) -> (shape: Double, parts: [(opacity: Double, blur: Double, scale: Double)]) {
            if entering {
                let parts = (0..<3).map { n -> (Double, Double, Double) in
                    let e = bezier(smooth, (t - contentDelay - Double(n) * stagger) / contentIn)
                    return (e, blur * (1 - e), contentScale + (1 - contentScale) * e)
                }
                return (max(seed, spring(t)), parts)
            }
            let e = bezier(smooth, t / contentOut)
            let shape = 1 - (1 - seed) * bezier(inOut, (t - contentOut) / shrink)
            return (shape, Array(repeating: (1 - e, blur * e, 1 - (1 - contentScale) * e), count: 3))
        }
    }

    /// The content (28 pt: the thumbnail, and the two lines) with 14 pt above and below.
    static let height: CGFloat = 56
    static let minWidth: CGFloat = 260
    static let maxWidth: CGFloat = 340
    /// The window is a little wider than the widest pill; the rest of it is clear.
    static let windowWidth: CGFloat = 350
    /// The inner (top-right) corner's radius.
    static let innerRadius: CGFloat = 14
    /// The pill image's own width: the nine-slice stretches its middle point.
    static let sliceWidth: CGFloat = 64
    /// 16:10, as the hidden monitor is.
    static let thumbSize = CGSize(width: 45, height: 28)
    static let thumbRadius: CGFloat = 5

    /// The one inset: from the inner edges to the content, and from where the outer corner's curve ends.
    static let inset: CGFloat = 14
    /// The outer corner's radius on the main display (`outerRadius`); the preview sets the built-in one.
    static var outer: CGFloat = outerRadius(builtIn: CGDisplayIsBuiltin(CGMainDisplayID()) != 0)
    private static var left: CGFloat { outer + inset }
    private static let right: CGFloat = inset
    private static let icon: CGFloat = 24
    /// Icon to text, and text to thumbnail.
    private static let gap: CGFloat = 10
    private static let thumbGap: CGFloat = 14
    /// Line 2's baseline and line 1's, 15 pt above it: the block's middle (line 2's baseline to line 1's cap height) is the pill's.
    private static let baseline2: CGFloat = 16
    private static let baseline1: CGFloat = 31
    private static let title = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
    private static let subtitle = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    private static let red = NSColor(srgbRed: 1, green: 0x3B / 255.0, blue: 0x30 / 255.0, alpha: 1)

    /**
     * The display's own corner radius, so the pill's outer corner is the
     * screen's. macOS gives no public value: about 10 pt on a MacBook's
     * built-in display; external displays have square corners, so 6 pt.
     */
    static func outerRadius(builtIn: Bool) -> CGFloat { builtIn ? 10 : 6 }

    static func width(of c: CueContent) -> CGFloat {
        let text = max((c.title as NSString).size(withAttributes: [.font: title]).width, (c.recordingSince == nil ? 0 : 10) + (c.line2 as NSString).size(withAttributes: [.font: subtitle]).width)
        return min(maxWidth, max(minWidth, (left + icon + gap + text + thumbGap + thumbSize.width + right).rounded(.up)))
    }

    /// The icon's layer: its 24 pt column, with room right and below for the "+1" badge.
    static var iconFrame: CGRect { CGRect(x: left, y: 0, width: icon + 8, height: height) }

    /** The two lines' layer, from right of the icon to the gap before the thumbnail. */
    static func textFrame(width: CGFloat) -> CGRect {
        let x = left + icon + gap
        return CGRect(x: x, y: 0, width: max(0, width - x - thumbGap - thumbSize.width - right), height: height)
    }

    /** Where the thumbnail sits in a pill `width` wide: at its right, centred on its height. */
    static func thumbFrame(width: CGFloat) -> CGRect {
        CGRect(x: width - right - thumbSize.width, y: (height - thumbSize.height) / 2, width: thumbSize.width, height: thumbSize.height)
    }

    /**
     * The black quarter-pill: square where it meets the screen's left and
     * bottom edges, its outer (bottom-left) corner the display's, its inner
     * (top-right) corner 14 pt. Near black at the screen edges and a little
     * lighter and clearer toward the inside, so it melts into the bezel, with
     * a 0.5 pt line of white at 8% along the inner edges only.
     */
    static func pill(width: CGFloat, outer: CGFloat, scale: CGFloat) -> CGImage? {
        let h = height, r = innerRadius
        guard let context = canvas(CGSize(width: width, height: h), scale: scale) else { return nil }
        let shape = CGMutablePath()
        shape.move(to: CGPoint(x: outer, y: 0))
        shape.addLine(to: CGPoint(x: width, y: 0))
        shape.addLine(to: CGPoint(x: width, y: h - r))
        shape.addArc(tangent1End: CGPoint(x: width, y: h), tangent2End: CGPoint(x: width - r, y: h), radius: r)
        shape.addLine(to: CGPoint(x: 0, y: h))
        shape.addLine(to: CGPoint(x: 0, y: outer))
        if outer > 0 { shape.addArc(tangent1End: .zero, tangent2End: CGPoint(x: outer, y: 0), radius: outer) } else { shape.addLine(to: .zero) }
        shape.closeSubpath()
        context.saveGState()
        context.addPath(shape)
        context.clip()
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        // Bottom edge to top: the bezel's black into a near-black that lets a little of the desktop through.
        if let up = CGGradient(colorsSpace: space, colors: [CGColor(gray: 0, alpha: 1), CGColor(srgbRed: 0.075, green: 0.075, blue: 0.08, alpha: 0.9)] as CFArray, locations: [0, 1]) {
            context.drawLinearGradient(up, start: .zero, end: CGPoint(x: 0, y: h), options: [])
        }
        // And the left edge back to the bezel's black over its first 14 pt.
        if let side = CGGradient(colorsSpace: space, colors: [CGColor(gray: 0, alpha: 1), CGColor(gray: 0, alpha: 0)] as CFArray, locations: [0, 1]) {
            context.drawLinearGradient(side, start: .zero, end: CGPoint(x: 14, y: 0), options: [])
        }
        context.restoreGState()
        // The inner edges' hairline: the top, the inner corner and the right side. None on the bezel side.
        let line = CGMutablePath()
        line.move(to: CGPoint(x: 0, y: h - 0.25))
        line.addLine(to: CGPoint(x: width - r, y: h - 0.25))
        line.addArc(tangent1End: CGPoint(x: width - 0.25, y: h - 0.25), tangent2End: CGPoint(x: width - 0.25, y: h - r), radius: r - 0.25)
        line.addLine(to: CGPoint(x: width - 0.25, y: 0))
        context.addPath(line)
        context.setStrokeColor(CGColor(gray: 1, alpha: 0.08))
        context.setLineWidth(0.5)
        context.strokePath()
        return context.makeImage()
    }

    /** The app's icon at 24 pt (a dashed screen when no app runs yet), with a "+1" badge when more apps run off screen. Drawn in `iconFrame`. */
    static func icon(_ c: CueContent, scale: CGFloat) -> CGImage? {
        let frame = iconFrame
        guard let context = canvas(frame.size, scale: scale) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let box = CGRect(x: 0, y: (height - icon) / 2, width: icon, height: icon)
        let picture = c.app.map { NSWorkspace.shared.icon(forFile: $0) } ?? NSImage(systemSymbolName: "rectangle.dashed", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 17, weight: .regular).applying(.init(paletteColors: [.white.withAlphaComponent(0.7)])))
        if let picture {
            let size = c.app == nil ? picture.size : box.size
            picture.draw(in: CGRect(x: box.midX - size.width / 2, y: box.midY - size.height / 2, width: size.width, height: size.height))
        }
        if c.more > 0 {
            let badge = "+\(c.more)" as NSString
            let font = NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .semibold)
            let size = badge.size(withAttributes: [.font: font])
            let pill = CGRect(x: box.maxX - size.width / 2 - 3, y: box.minY - 2, width: size.width + 6, height: 12)
            NSColor(white: 0.22, alpha: 1).setFill()
            NSBezierPath(roundedRect: pill, xRadius: 6, yRadius: 6).fill()
            badge.draw(at: CGPoint(x: pill.minX + 3, y: pill.minY + (12 - size.height) / 2), withAttributes: [.font: font, .foregroundColor: NSColor.white])
        }
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    /**
     * The two lines, placed by their baselines: what is being done in 13 pt
     * semibold (white at 90%, full white when it says hands off), how it
     * touches the person in 11 pt at 60% white, with a 6 pt red dot and the
     * time while recording. Drawn in `textFrame`.
     */
    static func text(_ c: CueContent, scale: CGFloat) -> CGImage? {
        let room = textFrame(width: width(of: c)).width
        guard room > 0, let context = canvas(CGSize(width: room, height: height), scale: scale) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let cut = NSMutableParagraphStyle()
        cut.lineBreakMode = .byTruncatingTail
        // A line box's bottom is its baseline plus the font's (negative) descender.
        func line(_ words: String, _ font: NSFont, _ colour: NSColor, x: CGFloat, baseline: CGFloat) {
            (words as NSString).draw(in: CGRect(x: x, y: baseline + font.descender, width: room - x, height: (font.ascender - font.descender).rounded(.up)), withAttributes: [.font: font, .foregroundColor: colour, .paragraphStyle: cut])
        }
        line(c.title, title, NSColor.white.withAlphaComponent(c.state == .handsOff ? 1 : 0.9), x: 0, baseline: baseline1)
        var x2: CGFloat = 0
        if c.recordingSince != nil {
            red.setFill()
            NSBezierPath(ovalIn: CGRect(x: 0, y: baseline2 + 0.5, width: 6, height: 6)).fill()
            x2 = 10
        }
        line(c.line2, subtitle, NSColor.white.withAlphaComponent(0.6), x: x2, baseline: baseline2)
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    /** A transparent canvas of `size` points at `scale` pixels a point. */
    static func canvas(_ size: CGSize, scale: CGFloat) -> CGContext? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: Int((size.width * scale).rounded(.up)), height: Int((size.height * scale).rounded(.up)), bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        return context
    }
}

/**
 * `offscreen notice --preview <folder> [--thumb <png>]`: the notice drawn
 * off screen at 2x, in the corner of a display as it sits in its bezel
 * (black outside, the screen's corner rounded), on a light and a dark
 * desktop. No window is made. Writes:
 *
 * - notice-<look>-<desktop>.png: every look, the bottom-left 600 x 300 pt;
 *   sheet.png: all of them.
 * - motion/: the way in and the way out at 60 fps, cropped to the corner,
 *   as frame strips (every frame) and 8-frame contact sheets, and the frames
 *   of a 3 s loop (in, hold, out) with the ffmpeg line that makes its mp4.
 *
 * The thumbnail is `--thumb` (a shot of the hidden monitor), else a drawn
 * stand-in. Never returns.
 */
func noticePreview(_ args: [String]) -> Never {
    guard args.count >= 2, args[0] == "--preview" else {
        print("usage: offscreen notice --preview <folder> [--thumb <png>]")
        exit(2)
    }
    let folder = URL(fileURLWithPath: args[1])
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    CueArt.outer = CueArt.outerRadius(builtIn: true)
    let textEdit = "/System/Applications/TextEdit.app"
    let started = Date().addingTimeInterval(-12)
    let looks: [(String, CueContent)] = [
        ("setting-up", CueContent(state: .inputFree, title: "Hidden monitor up", subtitle: "Offscreen · your screen is untouched")),
        ("input-free", CueContent(state: .inputFree, title: "Testing TextEdit", subtitle: "Offscreen · your screen is untouched", app: textEdit)),
        ("two-apps", CueContent(state: .inputFree, title: "Testing TextEdit", subtitle: "Offscreen · your screen is untouched", app: textEdit, more: 1)),
        ("recording", CueContent(state: .inputFree, title: "Recording TextEdit", subtitle: "", app: textEdit, recordingSince: started)),
        ("hands-off", CueContent(state: .handsOff, title: "Driving TextEdit", subtitle: "Hands off · keep off the keyboard", app: textEdit)),
        ("done", CueContent(state: .inputFree, title: "Offscreen is done", subtitle: "Your screen is back")),
    ]
    let desktops: [(String, CGColor, CGColor)] = [
        ("light", CGColor(srgbRed: 0.93, green: 0.92, blue: 0.9, alpha: 1), CGColor(srgbRed: 0.80, green: 0.85, blue: 0.93, alpha: 1)),
        ("dark", CGColor(srgbRed: 0.10, green: 0.11, blue: 0.14, alpha: 1), CGColor(srgbRed: 0.24, green: 0.18, blue: 0.30, alpha: 1)),
    ]
    let thumbnail = args.firstIndex(of: "--thumb").flatMap { $0 + 1 < args.count ? NSImage(contentsOfFile: args[$0 + 1]) : nil }?.cgImage(forProposedRect: nil, context: nil, hints: nil) ?? standInThumbnail()
    let corner = Corner(thumbnail: thumbnail)
    var stills: [CGImage] = []
    for (desk, low, high) in desktops {
        for (name, look) in looks {
            guard let image = corner.draw(look, low, high, crop: CGSize(width: 600, height: 300)) else { exit(1) }
            stills.append(image)
            savePNG(image, folder.appendingPathComponent("notice-\(name)-\(desk).png"))
        }
    }
    if let sheet = grid(stills, columns: desktops.count, byColumn: true) { savePNG(sheet, folder.appendingPathComponent("sheet.png")) }
    // The motion, on the light desktop: the way in and the way out at 60 fps.
    let motion = folder.appendingPathComponent("motion")
    let frames = motion.appendingPathComponent("frames")
    try? FileManager.default.removeItem(at: frames)
    try? FileManager.default.createDirectory(at: frames, withIntermediateDirectories: true)
    let look = looks[1].1, (_, low, high) = desktops[0]
    let crop = CGSize(width: 380, height: 110)
    let inLength = 0.55, outLength = CueArt.Motion.contentOut + CueArt.Motion.shrink
    func render(entering: Bool, seconds: Double) -> [CGImage] {
        (0...Int((seconds * 60).rounded())).compactMap { n in corner.draw(look, low, high, crop: crop, motion: CueArt.Motion.at(Double(n) / 60, entering: entering)) }
    }
    let enter = render(entering: true, seconds: inLength), leave = render(entering: false, seconds: outLength)
    for (name, set) in [("enter", enter), ("exit", leave)] {
        if let strip = grid(set, columns: 6, byColumn: false) { savePNG(strip, motion.appendingPathComponent("\(name)-strip.png")) }
        let eight = (0..<8).map { set[Int((Double($0) / 7 * Double(set.count - 1)).rounded())] }
        if let sheet = grid(eight, columns: 4, byColumn: false) { savePNG(sheet, motion.appendingPathComponent("\(name)-sheet.png")) }
    }
    // The 3 s loop: 0.3 s of empty corner, in, held, out, empty again.
    let empty = corner.draw(look, low, high, crop: crop, motion: (CueArt.Motion.seed, Array(repeating: (0.0, 0.0, 1.0), count: 3)))
    let hold = 180 - 36 - enter.count - leave.count
    var loop: [CGImage?] = Array(repeating: empty, count: 18)
    loop += enter.map { Optional($0) }
    loop += Array(repeating: enter.last, count: hold)
    loop += leave.map { Optional($0) }
    loop += Array(repeating: empty, count: 18)
    for (n, frame) in loop.enumerated() { if let frame { savePNG(frame, frames.appendingPathComponent(String(format: "%04d.png", n))) } }
    print("notice preview: \(stills.count) looks (\(looks.map(\.0).joined(separator: ", ")); light and dark) and sheet.png in \(folder.path)")
    print("motion: enter \(enter.count) frames, exit \(leave.count) frames (strips and 8-frame sheets) in \(motion.path)")
    print("3 s loop: ffmpeg -y -framerate 60 -i '\(frames.path)/%04d.png' -c:v libx264 -pix_fmt yuv420p -crf 16 '\(motion.appendingPathComponent("notice-enter-exit.mp4").path)'")
    exit(0)
}

/** The bottom-left corner of a display in its bezel, with the notice drawn on it, still or at one moment of its motion. */
private struct Corner {
    let thumbnail: CGImage?
    let scale: CGFloat = 2
    let bezel: CGFloat = 16
    private let ci = CIContext()

    init(thumbnail: CGImage?) { self.thumbnail = thumbnail }

    func draw(_ look: CueContent, _ low: CGColor, _ high: CGColor, crop: CGSize, motion: (shape: Double, parts: [(opacity: Double, blur: Double, scale: Double)])? = nil) -> CGImage? {
        let size = CGSize(width: crop.width + bezel, height: crop.height + bezel)
        let radius = CueArt.outer
        let w = CueArt.width(of: look)
        // The screen's own rounded corner clips the pill, as the display's corner does on the Mac (two equal arcs drawn over each other leave a hairline of desktop).
        guard let context = CueArt.canvas(size, scale: scale), let body = CueArt.pill(width: w, outer: 0, scale: scale),
              let icon = CueArt.icon(look, scale: scale), let text = CueArt.text(look, scale: scale) else { return nil }
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        context.saveGState()
        context.addPath(CGPath(roundedRect: CGRect(x: bezel, y: bezel, width: crop.width + radius, height: crop.height + radius), cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.clip()
        if let wash = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [low, high] as CFArray, locations: [0, 1]) {
            context.drawLinearGradient(wash, start: CGPoint(x: bezel, y: bezel), end: CGPoint(x: size.width, y: size.height), options: [])
        }
        let shape = motion?.shape ?? 1
        let pill = CGRect(x: bezel, y: bezel, width: w, height: CueArt.height)
        part(body, in: pill, opacity: 1, blur: 0, scale: shape, context)
        let still = (opacity: 1.0, blur: 0.0, scale: 1.0)
        let parts = motion?.parts ?? [still, still, still]
        let frames = [CueArt.iconFrame, CueArt.textFrame(width: w), CueArt.thumbFrame(width: w)].map { $0.offsetBy(dx: bezel, dy: bezel) }
        // The content is clipped to the shape's reach, as the window's stage layer clips it.
        context.clip(to: CGRect(x: bezel, y: bezel, width: w * shape, height: CueArt.height * shape))
        for (image, (frame, p)) in zip([icon, text, thumbnailPart() ?? icon], zip(frames, parts)) where p.opacity > 0.001 {
            part(image, in: frame, opacity: p.opacity, blur: p.blur, scale: p.scale, context)
        }
        context.restoreGState()
        return context.makeImage()
    }

    /** The thumbnail with its 5 pt corners and its 12% hairline, as one picture. */
    private func thumbnailPart() -> CGImage? {
        let size = CueArt.thumbSize, r = CueArt.thumbRadius
        guard let thumbnail, let context = CueArt.canvas(size, scale: scale) else { return nil }
        let box = CGRect(origin: .zero, size: size)
        context.saveGState()
        context.addPath(CGPath(roundedRect: box, cornerWidth: r, cornerHeight: r, transform: nil))
        context.clip()
        context.draw(thumbnail, in: box)
        context.restoreGState()
        context.addPath(CGPath(roundedRect: box.insetBy(dx: 0.25, dy: 0.25), cornerWidth: r - 0.25, cornerHeight: r - 0.25, transform: nil))
        context.setStrokeColor(CGColor(gray: 1, alpha: 0.12))
        context.setLineWidth(0.5)
        context.strokePath()
        return context.makeImage()
    }

    /** Draws one layer at a moment of the motion: scaled from its bottom-left, blurred by `blur` pt, at `opacity`. */
    private func part(_ image: CGImage, in frame: CGRect, opacity: Double, blur: Double, scale s: Double, _ context: CGContext) {
        var picture = image
        var rect = frame
        if blur > 0.05 {
            let sigma = blur * scale
            let input = CIImage(cgImage: image)
            let grown = input.extent.insetBy(dx: -3 * sigma, dy: -3 * sigma)
            if let out = ci.createCGImage(input.applyingGaussianBlur(sigma: sigma).cropped(to: grown), from: grown) {
                picture = out
                rect = frame.insetBy(dx: -3 * blur, dy: -3 * blur)
            }
        }
        context.saveGState()
        context.setAlpha(opacity)
        context.translateBy(x: frame.minX, y: frame.minY)
        context.scaleBy(x: s, y: s)
        context.translateBy(x: -frame.minX, y: -frame.minY)
        context.draw(picture, in: rect)
        context.restoreGState()
    }
}

/** Lays images out in a grid on mid-grey, 24 px apart: down each column first, or along each row. */
private func grid(_ images: [CGImage], columns: Int, byColumn: Bool) -> CGImage? {
    guard let first = images.first else { return nil }
    let rows = (images.count + columns - 1) / columns, gap = 24
    let perColumn = byColumn ? rows : 0
    guard let sheet = CGContext(data: nil, width: columns * first.width + (columns + 1) * gap, height: rows * first.height + (rows + 1) * gap, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    sheet.setFillColor(CGColor(gray: 0.5, alpha: 1))
    sheet.fill(CGRect(x: 0, y: 0, width: sheet.width, height: sheet.height))
    for (i, image) in images.enumerated() {
        let col = byColumn ? i / perColumn : i % columns, row = byColumn ? i % perColumn : i / columns
        sheet.draw(image, in: CGRect(x: gap + col * (first.width + gap), y: sheet.height - (row + 1) * (first.height + gap), width: image.width, height: image.height))
    }
    return sheet.makeImage()
}

/** A drawn stand-in for the hidden monitor's picture: its plain desktop with one window on it. */
private func standInThumbnail() -> CGImage? {
    let size = CueArt.thumbSize
    guard let context = CueArt.canvas(size, scale: 2) else { return nil }
    context.setFillColor(CGColor(srgbRed: 0xed / 255.0, green: 0xeb / 255.0, blue: 0xe7 / 255.0, alpha: 1))
    context.fill(CGRect(origin: .zero, size: size))
    let window = CGRect(x: 8, y: 6, width: 32, height: 21)
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.addPath(CGPath(roundedRect: window, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
    context.fillPath()
    context.setFillColor(CGColor(gray: 0.8, alpha: 1))
    for (i, w) in [20.0, 26, 14].enumerated() { context.fill(CGRect(x: 11, y: 21 - Double(i) * 3.5, width: w, height: 1.2)) }
    return context.makeImage()
}

private func savePNG(_ image: CGImage, _ file: URL) {
    guard let out = CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(out, image, nil)
    CGImageDestinationFinalize(out)
}

/** `offscreen selftest`: proves the gate's rule, the takeback, the monitor's corner, the pointer fence and the profile guard from numbers alone. No event is posted and no window is made. Never returns. */
func selftest() -> Never {
    var failed = 0
    func check(_ ok: Bool, _ what: String) {
        print("\(ok ? "PASS" : "FAIL")  \(what)")
        if !ok { failed += 1 }
    }
    let now = 1000.0
    func shown(_ state: CueState, for seconds: Double = 10, checked ago: Double = 0.1) -> InputGate.Shown {
        InputGate.Shown(state: state, since: now - seconds, checked: now - ago)
    }
    print("the gate every pointer and key event goes through:")
    check(InputGate.refusal(for: nil, at: now) == "no notice on screen: no input sent", "no notice on screen: a send is refused")
    check(InputGate.refusal(for: shown(.inputFree), at: now) != nil, "an input-free notice showing: a send is refused")
    check(InputGate.refusal(for: shown(.handsOff), at: now) == nil, "the hands-off notice showing: a send is allowed")
    check(InputGate.refusal(for: shown(.handsOff, for: 0.1), at: now) != nil, "the hands-off notice 0.1 s old, still fading in: refused")
    check(InputGate.refusal(for: shown(.handsOff, checked: 5), at: now) != nil, "a hands-off notice nobody has checked for 5 s: refused")
    // This process has made no notice, so the live gate (what `CGEvent.send` asks) must say no. Nothing is posted here.
    check(!InputGate.pass() && !InputGate.sentAny && InputGate.refused != nil, "this process, with no notice window: the live gate refuses and records why")
    print("the one pointer move an input-free mode may make (back to where a display change took it from):")
    check(InputGate.restoreRefusal(for: nil, at: now) != nil, "no notice on screen: the pointer is not put back")
    check(InputGate.restoreRefusal(for: shown(.inputFree), at: now) == nil, "an input-free notice showing: it may be put back")
    print("whose input an event is (events made here and never posted; a hardware event carries process id 0):")
    func event(_ type: CGEventType, key: CGKeyCode = 0, tagged: Bool = false, hardware: Bool = true, dx: Int64 = 0, momentum: Int64 = 0) -> CGEvent? {
        let e: CGEvent?
        switch type {
        case .keyDown: e = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true)
        case .scrollWheel: e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 10, wheel2: 0, wheel3: 0)
        default: e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: CGPoint(x: 100, y: 100), mouseButton: .left)
        }
        if tagged { e?.setIntegerValueField(.eventSourceUserData, value: marker) }
        if hardware { e?.setIntegerValueField(.eventSourceUnixProcessID, value: 0) }
        e?.setIntegerValueField(.mouseEventDeltaX, value: dx)
        e?.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        return e
    }
    func persons(_ e: CGEvent?, _ watch: inout Takeback, at t: Double = now) -> Bool { e.map { watch.persons($0, at: t) != nil } ?? false }
    var watch = Takeback()
    check(persons(event(.keyDown, key: 0), &watch), "an untagged key down: the person's, the action stops")
    check(!persons(event(.keyDown, key: 0, tagged: true), &watch), "the same key with offscreen's tag: offscreen's")
    check(!persons(event(.keyDown, key: 0, hardware: false), &watch), "a key with no tag but this process's id: offscreen's")
    check(!persons(event(.keyDown, key: 53), &watch), "one untagged Esc: not a takeback (Esc Esc keeps its own rule)")
    check(persons(event(.leftMouseDown), &watch) && persons(event(.rightMouseDown), &watch), "an untagged mouse button down: the person's")
    check(!persons(event(.leftMouseDown, tagged: true), &watch), "a tagged mouse button down: offscreen's")
    check(persons(event(.scrollWheel), &watch), "an untagged scroll: the person's")
    check(!persons(event(.scrollWheel, momentum: 2), &watch), "the momentum of a flick that ended before: not a takeback")
    check(!persons(event(.scrollWheel, tagged: true), &watch), "a tagged scroll: offscreen's")
    watch = Takeback()
    check(!persons(event(.mouseMoved, dx: 8), &watch), "the pointer moved 8 pt by the person: under 12, the action goes on")
    check(persons(event(.mouseMoved, dx: 8), &watch, at: now + 0.1), "8 pt more a tenth of a second later (16 in all): the person's")
    watch = Takeback()
    check(!persons(event(.mouseMoved, dx: 8), &watch) && !persons(event(.mouseMoved, dx: 8), &watch, at: now + 2), "8 pt, a 2 s pause, 8 pt: two bumps, not a hand")
    watch = Takeback()
    check(!persons(event(.leftMouseDragged, tagged: true, dx: 400), &watch), "a tagged 400 pt drag: offscreen's")
    check(marker != 0, "the tag is not zero (an untagged event reads zero)")
    print("where the fake monitor goes:")
    let size = CGSize(width: 1440, height: 900)
    let main = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    let layouts: [(String, [CGRect])] = [
        ("one display", [main]),
        ("a second display to the right", [main, CGRect(x: 1728, y: -200, width: 2560, height: 1440)]),
        ("a second display to the left, lower", [main, CGRect(x: -2560, y: 300, width: 2560, height: 1440)]),
        ("a second display above, flush left", [main, CGRect(x: 0, y: -1440, width: 2560, height: 1440)]),
    ]
    for (label, displays) in layouts {
        guard let origin = FakeMonitor.corner(for: size, beside: displays) else {
            check(false, "\(label): a place was found")
            continue
        }
        let fake = CGRect(origin: origin, size: size)
        let apart = displays.allSatisfy { !$0.intersects(fake) }
        let meets = displays.contains { $0.minX == fake.maxX && $0.minY == fake.maxY }
        check(apart && meets && FakeMonitor.sharedEdge(fake, displays) == 0, "\(label): at \(Int(origin.x)), \(Int(origin.y)) it meets the others at one corner and shares no edge")
    }
    check(FakeMonitor.sharedEdge(CGRect(x: -1440, y: 0, width: 1440, height: 900), [main]) == 900, "the old place (left of the main display, tops level) shares 900 pt of edge: this check can tell")
    print("the fence that keeps the person's pointer off the hidden monitor:")
    let hidden = CGRect(x: -1440, y: 0, width: 1440, height: 900)
    let back = Fence.nearest(CGPoint(x: -3, y: 400), in: [main])
    check(back.map { main.contains($0) && hypot($0.x, $0.y - 400) < 2 } == true, "a pointer 3 pt onto a monitor left of the main display goes back just inside the main display's left edge")
    check(Fence.inside(CGPoint(x: -3, y: 400), hidden) && !Fence.inside(CGPoint(x: 3, y: 400), hidden), "inside the hidden monitor is told from inside the main display")
    print("which profile folders a run may kill processes under:")
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    check(profileRefusal("/") != nil && profileRefusal(home) != nil && profileRefusal(home + "/Library/Application Support/SomeApp") != nil, "/, the home folder and a real app's own profile are refused")
    check(profileRefusal("relative/dir") != nil, "a relative path is refused")
    check(profileRefusal(home + "/.offscreen/profiles/someapp") == nil && profileRefusal("/tmp/offscreen-someapp") == nil, "a folder under ~/.offscreen/profiles or /tmp is allowed")
    print(failed == 0 ? "selftest: PASS" : "selftest: \(failed) FAILED")
    exit(failed == 0 ? 0 : 1)
}
