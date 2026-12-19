import Foundation
import Synchronization
import Testing
@testable import Orra

/// Vocabulary words with the same dates, for tests.
func vocabularyWords(_ texts: String..., added: Date = .distantPast) -> [VocabularyWord] {
    vocabularyWords(texts, added: added)
}

func vocabularyWords(_ texts: [String], added: Date = .distantPast) -> [VocabularyWord] {
    texts.map { VocabularyWord($0, added: added) }
}

struct VocabularyTests {
    private let day: TimeInterval = 24 * 60 * 60

    @Test func linesBecomeTermsTrimmedOnceEach() {
        let text = "  Claude Code \n\nQwen3-ASR\nclaude code\n阿里云\n  \n"
        #expect(Vocabulary.terms(from: text) == ["Claude Code", "Qwen3-ASR", "阿里云"])
    }

    @Test func longTermsAreCutAndOnlyRunawayListsAreCapped() {
        let long = String(repeating: "a", count: 100)
        #expect(Vocabulary.terms(from: long) == [String(repeating: "a", count: Vocabulary.maximumLength)])
        let many = (1...1_000).map { "term\($0)" }.joined(separator: "\n")
        #expect(Vocabulary.terms(from: many).count == 1_000)
        let runaway = (1...(Vocabulary.maximumCount + 10)).map { "term\($0)" }
        let terms = Vocabulary.terms(from: runaway)
        #expect(terms.count == Vocabulary.maximumCount)
        #expect(terms.first == "term1")
    }

    @Test func theModelGetsOneTermPerLineOrNothing() {
        #expect(Vocabulary.context([]) == nil)
        #expect(Vocabulary.context(["Orra", "通义千问"]) == "Orra\n通义千问")
    }

    @Test func addingAndRemovingKeepTheListClean() {
        let now = Date(timeIntervalSince1970: 1_000)
        #expect(Vocabulary.adding("  Orra ", to: [], at: now) == [VocabularyWord("Orra", added: now, source: .user)])
        #expect(Vocabulary.adding("Qwen", to: [], at: now, source: .learned).map(\.source) == [.learned])
        let orra = vocabularyWords("Orra")
        #expect(Vocabulary.adding("orra", to: orra, at: now) == orra)
        #expect(Vocabulary.adding("   ", to: orra, at: now) == orra)
        let many = vocabularyWords((1...1_000).map { "term\($0)" })
        #expect(Vocabulary.adding("one more", to: many, at: now).count == 1_001)
        let full = vocabularyWords((1...Vocabulary.maximumCount).map { "term\($0)" })
        #expect(Vocabulary.adding("one more", to: full, at: now) == full)
        #expect(Vocabulary.removing(["orra"], from: vocabularyWords("Orra", "通义千问")) == vocabularyWords("通义千问"))
    }

    /// Import Words adds many words at once: clean as typed words, never one the list
    /// holds, marked as added by the user, with one date, and none past the sanity cap.
    @Test func importingAddsOnlyNewWordsAsTheUsersOwn() {
        let now = Date(timeIntervalSince1970: 1_000)
        let before = [VocabularyWord("Orra", added: .distantPast, lastUsed: now, source: .learned)]
        let words = Vocabulary.importing(["  Quorvia ", "orra", "", "甄若岚", "QUORVIA", String(repeating: "a", count: 100)], into: before, at: now)
        // The word that was there keeps its spelling, dates and source.
        #expect(words.first == before[0])
        #expect(Set(words.dropFirst().map(\.text)) == ["Quorvia", "甄若岚", String(repeating: "a", count: Vocabulary.maximumLength)])
        #expect(words.dropFirst().allSatisfy { $0.added == now && $0.lastUsed == nil && $0.source == .user })
        #expect(Vocabulary.importing([], into: before, at: now) == before)
        #expect(Vocabulary.importing(["ORRA", " "], into: before, at: now) == before)
        // At the cap the first words of the checklist go in and the rest stays out.
        let nearlyFull = vocabularyWords((1...(Vocabulary.maximumCount - 2)).map { "term\($0)" })
        let full = Vocabulary.importing(["one", "two", "three"], into: nearlyFull, at: now)
        #expect(full.count == Vocabulary.maximumCount)
        #expect(Set(full.suffix(2).map(\.text)) == ["one", "two"])
        #expect(Vocabulary.importing(["four"], into: full, at: now) == full)
    }

