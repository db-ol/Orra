import Combine
import SwiftUI

/// The welcome window's content: the guide with its line for the step the user is on, the
/// languages, the three steps that make Orra ready, in any order, the choice of the talk
/// key, then the try box for the first dictation, see WelcomeTryBox. The download step asks nothing: on a Mac with enough memory
/// a new user's one download includes the cleanup model, see CleanupDefault. The download
/// comes before the permissions because it takes longest, and it goes on while the user
/// grants them.
///
/// The window shows the language picked in it right away, without a restart: SwiftUI looks
/// up text literals in the `locale` of the environment, and text built in code is looked
/// up in `interfaceLocale`. The rest of Orra keeps the language it started with, see
/// WelcomeWindow for the restart.
struct WelcomeView: View {
    let pushToTalk: PushToTalkController
    let setup: SetupDownload
    /// What the try box under "Orra is ready" shows. The window owns it and empties it
    /// when it closes.
    let tryBox: WelcomeTryBox
    let close: () -> Void
    /// Tells the window the localization shown, so its title follows.
    let localizationChanged: (String) -> Void
    /// Tells the window the language the user picked in it, not one that came from
    /// Settings, so only a choice made here can restart Orra when the window closes.
    let languagePicked: (AppLanguage) -> Void
    /// Shows the guide beside System Settings after a button here opened it.
    let guideSettings: (PermissionDemo.Kind) -> Void
    /// Tells the window that setup turned complete while the view shows, see
    /// WelcomeWindow.setupCompleted().
    let setupCompleted: () -> Void
    /// Opens Orra's Settings on a tab, for the suggestions once Orra is ready.
    let openSettings: @MainActor (SettingsTab) -> Void
    /// The Projects switch, for its row in Try next, nil where the window is shown without
    /// it, which leaves the row out.
    let projects: ProjectsSwitch?
    @State private var language: AppLanguage
    /// The localization the window shows, such as "zh-Hans". Kept, so a redraw for the
    /// download's progress does not read the Mac's languages again.
    @State private var localization: String
    private let initialWindowHeight: CGFloat
    /// Whether the steps scroll on a short screen. Off only to draw the whole window.
    let limitsHeight: Bool

    init(pushToTalk: PushToTalkController, setup: SetupDownload, tryBox: WelcomeTryBox, language: AppLanguage, projects: ProjectsSwitch? = nil, limitsHeight: Bool = true, close: @escaping () -> Void, localizationChanged: @escaping (String) -> Void, languagePicked: @escaping (AppLanguage) -> Void, guideSettings: @escaping (PermissionDemo.Kind) -> Void = { _ in }, setupCompleted: @escaping () -> Void = {}, openSettings: @escaping @MainActor (SettingsTab) -> Void = WelcomeView.openSettingsWindow) {
        self.projects = projects
        self.limitsHeight = limitsHeight
        initialWindowHeight = Self.windowHeight
        self.pushToTalk = pushToTalk
        self.setup = setup
        self.tryBox = tryBox
        self.close = close
        self.localizationChanged = localizationChanged
        self.languagePicked = languagePicked
        self.guideSettings = guideSettings
        self.setupCompleted = setupCompleted
        self.openSettings = openSettings
        _language = State(initialValue: language)
        _localization = State(initialValue: language.localization())
    }

