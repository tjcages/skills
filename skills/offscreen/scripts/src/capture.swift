/**
 * Records one display to a QuickTime file at a constant frame rate (60 fps
 * by default) through ScreenCaptureKit, and counts every frame it could not
 * write on time, with every window that is not the run's kept out of the
 * picture.
 *
 * `screenshot` below saves one picture of a display, or of one window.
 *
 * ScreenCaptureKit delivers a frame only when the picture changes, and a
 * recorder that throws frames away while the encoder is busy leaves gaps.
 * Here the newest delivered picture is kept, and a clock of its own at the
 * frame rate appends one frame per tick with presentation time n/fps, repeating the last
 * picture when nothing new arrived. A tick is never skipped because the
 * writer is busy: it waits in a bounded backlog, and only frames that
 * overflow the backlog are lost, counted as `dropped`.
 *
 * Two things Window Server draws are excluded from the stream before frame 0,
 * so the file never shows them: the recording indicator (a dot at the
 * display's top right, there because of the capture itself) and the shade
 * macOS lays on the desktop under the menu bar.
 */

import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit
import VideoToolbox

// -----------------------------------------------------------------------------
// Types
// -----------------------------------------------------------------------------

/** How well a recording kept time. */
struct CaptureReport {
    let frames: Int
    let dropped: Int
    let late: Int
    let worstGapMs: Int
    let codec: String
    let failed: Bool
    let fps: Int
    var seconds: Double { Double(frames) / Double(fps) }
    /// A recording fails when more than 0.5% of its ticks were dropped, or the writer failed.
    var ok: Bool { !failed && frames > 0 && Double(dropped) <= 0.005 * Double(frames + dropped) }
    var json: [String: Any] {
        ["frames": frames, "dropped": dropped, "late": late, "worstGapMs": worstGapMs, "seconds": round3(seconds), "ok": ok, "codec": codec]
    }
    var summary: String { "\(frames) frames (\(String(format: "%.1f", seconds)) s), \(dropped) dropped, \(late) late, worst gap \(worstGapMs) ms, \(codec)\(ok ? "" : ", NOT OK")" }
}

// -----------------------------------------------------------------------------
// Main export
// -----------------------------------------------------------------------------

final class Capture: NSObject, SCStreamOutput {
    private var stream: SCStream?
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let codec: String
    /// ScreenCaptureKit's deliveries arrive here.
    private let deliveries = DispatchQueue(label: "capture.deliveries")
    /// The frame clock and every writer call run here, so the clock's state needs no lock.
    private let clock = DispatchQueue(label: "capture.clock", qos: .userInteractive)
    /// The newest complete picture, shared between the two queues.
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    // Only touched on `deliveries`.
    private var clockStarted = false
    /// False until the recording indicator has been dealt with: pictures before then may show it.
    private var armed = false
    private let firstFrame = DispatchSemaphore(value: 0)

    // Clock state (only touched on `clock`).
    private var timer: DispatchSourceTimer?
    private var zero: TimeInterval = 0
    private var next = 0
    private var backlog: [(slot: Int, picture: CVPixelBuffer)] = []
    private var appended = 0
    private var dropped = 0
    private var late = 0
    private var lastSlot = -1
    private var lastAppend: TimeInterval?
    private var worstGap: TimeInterval = 0
    private var failed = false

    /// Two seconds of frames may wait for a busy encoder before any is dropped.
    private static let backlogLimit = 120
    /// A frame appended more than this after its slot counts as late.
    private static let lateAfter = 0.008

    /// The run's own processes. Every window of any other process is kept out of the picture
    /// (`hideSystemDrawing`, `keepOut`): the person is at the Mac, and a window of theirs may cross the display.
    private var only: Set<pid_t>?
    private let fps: Int
    private var display: SCDisplay?
    /// The windows left out of the picture now (guarded by `lock`).
    private var excluded: Set<CGWindowID> = []

