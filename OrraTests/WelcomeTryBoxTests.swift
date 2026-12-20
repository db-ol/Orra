import AppKit
import SwiftUI
import Testing
@testable import Orra

/// The try box of the welcome window: what it shows as a dictation goes on, when the window
/// takes the text in place of the paste, the sentences it offers, and that nothing of it
/// stays once the window closes. No test starts the microphone, installs a keyboard tap or
/// shows a window.
@MainActor
struct WelcomeTryBoxTests {
    let mic = FakeMicrophone()
    let speech = FakeSpeech()
    let inserter = FakeInserter()

    /// The welcome window as AppDelegate wires it, a real WelcomeWindow that never makes
    /// its NSWindow: what is in front comes from here in place of AppKit. The cues reach
    /// it through the delivery AppDelegate builds, one turn of the main queue later, as
    /// they reach the indicator, and the text through the insertion AppDelegate builds,
    /// before any paste.
    @MainActor
    final class Wiring {
        /// Whether the welcome window is the key window of the active app.
        var inFront = true
        var setupComplete = true
        var windowIsVisible = true
        /// Whether System Settings is the app in front.
        var settingsInFront = false
        /// How often the window brought itself to the front.
        var cameForward = 0
        private let suite: TestDefaults
        /// The window, made once the controller is, as AppDelegate's lazy one.
        private(set) var window: WelcomeWindow!

        init() throws {
            suite = try TestDefaults("welcome-try-box")
        }

        var box: WelcomeTryBox { window.tryBox }

        func open(for controller: PushToTalkController) {
            func installer() -> ModelInstaller {
                let folders = TemporaryModelFolders()
                let environment = ModelDownload.Environment(
                    fetch: FileFetch { _, _, _, _, _, _ in throw URLError(.notConnectedToInternet) },
                    freeSpace: { _ in 100_000_000_000 },
                    sleep: { _ in }
                )
                return ModelInstaller(manifest: folders.manifest, folders: folders.folders, environment: environment)
            }
            let cleanup = TextCleanup(isOn: false, save: { _ in }, models: installer(), engine: CleanupEngine(load: { _ in }, unload: {}, complete: { $0 }))
            window = WelcomeWindow(
                pushToTalk: controller,
                setup: SetupDownload(speech: installer(), cleanup: cleanup, physicalMemory: 16 << 30, savedChoice: { false }),
                projects: ProjectsSwitch(defaults: suite.defaults, isVisible: false),
                surroundings: { [weak self] in
                    WelcomeWindow.Surroundings(
                        appIsActive: self?.inFront == true,
                        windowIsKey: self?.inFront == true,
                        windowIsVisible: self?.windowIsVisible == true,
                        settingsInFront: self?.settingsInFront == true,
                        setupComplete: self?.setupComplete == true
                    )
                },
                comeForward: { [weak self] in self?.cameForward += 1 },
                willShow: {}
            )
        }

        func insertion(paste: @escaping @MainActor (String) async -> InsertionResult) -> @MainActor (String) async -> InsertionResult {
            AppDelegate.dictationInsertion(
                projects: { _ in false },
                welcome: { [weak self] text in self?.window?.takeDictation(text) ?? false },
                paste: paste
            )
        }

        func follow(_ controller: PushToTalkController) {
            controller.onCue = AppDelegate.cueDelivery(
                indicator: { _ in },
                welcome: { [weak self] cue in self?.window?.handle(cue) }
            )
        }
    }

    private func controller(_ wiring: Wiring, language: DictationLanguage = .chinese) async -> PushToTalkController {
        // As long as a sentence takes to read. A dictation keeps only as much text as its
        // recording has room for.
        mic.recording = AudioRecording(samples: FakeMicrophone.tone(count: 16_000 * 8), sampleRate: 16_000)
        let controller = PushToTalkController(
            capture: mic.capture,
            transcription: speech.transcription,
            insert: wiring.insertion(paste: inserter.insert),
            minimumHold: .zero,
            releaseTail: .zero,
            listeningCueDelay: .zero,
            dictationLanguage: language
        )
        wiring.follow(controller)
        wiring.open(for: controller)
        await controller.loadModel()
        return controller
    }