    var body: some View {
        let locale = Locale(identifier: localization)
        content
            .environment(\.locale, locale)
            .environment(\.interfaceLocale, locale)
            .onChange(of: language) { _, language in
                language.save()
                localization = language.localization()
            }
            .onChange(of: localization) { _, localization in
                localizationChanged(localization)
            }
            // Only a change while the view shows, never the state the window opens with.
            .onChange(of: SetupChecklist(pushToTalk, setup.speech).isComplete) { _, complete in
                if complete {
                    setupCompleted()
                }
            }
            // Settings can change the language while the window is open. The vocabulary is
            // saved on another thread, so changes are read on the main one.
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: DispatchQueue.main)) { _ in
                let saved = AppLanguage.load()
                if saved != language {
                    language = saved
                }
            }
    }

    @ViewBuilder private var content: some View {
        let checklist = SetupChecklist(pushToTalk, setup.speech)
        let summary = setup.summary(locale: Locale(identifier: localization))
        let downloadingCleanup = summary.active == .cleanup && setup.cleanup.models.state.isBusy
        let step = GuideStep.current(
            checklist: checklist,
            talkKeyChosen: pushToTalk.hasChosenTalkKey,
            downloadingCleanup: downloadingCleanup
        )
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Welcome to Orra")
                    .font(.title2.bold())
                intro
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 28)
            .padding(.top, 22)
            HStack(alignment: .center, spacing: 10) {
                OrraGuide(waves: step == .ready)
                    .frame(width: 76, height: 76)
                GuideBubble(line: step.line(talkMode: pushToTalk.talkMode, locale: Locale(identifier: localization)))
                Spacer(minLength: 0)
            }
            .padding(.top, 12)
            .padding(.bottom, 6)
            .padding(.horizontal, 28)
            if limitsHeight {
                ScrollViewReader { proxy in
                    ScrollView {
                        steps(checklist: checklist, summary: summary, step: step, downloadingCleanup: downloadingCleanup)
                    }
                    // The try box sits under the four steps, so it may be out of view.
                    // It is brought into view at two moments only, when it appears and
                    // when it follows a dictation, and never against the user's scrolling.
                    .onChange(of: checklist.isComplete) { _, complete in
                        if complete {
                            Self.showTryBox(proxy)
                        }
                    }
                    .onChange(of: tryBox.phase) { _, phase in
                        if phase != .idle {
                            Self.showTryBox(proxy)
                        }
                    }
                }
                .frame(maxHeight: .infinity)
            } else {
                steps(checklist: checklist, summary: summary, step: step, downloadingCleanup: downloadingCleanup)
            }
            HStack {
                Spacer()
                if checklist.isComplete {
                    Button("Done", action: close)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Not Now", action: close)
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 10)
            .padding(.bottom, 20)
        }
        .frame(width: 560, height: limitsHeight ? initialWindowHeight : nil)
    }

    /// What Orra does, with how the talk key works in its mode.
    private var intro: Text {
        switch pushToTalk.talkMode {
        case .hold: Text("Hold a key, speak, and let go. Orra types what you said into the app you are using. Your voice is turned into text on this Mac.")
        case .toggle: Text("Press a key, speak, and press it again. Orra types what you said into the app you are using. Your voice is turned into text on this Mac.")
        case .doubleTap: Text("Press a key twice, speak, and press it once more. Orra types what you said into the app you are using. Your voice is turned into text on this Mac.")
        }
    }

    /// The block "Orra is ready" with the try box, for the scroll to it.
    private static let readyBlock = "ready"

    /// Scrolls the steps so the whole try box shows, once the block is laid out.
    private static func showTryBox(_ proxy: ScrollViewProxy) {
        DispatchQueue.main.async {
            withAnimation {
                proxy.scrollTo(readyBlock, anchor: .bottom)
            }
        }
    }

    /// Turns Settings to `tab` and opens it in front, as the menu's Settings… does.
    static func openSettingsWindow(_ tab: SettingsTab) {
        SettingsWindow.show(tab)
        DockIcon.openSettings()
    }

    /// Keep the window at one height as the steps change, leaving room for the title bar.
    private static var windowHeight: CGFloat {
        max(min((NSScreen.main?.visibleFrame.height ?? 900) - 60, 700), 1)
    }

    private func steps(checklist: SetupChecklist, summary: DownloadSummary, step: GuideStep, downloadingCleanup: Bool) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            LanguageRow(language: Binding {
                language
            } set: { picked in
                language = picked
                languagePicked(picked)
                // For a new user the dictation language right below follows, until they
                // pick one or setup is done.
                pushToTalk.followAppLanguage(picked, setupComplete: checklist.isComplete)
            }, pushToTalk: pushToTalk)
            SetupStepRow(number: 1, status: downloadingCleanup ? .inProgress : checklist.model, title: setup.namesBothModels ? "Download the models" : "Download the speech model", isCurrent: step == .download || step == .downloading) {
                ModelStepDetail(setup: setup, summary: summary, pushToTalk: pushToTalk)
            }
            SetupStepRow(number: 2, status: checklist.microphone, title: "Allow the microphone", isCurrent: step == .microphone) {
                MicrophoneStepDetail(pushToTalk: pushToTalk, guideSettings: guideSettings)
            }
            SetupStepRow(number: 3, status: checklist.accessibility, title: "Allow Accessibility", isCurrent: step == .accessibility) {
                AccessibilityStepDetail(pushToTalk: pushToTalk, guideSettings: guideSettings)
            }
            // Not part of the checklist: right Control works when the user skips it.
            SetupStepRow(number: 4, status: pushToTalk.hasChosenTalkKey ? .done : .todo, title: "Choose your talk key", isCurrent: step == .talkKey) {
                TalkKeyStepDetail(pushToTalk: pushToTalk)
            }
            if checklist.isComplete {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Orra is ready")
                        .font(.headline)
                    TryBoxView(pushToTalk: pushToTalk, tryBox: tryBox)
                    if pushToTalk.handsFreeOn, pushToTalk.talkMode == .hold {
                        Text("For a longer text, press the talk key twice quickly and talk hands free. Press it once more to paste.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .id(Self.readyBlock)
            }
            if WelcomeSuggestion.shows(checklist: checklist) {
                SuggestionsBlock(
                    suggestions: WelcomeSuggestion.all(cleanupOn: setup.cleanup.isOn, cleanupModelInstalled: setup.cleanup.models.state.isInstalled, translationOn: setup.cleanup.translationIsOn, language: pushToTalk.dictationLanguage, translationKey: pushToTalk.translationKey, translationMode: pushToTalk.translationMode, projectsAvailable: projects?.canTurnOn ?? false, projectsOn: projects?.isOn ?? false, locale: Locale(identifier: localization)),
                    locale: Locale(identifier: localization),
                    open: { openSettings($0.settingsTab) }
                )
            }
        }
        // Room for the tint of the current step, which reaches past the steps.
        .padding(.horizontal, 28)
        .padding(.vertical, 12)
    }
}

