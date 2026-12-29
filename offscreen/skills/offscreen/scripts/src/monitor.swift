/**
 * The hidden monitor and what dresses it: `FakeMonitor` (the CGVirtualDisplay, placed at
 * one corner of the real displays), `MenuBarCover` (its menu bar hidden under
 * a strip of its wallpaper), `Pane`, `whenScreenKnown`, the solid wallpaper,
 * and `Fence`, which keeps the person's pointer off the monitor when macOS
 * will not move it to its corner.
 */

import AppKit
import CoreGraphics
import Foundation
import ImageIO

// -----------------------------------------------------------------------------
// Main export
// -----------------------------------------------------------------------------

/**
 * The hidden monitor: a CGVirtualDisplay (the private class DeskPad and
 * BetterDisplay use) of the given size in points and scale, made by the
 * daemon and gone when its process ends. It is never made the main display:
 * that moves the real display, and every window on it stays behind at its old
 * coordinates, now on the fake monitor.
 *
 * It is placed up and to the left of the real displays, touching them at
 * one corner point only. macOS puts a new display against a whole edge of
 * another, and the person's pointer then slides across that edge onto a
 * screen they cannot see and is gone from theirs. Commands reach the
 * monitor by absolute coordinates from `origin`, so no edge is needed.
 * When macOS will not move it, the run says so and goes on (`moveToCorner`).
 * Where the real pointer was before and after the display came, and before
 * and after it went, is printed and kept in `NoticeLog`.
 */
final class FakeMonitor {
    private var display: NSObject?
    let id: CGDirectDisplayID
    init?(width: UInt32 = 1440, height: UInt32 = 900, scale: UInt32 = 2) {
        let pointer = PointerMark()
        guard let d = FakeMonitor.make(width: width, height: height, scale: scale) else { return nil }
        display = d
        id = (d.value(forKey: "displayID") as? NSNumber)?.uint32Value ?? 0
        // To its corner as soon as macOS lists it, so it lies against an edge for as short a time as can be.
        let shared = FakeMonitor.moveToCorner(id)
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        let touches: String
        switch shared {
        case nil: touches = "no other display"
        case 0?: touches = "the other displays at one corner"
        case let edge?: touches = "\(Int(edge)) pt of another display's edge: the pointer can slide onto it there"
        }
        NoticeLog.mark("fake monitor \(id) created at (\(Int(origin.x)), \(Int(origin.y))), touching \(touches)")
        NoticeLog.note("fakeMonitor", ["origin": [Double(origin.x), Double(origin.y)], "sharedEdge": Double(shared ?? 0)])
        NoticeLog.note("pointerAtCreation", pointer.after("the fake monitor was created"))
    }

    var origin: CGPoint { CGDisplayBounds(id).origin }
    /// Its frame in AppKit's coordinates (bottom-left origin), from CoreGraphics: AppKit
    /// only learns of the new screen once the app's run loop starts, after the overlay is made.
    var frame: NSRect {
        let b = CGDisplayBounds(id)
        return NSRect(x: b.minX, y: CGDisplayBounds(CGMainDisplayID()).height - b.maxY, width: b.width, height: b.height)
    }

    func remove() {
        let pointer = PointerMark()
        display = nil
        Thread.sleep(forTimeInterval: 1.0)
        NoticeLog.mark("fake monitor removed")
        NoticeLog.note("pointerAtRemoval", pointer.after("the fake monitor was removed"))
    }

    /**
     * Where a fake monitor of `size` goes among the real displays (global
     * points, y down): its bottom-right corner on the top-left corner of the
     * display furthest left, the highest one if several are that far left.
     * Nothing else can lie against either line through that corner on the
     * fake monitor's side, so it meets the others at that one point.
     */
    static func corner(for size: CGSize, beside others: [CGRect]) -> CGPoint? {
        guard let anchor = others.min(by: { ($0.minX, $0.minY) < ($1.minX, $1.minY) }) else { return nil }
        return CGPoint(x: anchor.minX - size.width, y: anchor.minY - size.height)
    }

