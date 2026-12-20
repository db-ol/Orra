import Foundation
import Testing
@testable import Orra

/// Runs the real model on the 75 mixed cases of Tools/rewrite-eval/mixed-english.jsonl,
/// for the translation key of a user who dictates in Chinese and wants written English:
/// Chinese with English words, sentences that switch language, Chinese only, rough English
/// and clear English. Only when asked for, with TEST_RUNNER_ORRA_MIXED_EVAL=1, and only
/// when the model is on this Mac, see RewriteTestModel. It loads 3 GB, so run it on its
/// own, in a Release build, as CleanupModelEvaluationTests says:
///
///     TEST_RUNNER_ORRA_MIXED_EVAL=1 TEST_RUNNER_ORRA_REWRITE_MODEL_DIR=<folder> xcodebuild ... -configuration Release ... ENABLE_TESTABILITY=YES test -only-testing:OrraTests/MixedEnglishEvaluationTests
///
/// Each case runs as the app runs it, after the filler and number rules, through the
/// translation step with cleanup on. The report scores two choices of Translate into:
/// English, which sends every case into English, and Automatic, which sends the English
/// and mostly English ones into Chinese. Per category it counts the strings that must
/// stay and are in the paste, the strings that must go and are gone, the pastes with a Han
/// character, the pastes that are the text as said, what the step did and the times. The
/// report holds IDs and counts, no text. With TEST_RUNNER_ORRA_MIXED_DETAILS=<file> it
/// also writes every run with its text to that file, one JSON object per line, for a
/// person to read and for `score.py --mixed`. The cases are written by hand and hold no
/// one's dictation.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["ORRA_MIXED_EVAL"] != nil && RewriteTestModel.folder != nil))
struct MixedEnglishEvaluationTests {
    /// What one run of the step gave for a case and a target.
    private struct Run {
        let result: TranslationStep.Result
        let seconds: Double
    }

    private static func run(_ source: String, into target: TranslationTarget, engine: RewriteEngine) async -> Run {
        let call = StepModelCall()
        let started = ContinuousClock.now
        let result = await TranslationStep.run(source, into: target, cleansUp: true, complete: { text, target in
            try await call.answer { try await engine.translate(text, into: target, usingPrefixCache: true) }
        })
        // Until the paste, as in the app, and not the rest of a call that timed out.
        let seconds = started.duration(to: .now) / .seconds(1)
        _ = await call.completion(timedOut: result.outcome == .timedOut)
        return Run(result: result, seconds: seconds)
    }

