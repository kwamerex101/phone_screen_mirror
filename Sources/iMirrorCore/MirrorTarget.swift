// Which phone the mirror window shows, and the rule for picking one when several
// are connected. Pure so the choice is unit-testable without hardware.

import Foundation

public enum MirrorTarget: Equatable, Codable, Sendable {
    case iPhone
    case android(serial: String, model: String)
}

/// Spec rules: only `.device` Androids count; with both kinds present the preferred
/// target wins if still connected, else the iPhone; among Androids the preferred
/// serial wins, else the lowest serial; nothing connected gives nil.
public func chooseTarget(iPhonePresent: Bool,
                         androids: [AndroidDevice],
                         preferred: MirrorTarget?) -> MirrorTarget? {
    let ready = androids.filter { $0.state == .device }.sorted { $0.serial < $1.serial }
    if case .android(let serial, _)? = preferred,
       let match = ready.first(where: { $0.serial == serial }) {
        return .android(serial: match.serial, model: match.model)
    }
    if iPhonePresent { return .iPhone }
    return ready.first.map { .android(serial: $0.serial, model: $0.model) }
}
