import Foundation
import iMirrorCore

/// Decides which phone the main window mirrors and drives the switch between the iPhone path and an
/// Android session through injected closures, so the rules are testable without AppKit or hardware.
///
/// Main thread only. The iPhone path is assumed running at creation (the app starts it at launch),
/// so with no Android phone connected the coordinator never calls any closure and the iPhone path
/// behaves exactly as before. A nil choice (nothing connected) keeps the iPhone path running: its
/// empty state is the app's empty state.
final class MirrorTargetCoordinator {
    static let defaultsKey = "imirror.mirrorTarget"

    /// The user's last toolbar choice, persisted as JSON under `defaultsKey`.
    private(set) var preferred: MirrorTarget?
    /// The target `chooseTarget` picked from the latest presence, nil when nothing is connected.
    private(set) var active: MirrorTarget?
    /// Targets the toolbar switch lists: the iPhone when present, then ready Android phones by serial.
    private(set) var available: [MirrorTarget] = []
    /// Called after `active` or `available` changes.
    var onChange: (() -> Void)?

    var isAndroidActive: Bool { runningAndroid != nil }

    private let defaults: UserDefaults
    private let startIPhone: () -> Void
    private let stopIPhone: () -> Void
    private let startAndroid: (String) -> Void
    private let stopAndroid: () -> Void

    private var iPhonePresent = false
    /// Until iPhone presence has been sampled once, Android is never auto-chosen (no double switch at launch).
    private var iPhoneSampled = false
    private var androids: [AndroidDevice] = []
    private var iPhoneRunning = true
    private var runningAndroid: String?

    init(defaults: UserDefaults = .standard,
         startIPhone: @escaping () -> Void,
         stopIPhone: @escaping () -> Void,
         startAndroid: @escaping (String) -> Void,
         stopAndroid: @escaping () -> Void) {
        self.defaults = defaults
        self.startIPhone = startIPhone
        self.stopIPhone = stopIPhone
        self.startAndroid = startAndroid
        self.stopAndroid = stopAndroid
        if let data = defaults.data(forKey: Self.defaultsKey) {
            preferred = try? JSONDecoder().decode(MirrorTarget.self, from: data)
        }
    }

    func update(iPhonePresent present: Bool) {
        guard present != iPhonePresent || !iPhoneSampled else { return }
        iPhoneSampled = true
        iPhonePresent = present
        reconcile()
    }

    func update(androids devices: [AndroidDevice]) {
        guard devices != androids else { return }
        androids = devices
        reconcile()
    }

    /// A toolbar choice: remembered and applied at once if that target is connected.
    func select(_ target: MirrorTarget) {
        preferred = target
        do {
            defaults.set(try JSONEncoder().encode(target), forKey: Self.defaultsKey)
        } catch {
            NSLog("iMirror: could not store the mirror target preference: \(error.localizedDescription)")
        }
        reconcile()
    }

    private func reconcile() {
        let choice = iPhoneSampled
            ? chooseTarget(iPhonePresent: iPhonePresent, androids: androids, preferred: preferred)
            : nil
        let ready = androids.filter { $0.state == .device }.sorted { $0.serial < $1.serial }
        let targets = (iPhonePresent ? [MirrorTarget.iPhone] : [])
            + ready.map { MirrorTarget.android(serial: $0.serial, model: $0.model) }

        if case .android(let serial, _)? = choice {
            if runningAndroid != serial {
                // One source at a time: the current one stops before the next starts.
                if iPhoneRunning {
                    iPhoneRunning = false
                    stopIPhone()
                }
                if runningAndroid != nil { stopAndroid() }
                runningAndroid = serial
                startAndroid(serial)
            }
        } else {
            if runningAndroid != nil {
                runningAndroid = nil
                stopAndroid()
            }
            if !iPhoneRunning {
                iPhoneRunning = true
                startIPhone()
            }
        }

        guard choice != active || targets != available else { return }
        active = choice
        available = targets
        onChange?()
    }
}

/// How a string from `PreviewView.onType` reaches an Android phone: special keys become keycodes,
/// printable text is injected as text, and keys with no Android equivalent are dropped.
enum AndroidTypedInput: Equatable {
    case key(AndroidKey)
    case text(String)
    case ignored

    static func classify(_ typed: String) -> AndroidTypedInput {
        switch typed {
        case "": return .ignored
        case "\u{8}": return .key(.del)
        case "\n", "\r": return .key(.enter)
        case "\t": return .key(.tab)
        case "\u{1B}": return .key(.escape)
        default: break
        }
        if typed.unicodeScalars.count == 1, let scalar = typed.unicodeScalars.first {
            switch Int(scalar.value) {
            case 0xF700: return .key(.dpadUp)      // NSUpArrowFunctionKey
            case 0xF701: return .key(.dpadDown)    // NSDownArrowFunctionKey
            case 0xF702: return .key(.dpadLeft)    // NSLeftArrowFunctionKey
            case 0xF703: return .key(.dpadRight)   // NSRightArrowFunctionKey
            case 0xF704...0xF8FF: return .ignored  // other AppKit function keys
            case 0x7F: return .ignored             // forward delete has no AndroidKey case
            case ..<0x20: return .ignored          // other control characters
            default: break
            }
        }
        return .text(typed)
    }
}