    /** The longest stretch of edge `a` shares with any of `others`, in points: 0 when it meets them at a corner or not at all. */
    static func sharedEdge(_ a: CGRect, _ others: [CGRect]) -> CGFloat {
        others.map { b in
            let alongY = min(a.maxY, b.maxY) - max(a.minY, b.minY)
            let alongX = min(a.maxX, b.maxX) - max(a.minX, b.minX)
            if a.maxX == b.minX || a.minX == b.maxX { return max(alongY, 0) }
            if a.maxY == b.minY || a.minY == b.maxY { return max(alongX, 0) }
            return 0
        }.max() ?? 0
    }

    /** The frames of every active display but `id`, in global points. */
    static func others(than id: CGDirectDisplayID) -> [CGRect] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        return ids.prefix(Int(count)).filter { $0 != id }.map { CGDisplayBounds($0) }
    }

    /**
     * Moves the display to its corner and returns how much edge it then
     * shares with another display: 0 when it meets them at a point, nil
     * when there is no other display. Each request and macOS's answer goes
     * in the run's output.
     *
     * 1. Nothing is asked when macOS already made the display at its corner
     *    (it remembers where a display it has seen before sat).
     * 2. For this login session only. macOS 27.0 refused this with 1006
     *    (not implemented); 27.2 grants it. Never asked permanently: that
     *    would write the person's saved display arrangement.
     * Under it, the corner itself is asked for first; if macOS grants the
     * request but will not have two displays meet at a point, 1 pt of
     * shared edge at the top is asked for, then 44 pt (a menu bar's height).
     */
    private static func moveToCorner(_ id: CGDirectDisplayID) -> CGFloat? {
        // macOS lists a new display a moment after it is made, and its size is nothing until then.
        for _ in 0..<40 where CGDisplayBounds(id).width == 0 || CGDisplayIsActive(id) == 0 { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        let size = CGDisplayBounds(id).size
        // Never asked for with no size: the "corner" would be the main display's own origin, which makes this the main display.
        guard size.width > 0, let corner = corner(for: size, beside: others(than: id)) else { return nil }
        let first = CGDisplayBounds(id).origin
        // For this session only. Asking permanently would write the fake monitor's place into macOS's
        // saved display arrangement, which is the person's setting to change, not this tool's.
        let lastings: [(CGConfigureOption, String)] = [(.forSession, "for this session")]
        asking: for (lasting, how) in lastings where first != corner {
            for overlap in [0.0, 1.0, 44.0] {
                let target = CGPoint(x: corner.x, y: corner.y + overlap)
                var config: CGDisplayConfigRef?
                var answer = CGBeginDisplayConfiguration(&config)
                if answer == .success { answer = CGConfigureDisplayOrigin(config, id, Int32(target.x), Int32(target.y)) }
                if answer == .success { answer = CGCompleteDisplayConfiguration(config, lasting) } else { CGCancelDisplayConfiguration(config) }
                RunLoop.current.run(until: Date().addingTimeInterval(0.4))
                let now = CGDisplayBounds(id).origin
                NoticeLog.mark("fake monitor was at (\(Int(first.x)), \(Int(first.y))), asked to (\(Int(target.x)), \(Int(target.y))) \(how), macOS answered \(answer == .success ? "yes" : "no (\(answer.rawValue))"): it is at (\(Int(now.x)), \(Int(now.y)))")
                if now == target { break asking }
                // Refused outright: another place under the same terms would be refused too.
                if answer != .success { break }
            }
        }
        return sharedEdge(CGDisplayBounds(id), others(than: id))
    }

    private static func make(width: UInt32, height: UInt32, scale: UInt32) -> NSObject? {
        guard let Descriptor = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let Display = NSClassFromString("CGVirtualDisplay") as? NSObject.Type,
              let Settings = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let Mode = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type else { return nil }
        let d = Descriptor.init()
        d.setValue(DispatchQueue.main, forKey: "queue")
        d.setValue("Offscreen", forKey: "name")
        d.setValue(width * scale, forKey: "maxPixelsWide")
        d.setValue(height * scale, forKey: "maxPixelsHigh")
        // A 27-inch 5K display's physical size at 2560 points, scaled with the width.
        d.setValue(NSValue(size: NSSize(width: 597.0 * Double(width) / 2560, height: 336.0 * Double(height) / 1440)), forKey: "sizeInMillimeters")
        d.setValue(UInt32(0xF11F), forKey: "productID")
        d.setValue(UInt32(0x5A00), forKey: "vendorID")
        // Its own serial: macOS keeps a display's place and wallpaper by its identity, so another tool's virtual display uses another.
        d.setValue(UInt32(2), forKey: "serialNum")
        typealias InitD = @convention(c) (AnyObject, Selector, AnyObject) -> Unmanaged<NSObject>?
        let initWith = NSSelectorFromString("initWithDescriptor:")
        let alloc = Display.perform(NSSelectorFromString("alloc")).takeUnretainedValue()
        guard let display = unsafeBitCast(alloc.method(for: initWith), to: InitD.self)(alloc, initWith, d)?.takeRetainedValue() else { return nil }
        typealias InitM = @convention(c) (AnyObject, Selector, UInt32, UInt32, Double) -> Unmanaged<NSObject>?
        let initMode = NSSelectorFromString("initWithWidth:height:refreshRate:")
        let mAlloc = Mode.perform(NSSelectorFromString("alloc")).takeUnretainedValue()
        guard let mode = unsafeBitCast(mAlloc.method(for: initMode), to: InitM.self)(mAlloc, initMode, width, height, 60)?.takeRetainedValue() else { return nil }
        let settings = Settings.init()
        settings.setValue(UInt32(scale > 1 ? 1 : 0), forKey: "hiDPI")
        settings.setValue([mode], forKey: "modes")
        typealias Apply = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        let apply = NSSelectorFromString("applySettings:")
        return unsafeBitCast(display.method(for: apply), to: Apply.self)(display, apply, settings) ? display : nil
    }
}

