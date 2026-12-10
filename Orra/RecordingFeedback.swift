import AppKit
import Observation

/// Shows the recording indicator and plays the start and stop sounds, following the
/// controller's cues. Settings can turn either off.
///
/// The indicator shows white bars that move with the voice while Orra listens, with how to
/// finish during a hands free dictation, a slow wave of the same bars while it transcribes,
/// and for a few seconds the reason when a hold ends without a paste. In the last seconds
/// before the recording limit, the seconds left show next to the bars. Next to the bars of a
/// dictation of the translation key, a small badge says that it will be translated. While
/// Show text while you speak is on, the speech model's text shows above the bars as the
/// user speaks, and stays as it was until the paste. In between, while
/// Orra can dictate, a small bar at the bottom of the screen shows that it is ready, unless
/// Settings turns it off.
@Observable
final class RecordingFeedback {
    /// What the indicator shows.
    nonisolated enum Display: Equatable, Sendable {
        case listening
        /// The bars during a hands free dictation, with how to finish it.
        case handsFree(finishHint: String)
        case transcribing
        case message(String)
        /// The small bar while Orra waits. Only ever presented, never in `display`.
        case idle

        /// Whether the level meter shows.
        var showsMeter: Bool {
            switch self {
            case .listening, .handsFree: true
            case .transcribing, .message, .idle: false
            }
        }
    }

    nonisolated enum Sound: Equatable, Sendable {
        case start
        case stop
    }

    /// What the indicator shows, or nil while there is nothing to show.
    private(set) var display: Display?
    /// The direction of the dictation on screen when the translation key started it, so
    /// the indicator shows the badge, from its listening cue until it finishes. Nil for a
    /// dictation of the talk key.
    private(set) var translation: TranslationCue?
    /// The microphone level for the meter, from 0 to 1, falling slowly after a peak.
    private(set) var level = 0.0
    /// The whole seconds left before the recording limit stops the dictation on screen,
    /// from its limitNear cue until it stops recording. Nil otherwise.
    private(set) var secondsLeft: Int?
    /// The speech model's text of the dictation on screen while the user speaks, which the
    /// indicator shows above the bars, see LiveDictation. Nil while there is none, and from
    /// the end of the dictation on. In memory only, never logged or saved.
    private(set) var liveText: LiveText?
    /// Told when the text above the bars appears and when it goes, so the notice of a
    /// learned word steps aside meanwhile. AppDelegate sets it.
    @ObservationIgnored var onLiveTextShown: (Bool) -> Void = { _ in }
    /// The indicator and the idle bar as the one choice Settings shows. Setting it saves once
    /// and updates the panel once.
    var onScreenHint: OnScreenHint {
        didSet {
            guard onScreenHint != oldValue else { return }
            savePreferences()
            present(presented)
            updateLevelTask()
        }
    }
    var showsIndicator: Bool {
        onScreenHint.showsIndicator
    }
    var showsIdleBar: Bool {
        onScreenHint.showsIdleBar
    }
    /// True while the pointer is over the idle bar, which then shows how to talk.
    var pointerIsOverIdleBar = false
    /// Whether a hold would dictate: the talk key is watched and the model is loaded.
    /// AppDelegate keeps it current. The idle bar shows only then, so it never says Orra
    /// is ready when it is not.
    var canDictate = false {
        didSet {
            guard canDictate != oldValue else { return }
            present(presented)
        }
    }

    /// What the panel shows: the indicator, or the idle bar when the indicator has nothing
    /// to show and Orra can dictate.
    var presented: Display? {
        (showsIndicator ? display : nil) ?? (showsIdleBar && canDictate ? .idle : nil)
    }

    /// The hint the idle bar shows, such as "Hold right Control to talk".
    @ObservationIgnored let holdHint: () -> String
    var playsSounds: Bool {
        didSet {
            guard playsSounds != oldValue else { return }
            savePreferences()
        }
    }

    @ObservationIgnored private let inputLevel: () -> Float
    @ObservationIgnored private let present: (Display?) -> Void
    @ObservationIgnored private let play: (Sound) -> Void
    @ObservationIgnored private let save: (FeedbackPreference.Values) -> Void
    @ObservationIgnored private let messageDuration: Duration
    @ObservationIgnored private let limitMessageDuration: Duration
    @ObservationIgnored private let levelInterval: Duration
    @ObservationIgnored private var levelTask: Task<Void, Never>?
    @ObservationIgnored private var hideTask: Task<Void, Never>?
    @ObservationIgnored private var countdownTask: Task<Void, Never>?

