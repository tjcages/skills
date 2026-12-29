/**
 * Accessibility, with no pointer and no keyboard: reading and moving an
 * app's windows, finding an element by the name a person knows it by,
 * pressing it, setting its value, walking a menu, and a signature of what an
 * app shows (to tell whether a pid-targeted event landed). The window and
 * tree helpers handle apps that swap or re-centre their windows.
 */

import AppKit
import ApplicationServices

// -----------------------------------------------------------------------------
// Types
// -----------------------------------------------------------------------------

/** An element with the name a person would know it by: its title, description, identifier, placeholder or (static text) value. */
struct Named {
    let element: AXUIElement
    let role: String
    let name: String
    let frame: CGRect?
}

// -----------------------------------------------------------------------------
// Main export
// -----------------------------------------------------------------------------

enum AX {
    static func app(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        // A hung app must not hang the caller (the daemon's keeper reads every tenth of a second).
        AXUIElementSetMessagingTimeout(app, 1)
        return app
    }

    static func value<T>(_ element: AXUIElement, _ attribute: String) -> T? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success else { return nil }
        return raw as? T
    }

    static func string(_ element: AXUIElement, _ attribute: String) -> String? { value(element, attribute) }

    static func windows(of app: AXUIElement) -> [AXUIElement] { value(app, kAXWindowsAttribute) ?? [] }

    /** The app's first standard window, else its first window of any kind. */
    static func mainWindow(of app: AXUIElement) -> AXUIElement? {
        let all = windows(of: app)
        return all.first { string($0, kAXSubroleAttribute) == (kAXStandardWindowSubrole as String) } ?? all.first
    }

    /** An element's frame in global points (top-left origin), or nil when it cannot be read. */
    static func frame(_ element: AXUIElement) -> CGRect? {
        var point = CGPoint.zero, size = CGSize.zero
        guard let p: AnyObject = value(element, kAXPositionAttribute), let s: AnyObject = value(element, kAXSizeAttribute),
              AXValueGetValue(p as! AXValue, .cgPoint, &point), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    /** Position, size, position again: a resize can shift a window, and macOS clamps a window too big for where it was. */
    static func set(_ window: AXUIElement, _ rect: CGRect) {
        var point = rect.origin, size = rect.size
        guard let p = AXValueCreate(.cgPoint, &point), let s = AXValueCreate(.cgSize, &size) else { return }
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, p)
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, s)
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, p)
    }

    /**
     * Whether a window is on `display` and on no other: its sides and title
     * bar inside it, and no other display under it.
     */
    static func on(_ display: CGRect, _ frame: CGRect) -> Bool {
        let screen = display.insetBy(dx: -1, dy: -1)
        guard screen.contains(CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: min(frame.height, 28))) else { return false }
        return !FakeMonitor.others(than: 0).contains { $0 != display && $0.intersects(frame) }
    }

    /** Two frames within a point of each other on every side (the test for a settled window). */
    static func near(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 1 && abs(a.minY - b.minY) <= 1 && abs(a.width - b.width) <= 1 && abs(a.height - b.height) <= 1
    }

    /** Where a window of `size` goes on `display`: centred, shrunk to fit with a 40 pt margin. */
    static func centred(_ size: CGSize, on display: CGRect) -> CGRect {
        let w = min(size.width, display.width - 80), h = min(size.height, display.height - 80)
        return CGRect(x: (display.midX - w / 2).rounded(), y: (display.midY - h / 2).rounded(), width: w, height: h)
    }

    /** The app's elements of the given roles (all for nil) in its windows, depth first, from a bounded walk. */
    static func elements(in root: AXUIElement, roles: Set<String>? = nil, limit: Int = 6000) -> [AXUIElement] {
        var out: [AXUIElement] = []
        var seen = 0
        func walk(_ element: AXUIElement, _ depth: Int) {
            guard depth < 90, seen < limit else { return }
            seen += 1
            if let role = string(element, kAXRoleAttribute), roles?.contains(role) ?? true { out.append(element) }
            for child in (value(element, kAXChildrenAttribute) as [AXUIElement]?) ?? [] { walk(child, depth + 1) }
        }
        walk(root, 0)
        return out
    }

    /** Everything with a name in the app's windows (never its menu bar: pressing a menu bar item opens it on the person's screen). */
    static func named(in pid: pid_t) -> [Named] {
        let root = app(pid)
        wake(root)
        return windows(of: root).flatMap { elements(in: $0) }.compactMap { element in
            let role = string(element, kAXRoleAttribute) ?? "?"
            let names: [String?] = [string(element, kAXTitleAttribute), string(element, kAXDescriptionAttribute), string(element, kAXIdentifierAttribute),
                                    string(element, kAXPlaceholderValueAttribute), role == "AXStaticText" ? string(element, kAXValueAttribute) : nil]
            guard let name = names.compactMap({ $0 }).first(where: { !$0.isEmpty }) else { return nil }
            return Named(element: element, role: role, name: name, frame: frame(element))
        }
    }

    /**
     * Presses, through Accessibility, each part of `path` ("Sidebar>New
     * chat") in turn: the smallest element whose name is the part (any case),
     * else the smallest whose name contains it. Returns what was pressed, or
     * why it stopped.
     */
    static func press(_ pid: pid_t, path: String) -> (ok: Bool, said: [String]) {
        var said: [String] = []
        for part in path.split(separator: ">").map({ plain(String($0)) }) {
            let all = named(in: pid)
            let exact = all.filter { plain($0.name) == part }
            let hits = (exact.isEmpty ? all.filter { plain($0.name).contains(part) } : exact).sorted { area($0.frame) < area($1.frame) }
            guard let hit = hits.first(where: { AXUIElementPerformAction($0.element, kAXPressAction as CFString) == .success }) else {
                said.append("nothing named \"\(part)\" could be pressed (\(hits.count) with that name; `offscreen tree` lists them)")
                return (false, said)
            }
            said.append("pressed \(hit.role) \"\(hit.name.prefix(60))\"")
            Thread.sleep(forTimeInterval: 0.6)
        }
        return (true, said)
    }

    /**
     * Sets the value of the element `field` names (its identifier, title,
     * description or placeholder, or a role such as AXTextArea, or
     * "focused"), and reads it back. Returns what happened.
     */
    static func setValue(_ pid: pid_t, field: String, to text: String) -> (ok: Bool, said: String) {
        let root = app(pid)
        wake(root)
        var target: AXUIElement?
        if field == "focused" {
            target = (value(root, kAXFocusedUIElementAttribute) as AnyObject?).map { $0 as! AXUIElement }
        } else {
            let settable = windows(of: root).flatMap { elements(in: $0) }.filter { element in
                var can: DarwinBoolean = false
                AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &can)
                return can.boolValue
            }
            let want = plain(field)
            target = settable.first { string($0, kAXRoleAttribute) == field }
                ?? settable.first { e in [kAXIdentifierAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute].contains { plain(string(e, $0) ?? "") == want } }
                ?? settable.first { e in [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute].contains { plain(string(e, $0) ?? "").contains(want) } }
        }
        guard let target else { return (false, "no element whose value can be set matches \"\(field)\" (`offscreen tree` lists them)") }
        let role = string(target, kAXRoleAttribute) ?? "?"
        let result = AXUIElementSetAttributeValue(target, kAXValueAttribute as CFString, text as CFString)
        Thread.sleep(forTimeInterval: 0.2)
        let now = string(target, kAXValueAttribute) ?? ""
        guard result == .success, now == text else { return (false, "\(role): set returned \(result.rawValue), it now reads \"\(now.prefix(80))\"") }
        return (true, "\(role) now reads \"\(now.prefix(80))\"")
    }

    /**
     * Presses a menu item by its path ("File>Open…"): the menu bar's item,
     * then each menu's item by title, without opening any menu (a menu opens
     * on whatever screen has the menu bar, the person's). Only the last item
     * is pressed.
     */
    static func menu(_ pid: pid_t, path: String) -> (ok: Bool, said: String) {
        let parts = path.split(separator: ">").map { plain(String($0)) }
        guard let bar: AnyObject = value(app(pid), kAXMenuBarAttribute) else { return (false, "the app has no menu bar to read") }
        var items: [AXUIElement] = value(bar as! AXUIElement, kAXChildrenAttribute) ?? []
        for (n, part) in parts.enumerated() {
            let titles = items.map { plain(string($0, kAXTitleAttribute) ?? "") }
            guard let i = titles.firstIndex(of: part) ?? titles.firstIndex(where: { !$0.isEmpty && ($0.hasPrefix(part) || $0.replacingOccurrences(of: "…", with: "") == part) }) else {
                return (false, "no menu item \"\(part)\" (there: \(titles.filter { !$0.isEmpty }.joined(separator: ", ")))")
            }
            let item = items[i]
            if n == parts.count - 1 {
                if (value(item, kAXEnabledAttribute) as Bool?) == false { return (false, "\"\(part)\" is disabled") }
                let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
                return (result == .success, result == .success ? "pressed \(path)" : "pressing \(part) returned \(result.rawValue)")
            }
            // Into the item's menu (its one AXMenu child) without pressing it.
            guard let submenu = ((value(item, kAXChildrenAttribute) as [AXUIElement]?) ?? []).first else { return (false, "\"\(part)\" has no menu") }
            items = value(submenu, kAXChildrenAttribute) ?? []
        }
        return (false, "an empty menu path")
    }

    /**
     * What the app shows, as one string: every element's role, value, title,
     * frame and selection, plus which element has focus. Two reads that
     * differ mean something changed (a pid-targeted click or key landed).
     */
    static func signature(_ pid: pid_t) -> String {
        let root = app(pid)
        var parts: [String] = []
        for window in windows(of: root) {
            for e in elements(in: window, limit: 3000) {
                let v: AnyObject? = value(e, kAXValueAttribute)
                let sel: AnyObject? = value(e, kAXSelectedTextRangeAttribute)
                parts.append("\(string(e, kAXRoleAttribute) ?? "")|\(v.map { "\($0)".prefix(400) } ?? "")|\(string(e, kAXTitleAttribute) ?? "")|\(frame(e).map(text) ?? "")|\(sel.map { "\($0)" } ?? "")")
            }
        }
        let focused: AnyObject? = value(root, kAXFocusedUIElementAttribute)
        parts.append("focus|\(focused.map { string($0 as! AXUIElement, kAXRoleAttribute) ?? "" } ?? "")")
        return parts.joined(separator: "\n")
    }

    /**
     * Electron builds a page's accessibility tree only when asked to, so it
     * is asked before every read. Chrome itself
     * wants AXEnhancedUserInterface, which a native app reads as a screen
     * reader turning on (an Electron editor showed a toast): only asked for when
     * the windows read as almost empty.
     */
    static func wake(_ root: AXUIElement) {
        AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let total = windows(of: root).reduce(0) { $0 + elements(in: $1, limit: 8).count }
        if total > 0, total < 8 {
            AXUIElementSetAttributeValue(root, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    /** A name for matching: lower case, every run of white space one space. */
    static func plain(_ name: String) -> String {
        name.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func area(_ r: CGRect?) -> CGFloat { r.map { $0.width * $0.height } ?? .greatestFiniteMagnitude }
}