/**
 * A strip of the desktop picture over a screen's menu bar, just above the
 * bar and below everything an app draws there on purpose (a notch overlay's
 * windows sit far higher), so a recording of the screen shows no menu bar.
 */
final class MenuBarCover {
    private let window: NSWindow

    init?(picture: URL, on screen: NSScreen) {
        guard let image = NSImage(contentsOf: picture) else { return nil }
        let bar = max(screen.frame.maxY - screen.visibleFrame.maxY, NSStatusBar.system.thickness)
        let frame = NSRect(x: screen.frame.minX, y: screen.frame.maxY - bar, width: screen.frame.width, height: bar)
        window = NSWindow(contentRect: NSRect(origin: .zero, size: frame.size), styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
        window.setFrame(frame, display: false)
        window.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .stationary]
        // The whole picture, sized to the screen and hung from the window's top, so the strip lines up with the desktop.
        let view = NSImageView(frame: NSRect(x: 0, y: bar - screen.frame.height, width: screen.frame.width, height: screen.frame.height))
        view.image = image
        view.imageScaling = .scaleAxesIndependently
        let clip = NSView(frame: NSRect(origin: .zero, size: frame.size))
        clip.wantsLayer = true
        clip.layer?.masksToBounds = true
        clip.addSubview(view)
        window.contentView = clip
        window.orderFrontRegardless()
    }

    /// Takes the strip away; it is gone when this returns. Called before its display is removed,
    /// or AppKit moves the strip onto the person's screen. Safe from any thread.
    func close() {
        if Thread.isMainThread { window.orderOut(nil) } else { DispatchQueue.main.sync { self.window.orderOut(nil) } }
    }
}