    /**
     * Starts capturing `display` at its pixel size. Writing begins with the
     * first complete picture; `waitForFirstFrame` returns its uptime, which is
     * frame 0 of the file.
     */
    init?(display id: CGDirectDisplayID, file: URL, cursor: Bool, only: Set<pid_t>? = nil, fps: Int = 60) {
        self.only = only
        self.fps = fps
        let wait = DispatchSemaphore(value: 0)
        var found: SCDisplay?
        SCShareableContent.getWithCompletionHandler { content, _ in
            found = content?.displays.first { $0.displayID == id }
            wait.signal()
        }
        wait.wait()
        // AVAssetWriter refuses a path that exists.
        try? FileManager.default.removeItem(at: file)
        guard let display = found, let writer = try? AVAssetWriter(outputURL: file, fileType: .mov) else { return nil }
        let scale = max(1, (CGDisplayCopyDisplayMode(id)?.pixelWidth ?? display.width) / display.width)
        let config = SCStreamConfiguration()
        config.width = display.width * scale
        config.height = display.height * scale
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.showsCursor = cursor
        config.queueDepth = 8
        // HEVC in hardware holds 60 fps up to 3840 x 2400 (1920 x 1200 points at 2x) on Apple silicon;
        // H.264 only where no hardware HEVC encoder exists.
        let hevc = Capture.hardwareHEVC()
        codec = hevc ? "hevc" : "h264"
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: config.width,
            AVVideoHeightKey: config.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoExpectedSourceFrameRateKey: fps,
                // A key frame every second, so the cutter can seek by time cheaply.
                AVVideoMaxKeyFrameIntervalKey: fps,
                // No B-frames: lower latency, so the encoder keeps up in real time.
                AVVideoAllowFrameReorderingKey: false,
                // About 25 Mbit/s at 2880 x 1800; repeated frames cost almost nothing.
                AVVideoAverageBitRateKey: Int(Double(config.width * config.height) * Double(fps) * 0.08),
                kVTCompressionPropertyKey_RealTime as String: true,
            ],
        ])
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        self.writer = writer
        super.init()
        let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: config, delegate: nil)
        do { try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: deliveries) } catch { return nil }
        var started = true
        stream.startCapture { error in
            started = error == nil
            wait.signal()
        }
        wait.wait()
        guard started else { return nil }
        self.stream = stream
        // Pictures already on their way when Window Server's drawing is excluded still show it; a few
        // frame intervals later (the stream queues 8) the newest one does not, and the clock may start
        // on it. A still screen delivers nothing more, so the clock starts here with the picture in hand.
        self.display = display
        if hideSystemDrawing(stream, on: display) { Thread.sleep(forTimeInterval: 0.25) }
        deliveries.sync {
            armed = true
            lock.lock()
            let ready = latest != nil
            lock.unlock()
            if ready { startClock() }
        }
        print("recording display \(id) at \(config.width)x\(config.height), \(fps) fps, \(codec)")
    }

    /** Blocks until frame 0 is written and returns its uptime, or nil if no picture arrives in `timeout` seconds. */
    func waitForFirstFrame(timeout: TimeInterval) -> TimeInterval? {
        guard firstFrame.wait(timeout: .now() + timeout) == .success else { return nil }
        return clock.sync { zero }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        // Only complete frames carry pixels; idle and blank notices are skipped (the clock repeats the last picture).
        guard type == .screen, buffer.isValid,
              let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              (info[.status] as? Int) == SCFrameStatus.complete.rawValue,
              let picture = CMSampleBufferGetImageBuffer(buffer) else { return }
        lock.lock()
        latest = picture
        lock.unlock()
        if armed { startClock() }
    }

    /** Stops the clock, writes what is waiting, finishes the file and says how it kept time. */
    @discardableResult
    func stop() -> CaptureReport {
        // 1. The clock first: the last tick defines the end of the file.
        clock.sync {
            timer?.cancel()
            timer = nil
            // 2. Give a busy encoder up to five seconds to take the backlog; what it cannot take was dropped.
            let deadline = uptime() + 5
            while !backlog.isEmpty, !failed, uptime() < deadline {
                drain()
                if !backlog.isEmpty { usleep(2000) }
            }
            dropped += backlog.count
            backlog.removeAll()
        }
        // 3. Then the stream, and any delivery still in flight.
        let wait = DispatchSemaphore(value: 0)
        stream?.stopCapture { _ in wait.signal() }
        wait.wait()
        deliveries.sync {}
        return clock.sync {
            if appended > 0 {
                input.markAsFinished()
                // The last frame lasts its full 1/fps s.
                writer.endSession(atSourceTime: CMTime(value: Int64(lastSlot + 1), timescale: CMTimeScale(fps)))
                writer.finishWriting { wait.signal() }
                wait.wait()
                if writer.status != .completed {
                    failed = true
                    print("recording failed: \(writer.error.map { String(describing: $0) } ?? "status \(writer.status.rawValue)")")
                }
            } else {
                print("recording: no frame was captured, so no file was written")
            }
            return CaptureReport(frames: appended, dropped: dropped, late: late, worstGapMs: Int((worstGap * 1000).rounded()), codec: codec, failed: failed, fps: fps)
        }
    }

    // -------------------------------------------------------------------------
    // Helpers
    // -------------------------------------------------------------------------

    /**
     * Takes out of the picture what Window Server draws on a display and no
     * window can cover or match:
     *
     * - the recording indicator, in windows titled StatusIndicator above
     *   every other window, which appear a moment after capture starts (this
     *   waits up to 1.5 s for them);
     * - "underbelly", the shade under the menu bar, 76 points tall. It darkens
     *   a bright desktop picture below the bar, so a covered bar would leave
     *   an edge where its cover ends.
     *
     * False when there was nothing to exclude or the stream refused.
     */
    private func hideSystemDrawing(_ stream: SCStream, on display: SCDisplay) -> Bool {
        var found: [SCWindow] = []
        for _ in 0..<15 {
            found = unwanted()
            if found.contains(where: { $0.title == "StatusIndicator" }) { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard !found.isEmpty else { return false }
        // ponytail: only the windows that exist now. If macOS remakes the indicator mid-recording (it has
        // not been seen to), the dot returns; the recorder re-checks twice a second (`keepOut`).
        return exclude(found, from: stream, on: display)
    }

    /**
     * The recorder calls this twice a second: a window another process
     * has made since the last look is taken out of the picture too. A window
     * that exists is left out before it can be moved onto the display; only
     * one made on the display itself can show, for up to half a second
     * (`leavesOut` then says no).
     */
    func keepOut(only now: Set<pid_t>) {
        only = now
        guard only != nil, let stream, let display else { return }
        let found = unwanted()
        lock.lock()
        let same = Set(found.map(\.windowID)) == excluded
        lock.unlock()
        if !same { _ = exclude(found, from: stream, on: display) }
    }

    /** Whether this window is left out of the picture now. */
    func leavesOut(_ window: CGWindowID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return excluded.contains(window)
    }

    /** What must not be in the picture: Window Server's own drawing, and with `only` every window of a process that is not the run's. */
    private func unwanted() -> [SCWindow] {
        let wait = DispatchSemaphore(value: 0)
        var found: [SCWindow] = []
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: only == nil) { [only] content, _ in
            found = content?.windows.filter {
                // Window Server's own layers, far above and below any app's: a title alone could be anyone's.
                if ($0.title == "StatusIndicator" && $0.windowLayer > 1_000_000) || ($0.title == "underbelly" && $0.windowLayer < -1_000_000) { return true }
                // Another process's window at any level from the ordinary one up (the desktop's picture is below it).
                guard let only, let owner = $0.owningApplication?.processID else { return false }
                return $0.windowLayer >= 0 && !only.contains(owner)
            } ?? []
            wait.signal()
        }
        wait.wait()
        return found
    }

    private func exclude(_ windows: [SCWindow], from stream: SCStream, on display: SCDisplay) -> Bool {
        let wait = DispatchSemaphore(value: 0)
        var done = false
        stream.updateContentFilter(SCContentFilter(display: display, excludingWindows: windows)) { error in
            done = error == nil
            wait.signal()
        }
        wait.wait()
        if done {
            lock.lock()
            excluded = Set(windows.map(\.windowID))
            lock.unlock()
        }
        return done
    }

    /** On `deliveries`, once armed and with a picture in hand: starts the clock, once. */
    private func startClock() {
        guard !clockStarted else { return }
        clockStarted = true
        clock.async { self.begin() }
    }

    /** On `clock`, with the first picture in hand: frame 0 now, then a tick at every 1/fps s after it. */
    private func begin() {
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        zero = uptime()
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: clock)
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        tick()
        timer.resume()
        firstFrame.signal()
    }

    /**
     * Queues every slot that is due (more than one when the tick ran late, so
     * none is skipped), writes what the encoder will take, then re-arms the
     * timer for the next slot's exact time. Absolute deadlines, not a
     * repeating interval, so the ticks cannot drift off the slots.
     */
    private func tick() {
        let now = uptime()
        // A tick that fires a hair early still counts for its slot.
        let due = Int(((now - zero) * Double(fps) + 0.05).rounded(.down))
        lock.lock()
        let picture = latest
        lock.unlock()
        while next <= due, let picture {
            if backlog.count >= Capture.backlogLimit { dropped += 1 } else { backlog.append((next, picture)) }
            next += 1
        }
        drain()
        let at = zero + Double(next) / Double(fps)
        timer?.schedule(deadline: DispatchTime(uptimeNanoseconds: UInt64(at * 1_000_000_000)), repeating: .never, leeway: .nanoseconds(0))
    }

    /** Appends waiting frames while the encoder takes them, keeping the counts. */
    private func drain() {
        while !failed, let (slot, picture) = backlog.first, input.isReadyForMoreMediaData {
            let now = uptime()
            guard adaptor.append(picture, withPresentationTime: CMTime(value: Int64(slot), timescale: CMTimeScale(fps))) else {
                // Said once, as it happens, so the recording can be judged instead of run to no file.
                failed = true
                print("recording stopped taking frames: \(writer.error.map { String(describing: $0) } ?? "status \(writer.status.rawValue)")")
                return
            }
            backlog.removeFirst()
            appended += 1
            lastSlot = slot
            if now - (zero + Double(slot) / Double(fps)) > Capture.lateAfter { late += 1 }
            if let lastAppend { worstGap = max(worstGap, now - lastAppend) }
            lastAppend = now
        }
    }

    /** Whether this Mac has a hardware HEVC encoder. */
    private static func hardwareHEVC() -> Bool {
        var list: CFArray?
        guard VTCopyVideoEncoderList(nil, &list) == noErr, let encoders = list as? [[String: Any]] else { return false }
        return encoders.contains {
            ($0[kVTVideoEncoderList_CodecType as String] as? UInt32) == kCMVideoCodecType_HEVC
                && ($0[kVTVideoEncoderList_IsHardwareAccelerated as String] as? Bool) == true
        }
    }
}