    /// - Parameters:
    ///   - preferences: Whether the indicator shows and the sounds play, as saved.
    ///   - inputLevel: The peak of the latest audio while recording. Read about 30 times a
    ///     second while the indicator listens.
    ///   - present: Shows the indicator, or hides it for nil. Tests pass fakes, so they
    ///     never open a window.
    ///   - play: Plays a sound. Tests pass fakes.
    ///   - save: Saves the preferences after a change.
    ///   - holdHint: How to talk, for the idle bar.
    ///   - messageDuration: How long a message stays.
    ///   - limitMessageDuration: How long the message after a stop at the recording limit
    ///     stays, unless the controller dismisses it sooner.
    ///   - levelInterval: How often the meter reads the level.
    init(
        preferences: FeedbackPreference.Values,
        inputLevel: @escaping () -> Float,
        present: @escaping (Display?) -> Void,
        play: @escaping (Sound) -> Void,
        save: @escaping (FeedbackPreference.Values) -> Void,
        holdHint: @escaping () -> String = { "" },
        messageDuration: Duration = .seconds(4),
        limitMessageDuration: Duration = RecordingLimits.noticeWindow,
        levelInterval: Duration = .milliseconds(33)
    ) {
        onScreenHint = OnScreenHint(preferences)
        playsSounds = preferences.playsSounds
        self.inputLevel = inputLevel
        self.holdHint = holdHint
        self.present = present
        self.play = play
        self.save = save
        self.messageDuration = messageDuration
        self.limitMessageDuration = limitMessageDuration
        self.levelInterval = levelInterval
    }

    /// The app's feedback: the floating panel and the system's Tink and Pop sounds.
    static func live(inputLevel: @escaping () -> Float, holdHint: @escaping () -> String) -> RecordingFeedback {
        let panel = RecordingIndicatorPanel()
        let sounds = DictationSounds()
        let feedback = RecordingFeedback(
            preferences: FeedbackPreference.load(),
            inputLevel: inputLevel,
            present: { panel.present($0) },
            play: { sounds.play($0) },
            save: { FeedbackPreference.save($0) },
            holdHint: holdHint
        )
        panel.feedback = feedback
        panel.prepare()
        return feedback
    }

    func handle(_ cue: DictationCue) {
        switch cue {
        case .listening(let translation):
            if playsSounds {
                play(.start)
            }
            // A new dictation never shows the text of an earlier one.
            if display?.showsMeter != true {
                showLiveText(nil)
            }
            self.translation = translation
            show(.listening)
        case .handsFree(let hint, let translation):
            self.translation = translation
            // A hold that turned hands free has played the start sound already.
            if playsSounds, display?.showsMeter != true {
                play(.start)
            }
            if display?.showsMeter != true {
                showLiveText(nil)
            }
            show(.handsFree(finishHint: hint))
        case .transcribing:
            show(.transcribing)
        case .recordingStopped:
            if playsSounds {
                play(.stop)
            }
        case .finished(let message?):
            translation = nil
            showLiveText(nil)
            showMessage(message, for: messageDuration)
        case .finished(nil):
            translation = nil
            showLiveText(nil)
            show(nil)
        case .limitNear(let remaining):
            countDown(to: .now + remaining)
        case .stoppedAtLimit(let message):
            translation = nil
            showLiveText(nil)
            showMessage(message, for: limitMessageDuration)
        }
    }

    /// Shows the speech model's text of the dictation on screen above the bars, or takes it
    /// away for nil or an empty text. The view follows on its own, so the panel stays where
    /// it is.
    func showLiveText(_ text: LiveText?) {
        let shown = text?.isEmpty == false ? text : nil
        guard shown != liveText else { return }
        let appears = (liveText == nil) != (shown == nil)
        liveText = shown
        if appears {
            onLiveTextShown(shown != nil)
        }
    }

    /// The seconds left as the indicator shows them, such as "Stops in 12 s", or nil.
    var countdownText: String? {
        secondsLeft.map { Self.countdownText(seconds: $0) }
    }

    /// The countdown text for `seconds`.
    nonisolated static func countdownText(seconds: Int) -> String {
        String(localized: "Stops in \(seconds) s")
    }