/**
 * The overlay's window. AppKit pulls a window back onto a screen it knows, and
 * it learns of the fake monitor only after the run loop starts, so the
 * overlay keeps exactly the frame it is given.
 */
final class Pane: NSWindow {
    override func constrainFrameRect(_ rect: NSRect, to screen: NSScreen?) -> NSRect { rect }
}

/**
 * Runs `then` on the main queue once NSScreen.screens includes `display`
 * (at once when there is none), polling every 0.1 s for up to 5 s, and
 * `failed` if it never appears. AppKit learns of a new display a variable
 * moment after the run loop starts, so waiting for the loop is not enough.
 */
func whenScreenKnown(_ display: CGDirectDisplayID?, tries: Int = 50, failed: @escaping () -> Void, then: @escaping () -> Void) {
    DispatchQueue.main.async {
        guard let display else { return then() }
        let known = NSScreen.screens.contains { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display }
        if known { return then() }
        guard tries > 0 else { return failed() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { whenScreenKnown(display, tries: tries - 1, failed: failed, then: then) }
    }
}

/** Runs a shell command and returns what it printed. */
@discardableResult
func shell(_ command: String) -> String {
    let p = Process()
    let pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: "/bin/zsh")
    p.arguments = ["-lc", command]
    p.standardOutput = pipe
    try? p.run()
    // Read before waiting: a command that prints more than the pipe holds (about 64 KB,
    // as `ps` does on a busy Mac) blocks until someone reads, so waiting first never returns.
    let printed = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(data: printed, encoding: .utf8) ?? ""
}


/**
 * Keeps the person's pointer on the screens they can see. macOS puts a new
 * display against a whole edge of another and on macOS 27 refuses to move it
 * to its corner (error 1006 on macOS 27.0), so the pointer can slide onto the
 * hidden monitor and vanish. While the monitor shares an edge, the daemon
 * checks 30 times a second and puts a pointer that crossed back just inside
 * the nearest real display, without posting an event (`InputGate.restorePointer`).
 */
enum Fence {
    static func inside(_ p: CGPoint, _ r: CGRect) -> Bool { p.x >= r.minX && p.x < r.maxX && p.y >= r.minY && p.y < r.maxY }

    /** The point nearest `p` that lies a point inside one of `screens`. */
    static func nearest(_ p: CGPoint, in screens: [CGRect]) -> CGPoint? {
        screens.map { r in
            let inner = r.insetBy(dx: 1, dy: 1)
            return CGPoint(x: min(max(p.x, inner.minX), inner.maxX), y: min(max(p.y, inner.minY), inner.maxY))
        }.min { hypot($0.x - p.x, $0.y - p.y) < hypot($1.x - p.x, $1.y - p.y) }
    }
}

// -----------------------------------------------------------------------------
// Helpers
// -----------------------------------------------------------------------------

/** Writes a PNG of one sRGB colour (`#rrggbb`), `width` x `height` pixels; false if the colour or the file fails. */
func solidPicture(_ hex: String, width: Int, height: Int, to file: URL) -> Bool {
    guard let (red, green, blue) = colour(hex), let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
    context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    guard let image = context.makeImage(), let out = CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil) else { return false }
    CGImageDestinationAddImage(out, image, nil)
    return CGImageDestinationFinalize(out)
}

/** `#rrggbb` as red, green and blue from 0 to 1; nil for anything else. */
func colour(_ hex: String) -> (Double, Double, Double)? {
    guard hex.count == 7, hex.hasPrefix("#"), hex.dropFirst().allSatisfy(\.isHexDigit), let v = UInt32(hex.dropFirst(), radix: 16) else { return nil }
    return (Double(v >> 16) / 255, Double(v >> 8 & 0xFF) / 255, Double(v & 0xFF) / 255)
}

/** Rounds to a tenth, for printing points. */
func round1(_ x: Double) -> Double { (x * 10).rounded() / 10 }
