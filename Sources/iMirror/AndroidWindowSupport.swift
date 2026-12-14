import AVFoundation
import CoreGraphics
import CoreMedia
import CoreMediaIO
import Foundation

// Small pieces the main window uses to show an Android phone: the user-visible status wording, the
// sample buffer wrapper for `AVSampleBufferDisplayLayer`, and a passive iPhone presence check that
// keeps working while the iPhone path is stopped.

/// Embed scrolls and short drags arrive as a start and an end point. Replayed as-is they finish in one
/// paced step (a fling), so they are spread over evenly spaced points first.
enum AndroidEmbedPath {
    static let steps = 12

    /// `count` points from `start` to `end`, both included. A count below 2 is treated as 2.
    static func interpolated(from start: CGPoint, to end: CGPoint, count: Int) -> [CGPoint] {
        let n = max(count, 2)
        return (0..<n).map { i in
            let t = CGFloat(i) / CGFloat(n - 1)
            return CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
        }
    }

    /// A two-point path becomes `count` interpolated points; any other path is returned unchanged.
    static func densified(_ path: [CGPoint], count: Int = steps) -> [CGPoint] {
        guard path.count == 2, count > 2 else { return path }
        return interpolated(from: path[0], to: path[1], count: count)
    }
}

enum AndroidStatusText {
    static let adbMissing = "Install adb to mirror Android: brew install --cask android-platform-tools"
    static let unauthorized = "Accept USB debugging on the phone"
    static let lost = "Lost connection to the phone"
    static let serverMissing = "scrcpy server not found: run scripts/fetch-scrcpy-server.sh"

    /// The status line for the active Android phone; nil when there is nothing to say.
    static func line(for status: AndroidMirrorController.Status, model: String) -> String? {
        switch status {
        case .adbMissing: return adbMissing
        case .serverMissing: return serverMissing
        case .unauthorized: return unauthorized
        case .lost: return lost
        case .connecting: return "Connecting to \(model)…"
        case .live: return "Mirroring \(model) over USB. Turn on Control to drive it."
        case .idle: return nil
        }
    }

    /// The Settings status line for the active Android phone.
    static func settingsLine(for status: AndroidMirrorController.Status, model: String) -> String {
        if case .live = status { return "Mirroring \(model) over USB" }
        return line(for: status, model: model) ?? "Connecting to \(model)…"
    }

    /// Empty-state title and hint while the Android phone shows no picture.
    static func emptyState(for status: AndroidMirrorController.Status, model: String) -> (title: String, hint: String) {
        switch status {
        case .adbMissing: return ("adb not found", adbMissing)
        case .serverMissing: return ("Cannot mirror \(model)", serverMissing)
        case .unauthorized: return (unauthorized, "Unlock the phone and allow USB debugging for this Mac.")
        case .lost: return (lost, "Check the cable and unlock the phone, then retry.")
        case .connecting, .idle, .live: return ("Connecting to \(model)", "Keep the phone unlocked.")
        }
    }
}

/// Wraps a decoded frame for `AVSampleBufferDisplayLayer`, marked to display at once (no timing).
func makeImmediateSampleBuffer(from pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
    var format: CMVideoFormatDescription?
    guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
                                                       formatDescriptionOut: &format) == noErr,
          let format else { return nil }
    var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
                                                   formatDescription: format, sampleTiming: &timing,
                                                   sampleBufferOut: &sample) == noErr,
          let sample else { return nil }
    if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
       CFArrayGetCount(attachments) > 0 {
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }
    return sample
}

/// Whether macOS currently publishes an iPhone screen capture device (the same discovery
/// `USBVideoCapture` uses). Passive: it never opens a capture session and never asks for camera
/// access, so it can run while the iPhone path is stopped. Main thread only.
final class IPhoneCapturePresence {
    private var discovery: AVCaptureDevice.DiscoverySession?
    private var timer: Timer?

    /// Calls `tick` every `interval` seconds on the main run loop until `stop()`.
    func start(interval: TimeInterval, tick: @escaping () -> Void) {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { _ in tick() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        discovery = nil
    }

    /// `sawIPhone` is false without camera permission (the device list is not visible then).
    /// `authoritative` is true only when a false result means something: camera authorized and the
    /// discovery session created on an earlier call (CMIO publishes devices asynchronously).
    func check() -> (sawIPhone: Bool, authoritative: Bool) {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return (false, false) }
        let warm = discovery != nil
        if discovery == nil {
            // Same process-wide opt-in USBVideoCapture sets; CMIO then publishes iOS screens.
            var address = CMIOObjectPropertyAddress(
                mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
            var allow: UInt32 = 1
            let code = CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address,
                                                0, nil, UInt32(MemoryLayout<UInt32>.size), &allow)
            guard code == 0 else { return (false, false) }
            discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .muxed,
                                                         position: .unspecified)
        }
        return (discovery?.devices.isEmpty == false, warm)
    }
}
