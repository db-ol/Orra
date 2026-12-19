import Foundation
import MLX
import Synchronization
import Testing
@testable import Orra

#if canImport(Qwen3TTS)
/// Measures what a memory budget does with the real speech, cleanup and voice models, as
/// the app loads and runs them: the footprint Activity Monitor shows, at rest and at its
/// highest, and the times. Only when asked for, with TEST_RUNNER_ORRA_MEMORY_BUDGET set to
/// `small`, `medium` or `large`, the size whose budget it applies, or to `current` for the
/// budget of this Mac, and only when the three models are on this Mac. MLX's cache limit
/// is one for the process, so run one size per run, on its own, in a Release build:
///
///     TEST_RUNNER_ORRA_MEMORY_BUDGET=medium xcodebuild ... -configuration Release ... ENABLE_TESTABILITY=YES test -only-testing:OrraTests/MemoryBudgetMeasurementTests
///
/// It reads 8 Chinese and 8 English FLEURS clips of the evaluation folder. With
/// TEST_RUNNER_ORRA_MEMORY_BUDGET_OUT set to a folder, the report is written there too.
/// docs/asr-baseline.md has the numbers of 2026-12-19.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["ORRA_MEMORY_BUDGET"] != nil && RealModel.folder != nil && RewriteTestModel.folder != nil))
@MainActor
struct MemoryBudgetMeasurementTests {
    private static func gb(_ bytes: UInt64) -> String { String(format: "%.2f GB", Double(bytes) / 1e9) }
    private static func gb(_ bytes: Int) -> String { String(format: "%.2f GB", Double(bytes) / 1e9) }
    private static func s(_ seconds: Double) -> String { String(format: "%.3f s", seconds) }

    private static func line(_ label: String) -> String {
        "\(label): footprint \(gb(MemoryFootprint.current())), MLX active \(gb(Memory.activeMemory)), MLX cache \(gb(Memory.cacheMemory)), cache limit \(gb(Memory.cacheLimit))\n"
    }

    /// The footprint lags behind what MLX frees.
    private static func settle() async throws {
        try await Task.sleep(for: .seconds(2))
    }

    private static func median(_ values: [Double]) -> Double {
        values.sorted()[values.count / 2]
    }