    /// The words of one import are equally recent, so with more of them than the model
    /// takes, the ones at the top of the checklist reach it, and every older word drops out.
    @Test func ofALongImportTheTopOfTheChecklistReachesTheModel() {
        let now = Date(timeIntervalSince1970: 1_000)
        let old = vocabularyWords("Orra", "通义千问", added: Date(timeIntervalSince1970: 0))
        let imported = (1...(Vocabulary.modelLimit + 50)).map { "name\($0)" }
        let words = Vocabulary.importing(imported, into: old, at: now)
        #expect(words.count == old.count + imported.count)
        #expect(Set(Vocabulary.forModel(words)) == Set(imported.prefix(Vocabulary.modelLimit)))
        // A short import leaves the older words with the model.
        let few = Vocabulary.importing(["Quorvia", "Velloria"], into: old, at: now)
        #expect(Vocabulary.forModel(few) == ["Orra", "通义千问", "Velloria", "Quorvia"])
    }

    @Test func aShortListReachesTheModelWhole() {
        let words = vocabularyWords("Orra", "通义千问")
        #expect(Vocabulary.forModel(words) == ["Orra", "通义千问"])
    }

    @Test func theModelGetsTheWordsAddedOrUsedMostRecently() {
        let start = Date(timeIntervalSince1970: 0)
        // Added one day apart, so later words are more recent.
        var words = (0..<250).map { VocabularyWord("term\($0)", added: start.addingTimeInterval(Double($0) * day)) }
        // An early word used after every word was added counts as recent.
        words[3].lastUsed = start.addingTimeInterval(400 * day)
        // A use older than the word's own addition changes nothing.
        words[10].lastUsed = start
        let chosen = Vocabulary.forModel(words)
        #expect(chosen.count == Vocabulary.modelLimit)
        #expect(chosen.first == "term3")
        #expect(chosen.dropFirst() == ArraySlice((51..<250).map { "term\($0)" }))
        #expect(!chosen.contains("term10"))
        #expect(!chosen.contains("term50"))
    }

    @Test func amongEquallyRecentWordsTheOneAddedLaterIsChosen() {
        let same = Date(timeIntervalSince1970: 1_000)
        // As after the move from 0.1.0, when every word has the same date.
        let words = vocabularyWords((0..<5).map { "term\($0)" }, added: same)
        #expect(Vocabulary.forModel(words, limit: 3) == ["term2", "term3", "term4"])
        var used = words
        used[0].lastUsed = same.addingTimeInterval(1)
        #expect(Vocabulary.forModel(used, limit: 3) == ["term0", "term3", "term4"])
    }

    @Test func namesFromTheScreenComeFirstWithinTheLimit() {
        let start = Date(timeIntervalSince1970: 0)
        let words = (0..<250).map { VocabularyWord("term\($0)", added: start.addingTimeInterval(Double($0) * day)) }
        let chosen = Vocabulary.forModel(words, screenNames: ["Dana Whitfield", "TERM249", "Quorvia", "dana whitfield"])
        // A name the vocabulary holds keeps the vocabulary's spelling, and comes once.
        #expect(Array(chosen.prefix(3)) == ["Dana Whitfield", "term249", "Quorvia"])
        #expect(chosen.count == Vocabulary.modelLimit)
        // The names take the places of the oldest words.
        #expect(chosen.dropFirst(3) == ArraySlice((52..<249).map { "term\($0)" }))
        #expect(Vocabulary.forModel(vocabularyWords("Orra"), screenNames: []) == ["Orra"])
        #expect(Vocabulary.forModel([], screenNames: ["Quorvia"]) == ["Quorvia"])
    }

