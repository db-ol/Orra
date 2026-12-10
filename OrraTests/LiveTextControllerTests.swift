import CoreGraphics
import Foundation
import Testing
@testable import Orra

/// Show text while you speak in the controller: the text shows during the hold, the paste
/// stays the pass over the whole recording, and with the switch off nothing of it runs.
@MainActor
struct LiveTextControllerTests {
    let mic = FakeMicrophone()
    let speech = FakeSpeech()
    let inserter = FakeInserter()
    let recording = ScriptedRecording()
    let passes = LivePasses()
    let tapSystem = FakeTapSystem()

    /// What the controller told the indicator, nil for a hide.
    final class Shown {
        var texts: [LiveText?] = []
        var last: LiveText? {
            texts.last ?? nil
        }
    }

    /// A controller whose microphone also gives the recording in progress, and whose
    /// speech model has a stand in for the passes of the text. With `withTap` it is started
    /// with a fake keyboard tap, so a test can press keys through it.
    private func makeController(
        withTap: Bool = false,
        showsLiveText: Bool = true,
        allowed: @escaping () -> Bool = { true },
        transcribe: ((_ samples: [Float], _ context: String?, _ language: SpeechLanguage?) async throws -> String)? = nil
    ) async -> (PushToTalkController, Shown) {
        var capture = mic.capture
        capture.recorded = { [recording] count, number in recording.recorded(after: count, of: number) }
        var transcription = speech.transcription
        if let transcribe {
            transcription.transcribe = transcribe
        }
        transcription.stoppable = { [passes] samples in try await passes.pass(samples) }
        let controller = PushToTalkController(
            capture: capture,
            transcription: transcription,
            insert: inserter.insert,
            frontmostApp: { 100 },
            isTrusted: tapSystem.isTrusted,
            installTap: tapSystem.install,
            minimumHold: .zero,
            releaseTail: .zero,
            listeningCueDelay: .zero,
            showsLiveText: showsLiveText,
            liveTextAllowed: allowed,
            dictationLanguage: .chinese
        )
        let shown = Shown()
        controller.onLiveText = { shown.texts.append($0) }
        if withTap {
            controller.start()
        }
        await controller.loadModel()
        return (controller, shown)
    }

    private func press(_ controller: PushToTalkController) async throws {
        controller.handle(.pressed(isRepeat: false))
        try await waitUntil { mic.calls.contains("start") }
    }

    private func release(_ controller: PushToTalkController) async throws {
        controller.handle(.released)
        try await waitUntil { controller.state == .idle }
    }

    /// With the switch off a dictation runs exactly as before: nothing reads the recording
    /// during the hold, the speech model runs once after the release, and the indicator is
    /// told nothing.
    @Test func withTheSwitchOffNothingRunsDuringTheHold() async throws {
        let (controller, shown) = await makeController(showsLiveText: false)
        recording.samples = CaptionAudio.tone(1.5) + CaptionAudio.silence(1)
        try await press(controller)
        try await Task.sleep(for: .milliseconds(300))
        #expect(recording.reads == 0)
        #expect(passes.sampleCounts.isEmpty)
        #expect(speech.receivedSampleCounts.isEmpty)
        try await release(controller)
        #expect(inserter.inserted == ["你好"])
        #expect(speech.receivedSampleCounts == [16_000])
        #expect(speech.receivedContexts == [nil])
        #expect(recording.reads == 0)
        #expect(passes.sampleCounts.isEmpty)
        #expect(shown.texts.isEmpty)
    }

    @Test func theTextShowsWhileSpeakingAndThePasteIsThePassOverTheWholeRecording() async throws {
        speech.reply = "整段录音的文字"
        passes.reply = "片段"
        let (controller, shown) = await makeController()
        recording.samples = CaptionAudio.tone(1.5)
        try await press(controller)
        try await waitUntil { shown.last?.interim == "片段" }
        recording.samples += CaptionAudio.silence(1)
        try await waitUntil { shown.last?.finished == "片段" }
        try await release(controller)
        // The text shown is never pasted, nor kept for Copy Last Dictation.
        #expect(inserter.inserted == ["整段录音的文字"])
        #expect(controller.lastTranscript == "整段录音的文字")
        #expect(controller.originalText == nil)
        // One pass over the whole recording after the release, as without the text.
        #expect(speech.receivedSampleCounts == [16_000])
        // The end of the dictation takes the text away.
        #expect(shown.texts.last == .some(nil))
    }

