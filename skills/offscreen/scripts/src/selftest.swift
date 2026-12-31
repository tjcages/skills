/**
 * `offscreen selftest`: the gate's rule, the takeback, the hidden monitor's
 * corner, the pointer fence and the profile guard, proved from numbers alone.
 * No event is posted and no window is made.
 */

import AppKit
import CoreGraphics
import Foundation

// -----------------------------------------------------------------------------
// Main export
// -----------------------------------------------------------------------------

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
    print("when a run nobody uses ends by itself:")
    func ends(unused: Double, limit: Double = Unused.usual, recording: Double? = nil) -> Bool {
        Unused.reason(now: 1e6, lastUsed: 1e6 - unused * 60, limit: limit, recordingSince: recording.map { 1e6 - $0 * 60 }) != nil
    }
    check(!ends(unused: 4.9) && ends(unused: 5.1), "5 minutes after the last command, not before")
    check(Unused.limit(nil) == 5 && Unused.limit(2) == 2 && Unused.limit(180) == 15 && Unused.limit(0) == 15 && Unused.limit(-1) == 15 && Unused.limit(.infinity) == 5, "`--idle` moves the limit, never past 15 minutes and never off")
    check(!ends(unused: 20, recording: 20) && ends(unused: 31, recording: 31), "a recording counts as use for 30 minutes, then it was forgotten")
    print("which profile folders a run may kill processes under:")
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    check(profileRefusal("/") != nil && profileRefusal(home) != nil && profileRefusal(home + "/Library/Application Support/SomeApp") != nil, "/, the home folder and a real app's own profile are refused")
    check(profileRefusal("relative/dir") != nil, "a relative path is refused")
    check(profileRefusal(home + "/.offscreen/profiles/someapp") == nil && profileRefusal("/tmp/offscreen-someapp") == nil, "a folder under ~/.offscreen/profiles or /tmp is allowed")
    print(failed == 0 ? "selftest: PASS" : "selftest: \(failed) FAILED")
    exit(failed == 0 ? 0 : 1)
}