    @Test func aPasteDatesTheWordsItHoldsIgnoringCase() {
        let then = Date(timeIntervalSince1970: 1_000)
        let now = Date(timeIntervalSince1970: 2_000)
        let words = vocabularyWords("Orra", "通义千问", "IRS", "Qwen3", added: then)
        let marked = Vocabulary.markingUsed(in: "ORRA 用了通义千问，firs 不算，qwen3。", words, at: now)
        #expect(marked.map(\.lastUsed) == [now, now, nil, now])
        #expect(marked.map(\.text) == words.map(\.text))
        #expect(marked.map(\.added) == words.map(\.added))
        // Inside a longer Latin word it is not the word.
        #expect(Vocabulary.markingUsed(in: "Orrange", words, at: now).allSatisfy { $0.lastUsed == nil })
        // A later match counts when an earlier one is inside a word.
        #expect(Vocabulary.markingUsed(in: "Orrange and Orra", words, at: now)[0].lastUsed == now)
    }

    @Test func wordsAtEitherEndOfLatinOrWithSymbolsAreFoundOnlyWhole() {
        let now = Date(timeIntervalSince1970: 2_000)
        let cases: [(term: String, text: String, used: Bool)] = [
            ("Qwen3-ASR", "we use QWEN3-asr now", true),
            ("Qwen3-ASR", "Qwen3-ASRs", false),
            ("Claude Code", "Ask claude code.", true),
            ("Claude Code", "claude coder", false),
            ("C++", "learn c++ today", true),
            ("C++", "learn objc++", false),
            ("AI", "用AI写字", true),
            ("AI", "AIs", false),
            ("iOS 18", "新的 iOS 18。", true),
            ("通义千问", "我用通义千问写", true),
            ("通义千问", "通义问千", false),
            ("瑞麒 G 六", "瑞麒 g 六", true),
            ("Orra", "", false)
        ]
        for (term, text, used) in cases {
            let marked = Vocabulary.markingUsed(in: text, vocabularyWords(term), at: now)
            #expect((marked[0].lastUsed == now) == used, "\(term) in \(text)")
        }
    }

    @Test func aPasteFindsItsWordsAmongThousands() {
        let now = Date(timeIntervalSince1970: 2_000)
        var texts = (0..<2_500).map { "term\($0)" }
        texts += (0..<2_499).map { "词\(Character(UnicodeScalar(0x4E00 + $0)!))语" }
        texts.append("通义千问")
        let words = vocabularyWords(texts)
        let marked = Vocabulary.markingUsed(in: "Term42 和 term2499，还有通义千问，term25000 不算，词丁语也算。", words, at: now)
        let used = Set(marked.filter { $0.lastUsed == now }.map(\.text))
        #expect(used == ["term42", "term2499", "通义千问", "词\(Character(UnicodeScalar(0x4E01)!))语"])
    }

    @Test func aCopiedWordCanBeAddedButNotALongText() {
        #expect(Vocabulary.candidate(fromClipboard: "  KVLite-Nova \n", in: []) == "KVLite-Nova")
        #expect(Vocabulary.candidate(fromClipboard: "kvlite-nova", in: vocabularyWords("KVLite-Nova")) == nil)
        #expect(Vocabulary.candidate(fromClipboard: "two\nlines", in: []) == nil)
        #expect(Vocabulary.candidate(fromClipboard: String(repeating: "a", count: 41), in: []) == nil)
        #expect(Vocabulary.candidate(fromClipboard: nil, in: []) == nil)
    }

    @MainActor
    @Test func theClipboardIsNotReadWhileDictating() async {
        let reads = Mutex(0)
        var dictating = true
        let clipboard = ClipboardWord(read: { reads.withLock { $0 += 1 }; return "KVLite-Nova" }, isDictating: { dictating }, vocabulary: { [] })
        #expect(clipboard.refresh() == nil)
        #expect(reads.withLock { $0 } == 0)
        #expect(clipboard.word == nil)
        dictating = false
        await clipboard.refresh()?.value
        #expect(reads.withLock { $0 } == 1)
        #expect(clipboard.word == "KVLite-Nova")
        clipboard.clear()
        #expect(clipboard.word == nil)
    }

