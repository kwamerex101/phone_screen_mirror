import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import iMirrorCore

enum H264DecoderError: Error, Equatable {
    case missingParameterSets
    case formatDescription(OSStatus)
    case sessionCreate(OSStatus)
    case decode(OSStatus)
    case sampleBuffer(OSStatus)
}

/// Decodes scrcpy's H.264 (Annex-B) into BGRA pixel buffers with VideoToolbox.
/// All state lives on one private serial queue; `onFrame` and `onFailure` are
/// delivered on it, so consumers must only retain or hop off quickly.
final class H264Decoder {
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    var onFailure: ((Error) -> Void)?

    private static let maxConsecutiveErrors = 3

    private let queue = DispatchQueue(label: "imirror.h264.decoder", qos: .userInitiated)
    private var session: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private var currentSPS: Data?
    private var waitingForKey = true
    private var consecutiveErrors = 0
    private var generation = 0

    /// Number of decompression sessions built so far. Lets tests tell a rebuild from a reuse.
    var sessionGeneration: Int { queue.sync { generation } }

    /// Dimensions the decoder reports from its format description (may be macroblock padded).
    var formatDimensions: CMVideoDimensions? {
        queue.sync { formatDescription.map { CMVideoFormatDescriptionGetDimensions($0) } }
    }

    /// Feeds an Annex-B config packet (SPS + PPS). A config whose SPS matches the current
    /// one is ignored; a different SPS rebuilds the session and waits for the next key frame.
    func configure(config: Data) throws {
        try queue.sync {
            guard let sets = AnnexB.parameterSets(config) else {
                throw H264DecoderError.missingParameterSets
            }
            if session != nil, sets.sps == currentSPS { return }
            try rebuild(sps: sets.sps, pps: sets.pps)
        }
    }

    func decode(packet: Data, pts: UInt64?, isKey: Bool) {
        queue.async { [self] in
            guard let session, let formatDescription else { return }
            if waitingForKey {
                guard isKey else { return }
                waitingForKey = false
            }
            do {
                let sample = try makeSampleBuffer(packet: packet, pts: pts, format: formatDescription)
                let status = VTDecompressionSessionDecodeFrame(
                    session, sampleBuffer: sample, flags: [], infoFlagsOut: nil
                ) { [weak self] status, _, imageBuffer, presentationTime, _ in
                    self?.queue.async {
                        self?.handleOutput(status: status, image: imageBuffer, time: presentationTime)
                    }
                }
                if status != noErr { recordError(H264DecoderError.decode(status)) }
            } catch {
                recordError(error)
            }
        }
    }

    func invalidate() {
        queue.sync {
            tearDownSession()
            currentSPS = nil
            onFrame = nil
            onFailure = nil
        }
    }

    deinit { tearDownSession() }

    // MARK: - Queue-confined helpers

    private func tearDownSession() {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDescription = nil
    }

    private func rebuild(sps: Data, pps: Data) throws {
        var format: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsBuffer in
            pps.withUnsafeBytes { ppsBuffer in
                let pointers = [
                    spsBuffer.bindMemory(to: UInt8.self).baseAddress!,
                    ppsBuffer.bindMemory(to: UInt8.self).baseAddress!,
                ]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &format
                )
            }
        }
        guard status == noErr, let format else { throw H264DecoderError.formatDescription(status) }

        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
        ]
        var newSession: VTDecompressionSession?
        let createStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: format,
            decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        guard createStatus == noErr, let newSession else {
            throw H264DecoderError.sessionCreate(createStatus)
        }
        VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)

        tearDownSession()
        session = newSession
        formatDescription = format
        currentSPS = sps
        waitingForKey = true
        consecutiveErrors = 0
        generation += 1
    }

    private func makeSampleBuffer(packet: Data, pts: UInt64?, format: CMVideoFormatDescription) throws -> CMSampleBuffer {
        let avcc = AnnexB.toAVCC(packet)
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: avcc.count, flags: 0, blockBufferOut: &block
        )
        guard status == noErr, let block else { throw H264DecoderError.sampleBuffer(status) }
        status = avcc.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(
                with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count
            )
        }
        guard status == noErr else { throw H264DecoderError.sampleBuffer(status) }

        // scrcpy timestamps are microseconds.
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: pts.map { CMTime(value: CMTimeValue($0), timescale: 1_000_000) } ?? .invalid,
            decodeTimeStamp: .invalid
        )
        var size = avcc.count
        var sample: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample
        )
        guard status == noErr, let sample else { throw H264DecoderError.sampleBuffer(status) }
        return sample
    }

    private func handleOutput(status: OSStatus, image: CVImageBuffer?, time: CMTime) {
        guard status == noErr, let image else {
            recordError(H264DecoderError.decode(status))
            return
        }
        consecutiveErrors = 0
        onFrame?(image, time)
    }

    private func recordError(_ error: Error) {
        consecutiveErrors += 1
        if consecutiveErrors == Self.maxConsecutiveErrors {
            onFailure?(error)
        }
    }
}