    /// One dictation, then the cues it sent have reached the box.
    private func dictate(_ controller: PushToTalkController, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let starts = mic.calls.count { $0 == "start" }
        controller.handle(.pressed(isRepeat: false))
        try await waitUntil({ mic.calls.count { $0 == "start" } > starts }, sourceLocation: sourceLocation)
        controller.handle(.released)
        try await waitUntil({ controller.state == .idle }, sourceLocation: sourceLocation)
        await cuesArrived()
    }

    /// The cues sent so far are handled: each waits one turn of the main queue.
    private func cuesArrived() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    // MARK: The box

    @Test func theBoxFollowsADictation() {
        let box = WelcomeTryBox()
        #expect(box.phase == .idle)
        box.handle(.listening, takes: true)
        #expect(box.phase == .listening(handsFree: false))
        box.handle(.transcribing, takes: true)
        #expect(box.phase == .transcribing)
        box.handle(.recordingStopped, takes: true)
        #expect(box.phase == .transcribing)
        box.take("明天的 meeting 改到下午了。")
        #expect(box.phase == .result("明天的 meeting 改到下午了。"))
    }

    /// The text reaches the box before the cue that ends the dictation, which must not
    /// take it for a dictation that gave nothing.
    @Test func aFinishAfterATextKeepsTheText() {
        let box = WelcomeTryBox()
        box.handle(.listening, takes: true)
        box.handle(.transcribing, takes: true)
        box.take("Hello.")
        box.handle(.finished(message: nil), takes: true)
        #expect(box.phase == .result("Hello."))
        // A notice about a paste that worked, such as one about cleanup, keeps it too.
        box.handle(.finished(message: "Dictations over 500 characters are pasted without cleanup."), takes: true)
        #expect(box.phase == .result("Hello."))
        box.handle(.stoppedAtLimit(message: "Stopped at the limit."), takes: true)
        #expect(box.phase == .result("Hello."))
    }

    @Test func aSecondDictationReplacesTheText() {
        let box = WelcomeTryBox()
        box.take("One.")
        box.handle(.finished(message: nil), takes: true)
        box.handle(.listening, takes: true)
        #expect(box.phase == .listening(handsFree: false))
        box.handle(.transcribing, takes: true)
        box.take("Two.")
        #expect(box.phase == .result("Two."))
        #expect(box.lastText == "Two.")
    }

    @Test func aHoldWithoutSpeechShowsItsReason() {
        let box = WelcomeTryBox()
        box.handle(.listening, takes: true)
        box.handle(.transcribing, takes: true)
        box.handle(.finished(message: "No speech was recognized"), takes: true)
        #expect(box.phase == .missed("No speech was recognized"))
        // The limit that stopped a dictation without text says so.
        box.handle(.handsFree(finishHint: "Press right Control to finish"), takes: true)
        #expect(box.phase == .listening(handsFree: true))
        box.handle(.stoppedAtLimit(message: "Stopped at the limit. No speech was recognized"), takes: true)
        #expect(box.phase == .missed("Stopped at the limit. No speech was recognized"))
    }

    @Test func aShortPressSaysOrraDidNotCatchIt() {
        let box = WelcomeTryBox()
        box.handle(.listening, takes: true)
        box.handle(.finished(message: nil), takes: true)
        #expect(box.phase == .missed(nil))
    }

    /// A press that never recorded, such as one while a voice sample records, shows its
    /// reason in an empty box. A cue that only clears the indicator changes nothing.
    @Test func aPressThatNeverRecordedShowsItsReason() {
        let box = WelcomeTryBox()
        box.handle(.finished(message: nil), takes: true)
        #expect(box.phase == .idle)
        box.handle(.finished(message: "Orra is recording a voice sample in Settings"), takes: true)
        #expect(box.phase == .missed("Orra is recording a voice sample in Settings"))
    }