    /// The app that copied the text provides it only when asked, and is slow. The menu
    /// opens at once and offers the word once the text came.
    @MainActor
    @Test func aSlowClipboardDoesNotHoldTheMainActor() async {
        let (stream, copied) = AsyncStream<String?>.makeStream()
        let clipboard = ClipboardWord(read: {
            for await text in stream { return text }
            return nil
        }, isDictating: { false }, vocabulary: { [] })
        let read = clipboard.refresh()
        #expect(clipboard.word == nil)
        copied.yield("KVLite-Nova")
        await read?.value
        #expect(clipboard.word == "KVLite-Nova")
    }

    @MainActor
    @Test func aReadThatEndsAfterDictationStartsIsDropped() async {
        let (stream, copied) = AsyncStream<String?>.makeStream()
        var dictating = false
        let clipboard = ClipboardWord(read: {
            for await text in stream { return text }
            return nil
        }, isDictating: { dictating }, vocabulary: { [] })
        let read = clipboard.refresh()
        dictating = true
        copied.yield("KVLite-Nova")
        await read?.value
        #expect(clipboard.word == nil)
    }

    /// Two menus opened while the copying app was slow. The read of the first ends last
    /// and changes nothing.
    @MainActor
    @Test func theReadOfTheLatestMenuWins() async {
        let (firstStream, first) = AsyncStream<String?>.makeStream()
        let (secondStream, second) = AsyncStream<String?>.makeStream()
        let streams = Mutex([firstStream, secondStream])
        let clipboard = ClipboardWord(read: {
            let stream = streams.withLock { $0.removeFirst() }
            // In a task of its own, so the read ignores the refresh that drops it, as a read
            // that waits for another app does.
            return await Task {
                for await text in stream { return text }
                return nil
            }.value
        }, isDictating: { false }, vocabulary: { [] })
        let firstRead = clipboard.refresh()
        let secondRead = clipboard.refresh()
        second.yield("Qwen3-ASR")
        await secondRead?.value
        #expect(clipboard.word == "Qwen3-ASR")
        first.yield("KVLite-Nova")
        await firstRead?.value
        #expect(clipboard.word == "Qwen3-ASR")
    }

    @Test func theVocabularyIsSavedOnThisMacWithItsDates() throws {
        try withTestDefaults("vocabulary") { defaults in
            #expect(VocabularyPreference.load(from: defaults).isEmpty)
            let words = [
                VocabularyWord("Orra", added: Date(timeIntervalSince1970: 1_000), lastUsed: Date(timeIntervalSince1970: 3_000)),
                VocabularyWord("通义千问", added: Date(timeIntervalSince1970: 2_000))
            ]
            VocabularyPreference.save(words, to: defaults)
            #expect(VocabularyPreference.load(from: defaults) == words)
        }
    }

    @Test func theWordsOfOrra010AreTakenOverWithoutLosingAny() throws {
        try withTestDefaults("vocabulary") { defaults in
            let old = (1...100).map { "term\($0)" } + ["Orra", "通义千问"]
            defaults.set(old, forKey: VocabularyPreference.legacyKey)
            let moved = Date(timeIntervalSince1970: 5_000)
            let words = VocabularyPreference.load(from: defaults, now: moved)
            #expect(words.map(\.text) == old)
            #expect(words.allSatisfy { $0.added == moved && $0.lastUsed == nil && $0.source == nil })
            // Saved at once, so a later launch keeps the dates of the move.
            #expect(defaults.data(forKey: VocabularyPreference.defaultsKey) != nil)
            #expect(VocabularyPreference.load(from: defaults, now: .distantFuture) == words)
            // Every save also writes the plain list, which 0.1.0 reads.
            let later = Vocabulary.adding("Qwen", to: words, at: moved.addingTimeInterval(1))
            VocabularyPreference.save(later, to: defaults)
            #expect(VocabularyPreference.load(from: defaults, now: .distantFuture) == later)
            #expect(defaults.stringArray(forKey: VocabularyPreference.legacyKey) == old + ["Qwen"])
        }
    }