/**
 * The notice's live thumbnail: a small stream of the hidden monitor, two
 * pictures a second at 208 x 130 px (the thumbnail's 52 x 32 pt at 4x, for
 * a sharp 2x screen), with every window that is not the run's left out, as
 * the recorder leaves them out. A picture that arrives while the last is
 * still being turned into an image waits in ScreenCaptureKit's queue of 3,
 * and older ones are dropped there.
 */
final class Thumbnail: NSObject, SCStreamOutput {
    private var stream: SCStream?
    private var display: SCDisplay?
    private var only: Set<pid_t>
    private let queue = DispatchQueue(label: "offscreen.thumbnail", qos: .utility)
    private let deliver: (CGImage) -> Void

    init?(display id: CGDirectDisplayID, only: Set<pid_t>, deliver: @escaping (CGImage) -> Void) {
        self.only = only
        self.deliver = deliver
        super.init()
        let wait = DispatchSemaphore(value: 0)
        var content: SCShareableContent?
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { found, _ in
            content = found
            wait.signal()
        }
        wait.wait()
        guard let found = content?.displays.first(where: { $0.displayID == id }) else { return nil }
        display = found
        let config = SCStreamConfiguration()
        config.width = 208
        config.height = 130
        config.minimumFrameInterval = CMTime(value: 1, timescale: 2)
        config.showsCursor = false
        config.queueDepth = 3
        let stream = SCStream(filter: filter(content), configuration: config, delegate: nil)
        do { try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue) } catch { return nil }
        var started = false
        stream.startCapture { error in
            started = error == nil
            wait.signal()
        }
        wait.wait()
        guard started else { return nil }
        self.stream = stream
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, buffer.isValid,
              let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              (info[.status] as? Int) == SCFrameStatus.complete.rawValue,
              let picture = CMSampleBufferGetImageBuffer(buffer) else { return }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(picture, options: nil, imageOut: &image)
        if let image { deliver(image) }
    }

    /** Called once a second: when the run's processes changed, the picture leaves out everything else again. */
    func keepOut(_ now: Set<pid_t>) {
        guard now != only, let stream else { return }
        only = now
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, _ in
            guard let self else { return }
            stream.updateContentFilter(self.filter(content), completionHandler: nil)
        }
    }

    func stop() {
        let wait = DispatchSemaphore(value: 0)
        stream?.stopCapture { _ in wait.signal() }
        if stream != nil { wait.wait() }
        stream = nil
    }

    private func filter(_ content: SCShareableContent?) -> SCContentFilter {
        let out = content?.windows.filter {
            ($0.title == "StatusIndicator" && $0.windowLayer > 1_000_000) || ($0.title == "underbelly" && $0.windowLayer < -1_000_000)
                || ($0.windowLayer >= 0 && !only.contains($0.owningApplication?.processID ?? 0))
        } ?? []
        return SCContentFilter(display: display!, excludingWindows: out)
    }
}

