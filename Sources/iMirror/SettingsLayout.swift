import Foundation

/// Which Settings group comes first and how each is headed. The active phone's group leads with the
/// large title; with the iPhone (or nothing) active the layout is the original one.
struct SettingsLayout: Equatable {
    enum Group: Equatable { case iPhone, android }

    struct Heading: Equatable {
        let text: String
        /// Large title style (true) or small section heading (false).
        let isTitle: Bool
    }

    static let androidIntro = "iMirror mirrors this phone with scrcpy over adb."
    static let iPhoneInactivePreview = "Not active while an Android phone is mirrored."

    let androidActive: Bool

    var order: [Group] { androidActive ? [.android, .iPhone] : [.iPhone, .android] }

    var showsAndroidIntro: Bool { androidActive }

    func heading(_ group: Group) -> Heading {
        switch (group, androidActive) {
        case (.iPhone, false): return Heading(text: "iPhone mode", isTitle: true)
        case (.iPhone, true): return Heading(text: "iPhone", isTitle: false)
        case (.android, true): return Heading(text: "Android phone", isTitle: true)
        case (.android, false): return Heading(text: "Android", isTitle: false)
        }
    }
}
