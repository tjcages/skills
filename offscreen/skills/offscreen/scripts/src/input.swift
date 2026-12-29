/**
 * The two ways offscreen makes an event, and nothing else.
 *
 * 1. To one app's process (`postToApp`, CGEventPostToPid): the event goes
 *    straight into that app's queue. It never moves the person's pointer and
 *    never reaches the app they are in, so it needs no hands-off notice.
 *    Whether it landed is checked by reading the app before and after.
 * 2. To the whole system (`CGEvent.send`): the real pointer and keyboard.
 *    Only the daemon does this, only for `--hands-off`, and only while the
 *    notice it owns says hands off (`InputGate`).
 *
 * Every event carries offscreen's tag, so the takeback watch can tell it
 * from the person's own.
 */

import AppKit
import CoreGraphics
import IOKit

// -----------------------------------------------------------------------------
// Main export
// -----------------------------------------------------------------------------

/// Offscreen's tag on every event it makes.
let marker: Int64 = 0x0FF5C0

extension CGEvent {
    /**
     * Posts the event to the system: the one place a real pointer or key
     * event leaves offscreen. It goes only while the hands-off notice is on
     * the person's screen (`InputGate`), tagged. False when refused.
     */
    @discardableResult
    func send() -> Bool {
        guard InputGate.pass() else { return false }
        setIntegerValueField(.eventSourceUserData, value: marker)
        post(tap: .cghidEventTap)
        return true
    }

    /** Posts the event to one process only: it never touches the person's pointer or their front app. */
    func postToApp(_ pid: pid_t) {
        setIntegerValueField(.eventSourceUserData, value: marker)
        postToPid(pid)
    }
}

/**
 * A click at `p` (global points) delivered to the app's process alone, aimed
 * at its window there. Returns whether the app shows something different
 * afterwards.
 */
func clickByPid(_ pid: pid_t, at p: CGPoint, window: CGWindowID) -> Bool {
    let before = AX.signature(pid)
    for type in [CGEventType.leftMouseDown, .leftMouseUp] {
        guard let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left) else { continue }
        e.setIntegerValueField(.mouseEventClickState, value: 1)
        // The window it is for: an app routes a posted click by these, not by where the pointer is.
        e.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window))
        e.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window))
        e.postToApp(pid)
        Thread.sleep(forTimeInterval: 0.05)
    }
    Thread.sleep(forTimeInterval: 0.4)
    return AX.signature(pid) != before
}

/** Types `text` into the app's process alone, a character at a time; returns whether the app shows something different afterwards. */
func typeByPid(_ pid: pid_t, _ text: String, cps: Double = 30) -> Bool {
    let before = AX.signature(pid)
    for ch in text {
        let units = Array(String(ch).utf16)
        if ch == "\n" {
            key(36, to: pid)
        } else {
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { continue }
                e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                e.postToApp(pid)
            }
        }
        Thread.sleep(forTimeInterval: 1 / cps)
    }
    Thread.sleep(forTimeInterval: 0.4)
    return AX.signature(pid) != before
}

/**
 * Seconds since the person last touched any input device: IOHIDSystem's
 * HIDIdleTime, what `ioreg -c IOHIDSystem` prints. 0 when it cannot be read
 * (so nothing waiting on idleness ever starts by mistake).
 */
func hidIdleSeconds() -> Double {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
    guard service != 0 else { return 0 }
    defer { IOObjectRelease(service) }
    guard let value = IORegistryEntryCreateCFProperty(service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber else { return 0 }
    return value.doubleValue / 1_000_000_000
}

/** The topmost ordinary window of `pid` at a global point, if that window is the one in front there. */
func frontWindow(of pid: pid_t, at p: CGPoint) -> CGWindowID? {
    let all = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
    let front = all.first { w in
        (w[kCGWindowLayer as String] as? Int) == 0 && (w[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }?.contains(p) == true
    }
    guard (front?[kCGWindowOwnerPID as String] as? pid_t) == pid else { return nil }
    return (front?[kCGWindowNumber as String] as? NSNumber)?.uint32Value
}

// -----------------------------------------------------------------------------
// Helpers
// -----------------------------------------------------------------------------

private func key(_ code: CGKeyCode, to pid: pid_t) {
    for down in [true, false] { CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)?.postToApp(pid) }
}
