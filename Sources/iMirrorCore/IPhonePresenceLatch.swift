// Whether an iPhone counts as connected for the mirror target choice. Pure so the rule is testable.
//
// Evidence of presence (camera discovery, USB or MJPEG frames, a live WDA session) sets it.
// Only explicit evidence of absence clears it: a capture device disconnect, or go-ios discovery
// reporting no USB device. Missing evidence never clears it, because a suspended iPhone path has no
// frames or WDA, and camera discovery sees nothing without camera permission.

public struct IPhonePresenceLatch: Equatable, Sendable {
    /// False until the first observation; the window must not auto-choose Android before then.
    public private(set) var isSampled = false
    public private(set) var isPresent = false

    public init() {}

    public mutating func observe(evidence: Bool) {
        isSampled = true
        if evidence { isPresent = true }
    }

    public mutating func observeAbsence() {
        isSampled = true
        isPresent = false
    }
}