    /// The highest footprint while `body` runs, sampled every 2 ms.
    private static func peak<T: Sendable>(_ body: () async throws -> T) async rethrows -> (value: T, peak: UInt64) {
        let highest = Mutex<UInt64>(0)
        let sampler = Task.detached {
            while !Task.isCancelled {
                let now = MemoryFootprint.current()
                highest.withLock { $0 = max($0, now) }
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        defer { sampler.cancel() }
        let value = try await body()
        return (value, highest.withLock { $0 })
    }

    private static func clips() throws -> [[Float]] {
        var all: [[Float]] = []
        for set in ["fleurs_zh", "fleurs_en"] {
            for clip in try EvaluationData.clips(in: set, count: 8) {
                all.append(try EvaluationData.samples(set: set, name: clip.name))
            }
        }
        return all
    }

    private static var budget: (name: String, budget: MemoryBudget) {
        switch ProcessInfo.processInfo.environment["ORRA_MEMORY_BUDGET"] {
        case "small": ("small", .forSize(.small))
        case "medium": ("medium", .forSize(.medium))
        case "large": ("large", .forSize(.large))
        default: ("current", .current)
        }
    }

    @Test func theModelsUnderTheBudget() async throws {
        let (name, budget) = Self.budget
        let clips = try Self.clips()
        let cleanupFolder = try #require(RewriteTestModel.folder)
        let voiceFolders = (model: ModelFolders.live.installed(.qwen3Voice), codec: ModelFolders.live.installed(.qwen3VoiceCodec))
        try #require(ModelDisk.isComplete(voiceFolders.model, .qwen3Voice) && ModelDisk.isComplete(voiceFolders.codec, .qwen3VoiceCodec))
        var report = "# Memory budget \(name): cache limit \(budget.cacheLimit.map(Self.gb) ?? "the speech model's"), cache clear after speaking \(budget.clearsCacheAfterSpeaking), chip \(SpeechCorpus.chip()), \(Self.gb(MacMemory.detected)) of memory\n\n"

        // As the engines do before a load, for the budget asked for.
        budget.capCache()
        report += Self.line("Before any load")
        let speech = RealModel.engine()
        var started = ContinuousClock.now
        try await speech.load()
        report += "Speech model load and warm up \(Self.s(started.duration(to: .now) / .seconds(1)))\n"
        report += Self.line("Speech model loaded")
        // speech-swift keeps the lower limit it found.
        if let limit = budget.cacheLimit {
            #expect(Memory.cacheLimit == limit)
        }

        // Dictation with the speech model alone, the second pass counted.
        var times: [Double] = []
        _ = try await Self.peak {
            for clip in clips { _ = try await speech.transcribe(clip) }
        }
        let dictation = try await Self.peak {
            for clip in clips {
                let start = ContinuousClock.now
                _ = try await speech.transcribe(clip)
                times.append(start.duration(to: .now) / .seconds(1))
            }
        }
        report += "Dictation, speech model alone, \(clips.count) clips: median \(Self.s(Self.median(times))), highest footprint \(Self.gb(dictation.peak))\n"
        try await Self.settle()
        report += Self.line("Speech model at rest")

        // Dictation, cleanup, translation and Polish in turns.
        let rewrite = RewriteEngine()
        started = .now
        try await rewrite.load(from: cleanupFolder)
        report += "Cleanup model load \(Self.s(started.duration(to: .now) / .seconds(1)))\n"
        let short = "呃，我们下午两点，哦不对，下午三点开会，然后那个 design review 就是说改到周四。"
        let long = String(repeating: "我们这个季度的 roadmap 主要有三件事，第一是把 onboarding 的转化率提上去，第二是把 latency 压到一秒以内，第三呢就是说要把文档补齐。", count: 4)
        try await rewrite.prepareTranslation(into: .english)
        try await rewrite.preparePolish(.clear)
        var speechTimes: [Double] = []
        var cleanTimes: [Double] = []
        var translateTimes: [Double] = []
        var polishTimes: [Double] = []
        var longTimes: [Double] = []
        let turns = try await Self.peak {
            for round in 0..<6 {
                var start = ContinuousClock.now
                _ = try await speech.transcribe(clips[round])
                speechTimes.append(start.duration(to: .now) / .seconds(1))
                start = .now
                _ = try await rewrite.cleanUp(short)
                cleanTimes.append(start.duration(to: .now) / .seconds(1))
                start = .now
                _ = try await rewrite.translate(short, into: .english)
                translateTimes.append(start.duration(to: .now) / .seconds(1))
                start = .now
                _ = try await rewrite.polish(short, style: .clear)
                polishTimes.append(start.duration(to: .now) / .seconds(1))
                if round < 2 {
                    start = .now
                    _ = try await rewrite.cleanUp(long)
                    longTimes.append(start.duration(to: .now) / .seconds(1))
                }
            }
        }
        report += "Speech and cleanup models in turns: speech \(Self.s(Self.median(speechTimes))), cleanup \(Self.s(Self.median(cleanTimes))), translation \(Self.s(Self.median(translateTimes))), Polish \(Self.s(Self.median(polishTimes))), long cleanup \(Self.s(Self.median(longTimes))), highest footprint \(Self.gb(turns.peak))\n"
        try await Self.settle()
        report += Self.line("Speech and cleanup models at rest")

        // The voice as the app runs it, behind the wrapper that releases the cache.
        let voice = ExclusiveSynthesizer(Qwen3VoiceEngine(), gate: ModelGate(), releaseCache: budget.cacheRelease)
        started = .now
        try await voice.load(model: voiceFolders.model, codec: voiceFolders.codec)
        report += "Voice model load \(Self.s(started.duration(to: .now) / .seconds(1)))\n"
        let text = "Could we move the meeting to three in the afternoon? I will send the notes after it."
        var firsts: [Double] = []
        var totals: [Double] = []
        let speaking = try await Self.peak {
            for _ in 0..<4 {
                let start = ContinuousClock.now
                var first: Double?
                for try await _ in voice.speak(text, in: .english, voice: nil) {
                    if first == nil { first = start.duration(to: .now) / .seconds(1) }
                }
                totals.append(start.duration(to: .now) / .seconds(1))
                firsts.append(first ?? 0)
            }
        }
        report += "Voice, 4 pieces: first sound median \(Self.s(Self.median(firsts))), done \(Self.s(Self.median(totals))), highest footprint \(Self.gb(speaking.peak))\n"
        report += Self.line("All three, right after the last piece")
        try await Self.settle()
        report += Self.line("All three at rest")

        // What the idle unload of the voice gives back, and what a load after it costs.
        await voice.unload()
        report += Self.line("Voice unloaded, at once")
        try await Self.settle()
        report += Self.line("Voice unloaded, at rest")
        started = .now
        try await voice.load(model: voiceFolders.model, codec: voiceFolders.codec)
        let load = started.duration(to: .now) / .seconds(1)
        started = .now
        var first: Double?
        for try await _ in voice.speak(text, in: .english, voice: nil) {
            if first == nil { first = started.duration(to: .now) / .seconds(1) }
        }
        report += "Voice loaded again in \(Self.s(load)), first sound \(Self.s(first ?? 0)) after that\n"

        print(report)
        if let folder = ProcessInfo.processInfo.environment["ORRA_MEMORY_BUDGET_OUT"] {
            try report.write(toFile: folder + "/memory-budget-\(name).txt", atomically: true, encoding: .utf8)
        }
    }
}
#endif