    @Test func wordsAddedAfterGoingBackToOrra010AreKept() throws {
        try withTestDefaults("vocabulary") { defaults in
            let added = Date(timeIntervalSince1970: 1_000)
            let words = vocabularyWords((1...150).map { "term\($0)" }, added: added)
            VocabularyPreference.save(words, to: defaults)
            // 0.1.0 read the first 100, the user added one and it saved those 101 words.
            defaults.set((1...100).map { "term\($0)" } + ["Orra"], forKey: VocabularyPreference.legacyKey)
            let back = Date(timeIntervalSince1970: 9_000)
            let loaded = VocabularyPreference.load(from: defaults, now: back)
            #expect(loaded.map(\.text) == words.map(\.text) + ["Orra"])
            #expect(loaded.dropLast().allSatisfy { $0.added == added })
            #expect(loaded.last?.added == back)
            #expect(VocabularyPreference.load(from: defaults, now: .distantFuture) == loaded)
        }
    }

    @Test func anUnreadableSaveFallsBackToTheWordsOfTheLastSave() throws {
        try withTestDefaults("vocabulary") { defaults in
            VocabularyPreference.save(vocabularyWords("Orra", "Qwen"), to: defaults)
            defaults.set(Data("not json".utf8), forKey: VocabularyPreference.defaultsKey)
            let now = Date(timeIntervalSince1970: 7_000)
            #expect(VocabularyPreference.load(from: defaults, now: now) == vocabularyWords("Orra", "Qwen", added: now))
            // The unreadable value is replaced.
            #expect(VocabularyPreference.load(from: defaults, now: .distantFuture) == vocabularyWords("Orra", "Qwen", added: now))
        }
    }

    @Test func savesInTheBackgroundKeepTheirOrder() throws {
        let suite = try TestDefaults("vocabulary")
        defer { suite.remove() }
        for count in 1...20 {
            VocabularyPreference.saveInBackground(vocabularyWords((0..<count).map { "term\($0)" }), suiteName: suite.name)
        }
        VocabularyPreference.flush()
        #expect(VocabularyPreference.load(from: suite.defaults).count == 20)
    }

    @MainActor
    @Test func tableRowsShowWhereAWordCameFromAndHowItWasMisheard() {
        var store = CorrectionStore()
        let date = Date(timeIntervalSince1970: 1_000)
        for heard in ["Aura", "Ora", "Aura"] {
            store.record(Correction(heard: heard, corrected: "Orra"), at: date)
        }
        _ = store.acceptSeen(of: "Orra")
        // Seen only, not learned.
        store.record(Correction(heard: "Quen", corrected: "Qwen"), at: date)
        let used = Date(timeIntervalSince1970: 9_000)
        let words = [VocabularyWord("orra", added: date), VocabularyWord("Qwen", added: date, lastUsed: used)]
        let rows = VocabularyList.rows(words, store: store)
        // Words kept from 0.1.0 do not know their source: accepted pairs decide.
        #expect(rows.map(\.isLearned) == [true, false])
        #expect(rows.map(\.heardAs) == ["Aura, Ora", ""])
        #expect(rows.map(\.lastUsed) == [nil, used])
        #expect(rows[1].lastActive == used)
        // A word the user typed stays theirs after a correction of it is accepted, and a
        // learned word stays learned after the learning store is cleared.
        let sourced = [VocabularyWord("Orra", added: date, source: .user), VocabularyWord("Qwen", added: date, source: .learned)]
        #expect(VocabularyList.rows(sourced, store: store).map(\.isLearned) == [false, true])
        #expect(VocabularyList.rows(sourced, store: CorrectionStore()).map(\.isLearned) == [false, true])
    }