    /// A dictation into another app never moves the box.
    @Test func cuesAreIgnoredWhileTheWindowDoesNotTakeDictations() {
        let box = WelcomeTryBox()
        let cues: [DictationCue] = [.listening, .handsFree(finishHint: "Press fn to finish"), .transcribing, .recordingStopped, .finished(message: "No speech was recognized"), .finished(message: nil), .stoppedAtLimit(message: "Stopped."), .limitNear(remaining: .seconds(10))]
        for cue in cues {
            box.handle(cue, takes: false)
            #expect(box.phase == .idle)
        }
        box.take("Kept.")
        for cue in cues {
            box.handle(cue, takes: false)
            #expect(box.phase == .result("Kept."))
        }
    }

    /// A dictation that started in the window is followed to its end when the user leaves
    /// the window meanwhile, so the box does not stay at Listening.
    @Test func aDictationTheBoxFollowsEndsAlsoAfterTheUserLeft() {
        let box = WelcomeTryBox()
        box.handle(.listening, takes: true)
        box.handle(.transcribing, takes: false)
        #expect(box.phase == .transcribing)
        box.handle(.finished(message: "The app in front changed, so nothing was pasted."), takes: false)
        #expect(box.phase == .missed("The app in front changed, so nothing was pasted."))
    }

    /// The user went to another app during the dictation and the text was pasted there.
    /// The cue that ends it has no reason, and the box must not say that Orra missed it.
    @Test func aDictationPastedIntoAnotherAppLeavesTheBoxEmpty() {
        let box = WelcomeTryBox()
        box.handle(.listening, takes: true)
        box.handle(.transcribing, takes: false)
        box.handle(.finished(message: nil), takes: false)
        #expect(box.phase == .idle)
        // In the window, the same cue is a press too short to count.
        box.handle(.listening, takes: true)
        box.handle(.finished(message: nil), takes: true)
        #expect(box.phase == .missed(nil))
    }

    /// Through the controller: the dictation starts with the window in front, the user
    /// leaves before the release, and the paste goes to the other app.
    @Test func leavingTheWindowDuringADictationPastesAndLeavesTheBoxEmpty() async throws {
        let wiring = try Wiring()
        let controller = await controller(wiring)
        let starts = mic.calls.count { $0 == "start" }
        controller.handle(.pressed(isRepeat: false))
        try await waitUntil({ mic.calls.count { $0 == "start" } > starts })
        try await waitUntil({ wiring.box.phase == .listening(handsFree: false) })
        wiring.inFront = false
        controller.handle(.released)
        try await waitUntil({ controller.state == .idle })
        await cuesArrived()
        #expect(inserter.inserted == ["你好"])
        #expect(wiring.box.phase == .idle)
    }

    @Test func closingClearsTheBox() {
        let box = WelcomeTryBox()
        #expect(box.clear() == nil)
        box.take("Hello.")
        #expect(box.clear() == "Hello.")
        #expect(box.phase == .idle)
        #expect(box.lastText == nil)
        #expect(box.clear() == nil)
        box.handle(.listening, takes: true)
        box.clear()
        #expect(box.phase == .idle)
    }

    // MARK: The window

    @Test func theWindowTakesADictationOnlyWhenKeyActiveAndReady() {
        for active in [true, false] {
            for key in [true, false] {
                for complete in [true, false] {
                    for firstTry in [true, false] {
                        let box = WelcomeTryBox()
                        let took = WelcomeWindow.takeDictation("Hello.", into: box, appIsActive: active, windowIsKey: key, setupComplete: complete, firstTryInSettings: firstTry)
                        // The first try with System Settings in front needs neither.
                        let all = complete && (active && key || firstTry)
                        #expect(took == all)
                        #expect(WelcomeWindow.takesDictations(appIsActive: active, windowIsKey: key, setupComplete: complete, firstTryInSettings: firstTry) == all)
                        #expect(box.phase == (all ? .result("Hello.") : .idle))
                    }
                    // Left out, there is no first try.
                    #expect(WelcomeWindow.takesDictations(appIsActive: active, windowIsKey: key, setupComplete: complete) == (active && key && complete))
                }
            }
        }
        // Nothing to show is left to the paste, which pastes nothing.
        let box = WelcomeTryBox()
        #expect(!WelcomeWindow.takeDictation("", into: box, appIsActive: true, windowIsKey: true, setupComplete: true))
        #expect(box.phase == .idle)
    }

