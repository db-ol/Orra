import SwiftUI

/// The try box of the welcome window: what the box under "Orra is ready" shows for the
/// user's first dictation. The dictation is the real one, with the talk key, the keyboard
/// tap, the microphone, the speech model and the rules. Only its last step differs: while
/// the welcome window takes dictations, see WelcomeWindow.takeDictation(_:), the text
/// comes here in place of the paste, as the change box of Projects gets it, so it shows
/// whatever has the focus in the window and never touches the clipboard.
///
/// The box follows the cues the controller sends for the recording indicator. The text
/// stays in memory here until the window closes, and is never logged or saved.
@Observable
final class WelcomeTryBox {
    enum Phase: Equatable {
        /// Nothing dictated yet, or the window was closed since.
        case idle
        /// The microphone records. `handsFree` when a press of the key finishes it, also
        /// while the talk key works by holding.
        case listening(handsFree: Bool)
        case transcribing
        /// The text of the latest dictation.
        case result(String)
        /// A dictation ended without text. The message says why, when there is a reason.
        case missed(String?)
    }

    private(set) var phase: Phase = .idle
    /// The latest text the box took, so closing the window can have the controller forget
    /// it, see PushToTalkController.forgetLastDictation(_:).
    @ObservationIgnored private(set) var lastText: String?

    /// Whether the box follows a dictation that has not ended.
    private var isUnderWay: Bool {
        switch phase {
        case .listening, .transcribing: true
        case .idle, .result, .missed: false
        }
    }

    /// Follows a cue of the controller. `takes` is whether the welcome window takes
    /// dictations right now. A dictation that starts while it does not, such as one into
    /// another app, never moves the box. One the box follows is followed to its end, also
    /// when the user leaves the window meanwhile, so the box never stays at Listening. It
    /// then shows the reason when the dictation gave no text, and is empty again when the
    /// text went into the other app.
    func handle(_ cue: DictationCue, takes: Bool) {
        switch cue {
        case .listening:
            if takes { phase = .listening(handsFree: false) }
        case .handsFree:
            if takes { phase = .listening(handsFree: true) }
        case .transcribing:
            if takes || isUnderWay { phase = .transcribing }
        case .finished(let message):
            // The cue that follows a text the box took finds a result, which stays.
            if isUnderWay {
                // Without a reason while the window no longer takes dictations, the text
                // was pasted into the app the user went to, so nothing was missed.
                phase = message == nil && !takes ? .idle : .missed(message)
            } else if takes, let message, phase == .idle || isMissed {
                // A press that never got to record, with its reason.
                phase = .missed(message)
            }
        case .stoppedAtLimit(let message):
            if isUnderWay { phase = .missed(message) }
        case .recordingStopped, .limitNear:
            break
        }
    }

    private var isMissed: Bool {
        if case .missed = phase { true } else { false }
    }

    /// Shows the text of a dictation in place of what the box showed.
    func take(_ text: String) {
        lastText = text
        phase = .result(text)
    }

    /// Empties the box when the window closes, and returns the latest text it took.
    @discardableResult
    func clear() -> String? {
        let text = lastText
        lastText = nil
        phase = .idle
        return text
    }
}

/// The sentence the try box offers to read. It follows the dictation language, since that
/// is what the speech model expects, not the language of the interface, and is never
/// translated. Each is a sentence the rule steps leave as it is: no number, no filler, no
/// repeat and no spelled letters, so what shows is what was said.
nonisolated enum TryExample {
    /// The mix of Chinese and English that Orra is made for.
    static let chinese = "明天的 meeting 改到下午了，我晚点把 agenda 发给大家。"
    static let japanese = "明日の会議は午後に変わりました。あとでメールを送ります。"
    static let spanish = "La reunión de mañana se pasó a la tarde. Luego les mando la agenda."
    static let english = "The meeting moved to tomorrow afternoon. I will send the agenda later."

    /// `ownLanguage` is the user's language among the dictation languages, see OwnLanguage,
    /// and `picked` whether the user picked a dictation language. A user with neither
    /// dictates in Chinese and English only because that is where Orra starts, so they
    /// get the English sentence.
    static func sentence(language: DictationLanguage, ownLanguage: DictationLanguage?, picked: Bool) -> String {
        if ownLanguage == nil, !picked {
            return english
        }
        return switch language {
        case .chinese: chinese
        case .japanese: japanese
        case .spanish: spanish
        }
    }
}

/// The try box under "Orra is ready": how to use the talk key in its mode, a sentence to
/// read, and the box that shows what Orra heard.
struct TryBoxView: View {
    let pushToTalk: PushToTalkController
    let tryBox: WelcomeTryBox
    @Environment(\.interfaceLocale) private var interfaceLocale

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: pushToTalk.talkHint(in: interfaceLocale))
                .fixedSize(horizontal: false, vertical: true)
            Text("Read this aloud, or say anything you like:")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: TryExample.sentence(
                language: pushToTalk.dictationLanguage,
                ownLanguage: OwnLanguage.current(),
                picked: DictationLanguagePreference.isPicked()
            ))
            .font(.title3.weight(.medium))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            box
                .padding(10)
                .frame(maxWidth: .infinity, minHeight: 64, alignment: .topLeading)
                .background(.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.separator))
                // A group with a name, so VoiceOver still reads the text, the reason and
                // the button inside it.
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Your first dictation")
                .padding(.top, 2)
            if case .result = tryBox.phase {
                Text("That is all. In any other app, the text goes where you are typing.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: tryBox.phase) { _, phase in
            // VoiceOver hears the text, which appears without the focus moving.
            if case .result(let text) = phase {
                AccessibilityNotification.Announcement(text).post()
            }
        }
    }

    @ViewBuilder private var box: some View {
        switch tryBox.phase {
        case .idle:
            Text("What you say appears here.")
                .foregroundStyle(.tertiary)
        case .listening(let handsFree):
            VStack(alignment: .leading, spacing: 4) {
                Text("Listening…")
                    .font(.headline)
                if handsFree || pushToTalk.talkMode != .hold {
                    Text("Press the key again when you are done.")
                } else {
                    Text("Let go of the key when you are done.")
                }
            }
        case .transcribing:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Transcribing…")
            }
        case .result(let text):
            Text(verbatim: text)
                .font(.title3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        case .missed(let message):
            VStack(alignment: .leading, spacing: 4) {
                if let message {
                    // From the controller, in the language Orra started with.
                    Text(verbatim: message)
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    if let notice = pushToTalk.microphoneNotice {
                        Text(verbatim: notice)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("Check that the bars at the bottom of the screen move while you speak, then try again.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if pushToTalk.suggestsSoundSettings {
                        Button("Open Sound Settings…") {
                            pushToTalk.openSoundSettings()
                        }
                    }
                } else {
                    // How to talk is the first line of the block, right above.
                    Text("Orra did not catch that.")
                        .font(.headline)
                }
            }
        }
    }
}
