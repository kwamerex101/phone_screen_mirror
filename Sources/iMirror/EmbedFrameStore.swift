import CoreImage
import CoreVideo
import Foundation
import ImageIO

/// Newest frame from whichever source is showing (USB pixel buffer or WDA MJPEG
/// image), kept for the embed API. Writers are the USB capture queue and the main
/// thread; readers are the embed server queues. JPEG encoding is lazy and cached
/// per (seq, maxWidth).
final class EmbedFrameStore: @unchecked Sendable {
    struct Info: Equatable {
        let seq: UInt64
        let width: Int
        let height: Int
    }

    private enum Source {
        case pixels(CVPixelBuffer)
        case image(CGImage)
    }

    private struct Waiter {
        let after: UInt64
        let queue: DispatchQueue
        let completion: (UInt64?) -> Void
        let timeout: DispatchWorkItem
    }

    private let lock = NSLock()
    private var source: Source?
    private var currentInfo: Info?
    /// Monotonic across `clear()` so a client's `after` stays comparable.
    private var seq: UInt64 = 0
    private var cache: (seq: UInt64, maxWidth: Int?, data: Data)?
    private var waiters: [UInt64: Waiter] = [:]
    private var nextWaiterID: UInt64 = 0
    private let context = CIContext(options: [.cacheIntermediates: false])

    var info: Info? { lock.lock(); defer { lock.unlock() }; return currentInfo }

    func submit(pixelBuffer: CVPixelBuffer) {
        store(.pixels(pixelBuffer), width: CVPixelBufferGetWidth(pixelBuffer),
              height: CVPixelBufferGetHeight(pixelBuffer))
    }

    func submit(image: CGImage) {
        store(.image(image), width: image.width, height: image.height)
    }

    func clear() {
        lock.lock()
        source = nil
        currentInfo = nil
        cache = nil
        lock.unlock()
    }

    private func store(_ new: Source, width: Int, height: Int) {
        lock.lock()
        seq += 1
        source = new
        currentInfo = Info(seq: seq, width: width, height: height)
        let ready = waiters.filter { $0.value.after < seq }
        for id in ready.keys { waiters[id] = nil }
        let newest = seq
        lock.unlock()
        for waiter in ready.values {
            waiter.timeout.cancel()
            waiter.queue.async { waiter.completion(newest) }
        }
    }

    /// Calls `completion` on `queue` with the newest seq once it exceeds `after`, or
    /// with nil after `timeout`. Never blocks the caller.
    func waitForFrame(after: UInt64, timeout: TimeInterval, queue: DispatchQueue,
                      completion: @escaping (UInt64?) -> Void) {
        lock.lock()
        if let info = currentInfo, info.seq > after {
            lock.unlock()
            queue.async { completion(info.seq) }
            return
        }
        nextWaiterID += 1
        let id = nextWaiterID
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let waiter = self.waiters.removeValue(forKey: id)
            self.lock.unlock()
            waiter?.queue.async { waiter?.completion(nil) }
        }
        waiters[id] = Waiter(after: after, queue: queue, completion: completion, timeout: item)
        lock.unlock()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout, execute: item)
    }

    /// Encodes (or returns the cached) JPEG of the newest frame, downscaled so its
    /// width is at most `maxWidth`; never upscaled. Blocks on the encode, so call
    /// off the main thread.
    func jpeg(maxWidth: Int?, quality: Double = 0.7) -> (seq: UInt64, data: Data)? {
        lock.lock()
        guard let source, let info = currentInfo else { lock.unlock(); return nil }
        if let cache, cache.seq == info.seq, cache.maxWidth == maxWidth {
            lock.unlock()
            return (cache.seq, cache.data)
        }
        lock.unlock()

        var image: CIImage
        switch source {
        case .pixels(let buffer): image = CIImage(cvPixelBuffer: buffer)
        case .image(let cg): image = CIImage(cgImage: cg)
        }
        if let maxWidth, maxWidth < info.width {
            let scale = CGFloat(maxWidth) / CGFloat(info.width)
            image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale),
                                      highQualityDownsample: true)
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let data = context.jpegRepresentation(
                of: image, colorSpace: space,
                options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality])
        else { return nil }

        lock.lock()
        if currentInfo?.seq == info.seq { cache = (info.seq, maxWidth, data) }
        lock.unlock()
        return (info.seq, data)
    }
}
