import Foundation

// Whether an iPhone counts as connected for the mirror target choice. Pure so the rules are testable.
//
// Presence: positive evidence (camera discovery, MJPEG frames, a live WDA session, go-ios `.present`)
// sets it. Only explicit absence clears it: a capture device disconnect or go-ios `.absent`. Missing
// evidence never clears it, because a suspended iPhone path has no frames or WDA, and camera discovery
// sees nothing without camera permission.
//
// Sampled: true only after an authoritative result (positive evidence, a go-ios `.present` or
// `.absent`, a capture device disconnect, or a negative camera check that could see devices), or
// once `sampleFallback` seconds have passed with none, so Android is not blocked forever when there
// is no camera permission and no go-ios. The window must not auto-choose Android before then.

struct IPhonePresenceLatch: Equatable {
    static let sampleFallback: TimeInterval = 6

    private(set) var isSampled = false
    private(set) var isPresent = false
    private let startedAt: TimeInterval

    /// `startedAt` is a monotonic time (systemUptime) at which the wait for a first sample began.
    init(startedAt: TimeInterval) {
        self.startedAt = startedAt
    }

    /// `authoritative`: a false `evidence` came from a check able to see an iPhone (camera authorized
    /// and discovery already running), so it counts as a sample.
    mutating func observe(evidence: Bool, authoritative: Bool) {
        if evidence {
            isPresent = true
            isSampled = true
        } else if authoritative {
            isSampled = true
        }
    }

    mutating func observe(goIOS presence: DevicePresence) {
        switch presence {
        case .present: observe(evidence: true, authoritative: true)
        case .absent: observeAbsence()
        case .unavailable: break    // a failed discovery proves nothing
        }
    }

    mutating func observeAbsence() {
        isSampled = true
        isPresent = false
    }

    mutating func fallBackIfDue(now: TimeInterval) {
        if !isSampled, now - startedAt >= Self.sampleFallback { isSampled = true }
    }
}
