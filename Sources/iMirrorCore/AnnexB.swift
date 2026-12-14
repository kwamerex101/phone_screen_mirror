// Annex-B H.264 helpers: split a byte stream on start codes, pick out SPS and PPS,
// and rewrite to AVCC (4-byte big-endian length prefixes) for VideoToolbox.
// Pure so it is unit-testable without any framework.

import Foundation

public enum AnnexB {
    /// H.264 NAL unit types used here.
    public static let spsType: UInt8 = 7
    public static let ppsType: UInt8 = 8

    /// Splits on 3-byte (`00 00 01`) and 4-byte (`00 00 00 01`) start codes. The returned
    /// units carry no start code. Empty units and bytes before the first start code are dropped.
    public static func nalUnits(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var starts: [(codeStart: Int, payloadStart: Int)] = []
        var i = 0
        while i + 2 < bytes.count {
            if bytes[i + 2] > 1 {
                i += 3
            } else if bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
                // A zero byte right before `00 00 01` belongs to a 4-byte start code.
                let codeStart = (i > 0 && bytes[i - 1] == 0) ? i - 1 : i
                starts.append((codeStart, i + 3))
                i += 3
            } else {
                i += 1
            }
        }
        var units: [Data] = []
        for (index, start) in starts.enumerated() {
            let end = index + 1 < starts.count ? starts[index + 1].codeStart : bytes.count
            if end > start.payloadStart {
                units.append(Data(bytes[start.payloadStart..<end]))
            }
        }
        return units
    }

    /// The first SPS (type 7) and PPS (type 8) in an Annex-B buffer, without start codes.
    public static func parameterSets(_ data: Data) -> (sps: Data, pps: Data)? {
        var sps: Data?
        var pps: Data?
        for nal in nalUnits(data) {
            guard let header = nal.first else { continue }
            switch header & 0x1f {
            case spsType where sps == nil: sps = nal
            case ppsType where pps == nil: pps = nal
            default: break
            }
        }
        guard let sps, let pps else { return nil }
        return (sps, pps)
    }

    /// Rewrites Annex-B to AVCC: each NAL unit prefixed by its 4-byte big-endian length.
    public static func toAVCC(_ data: Data) -> Data {
        var out = Data()
        for nal in nalUnits(data) {
            let length = UInt32(nal.count)
            out.append(contentsOf: [UInt8(length >> 24), UInt8((length >> 16) & 0xff),
                                    UInt8((length >> 8) & 0xff), UInt8(length & 0xff)])
            out.append(nal)
        }
        return out
    }
}