    /// The cues reach the indicator, then the welcome window, one turn of the main queue
    /// after the controller sent them, since they can come from inside the keyboard tap.
    @Test func theCuesGoToTheIndicatorThenTheWelcomeWindow() async {
        var order: [String] = []
        var cues: [DictationCue] = []
        let deliver = AppDelegate.cueDelivery(
            indicator: {
                order.append("indicator")
                cues.append($0)
            },
            welcome: {
                order.append("welcome")
                cues.append($0)
            }
        )
        deliver(.listening)
        deliver(.transcribing)
        #expect(order.isEmpty)
        await cuesArrived()
        #expect(order == ["indicator", "welcome", "indicator", "welcome"])
        #expect(cues == [.listening, .listening, .transcribing, .transcribing])
    }

    // MARK: The moment setup completes

    /// The window comes to the front on its own only when it is on screen and System
    /// Settings is in front, and only once.
    @Test func theWindowComesForwardOnlyOnScreenWithSystemSettingsInFrontAndOnce() {
        for came in [true, false] {
            for visible in [true, false] {
                for settings in [true, false] {
                    #expect(WelcomeWindow.comesForward(cameForward: came, windowIsVisible: visible, settingsInFront: settings) == (!came && visible && settings))
                }
            }
        }
    }

    /// The usual first run: Accessibility is the last step, so System Settings is in front
    /// when setup turns complete.
    @Test func theWindowComesForwardOnceWhenSetupCompletesInSystemSettings() async throws {
        let wiring = try Wiring()
        _ = await controller(wiring)
        wiring.inFront = false
        wiring.settingsInFront = true
        wiring.window.setupCompleted()
        #expect(wiring.cameForward == 1)
        // A permission turned off and on again later does not bring it forward again.
        wiring.window.setupCompleted()
        #expect(wiring.cameForward == 1)
        // The next opening of the window is a new one.
        wiring.window.windowClosed()
        wiring.window.setupCompleted()
        #expect(wiring.cameForward == 2)
    }

    /// The user is never interrupted in another app, such as one they went to while the
    /// model loaded, and a closed window stays closed.
    @Test func theWindowStaysWhereItIsInAnyOtherCase() async throws {
        let wiring = try Wiring()
        let controller = await controller(wiring)
        // Another app in front.
        wiring.inFront = false
        wiring.window.setupCompleted()
        // The window itself in front.
        wiring.inFront = true
        wiring.window.setupCompleted()
        // System Settings in front and the window closed.
        wiring.inFront = false
        wiring.settingsInFront = true
        wiring.windowIsVisible = false
        wiring.window.setupCompleted()
        #expect(wiring.cameForward == 0)
        #expect(!wiring.window.takesFromSettings)
        // And a dictation in System Settings is pasted there.
        wiring.windowIsVisible = true
        try await dictate(controller)
        #expect(inserter.inserted == ["你好"])
        #expect(wiring.box.phase == .idle)
    }

    /// macOS may decline the activation, so the window is in front without being the key
    /// window and System Settings is still the app in front. The first sentence lands in
    /// the box all the same, and so does the next one said there.
    @Test func theFirstSentenceSaidWithSystemSettingsInFrontLandsInTheBox() async throws {
        let wiring = try Wiring()
        let controller = await controller(wiring)
        wiring.inFront = false
        wiring.settingsInFront = true
        wiring.window.setupCompleted()
        speech.reply = TryExample.chinese
        let starts = mic.calls.count { $0 == "start" }
        controller.handle(.pressed(isRepeat: false))
        try await waitUntil({ mic.calls.count { $0 == "start" } > starts })
        try await waitUntil({ wiring.box.phase == .listening(handsFree: false) })
        controller.handle(.released)
        try await waitUntil({ controller.state == .idle })
        await cuesArrived()
        #expect(wiring.box.phase == .result(TryExample.chinese))
        #expect(inserter.inserted.isEmpty)
        speech.reply = "第二句。"
        try await dictate(controller)
        #expect(wiring.box.phase == .result("第二句。"))
        #expect(inserter.inserted.isEmpty)
        // Setup that is no longer complete takes the block away, and the text is pasted.
        wiring.setupComplete = false
        try await dictate(controller)
        #expect(inserter.inserted == ["第二句。"])
    }