    /// The pass after the release starts only once the pass of the hold under way has
    /// stopped, which the release makes it do at once.
    @Test func theReleaseStopsThePassUnderWayAndTheTranscriptionFollowsIt() async throws {
        var runningAtTheFinalPass: [Int] = []
        var cancelledAtTheFinalPass: [Int] = []
        let (controller, _) = await makeController(transcribe: { [passes] _, _, _ in
            runningAtTheFinalPass.append(passes.running)
            cancelledAtTheFinalPass.append(passes.cancelled)
            return "整段"
        })
        // An hour, so only the release ends the pass, however long the test process stalls.
        // The wait for idle in release(_:) gives up long before, unless the release stops it.
        passes.delay = .seconds(3_600)
        var timings: [DictationTimings] = []
        controller.onTimings = { timings.append($0) }
        recording.samples = CaptionAudio.tone(1.5)
        try await press(controller)
        try await waitUntil { passes.running == 1 }
        try await release(controller)
        #expect(passes.cancelled == 1)
        // The pass had stopped at the cancel when the transcription started.
        #expect(runningAtTheFinalPass == [0])
        #expect(cancelledAtTheFinalPass == [1])
        #expect(inserter.inserted == ["整段"])
        let timing = try #require(timings.first)
        // The timings hold the wait for the pass to stop. Its length is not checked, since
        // the wait for idle above succeeds only when the release stopped the pass.
        _ = try #require(timing.durations[.liveTextStop])
    }

    @Test func aCancelTakesTheTextAwayAndPastesNothing() async throws {
        passes.reply = "片段"
        let (controller, shown) = await makeController()
        recording.samples = CaptionAudio.tone(1.5)
        try await press(controller)
        try await waitUntil { shown.last?.interim == "片段" }
        // The sentence ends, and the pass of its piece runs until the cancel. An hour, so no
        // stall of the test process outlasts it. A piece gets its pass whatever the earlier
        // passes took, unlike a second interim pass, which needs a second of new speech, or
        // twice the time the first one took when that is longer.
        passes.delay = .seconds(3_600)
        recording.samples += CaptionAudio.silence(1)
        try await waitUntil { passes.running == 1 }
        controller.handle(.cancelled)
        #expect(controller.state == .idle)
        #expect(shown.texts.last == .some(nil))
        try await waitUntil { passes.cancelled == 1 }
        #expect(inserter.inserted.isEmpty)
        #expect(speech.receivedSampleCounts.isEmpty)
    }

    /// When the text may not show at the press, such as in Low Power Mode, nothing of it
    /// runs and the dictation is as without it.
    @Test func whenTheTextMayNotShowNothingOfItRuns() async throws {
        let (controller, shown) = await makeController(allowed: { false })
        recording.samples = CaptionAudio.tone(1.5) + CaptionAudio.silence(1)
        try await press(controller)
        try await Task.sleep(for: .milliseconds(300))
        try await release(controller)
        #expect(recording.reads == 0)
        #expect(passes.sampleCounts.isEmpty)
        #expect(shown.texts.isEmpty)
        #expect(inserter.inserted == ["你好"])
    }

    /// A press that may still be a shortcut starts nothing of the text, and a dropped one
    /// leaves nothing behind. Once the press counts, the text reads from the start.
    @Test func aPressThatMayBeAShortcutStartsNothing() async throws {
        let (controller, shown) = await makeController()
        recording.samples = CaptionAudio.tone(1.5)
        controller.handle(.armed)
        try await waitUntil { mic.calls.contains("start") }
        try await Task.sleep(for: .milliseconds(200))
        #expect(recording.reads == 0)
        controller.handle(.cancelled)
        #expect(controller.state == .idle)
        try await Task.sleep(for: .milliseconds(100))
        #expect(recording.reads == 0)
        #expect(passes.sampleCounts.isEmpty)
        #expect(shown.texts.isEmpty)
        controller.handle(.armed)
        controller.handle(.pressed(isRepeat: false))
        #expect(controller.state == .listening)
        try await waitUntil { shown.last?.interim == "你好" }
        controller.handle(.cancelled)
    }

    /// A press of right Control through the tap: its key down, then its key up after 80 ms.
    private func keyDown(_ tap: HotkeyTap, at now: inout ContinuousClock.Instant) {
        _ = tap.handle(type: .flagsChanged, keyCode: TalkKey.rightControl.keyCode, flags: HotkeyTapTests.rightControlDown, at: now)
        now = now.advanced(by: .milliseconds(80))
    }

    private func keyUp(_ tap: HotkeyTap, at now: inout ContinuousClock.Instant) {
        _ = tap.handle(type: .flagsChanged, keyCode: TalkKey.rightControl.keyCode, flags: [], at: now)
        now = now.advanced(by: .milliseconds(100))
    }

    /// Starts a dictation through the tap that records until the next press of its key:
    /// one press in Press to start and stop, a double press in hold mode. Waits until the
    /// text has read the recording at least once.
    private func startHandsFree(_ mode: TriggerMode) async throws -> (PushToTalkController, HotkeyTap, ContinuousClock.Instant) {
        let (controller, _) = await makeController(withTap: true)
        controller.setTriggerMode(mode, for: .talk)
        let tap = try #require(tapSystem.installed)
        var now = ContinuousClock.now
        keyDown(tap, at: &now)
        keyUp(tap, at: &now)
        if mode != .toggle {
            keyDown(tap, at: &now)
            keyUp(tap, at: &now)
        }
        #expect(controller.state == .handsFree)
        try await waitUntil { recording.reads > 0 }
        return (controller, tap, now.advanced(by: .seconds(2)))
    }

