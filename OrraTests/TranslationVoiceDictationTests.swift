import Foundation
import Synchronization
import Testing
@testable import Orra

/// The translation key with Speak Translation on.
@MainActor
struct TranslationVoiceDictationTests {
    let mic = FakeMicrophone()
    let speech = FakeSpeech()
    let inserter = FakeInserter()

    /// A voice that records what it was handed.
    @MainActor
    final class Recorder {
        var spoken: [String] = []
        var speaks = true
        var alsoPastes = true
        /// Languages the voice does not speak, whose translations are pasted anyway.
        var unspoken: Set<TranslationTarget> = []
        /// How often the voice was told that the translation key went down.
        var prepared = 0

        var voice: TranslationVoice {
            TranslationVoice(
                speaks: { self.speaks },
                alsoPastes: { self.alsoPastes || self.unspoken.contains($0) },
                speak: { text, language in self.spoken.append("\(language.rawValue) \(text)") },
                prepare: { self.prepared += 1 }
            )
        }
    }

    private func controller(_ translation: PushToTalkControllerTests.FakeTranslation, voice: Recorder, language: DictationLanguage = .chinese) async -> PushToTalkController {
        let controller = PushToTalkController(
            capture: mic.capture,
            transcription: speech.transcription,
            translation: translation.model,
            voice: voice.voice,
            insert: inserter.insert,
            frontmostApp: { 100 },
            minimumHold: .zero,
            releaseTail: .zero,
            listeningCueDelay: .zero,
            dictationLanguage: language
        )
        controller.setTranslationKeyOn(true)
        await controller.loadModel()
        speech.reply = "呃，我们下周一，哦不是，下周二开会。"
        return controller
    }

    /// A voice sample for Speak Translation is written down by the speech model at 16 kHz,
    /// without the vocabulary and without a paste, and only once the model is loaded. A
    /// silent sample gives no words.
    @Test func aVoiceSampleIsWrittenDownByTheSpeechModel() async throws {
        let controller = PushToTalkController(
            capture: mic.capture,
            transcription: speech.transcription,
            insert: inserter.insert,
            frontmostApp: { 100 },
            minimumHold: .zero,
            releaseTail: .zero,
            listeningCueDelay: .zero,
            dictationLanguage: .chinese
        )
        let sample = VoiceSample(samples: (0..<96_000).map { sin(Float($0) * 0.05) * 0.3 }, sampleRate: 48_000)
        await #expect(throws: TranscriptionError.modelMissing) {
            try await controller.transcribeVoiceSample(sample)
        }
        await controller.loadModel()
        speech.reply = " We met at noon. "
        #expect(try await controller.transcribeVoiceSample(sample) == "We met at noon.")
        #expect(speech.receivedContexts == [nil])
        #expect(speech.receivedLanguages == [nil])
        #expect(abs((speech.receivedSampleCounts.last ?? 0) - 32_000) < 100)