    private static func hasHan(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: TranslationDirection.isHan)
    }

    @Test func mixedCasesIntoEnglish() async throws {
        let folder = try #require(RewriteTestModel.folder)
        let engine = RewriteEngine()
        try await engine.load(from: folder)
        for target in DictationLanguage.chinese.translationTargets {
            try await engine.prepareTranslation(into: target)
        }
        let cases = try MixedEnglishCases.all()
        // A first call after the load is slower, so it is not one of the cases.
        _ = await Self.run("我们下周二开会。", into: .english, engine: engine)

        var runs: [String: [TranslationTarget: Run]] = [:]
        var details = ""
        for item in cases {
            #expect(item.source.count <= TranslationStep.maximumLength, "\(item.id)")
            var targets: [TranslationTarget] = [.english]
            if let automatic = TranslationDirection.automatic.target(for: item.source), automatic != .english {
                targets.append(automatic)
            }
            for target in targets {
                let run = await Self.run(item.source, into: target, engine: engine)
                runs[item.id, default: [:]][target] = run
                #expect(run.result.outcome != .timedOut, "\(item.id) \(target)")
            }
        }
        await engine.unload()

        var report = "\(cases.count) mixed cases, each after the filler and number rules, with cleanup on\n"
        var medians: [TranslationDirection: Double] = [:]
        for mode in [TranslationDirection.english, .automatic] {
            report += "\nTranslate into \(mode.rawValue)\n"
            report += "category, cases, into English, must_keep kept, must_drop gone, pastes with Han, pasted as said, held back or failed, median s, max s\n"
            var totals = (cases: 0, english: 0, keep: 0, kept: 0, drop: 0, gone: 0, han: 0, asSaid: 0, held: 0)
            var allSeconds: [Double] = []
            var lost: [String] = []
            var left: [String] = []
            var held: [String] = []
            var han: [String] = []
            var categories: [String] = []
            for item in cases where !categories.contains(item.category) {
                categories.append(item.category)
            }
            for category in categories {
                var row = (cases: 0, english: 0, keep: 0, kept: 0, drop: 0, gone: 0, han: 0, asSaid: 0, held: 0)
                var seconds: [Double] = []
                for item in cases where item.category == category {
                    let target = try #require(mode.target(for: item.source))
                    let run = try #require(runs[item.id]?[target])
                    let pasted = run.result.text
                    row.cases += 1
                    seconds.append(run.seconds)
                    if target == .english {
                        row.english += 1
                    }
                    let missing = item.lost(in: pasted)
                    row.keep += item.mustKeep.count
                    row.kept += item.mustKeep.count - missing.count
                    let remaining = item.left(in: pasted)
                    row.drop += item.mustDrop.count
                    row.gone += item.mustDrop.count - remaining.count
                    if !missing.isEmpty {
                        lost.append(item.id)
                    }
                    if !remaining.isEmpty {
                        left.append(item.id)
                    }
                    if Self.hasHan(pasted) {
                        row.han += 1
                        han.append(item.id)
                    }
                    if pasted == item.source {
                        row.asSaid += 1
                    }
                    switch run.result.outcome {
                    case .translated, .unchanged:
                        break
                    case .unreadable, .heldBack, .timedOut, .failed:
                        row.held += 1
                        held.append("\(item.id) (\(run.result.outcome.logName))")
                    }
                    if mode == .english {
                        let line: [String: Any] = [
                            "id": item.id, "category": item.category, "source": item.source, "output": pasted,
                            "untranslated": run.result.untranslated, "outcome": run.result.outcome.logName, "seconds": run.seconds,
                            "automatic": TranslationDirection.automatic.target(for: item.source)?.rawValue ?? NSNull(),
                            "automaticOutput": runs[item.id]?[.chinese]?.result.text ?? NSNull(),
                        ]
                        details += String(decoding: try JSONSerialization.data(withJSONObject: line, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self) + "\n"
                    }
                }
                report += "\(category), \(row.cases), \(row.english), \(row.kept) of \(row.keep), \(row.gone) of \(row.drop), \(row.han), \(row.asSaid), \(row.held), \(TranslationScoring.format(TranslationScoring.median(seconds))), \(TranslationScoring.format(seconds.max() ?? 0))\n"
                totals.cases += row.cases
                totals.english += row.english
                totals.keep += row.keep
                totals.kept += row.kept
                totals.drop += row.drop
                totals.gone += row.gone
                totals.han += row.han
                totals.asSaid += row.asSaid
                totals.held += row.held
                // The long cases have a section of their own in the times.
                if category != "long" {
                    allSeconds += seconds
                }
            }
            report += "all, \(totals.cases), \(totals.english), \(totals.kept) of \(totals.keep), \(totals.gone) of \(totals.drop), \(totals.han), \(totals.asSaid), \(totals.held), \(TranslationScoring.format(TranslationScoring.median(allSeconds))), \(TranslationScoring.format(allSeconds.max() ?? 0)) (times without the long cases)\n"
            report += "must_keep strings missing in: \(lost.joined(separator: " "))\n"
            report += "must_drop strings left in: \(left.joined(separator: " "))\n"
            report += "pastes with Han: \(han.joined(separator: " "))\n"
            report += "held back or failed: \(held.joined(separator: ", "))\n"
            medians[mode] = TranslationScoring.median(allSeconds)
        }

        print(report)
        Attachment.record(report, named: "mixed-english-evaluation.txt")
        let environment = ProcessInfo.processInfo.environment
        if let path = environment["ORRA_MIXED_REPORT"] {
            try report.write(toFile: path, atomically: true, encoding: .utf8)
        }
        if let path = environment["ORRA_MIXED_DETAILS"] {
            try details.write(toFile: path, atomically: true, encoding: .utf8)
        }
        // The benchmark measured medians of 0.3 s with the prefix cache.
        #expect((medians[.english] ?? 0) < 1.0)
    }
}