/// What to try next, under "Orra is ready": one compact row for each feature, with its symbol,
/// its name and one line, and a button that opens Settings on the feature's page, or On when
/// it is on already. Projects comes last, on a Mac where it can be turned on.
private struct SuggestionsBlock: View {
    let suggestions: [WelcomeSuggestion]
    let locale: Locale
    let open: (WelcomeSuggestion.Kind) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Already in the window's language, so shown as they are.
            Text(verbatim: WelcomeSuggestion.heading(locale: locale))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(suggestions) { suggestion in
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: suggestion.symbol)
                        .font(.body)
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 22)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: suggestion.title)
                            .font(.callout.weight(.semibold))
                        Text(verbatim: suggestion.line)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let note = suggestion.note {
                            Text(verbatim: note)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 8)
                    if let button = suggestion.button {
                        Button(button) { open(suggestion.kind) }
                            .controlSize(.small)
                    } else if suggestion.isOn {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Text(verbatim: WelcomeSuggestion.onLabel(locale: locale))
                                .foregroundStyle(.secondary)
                        }
                        .font(.subheadline)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension WelcomeSuggestion.Kind {
    /// The page of Settings that the row's button opens, where the feature is set up.
    var settingsTab: SettingsTab {
        switch self {
        case .cleanup: .dictation
        case .translation: .translation
        case .meeting: .meeting
        case .projects: .projects
        }
    }
}