/** The system's monotonic clock in seconds: the same clock as ProcessInfo.systemUptime in every process, which DIRECTOR_EVENTS lines carry. */
func uptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

/** Rounds to milliseconds, for JSON. */
func round3(_ x: Double) -> Double { (x * 1000).rounded() / 1000 }

/**
 * Saves one picture of `display` at the display's own pixel size, without
 * the pointer, as PNG (or JPEG for a .jpg name). With `only`, every window at
 * the ordinary level or above that belongs to another process is left out, as
 * the recorder leaves it out: the person's own windows, the menu bar's status
 * items, a notification. With `window`, the picture is that one window alone.
 * False when there was no picture.
 */
func screenshot(of display: CGDirectDisplayID, to file: URL, only: Set<pid_t>? = nil, window: CGWindowID? = nil) -> Bool {
    let done = DispatchSemaphore(value: 0)
    var ok = false
    SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, _ in
        guard let found = content?.displays.first(where: { $0.displayID == display }) else {
            done.signal()
            return
        }
        let config = SCStreamConfiguration()
        let filter: SCContentFilter
        if let window {
            guard let one = content?.windows.first(where: { $0.windowID == window }) else {
                done.signal()
                return
            }
            filter = SCContentFilter(desktopIndependentWindow: one)
            let scale = Double(CGDisplayCopyDisplayMode(display)?.pixelWidth ?? found.width) / Double(found.width)
            config.width = Int(one.frame.width * scale)
            config.height = Int(one.frame.height * scale)
        } else {
            // As the recorder leaves them out: the recording indicator, the shade under the menu bar, and with `only` everything not ours.
            let system = content?.windows.filter {
                ($0.title == "StatusIndicator" && $0.windowLayer > 1_000_000) || ($0.title == "underbelly" && $0.windowLayer < -1_000_000)
                    || (only != nil && $0.windowLayer >= 0 && !only!.contains($0.owningApplication?.processID ?? 0))
            } ?? []
            filter = SCContentFilter(display: found, excludingWindows: system)
            let mode = CGDisplayCopyDisplayMode(display)
            config.width = mode?.pixelWidth ?? found.width
            config.height = mode?.pixelHeight ?? found.height
        }
        config.showsCursor = false
        SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { image, _ in
            let jpeg = ["jpg", "jpeg"].contains(file.pathExtension.lowercased())
            if let image, let out = CGImageDestinationCreateWithURL(file as CFURL, (jpeg ? "public.jpeg" : "public.png") as CFString, 1, nil) {
                CGImageDestinationAddImage(out, image, jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary : nil)
                ok = CGImageDestinationFinalize(out)
            }
            done.signal()
        }
    }
    done.wait()
    return ok
}