    /// The first try in System Settings ends with a dictation anywhere else, so a later
    /// dictation in System Settings is pasted there as always.
    @Test func aDictationAnywhereElseEndsTheFirstTryInSystemSettings() async throws {
        let wiring = try Wiring()
        let controller = await controller(wiring)
        wiring.inFront = false
        wiring.settingsInFront = true
        wiring.window.setupCompleted()
        #expect(wiring.window.takesFromSettings)
        // The activation worked: the window is the key window of the active app.
        wiring.inFront = true
        wiring.settingsInFront = false
        speech.reply = "第一句。"
        try await dictate(controller)
        #expect(wiring.box.phase == .result("第一句。"))
        #expect(!wiring.window.takesFromSettings)
        // Back in System Settings, such as in its search field.
        wiring.inFront = false
        wiring.settingsInFront = true
        speech.reply = "辅助功能"
        try await dictate(controller)
        #expect(inserter.inserted == ["辅助功能"])
        #expect(wiring.box.phase == .result("第一句。"))
    }

    /// A user who opens Getting Started with setup already complete gets no first try in
    /// System Settings, and neither does one who closed the window after setup completed.
    @Test func aDictationInSystemSettingsIsPastedWithoutTheMomentSetupCompleted() async throws {
        let wiring = try Wiring()
        let controller = await controller(wiring)
        wiring.inFront = false
        wiring.settingsInFront = true
        try await dictate(controller)
        #expect(inserter.inserted == ["你好"])
        #expect(wiring.box.phase == .idle)
        // Setup completes there, then the window is closed and opened again.
        wiring.window.setupCompleted()
        wiring.window.windowClosed()
        #expect(!wiring.window.takesFromSettings)
        try await dictate(controller)
        #expect(inserter.inserted == ["你好", "你好"])
        #expect(wiring.box.phase == .idle)
    }

    /// The Projects window is asked first, then the welcome window, and the paste only
    /// when neither took the text.
    @Test func aDictationGoesToProjectsThenTheWelcomeWindowThenThePaste() async {
        final class Seen {
            var projectsTakes = false
            var welcomeTakes = false
            var asked: [String] = []
            var pasted: [String] = []
        }
        let seen = Seen()
        let insert = AppDelegate.dictationInsertion(
            projects: { _ in
                seen.asked.append("projects")
                return seen.projectsTakes
            },
            welcome: { _ in
                seen.asked.append("welcome")
                return seen.welcomeTakes
            },
            paste: { text in
                seen.pasted.append(text)
                return .skippedAppChanged
            }
        )
        #expect(await insert("One.") == .skippedAppChanged)
        #expect(seen.asked == ["projects", "welcome"])
        #expect(seen.pasted == ["One."])
        seen.welcomeTakes = true
        #expect(await insert("Two.") == .pasted)
        #expect(seen.pasted == ["One."])
        seen.asked = []
        seen.projectsTakes = true
        #expect(await insert("Three.") == .pasted)
        #expect(seen.asked == ["projects"])
        #expect(seen.pasted == ["One."])
    }

    // MARK: Through the controller

    /// The real path up to the text: the press, the recording, the speech model and the
    /// rules, then the box in place of the paste.
    @Test func aDictationWithTheWindowInFrontShowsInTheBoxAndIsNotPasted() async throws {
        let wiring = try Wiring()
        let controller = await controller(wiring)
        speech.reply = TryExample.chinese
        try await dictate(controller)
        #expect(wiring.box.phase == .result(TryExample.chinese))
        #expect(inserter.inserted.isEmpty)
        #expect(controller.lastTranscript == TryExample.chinese)
        #expect(controller.notice == nil)
    }