/// The language of Orra and the dictation language, with the same choices as in Settings.
/// Each language reads in its own name, so a user who cannot read the window's language
/// still finds theirs. A new user's dictation language starts as their own language and
/// follows Orra's language picked here until they pick one or setup is done, see
/// DictationLanguagePreference, and a pick here is saved as in Settings.
private struct LanguageRow: View {
    @Binding var language: AppLanguage
    let pushToTalk: PushToTalkController

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker(selection: $language) {
                ForEach(AppLanguage.allCases) { language in
                    if let name = language.nativeName {
                        Text(verbatim: name).tag(language)
                    } else {
                        Text("Same as the Mac").tag(language)
                    }
                }
            } label: {
                Label("Language", systemImage: "globe")
            }
            .fixedSize()
            Picker(selection: Binding(
                get: { pushToTalk.dictationLanguage },
                set: { pushToTalk.setDictationLanguage($0) }
            )) {
                ForEach(DictationLanguage.allCases) { language in
                    language.title.tag(language)
                }
            } label: {
                Label("Dictation language", systemImage: "character.bubble")
            }
            .fixedSize()
            Text("You can change this later in Settings, under Dictation.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The one download of the speech model and, with cleanup on, the cleanup model: how the
/// speech model stands, one bar for the bytes of both, the lines, and the button. Cleanup
/// is turned on or off in Settings, not here.
private struct ModelStepDetail: View {
    let setup: SetupDownload
    let summary: DownloadSummary
    let pushToTalk: PushToTalkController
    @Environment(\.interfaceLocale) private var interfaceLocale

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if case .installed = setup.speech.state {
                switch pushToTalk.modelState {
                // While the cleanup model downloads, the step shows only the download.
                case .ready:
                    if summary.active != .cleanup {
                        Text("The speech model is ready.")
                            .foregroundStyle(.secondary)
                    }
                case .notLoaded, .loading:
                    if summary.active != .cleanup {
                        Text("Loading the speech model…")
                            .foregroundStyle(.secondary)
                    }
                case .unavailable(let problem):
                    Text(verbatim: problem.message(in: interfaceLocale))
                        .foregroundStyle(.secondary)
                    Button("Try Again") {
                        // As in the menu: checks the files again, hashes included.
                        Task { await setup.speech.prepare(checkingHashes: true) }
                    }
                }
            }
            if let progress = summary.progress {
                ProgressView(value: progress.fraction)
                    .frame(maxWidth: 360)
            }
            ForEach(summary.lines, id: \.self) { line in
                // Already in the window's language, so shown as it is.
                Text(verbatim: line)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let title = summary.button {
                Button(title) {
                    if summary.cancels {
                        setup.cancel()
                    } else {
                        setup.start()
                    }
                }
            }
        }
    }
}

private struct MicrophoneStepDetail: View {
    let pushToTalk: PushToTalkController
    let guideSettings: (PermissionDemo.Kind) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch pushToTalk.microphoneAccess {
            case .authorized:
                Text("Orra can use the microphone.")
                    .foregroundStyle(.secondary)
            case .notDetermined:
                // When Orra records for dictation, and that Live Captions use the microphone
                // only once the user chooses it.
                Group {
                    if pushToTalk.talkMode == .hold, pushToTalk.handsFreeOn {
                        Text("For dictation, Orra records only while you hold the talk key, or after you press it twice quickly, until you press it once more.")
                    } else if pushToTalk.talkMode == .hold {
                        Text("For dictation, Orra records only while you hold the talk key.")
                    } else {
                        Text("For dictation, Orra records only after you press the talk key, until you press it again.")
                    }
                    Text("Live Captions listen to the microphone only when you choose it.")
                }
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                Button("Allow Microphone Access…") {
                    pushToTalk.requestMicrophoneAccess()
                }
            case .denied:
                Text("Microphone access is off. Turn on Orra under Microphone in System Settings.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open Microphone Settings…") {
                    pushToTalk.requestMicrophoneAccess()
                    guideSettings(.microphone)
                }
            case .notConfigured:
                Text("This build has no microphone usage description")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// The talk key: the recorder that shows the key and changes it, which key suits this
/// Mac's keyboard, and the key's mode with every choice in view, as Settings saves it.
private struct TalkKeyStepDetail: View {
    let pushToTalk: PushToTalkController
    /// Read once when the step appears, not in an initial value, which SwiftUI would
    /// evaluate again each time the window redraws, such as for download progress.
    /// Reading the registry needs no permission. Nil until then.
    @State private var keyboard: KeyboardKind?
    @Environment(\.interfaceLocale) private var interfaceLocale

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TalkKeyRecorder(pushToTalk: pushToTalk)
            if let keyboard {
                recommendation(for: keyboard)
            }
            TriggerModePicker(pushToTalk: pushToTalk, slot: .talk, showsEveryMode: true)
                .padding(.top, 4)
        }
        .task {
            if keyboard == nil {
                keyboard = KeyboardKind.current()
            }
        }
    }

    @ViewBuilder private func recommendation(for keyboard: KeyboardKind) -> some View {
        let recommended = keyboard.recommendedKey
        Group {
            Group {
                switch keyboard {
                case .builtIn:
                    Text("On this Mac's own keyboard, fn (Globe) at the bottom left is comfortable while your right hand is on the mouse. On an external keyboard, choose right Control, because some, such as the Logitech MX Keys, never send fn.")
                case .external:
                    Text("On an external keyboard, right Control works best, because some, such as the Logitech MX Keys, never send fn. On a Mac's built in keyboard, fn (Globe) at the bottom left is comfortable while your right hand is on the mouse.")
                }
            }
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            // Also shown while the recommended key is only the default, so keeping it
            // completes the step.
            if !pushToTalk.isChoosingTalkKey, pushToTalk.talkKey != .key(recommended) || !pushToTalk.hasChosenTalkKey {
                Button("Use \(recommended.sentenceName(in: interfaceLocale))") {
                    pushToTalk.chooseTalkKey(.key(recommended))
                }
            }
        }
    }
}

private struct AccessibilityStepDetail: View {
    let pushToTalk: PushToTalkController
    let guideSettings: (PermissionDemo.Kind) -> Void
    @Environment(\.interfaceLocale) private var interfaceLocale

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if pushToTalk.isHotkeyActive {
                Text(verbatim: pushToTalk.talkHint(in: interfaceLocale))
                    .foregroundStyle(.secondary)
            } else {
                Text("Orra needs it to notice the talk key and to paste the text. Turn on Orra in the list that opens, then come back here.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Grant Accessibility Access…") {
                    pushToTalk.promptForAccessibility()
                    guideSettings(.accessibility)
                }
            }
        }
    }
}
