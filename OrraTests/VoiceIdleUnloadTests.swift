import Foundation
import Synchronization
import Testing
@testable import Orra

/// The idle unload of the voice model, which only the preference voiceIdleUnloadSeconds
/// turns on: after that long without a spoken translation the model is unloaded, and the
/// next translation loads it again. Without the preference the model stays loaded.
@MainActor
struct VoiceIdleUnloadTests {
    let synthesizer = FakeSynthesizer()
    let playback = FakePlayback()
    let clock = TestClock()
    let idle = Duration.seconds(300)

    private func makeSpeech(idleUnloadDelay: Duration?, on: Bool = true) -> TranslationSpeech {
        TranslationSpeech(
            engines: .only(synthesizer),
            playback: playback,
            outputs: { [TranslationSpeechTests.orraMicrophone] },
            folders: { TranslationSpeechTests.folders },
            settings: TranslationSpeech.Settings(isOn: on),
            dictationPoll: .milliseconds(1),
            idleUnloadDelay: idleUnloadDelay,
            sleep: { [clock] in try await clock.sleep(for: $0) }
        )
    }

    private var loads: Int {
        synthesizer.loads.withLock { $0 }
    }

    private var unloads: Int {
        synthesizer.unloads.withLock { $0 }
    }

    /// Lets the tasks the clock woke run, for a moment.
    private func settle() async throws {
        for _ in 0..<25 {
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    /// Moves the clock once the idle timer sleeps on it.
    private func advance(by duration: Duration, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitUntil({ clock.sleeping > 0 }, sourceLocation: sourceLocation)
        clock.advance(by: duration)
        try await settle()
    }

    /// Moves the clock to the end of the idle timer and waits for the unload it asks for,
    /// however long the timer's task takes to get its turn on a busy Mac.
    private func advanceToUnload(_ speech: TranslationSpeech, by duration: Duration, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitUntil({ clock.sleeping > 0 }, sourceLocation: sourceLocation)
        clock.advance(by: duration)
        try await waitUntil({ !speech.isLoaded }, sourceLocation: sourceLocation)
        await speech.waitUntilDone()
    }

    /// Without the preference, as for every user: the model loads once and stays, and no
    /// timer runs.
    @Test func withoutADelayTheVoiceStaysLoaded() async throws {
        let speech = makeSpeech(idleUnloadDelay: nil)
        speech.prepare()
        await speech.waitUntilDone()
        speech.speak("We met at noon.", in: .english)
        await speech.waitUntilDone()
        try await settle()
        #expect(clock.sleeping == 0)
        #expect(speech.isLoaded)
        #expect(loads == 1)
        #expect(unloads == 0)
        // The press of the translation key asks for nothing either.
        speech.voiceForDictation.prepare()
        await speech.waitUntilDone()
        #expect(loads == 1)
    }

    /// The model is unloaded after the delay and not before, counted from the load.
    @Test func theVoiceIsUnloadedAfterTheDelay() async throws {
        let speech = makeSpeech(idleUnloadDelay: idle)
        speech.prepare()
        await speech.waitUntilDone()
        #expect(speech.isLoaded)
        try await advance(by: idle - .seconds(1))
        await speech.waitUntilDone()
        #expect(speech.isLoaded)
        #expect(unloads == 0)
        try await advanceToUnload(speech, by: .seconds(1))
        #expect(unloads == 1)
        #expect(speech.problem == nil)
        // Nothing left to unload, so no timer runs.
        #expect(clock.sleeping == 0)
    }

    /// A translation after the unload loads the model again and is spoken, and the delay
    /// counts anew from its end.
    @Test func aTranslationAfterTheUnloadLoadsTheVoiceAgain() async throws {
        let speech = makeSpeech(idleUnloadDelay: idle)
        speech.prepare()
        await speech.waitUntilDone()
        try await advanceToUnload(speech, by: idle)
        speech.speak("We met at noon.", in: .english)
        await speech.waitUntilDone()
        #expect(speech.isLoaded)
        #expect(loads == 2)
        #expect(synthesizer.spoken.withLock { $0 } == ["en We met at noon."])
        try await advanceToUnload(speech, by: idle)
        #expect(unloads == 2)
    }

    /// Each spoken translation starts the delay again, so a model in use stays loaded.
    @Test func aSpokenTranslationStartsTheDelayAgain() async throws {
        let speech = makeSpeech(idleUnloadDelay: idle)
        speech.prepare()
        await speech.waitUntilDone()
        try await advance(by: idle - .seconds(1))
        speech.speak("We met at noon.", in: .english)
        await speech.waitUntilDone()
        // Past the end of the first timer, which the translation stopped.
        try await advance(by: .seconds(2))
        await speech.waitUntilDone()
        #expect(speech.isLoaded)
        #expect(unloads == 0)
        try await advanceToUnload(speech, by: idle)
        #expect(loads == 1)
        #expect(unloads == 1)
    }

    /// The press of the translation key stops the timer, so the model is not unloaded
    /// during the dictation that needs it, and loads a model that was unloaded.
    @Test func theTranslationKeyKeepsTheVoiceAndLoadsItAgain() async throws {
        let speech = makeSpeech(idleUnloadDelay: idle)
        var dictating = false
        speech.isDictating = { dictating }
        speech.prepare()
        await speech.waitUntilDone()
        try await waitUntil { clock.sleeping == 1 }
        dictating = true
        speech.voiceForDictation.prepare()
        #expect(clock.sleeping == 0)
        clock.advance(by: idle)
        try await settle()
        #expect(speech.isLoaded)
        #expect(unloads == 0)
        dictating = false
        await speech.waitUntilDone()
        // Unloaded while idle, then the key again: loaded once the dictation is over.
        try await advanceToUnload(speech, by: idle)
        dictating = true
        speech.voiceForDictation.prepare()
        try await settle()
        #expect(loads == 1)
        dictating = false
        await speech.waitUntilDone()
        #expect(speech.isLoaded)
        #expect(loads == 2)
    }

    /// Turning the switch off during the delay unloads once, and the timer is gone.
    @Test func turningTheSwitchOffLeavesNoSecondUnload() async throws {
        let speech = makeSpeech(idleUnloadDelay: idle)
        speech.prepare()
        await speech.waitUntilDone()
        try await waitUntil { clock.sleeping == 1 }
        speech.setOn(false)
        await speech.waitUntilDone()
        #expect(clock.sleeping == 0)
        #expect(unloads == 1)
        clock.advance(by: idle)
        try await settle()
        await speech.waitUntilDone()
        #expect(unloads == 1)
        #expect(!speech.isLoaded)
    }

    /// A load that fails after an idle unload shows the usual problem, and no timer runs
    /// for a model that is not loaded.
    @Test func aFailedLoadAfterTheUnloadShowsTheProblem() async throws {
        let speech = makeSpeech(idleUnloadDelay: idle)
        speech.prepare()
        await speech.waitUntilDone()
        try await advanceToUnload(speech, by: idle)
        synthesizer.failsLoad.withLock { $0 = true }
        speech.speak("We met at noon.", in: .english)
        await speech.waitUntilDone()
        #expect(!speech.isLoaded)
        #expect(speech.problem == "The voice model could not be loaded.")
        #expect(synthesizer.spoken.withLock { $0 }.isEmpty)
        try await settle()
        #expect(clock.sleeping == 0)
    }

    /// The preference is not set for anyone, so the model stays loaded. A number of
    /// seconds above 0 sets the delay.
    @Test func thePreferenceIsOffUntilItIsSet() throws {
        try withTestDefaults("voice-idle") { defaults in
            #expect(SpeechPreference.idleUnloadDelay(in: defaults) == nil)
            defaults.set(300, forKey: SpeechPreference.idleUnloadKey)
            #expect(SpeechPreference.idleUnloadDelay(in: defaults) == .seconds(300))
            defaults.set("120", forKey: SpeechPreference.idleUnloadKey)
            #expect(SpeechPreference.idleUnloadDelay(in: defaults) == .seconds(120))
            defaults.set(0, forKey: SpeechPreference.idleUnloadKey)
            #expect(SpeechPreference.idleUnloadDelay(in: defaults) == nil)
            defaults.set(-5, forKey: SpeechPreference.idleUnloadKey)
            #expect(SpeechPreference.idleUnloadDelay(in: defaults) == nil)
        }
    }
}