    @Test func aDictationWithAnotherAppInFrontIsPastedAndLeavesTheBoxAlone() async throws {
        let wiring = try Wiring()
        wiring.inFront = false
        let controller = await controller(wiring)
        try await dictate(controller)
        #expect(wiring.box.phase == .idle)
        #expect(inserter.inserted == ["你好"])
        // Before setup is complete the block is not there, so the text is pasted too.
        wiring.inFront = true
        wiring.setupComplete = false
        try await dictate(controller)
        #expect(wiring.box.phase == .idle)
        #expect(inserter.inserted == ["你好", "你好"])
    }

    @Test func aDictationWithoutSpeechShowsWhyInTheBox() async throws {
        let wiring = try Wiring()
        let controller = await controller(wiring)
        speech.reply = TryExample.english
        try await dictate(controller)
        #expect(wiring.box.phase == .result(TryExample.english))
        speech.reply = "  "
        try await dictate(controller)
        #expect(wiring.box.phase == .missed("No speech was recognized"))
        #expect(inserter.inserted.isEmpty)
    }

    /// Paste Original Text in the menu goes through the same insertion.
    @Test func closingTheWindowForgetsTheDictationOfTheBox() async throws {
        let wiring = try Wiring()
        let controller = await controller(wiring)
        var stopped: [String] = []
        controller.onPasteOriginal = { stopped.append($0) }
        speech.reply = TryExample.chinese
        try await dictate(controller)
        #expect(controller.lastTranscript == TryExample.chinese)
        wiring.window.windowClosed()
        #expect(wiring.box.phase == .idle)
        #expect(controller.lastTranscript == nil)
        #expect(controller.originalText == nil)
        // Learning stops following it.
        #expect(stopped == [TryExample.chinese])
    }

    /// A dictation made after the one in the box, such as into another app, is not the
    /// box's to forget.
    @Test func closingTheWindowLeavesALaterDictationAlone() async throws {
        let wiring = try Wiring()
        let controller = await controller(wiring)
        speech.reply = "第一句。"
        try await dictate(controller)
        wiring.inFront = false
        speech.reply = "第二句。"
        try await dictate(controller)
        #expect(inserter.inserted == ["第二句。"])
        #expect(wiring.box.lastText == "第一句。")
        wiring.window.windowClosed()
        #expect(controller.lastTranscript == "第二句。")
    }

    // MARK: The sentences

    @Test func eachDictationLanguageHasItsSentence() {
        #expect(TryExample.sentence(language: .chinese, ownLanguage: .chinese, picked: false) == "明天的 meeting 改到下午了，我晚点把 agenda 发给大家。")
        #expect(TryExample.sentence(language: .japanese, ownLanguage: .japanese, picked: false) == TryExample.japanese)
        #expect(TryExample.sentence(language: .spanish, ownLanguage: .spanish, picked: false) == TryExample.spanish)
        // The dictation language counts, not the user's own.
        #expect(TryExample.sentence(language: .japanese, ownLanguage: .chinese, picked: true) == TryExample.japanese)
        #expect(Set(DictationLanguage.allCases.map { TryExample.sentence(language: $0, ownLanguage: $0, picked: true) }).count == DictationLanguage.allCases.count)
    }

    /// A Mac with none of the dictation languages dictates in Chinese and English only
    /// because Orra starts there, so the sentence is English until the user picks.
    @Test func aMacWithNoneOfTheLanguagesGetsEnglish() {
        #expect(TryExample.sentence(language: .chinese, ownLanguage: nil, picked: false) == "The meeting moved to tomorrow afternoon. I will send the agenda later.")
        #expect(TryExample.sentence(language: .chinese, ownLanguage: nil, picked: true) == TryExample.chinese)
        #expect(TryExample.sentence(language: .spanish, ownLanguage: nil, picked: true) == TryExample.spanish)
    }