    @MainActor
    @Test func theSearchMatchesWordsAndMisheardSpellingsIgnoringCase() {
        var store = CorrectionStore()
        store.record(Correction(heard: "Aura", corrected: "Orra"), at: .distantPast)
        _ = store.acceptSeen(of: "Orra")
        let rows = VocabularyList.rows(vocabularyWords("Orra", "通义千问", "Qwen"), store: store)
        #expect(VocabularyList.filter(rows, by: "").map(\.word) == ["Orra", "通义千问", "Qwen"])
        #expect(VocabularyList.filter(rows, by: " AUR ").map(\.word) == ["Orra"])
        #expect(VocabularyList.filter(rows, by: "千问").map(\.word) == ["通义千问"])
        #expect(VocabularyList.filter(rows, by: "q").map(\.word) == ["Qwen"])
    }

    @MainActor
    @Test func removingFromTheTableForgetsLearnedWords() {
        let controller = PushToTalkController(capture: FakeMicrophone().capture, transcription: FakeSpeech().transcription, insert: { _ in .pasted }, dictationLanguage: .chinese)
        let learning = CorrectionLearning(
            isOn: true,
            store: CorrectionStore(),
            watcher: CorrectionWatcher(),
            saveSetting: { _ in },
            saveStore: { _ in },
            addToVocabulary: { controller.addToVocabulary($0, source: .learned) },
            removeFromVocabulary: { controller.removeFromVocabulary([$0]) },
            isInVocabulary: { controller.vocabularyContains($0) }
        )
        var learned: [CorrectionLearning.Learned] = []
        learning.onLearned = { learned.append($0) }
        controller.addToVocabulary("Qwen")
        controller.addToVocabulary("通义千问")
        learning.record(Correction(heard: "Aura", corrected: "Orra"))
        #expect(controller.vocabulary.map(\.text) == ["Qwen", "通义千问", "Orra"])
        #expect(controller.vocabulary.map(\.source) == [.user, .user, .learned])
        #expect(learning.store.acceptedWords == ["Orra"])
        VocabularyList.remove(["orra", "qwen"], pushToTalk: controller, learning: learning)
        #expect(controller.vocabulary.map(\.text) == ["通义千问"])
        #expect(learning.store.acceptedWords.isEmpty)
        // The next fix learns it again, with the notice.
        learning.record(Correction(heard: "Aura", corrected: "Orra"))
        #expect(learned.map(\.outcome) == [.added, .added])
        #expect(controller.vocabulary.map(\.text) == ["通义千问", "Orra"])
    }

    /// Undo after Import Words takes out the words the import added and leaves every word
    /// that was there before, also one the checklist found in another spelling. A word of
    /// the import that the user removed since is not counted any more.
    @MainActor
    @Test func undoingAnImportRemovesExactlyItsWords() {
        let controller = PushToTalkController(capture: FakeMicrophone().capture, transcription: FakeSpeech().transcription, insert: { _ in .pasted }, dictationLanguage: .chinese)
        let learning = CorrectionLearning(isOn: false, store: CorrectionStore(), watcher: CorrectionWatcher(), saveSetting: { _ in }, saveStore: { _ in }, addToVocabulary: { _ in .added }, removeFromVocabulary: { _ in })
        controller.addToVocabulary("gRPC")
        controller.addToVocabulary("通义千问")
        let imported = controller.importIntoVocabulary(["Quorvia", "GRPC", "甄若岚", "Velloria"])
        #expect(imported == ["Quorvia", "甄若岚", "Velloria"])
        #expect(controller.vocabulary.count == 5)
        // The user removes one of them in the table.
        controller.removeFromVocabulary(["velloria"])
        let left = VocabularyList.stillThere(imported, in: controller.vocabulary)
        #expect(left == ["Quorvia", "甄若岚"])
        #expect(VocabularyImportText.added(left.count) == "Added 2 words.")
        VocabularyList.undoImport(of: left, pushToTalk: controller, learning: learning)
        #expect(controller.vocabulary.map(\.text) == ["gRPC", "通义千问"])
        #expect(VocabularyList.stillThere(left, in: controller.vocabulary).isEmpty)
        #expect(VocabularyList.stillThere([], in: controller.vocabulary).isEmpty)
    }