    /// The press that finishes a dictation in Press to start and stop or hands free starts
    /// no pass from its key down on. Its release would cancel a pass that started in
    /// between, but not before the work at the start of that pass that a cancel cannot cut
    /// short, which the paste would wait for.
    @Test(arguments: [TriggerMode.toggle, .hold])
    func noPassStartsOnceTheKeyThatFinishesIsDown(_ mode: TriggerMode) async throws {
        let (controller, tap, start) = try await startHandsFree(mode)
        var now = start
        keyDown(tap, at: &now)
        // A sentence ends while the key is down, so its piece would get a pass at the next
        // read. Several reads later the dictation chose its next step after it at least
        // once, however long the test process stalls.
        recording.samples = CaptionAudio.tone(1.5) + CaptionAudio.silence(1)
        let reads = recording.reads
        try await waitUntil { recording.reads > reads + 3 }
        #expect(passes.sampleCounts.isEmpty)
        keyUp(tap, at: &now)
        try await waitUntil { controller.state == .idle && !inserter.inserted.isEmpty }
        #expect(passes.sampleCounts.isEmpty)
        #expect(inserter.inserted == ["你好"])
        #expect(speech.receivedSampleCounts == [16_000])
    }

    /// A press of the key that turns out to be a shortcut does not finish the dictation, so
    /// the passes go on once it does.
    @Test func passesGoOnWhenThePressOfTheKeyIsAShortcut() async throws {
        let (controller, tap, start) = try await startHandsFree(.toggle)
        var now = start
        keyDown(tap, at: &now)
        recording.samples = CaptionAudio.tone(1.5) + CaptionAudio.silence(1)
        // A key while it is down, such as right Control and C.
        _ = tap.handle(type: .keyDown, keyCode: 8, flags: HotkeyTapTests.rightControlDown, at: now)
        try await waitUntil { passes.sampleCounts.count == 1 }
        keyUp(tap, at: &now)
        #expect(controller.state == .handsFree)
        controller.handle(.cancelled)
        #expect(controller.state == .idle)
    }

    /// For measurements only: the paste joins the pieces the hold transcribed with the rest
    /// of the recording after them.
    @Test func joinedPiecesPasteTheirTextsWithTheRest() async throws {
        let (controller, _) = await makeController()
        controller.joinsLivePieces = true
        speech.queued = [.success("第一句。"), .success("第二句。")]
        // The second sentence has not ended at the release.
        recording.samples = CaptionAudio.tone(1) + CaptionAudio.silence(1) + CaptionAudio.tone(1) + CaptionAudio.silence(0.3)
        mic.recording = AudioRecording(samples: recording.samples, sampleRate: 16_000)
        try await press(controller)
        try await waitUntil { speech.receivedSampleCounts.count == 1 }
        try await release(controller)
        #expect(inserter.inserted == ["第一句。第二句。"])
        let counts = speech.receivedSampleCounts
        try #require(counts.count == 2)
        #expect(counts[0] + counts[1] == recording.samples.count)
    }

    /// Joined pieces need the context the release gives. A vocabulary that changed during
    /// the hold makes the paste the pass over the whole recording.
    @Test func joinedPiecesWithAnotherContextGiveWayToTheWholeRecording() async throws {
        let (controller, _) = await makeController()
        controller.joinsLivePieces = true
        speech.queued = [.success("第一句。"), .success("整段。")]
        recording.samples = CaptionAudio.tone(1) + CaptionAudio.silence(1) + CaptionAudio.tone(1) + CaptionAudio.silence(0.3)
        mic.recording = AudioRecording(samples: recording.samples, sampleRate: 16_000)
        try await press(controller)
        try await waitUntil { speech.receivedSampleCounts.count == 1 }
        controller.addToVocabulary("Orra")
        try await release(controller)
        #expect(inserter.inserted == ["整段。"])
        #expect(speech.receivedSampleCounts.last == recording.samples.count)
    }

    @Test func theSwitchIsSavedAndOffUntilTurnedOn() throws {
        let suite = try TestDefaults("live-text")
        defer { suite.remove() }
        #expect(LiveTextPreference.load(from: suite.defaults) == false)
        var saved: [Bool] = []
        let controller = PushToTalkController(
            capture: mic.capture,
            transcription: speech.transcription,
            insert: inserter.insert,
            showsLiveText: LiveTextPreference.load(from: suite.defaults),
            saveShowsLiveText: {
                saved.append($0)
                LiveTextPreference.save($0, to: suite.defaults)
            },
            dictationLanguage: .chinese
        )
        #expect(controller.showsLiveText == false)
        controller.setShowsLiveText(true)
        controller.setShowsLiveText(true)
        #expect(saved == [true])
        #expect(LiveTextPreference.load(from: suite.defaults))
    }
}