    /// What shows is what was said: the rules change no sentence, and none holds work for
    /// the cleanup model, so the first dictation never waits for that model.
    @Test(arguments: [
        (TryExample.chinese, DictationLanguage.chinese),
        (TryExample.japanese, .japanese),
        (TryExample.spanish, .spanish),
        (TryExample.english, .chinese),
        (TryExample.english, .japanese),
        (TryExample.english, .spanish),
    ])
    func theRulesLeaveTheSentenceAsItIs(_ sentence: String, language: DictationLanguage) async throws {
        #expect(DictationRules.ruled(sentence, for: language) == sentence)
        #expect(!CleanupStep.hasWorkForModel(sentence))
        // And through the controller, with every rule it runs.
        let wiring = try Wiring()
        let controller = await controller(wiring, language: language)
        speech.reply = sentence
        try await dictate(controller)
        #expect(wiring.box.phase == .result(sentence))
        #expect(controller.originalText == nil)
    }

    // MARK: The guide

    @Test func theGuidePointsAtTheSentenceInEveryLanguage() {
        let lines: [(String, TriggerMode, String)] = [
            ("en", .hold, "All set! Hold the talk key and read the sentence below."),
            ("en", .toggle, "All set! Press the talk key and read the sentence below."),
            ("en", .doubleTap, "All set! Press the talk key twice and read the sentence below."),
            ("zh-Hans", .hold, "准备好了！按住说话键，读一读下面这句话。"),
            ("zh-Hans", .toggle, "准备好了！按一下说话键，读一读下面这句话。"),
            ("zh-Hans", .doubleTap, "准备好了！连按两下说话键，读一读下面这句话。"),
            ("ja", .toggle, "準備ができました。音声入力キーを押して、下の文を読んでみてください。"),
            ("es-419", .toggle, "¡Todo listo! Presiona la tecla para hablar y lee la oración de abajo."),
        ]
        for (language, mode, line) in lines {
            #expect(GuideStep.ready.line(talkMode: mode, locale: Locale(identifier: language)) == line)
        }
    }

    // MARK: Pictures

    /// Renders the block "Orra is ready" with the try box in each of its states and in the
    /// four languages to PNG files, for a look at the layout and the translations without
    /// running the app. Off unless ORRA_TRY_BOX_SNAPSHOTS names a folder to write to, which
    /// the test command passes as TEST_RUNNER_ORRA_TRY_BOX_SNAPSHOTS. CI never sets it.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ORRA_TRY_BOX_SNAPSHOTS"] != nil))
    func renderEveryState() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ORRA_TRY_BOX_SNAPSHOTS"]!, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let languages: [(String, DictationLanguage, TriggerMode)] = [("en", .chinese, .toggle), ("zh-Hans", .chinese, .toggle), ("ja", .japanese, .hold), ("es-419", .spanish, .doubleTap)]
        for (language, dictation, mode) in languages {
            let controller = await controller(try Wiring(), language: dictation)
            controller.setTriggerMode(mode, for: .talk)
            let sentence = TryExample.sentence(language: dictation, ownLanguage: dictation, picked: true)
            let states: [(String, (WelcomeTryBox) -> Void)] = [
                ("1-idle", { _ in }),
                ("2-listening", { $0.handle(.listening, takes: true) }),
                ("3-transcribing", { $0.handle(.transcribing, takes: true) }),
                ("4-result", { $0.take(sentence) }),
                ("5-no-speech", { box in
                    box.handle(.listening, takes: true)
                    box.handle(.finished(message: String(localized: LocalizedStringResource("No speech was recognized", locale: Locale(identifier: language)))), takes: true)
                }),
                ("6-not-caught", { box in
                    box.handle(.listening, takes: true)
                    box.handle(.finished(message: nil), takes: true)
                }),
            ]
            for (name, prepare) in states {
                let box = WelcomeTryBox()
                prepare(box)
                let locale = Locale(identifier: language)
                let view = VStack(alignment: .leading, spacing: 4) {
                    Text("Orra is ready")
                        .font(.headline)
                    TryBoxView(pushToTalk: controller, tryBox: box)
                }
                .padding(12)
                .frame(width: 504, alignment: .leading)
                .background(.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(16)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.locale, locale)
                .environment(\.interfaceLocale, locale)
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                let image = try #require(renderer.nsImage)
                let tiff = try #require(image.tiffRepresentation)
                let png = try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
                try png.write(to: folder.appendingPathComponent("\(language)-\(name).png"))
            }
        }
    }
}