    /// The whole seconds from `now` to `end`, rounded up, so the count reaches 1 in the
    /// last second.
    nonisolated static func secondsLeft(until end: ContinuousClock.Instant, now: ContinuousClock.Instant = .now) -> Int {
        let left = now.duration(to: end)
        return left > .zero ? Int((left / .seconds(1)).rounded(.up)) : 0
    }

    /// Counts `secondsLeft` down to `end`, one step at each whole second before it. It
    /// stops at 1, also when the main actor is late, since the recording stops at `end`
    /// and the indicator then moves on.
    private func countDown(to end: ContinuousClock.Instant) {
        countdownTask?.cancel()
        secondsLeft = max(Self.secondsLeft(until: end), 1)
        countdownTask = Task { [weak self] in
            while let left = self?.secondsLeft, left > 1 {
                try? await Task.sleep(until: end - .seconds(left - 1), clock: .continuous)
                guard !Task.isCancelled else { return }
                self?.secondsLeft = max(Self.secondsLeft(until: end), 1)
            }
        }
    }

    private func showMessage(_ message: String, for duration: Duration) {
        show(.message(message))
        let shown = display
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self, display == shown else { return }
            show(nil)
        }
    }

    /// Maps a peak to the meter, from -50 dB at the bottom to -10 dB at the top. Speech
    /// into a Mac's microphone peaks between about -35 and -10 dB.
    nonisolated static func meterLevel(peak: Float) -> Double {
        guard peak > 0 else { return 0 }
        let decibels = 20 * log10(Double(peak))
        return min(max((decibels + 50) / 40, 0), 1)
    }

    /// The meter after `previous` for the latest peak. It rises at once and falls slowly,
    /// so it does not flicker. The recording indicator and the voice sample sheet use it.
    nonisolated static func meterLevel(peak: Float, after previous: Double) -> Double {
        let target = meterLevel(peak: peak)
        return target >= previous ? target : max(target, previous * 0.85)
    }

    private func show(_ newDisplay: Display?) {
        hideTask?.cancel()
        hideTask = nil
        display = newDisplay
        if newDisplay?.showsMeter != true {
            level = 0
            // The recording has stopped, so the countdown is over.
            countdownTask?.cancel()
            countdownTask = nil
            secondsLeft = nil
        }
        present(presented)
        updateLevelTask()
    }

    /// Reads the level only while the meter is on screen.
    private func updateLevelTask() {
        guard showsIndicator, display?.showsMeter == true else {
            levelTask?.cancel()
            levelTask = nil
            return
        }
        guard levelTask == nil else { return }
        levelTask = Task { [weak self, levelInterval] in
            while !Task.isCancelled, self?.readLevel() == true {
                try? await Task.sleep(for: levelInterval)
            }
        }
    }

    /// Moves the meter toward the latest peak. It rises at once and falls slowly, so it
    /// does not flicker.
    private func readLevel() -> Bool {
        level = Self.meterLevel(peak: inputLevel(), after: level)
        return true
    }

    private func savePreferences() {
        save(FeedbackPreference.Values(showsIndicator: showsIndicator, playsSounds: playsSounds, showsIdleBar: showsIdleBar))
    }
}

nonisolated extension TranslationDirection {
    /// The badge next to the bars for a user who dictates in Chinese: 译 when the language
    /// is picked per dictation, and the target, EN or 中, when it is fixed. 日 and ES for a
    /// fixed Japanese or Spanish. The same in every interface language, like a keycap.
    var badge: String {
        switch self {
        case .automatic: "译"
        case .english: "EN"
        case .chinese: "中"
        case .japanese: "日"
        case .spanish: "ES"
        }
    }

    /// What VoiceOver says about the badge.
    func badgeDescription(in locale: Locale = .interface) -> String {
        switch self {
        case .automatic: String(localized: LocalizedStringResource("This dictation will be translated.", locale: locale))
        case .english: String(localized: LocalizedStringResource("This dictation will be translated into English.", locale: locale))
        case .chinese: String(localized: LocalizedStringResource("This dictation will be translated into Chinese.", locale: locale))
        case .japanese: String(localized: LocalizedStringResource("This dictation will be translated into Japanese.", locale: locale))
        case .spanish: String(localized: LocalizedStringResource("This dictation will be translated into Spanish.", locale: locale))
        }
    }
}