    @MainActor
    @Test func theHeaderSaysHowManyWordsTheModelGets() {
        #expect(VocabularyList.summary(count: 1) == "1 word")
        #expect(VocabularyList.summary(count: 200) == "200 words")
        #expect(VocabularyList.summary(count: 236) == "236 words. Orra gives the 200 most recently added or used to the speech model.")
    }

    @Test func onlyTermsInAnyOrderAndRepeatedCountAsAnEcho() {
        let terms = ["极速借呗", "IRS transcripts", "Pine Bluff", "瑞麒 G 六"]
        #expect(VocabularyEcho.isOnlyTerms("极速借呗。", of: terms))
        #expect(VocabularyEcho.isOnlyTerms("极速借呗", of: terms))
        #expect(VocabularyEcho.isOnlyTerms("I R S transcripts。极速借呗。Pine Bluff。", of: terms))
        #expect(VocabularyEcho.isOnlyTerms("pine bluff, PINE BLUFF! 極速借唄", of: terms))
        #expect(VocabularyEcho.isOnlyTerms("瑞麒G六，极速借呗", of: terms))
    }

    @Test func aLastTermCutShortStillCountsAfterAWholeOne() {
        let terms = ["极速借呗", "Equifax reports", "Rafael Rosen"]
        #expect(VocabularyEcho.isOnlyTerms("极速借呗。Equifax repo", of: terms))
        #expect(VocabularyEcho.isOnlyTerms("极速借呗。 Rafael R", of: terms))
        #expect(!VocabularyEcho.isOnlyTerms("Equifax", of: terms))
    }

    @Test func speechAroundTermsIsNotAnEcho() {
        let terms = ["Orra", "极速借呗", "a"]
        #expect(!VocabularyEcho.isOnlyTerms("我们用 Orra 写字", of: terms))
        #expect(!VocabularyEcho.isOnlyTerms("Orra is great", of: terms))
        #expect(!VocabularyEcho.isOnlyTerms("极速借呗怎么样", of: terms))
        #expect(!VocabularyEcho.isOnlyTerms("你好", of: terms))
    }

    @Test func traditionalCharactersMatchInMostlyEnglishText() {
        let terms = ["极速借呗", "IRS transcripts", "Pine Bluff", "Equifax reports", "Rafael Rosen"]
        #expect(VocabularyEcho.isOnlyTerms("Pine Bluff IRS transcripts Equifax reports Rafael Rosen 極速借唄", of: terms))
    }

    @Test func fullWidthLatinAndAccentsMatch() {
        #expect(VocabularyEcho.isOnlyTerms("ＯＲＲＡ", of: ["Orra"]))
        #expect(VocabularyEcho.isOnlyTerms("café", of: ["Cafe"]))
        #expect(VocabularyEcho.isOnlyTerms("Cafe", of: ["café"]))
    }

    @Test func emptyTextOrNoTermsIsNeverAnEcho() {
        #expect(!VocabularyEcho.isOnlyTerms("", of: ["Orra"]))
        #expect(!VocabularyEcho.isOnlyTerms("。，  ", of: ["Orra"]))
        #expect(!VocabularyEcho.isOnlyTerms("Orra", of: []))
        #expect(!VocabularyEcho.isOnlyTerms("Orra", of: ["。", "  "]))
    }
}

/// The vocabulary table grows with its rows, so Remove sits right under the last word.
struct VocabularyTableHeightTests {
    @Test func theTableFitsItsRowsUpToTheMaximum() {
        #expect(VocabularyTable.height(rows: 0) == VocabularyTable.height(rows: 3))
        #expect(VocabularyTable.height(rows: 5) > VocabularyTable.height(rows: 4))
        #expect(VocabularyTable.height(rows: 5000) == VocabularyTable.maximumHeight)
    }
}