        let silent = VoiceSample(samples: [Float](repeating: 0, count: 48_000), sampleRate: 16_000)
        #expect(try await controller.transcribeVoiceSample(silent) == "")
        #expect(speech.receivedContexts.count == 1)
        #expect(inserter.inserted.isEmpty)
    }

    /// The translation is spoken and pasted, and Copy Last Dictation still has it.
    @Test func theTranslationIsSpokenAndPasted() async throws {
        let voice = Recorder()
        let controller = await controller(PushToTalkControllerTests.FakeTranslation(), voice: voice)
        try await mic.dictate(controller, with: .rightOption)
        #expect(voice.spoken == ["en We have a meeting next Tuesday."])
        #expect(inserter.inserted == ["We have a meeting next Tuesday."])
        #expect(controller.lastTranscript == "We have a meeting next Tuesday.")
    }

    /// The voice hears of each press of the translation key once, so it can load a model
    /// that was unloaded while idle. Never of the talk key, and not while the switch is off.
    @Test func theVoiceHearsOfTheTranslationKeyOnly() async throws {
        let voice = Recorder()
        let controller = await controller(PushToTalkControllerTests.FakeTranslation(), voice: voice)
        try await mic.dictate(controller, with: .rightControl)
        #expect(voice.prepared == 0)
        try await mic.dictate(controller, with: .rightOption)
        #expect(voice.prepared == 1)
        try await mic.dictate(controller, with: .rightOption)
        #expect(voice.prepared == 2)
        voice.speaks = false
        try await mic.dictate(controller, with: .rightOption)
        #expect(voice.prepared == 2)
    }

    /// A press that may still turn out to be a shortcut starts the microphone early. The
    /// voice hears of it once it counts, and never of one that was dropped.
    @Test func theVoiceHearsOfAnEarlyPressOnceItCounts() async throws {
        let voice = Recorder()
        let controller = await controller(PushToTalkControllerTests.FakeTranslation(), voice: voice)
        controller.handle(.armed, key: .key(.rightOption))
        try await waitUntil { mic.calls == ["start"] }
        #expect(voice.prepared == 0)
        controller.handle(.cancelled, key: .key(.rightOption))
        #expect(controller.state == .idle)
        #expect(voice.prepared == 0)
        try await waitUntil { mic.calls.count == 2 }

        controller.handle(.armed, key: .key(.rightOption))
        try await waitUntil { mic.calls.count == 3 }
        controller.handle(.pressed(isRepeat: false), key: .key(.rightOption))
        #expect(voice.prepared == 1)
        controller.handle(.released, key: .key(.rightOption))
        try await waitUntil { controller.state == .idle }
        #expect(voice.prepared == 1)
        #expect(voice.spoken == ["en We have a meeting next Tuesday."])
    }

    /// With Also paste off, the translation is only spoken.
    @Test func theTranslationCanBeSpokenWithoutPasting() async throws {
        let voice = Recorder()
        voice.alsoPastes = false
        let controller = await controller(PushToTalkControllerTests.FakeTranslation(), voice: voice)
        try await mic.dictate(controller, with: .rightOption)
        #expect(voice.spoken == ["en We have a meeting next Tuesday."])
        #expect(inserter.inserted.isEmpty)
        #expect(controller.lastTranscript == "We have a meeting next Tuesday.")
        #expect(controller.notice == nil)
    }

    /// Only a translation is spoken: not the talk key's dictation, not a translation that
    /// failed its checks, which is pasted as said, and nothing while the switch is off.
    @Test func onlyATranslationIsSpoken() async throws {
        let voice = Recorder()
        voice.alsoPastes = false
        let translation = PushToTalkControllerTests.FakeTranslation(answer: #"{"cleaned": "我们下周二开会。", "translation": "We have a meeting next Tuesday at 3."}"#)
        let controller = await controller(translation, voice: voice)
        try await mic.dictate(controller, with: .rightOption)
        #expect(voice.spoken.isEmpty)
        #expect(inserter.inserted.count == 1)
        #expect(controller.notice == "This dictation was pasted without translation.")
        try await mic.dictate(controller, with: .rightControl)
        #expect(voice.spoken.isEmpty)
        #expect(inserter.inserted.count == 2)
        translation.shared.answer.withLock { $0 = #"{"cleaned": "我们下周二开会。", "translation": "We have a meeting next Tuesday."}"# }
        voice.speaks = false
        try await mic.dictate(controller, with: .rightOption)
        #expect(voice.spoken.isEmpty)
        #expect(inserter.inserted.last == "We have a meeting next Tuesday.")
    }

    /// The voice speaks a translation in its target language: Japanese and Spanish too.
    @Test func eachTranslationIsSpokenInItsLanguage() async throws {
        let voice = Recorder()
        let translation = PushToTalkControllerTests.FakeTranslation(answer: #"{"cleaned": "Can you send me the report today?", "translation": "¿Me puedes mandar el reporte hoy?"}"#)
        let spanish = await controller(translation, voice: voice, language: .spanish)
        speech.reply = "Can you send me the report today?"
        try await mic.dictate(spanish, with: .rightOption)
        #expect(voice.spoken == ["es ¿Me puedes mandar el reporte hoy?"])
        translation.shared.answer.withLock { $0 = #"{"cleaned": "ありがとうございます", "translation": "Thank you very much."}"# }
        let japanese = await controller(translation, voice: voice, language: .japanese)
        speech.reply = "ありがとうございます"
        try await mic.dictate(japanese, with: .rightOption)
        #expect(voice.spoken.last == "en Thank you very much.")
        translation.shared.answer.withLock { $0 = #"{"cleaned": "See you tomorrow.", "translation": "また明日。"}"# }
        speech.reply = "See you tomorrow."
        try await mic.dictate(japanese, with: .rightOption)
        #expect(voice.spoken.last == "ja また明日。")
    }

    /// With Also Paste off, a translation into a language the voice model does not speak,
    /// as CosyVoice3 does not speak Japanese, is pasted, so it is not lost.
    @Test func aTranslationTheVoiceDoesNotSpeakIsPasted() async throws {
        let voice = Recorder()
        voice.alsoPastes = false
        voice.unspoken = [.japanese]
        let translation = PushToTalkControllerTests.FakeTranslation(answer: #"{"cleaned": "See you tomorrow.", "translation": "また明日。"}"#)
        let japanese = await controller(translation, voice: voice, language: .japanese)
        speech.reply = "See you tomorrow."
        try await mic.dictate(japanese, with: .rightOption)
        #expect(voice.spoken == ["ja また明日。"])
        #expect(inserter.inserted == ["また明日。"])
        // An English translation is only spoken.
        translation.shared.answer.withLock { $0 = #"{"cleaned": "ありがとうございます", "translation": "Thank you very much."}"# }
        speech.reply = "ありがとうございます"
        try await mic.dictate(japanese, with: .rightOption)
        #expect(voice.spoken.last == "en Thank you very much.")
        #expect(inserter.inserted == ["また明日。"])
    }
}