/// A dictation of the translation key, for the recording indicator: the direction as it
/// acts for the dictation language, see TranslationDirection.effective(for:), and that
/// language.
nonisolated struct TranslationCue: Equatable, Sendable {
    let direction: TranslationDirection
    let language: DictationLanguage

    init(direction: TranslationDirection, language: DictationLanguage) {
        self.direction = direction.effective(for: language)
        self.language = language
    }

    /// The cues of a user who dictates in Chinese.
    static let automatic = TranslationCue(direction: .automatic, language: .chinese)
    static let english = TranslationCue(direction: .english, language: .chinese)
    static let chinese = TranslationCue(direction: .chinese, language: .chinese)

    /// The badge: the one of the direction, with 訳 for Automatic in Japanese, which writes
    /// that character in place of 译, and ⇄ in Spanish, whose speakers read neither. Each
    /// dictation language names its badge for Automatic.
    var badge: String {
        guard direction == .automatic else { return direction.badge }
        switch language {
        case .chinese: return direction.badge
        case .japanese: return "訳"
        case .spanish: return "⇄"
        }
    }

    /// What VoiceOver says about the badge.
    func badgeDescription(in locale: Locale = .interface) -> String {
        direction.badgeDescription(in: locale)
    }
}

/// Whether the recording indicator shows, the sounds play and the idle bar shows. All are
/// on until the user turns them off in Settings.
nonisolated enum FeedbackPreference {
    struct Values: Equatable, Sendable {
        var showsIndicator = true
        var playsSounds = true
        var showsIdleBar = true
    }

    static let indicatorKey = "showsRecordingIndicator"
    static let soundsKey = "playsSounds"
    static let idleBarKey = "showsIdleBar"

    static func load(from defaults: UserDefaults = .standard) -> Values {
        Values(
            showsIndicator: defaults.bool(forKey: indicatorKey, default: true),
            playsSounds: defaults.bool(forKey: soundsKey, default: true),
            showsIdleBar: defaults.bool(forKey: idleBarKey, default: true)
        )
    }

    static func save(_ values: Values, to defaults: UserDefaults = .standard) {
        defaults.set(values.showsIndicator, forKey: indicatorKey)
        defaults.set(values.playsSounds, forKey: soundsKey)
        defaults.set(values.showsIdleBar, forKey: idleBarKey)
    }
}

/// What Settings offers as the on screen hint. It is saved as the two switches of earlier
/// versions, the recording indicator and the idle bar, so a saved choice keeps meaning
/// what it did and nothing is rewritten on disk.
nonisolated enum OnScreenHint: String, CaseIterable, Identifiable, Sendable {
    /// The indicator while dictating, and the idle bar while Orra is ready.
    case always
    /// The indicator only.
    case whileDictating
    /// Neither. The menu bar icon then shows listening and transcribing.
    case off
    /// The idle bar only. Settings offers it only to someone who had turned the indicator
    /// off and kept the bar, so their choice still shows.
    case whileReady

    var id: String { rawValue }

    init(showsIndicator: Bool, showsIdleBar: Bool) {
        switch (showsIndicator, showsIdleBar) {
        case (true, true): self = .always
        case (true, false): self = .whileDictating
        case (false, false): self = .off
        case (false, true): self = .whileReady
        }
    }

    init(_ values: FeedbackPreference.Values) {
        self.init(showsIndicator: values.showsIndicator, showsIdleBar: values.showsIdleBar)
    }

    var showsIndicator: Bool {
        self == .always || self == .whileDictating
    }

    var showsIdleBar: Bool {
        self == .always || self == .whileReady
    }

    /// The choices in Settings, in order. Only the bar while ready is left out, unless it
    /// is the current choice.
    static func choices(current: OnScreenHint) -> [OnScreenHint] {
        current == .whileReady ? allCases : [.always, .whileDictating, .off]
    }
}

/// The start and stop sounds, from the system's sound folder. Loaded once, so playing
/// reads no file. NSSound plays without blocking.
final class DictationSounds {
    private let start = NSSound(named: "Tink")
    private let stop = NSSound(named: "Pop")

    init() {
        start?.volume = 0.5
        stop?.volume = 0.5
    }

    func play(_ sound: RecordingFeedback.Sound) {
        let player = sound == .start ? start : stop
        // A sound that is still playing would ignore play().
        player?.stop()
        player?.play()
    }
}
