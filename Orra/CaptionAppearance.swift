import SwiftUI

/// How large the caption window draws its text. Saved, so the window opens the way the
/// user left it. Standard is the size the window always had.
nonisolated enum CaptionTextSize: String, CaseIterable, Sendable {
    case standard
    case large
    case largest

    static let defaultsKey = "captionTextSize"

    /// The saved size, or Standard while none is saved or the value is unknown.
    static func load(from defaults: UserDefaults = .standard) -> CaptionTextSize {
        defaults.string(forKey: defaultsKey).flatMap(CaptionTextSize.init(rawValue:)) ?? .standard
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }

    /// The size of the line to read, in points, or nil for the system's title 3.
    var mainPoints: Double? {
        switch self {
        case .standard: nil
        case .large: 24
        case .largest: 36
        }
    }

    /// The size of the other lines of a sentence, about three quarters of the main line,
    /// or nil for the system's callout.
    var secondaryPoints: Double? {
        switch self {
        case .standard: nil
        case .large: 18
        case .largest: 27
        }
    }

    /// The size of the notes, the placeholder and the times, one step above the callout
    /// they have in Standard, or nil for the callout. The controls of the top row keep
    /// their size, so they still fit in a narrow window.
    var notePoints: Double? {
        switch self {
        case .standard: nil
        case .large: 16
        case .largest: 20
        }
    }

    /// Room between the lines of a sentence, so large Chinese and Japanese characters do
    /// not crowd the line below.
    var lineSpacing: Double {
        self == .largest ? 4 : 0
    }
}

/// The colors of the caption window. Saved like the text size.
nonisolated enum CaptionStyle: String, CaseIterable, Sendable {
    /// The translucent window of the system.
    case standard
    /// Yellow and white text on an opaque black window.
    case highContrast

    static let defaultsKey = "captionStyle"

    /// The saved style, or Standard while none is saved or the value is unknown.
    static func load(from defaults: UserDefaults = .standard) -> CaptionStyle {
        defaults.string(forKey: defaultsKey).flatMap(CaptionStyle.init(rawValue:)) ?? .standard
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }
}

/// How the caption window draws its sentences: the text size, the style and whether each
/// sentence shows the time it was heard. The window's menu and Settings change the same
/// values, through MeetingCaptions.
nonisolated struct CaptionLook: Equatable, Sendable {
    static let showsTimesKey = "captionShowsTimes"

    var textSize = CaptionTextSize.standard
    var style = CaptionStyle.standard
    /// Off unless the user turns it on.
    var showsTimes = false

    /// The saved look, with the default of each value that was never saved.
    static func load(from defaults: UserDefaults = .standard) -> CaptionLook {
        CaptionLook(textSize: .load(from: defaults), style: .load(from: defaults), showsTimes: defaults.bool(forKey: showsTimesKey))
    }

    func save(to defaults: UserDefaults = .standard) {
        textSize.save(to: defaults)
        style.save(to: defaults)
        defaults.set(showsTimes, forKey: Self.showsTimesKey)
    }

    /// The values for the log, never any text.
    var logDescription: String {
        "\(textSize.rawValue), \(style.rawValue), times \(showsTimes ? "on" : "off")"
    }
}

extension CaptionTextSize {
    /// The name in the window's menu and in Settings.
    var title: LocalizedStringKey {
        switch self {
        case .standard: "Standard"
        case .large: "Large"
        case .largest: "Largest"
        }
    }

    var mainFont: Font {
        mainPoints.map { Font.system(size: $0) } ?? .title3
    }

    var secondaryFont: Font {
        secondaryPoints.map { Font.system(size: $0) } ?? .callout
    }

    var noteFont: Font {
        notePoints.map { Font.system(size: $0) } ?? .callout
    }
}

extension CaptionStyle {
    /// The yellow of the main lines in high contrast, about 15 to 1 against black.
    static let highContrastYellow = Color(red: 1, green: 0xD6 / 255, blue: 0x0A / 255)
    /// Lines still being heard and lines waiting for their translation, about 15 to 1
    /// against black.
    static let highContrastWaiting = Color.white.opacity(0.85)
}
