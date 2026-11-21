import Foundation

/// A word the speech model wrote one way and the user changed to another, such as
/// "克劳德" to "Claude".
nonisolated struct Correction: Codable, Equatable, Hashable, Sendable {
    var heard: String
    var corrected: String
}

/// A fix the user made in dictated text: a misheard word Orra learns on its own, or a word
/// it offers to add after a fix of one Chinese character.
nonisolated enum Finding: Equatable, Hashable, Sendable {
    case word(Correction)
    case suggestion(WordSuggestion)

    /// The word pair, as heard and as corrected.
    var correction: Correction {
        switch self {
        case .word(let correction): correction
        case .suggestion(let suggestion): suggestion.pair
        }
    }

    /// Whether this is a word Orra learns on its own.
    var isWord: Bool {
        if case .word = self { true } else { false }
    }
}

/// Finds the corrections a user made in dictated text, from the field's text right after
/// the paste and a little later. Pure, so tests can feed it text.
nonisolated enum CorrectionFinder {
    /// The longest a heard or corrected word may be, in characters.
    static let maximumLength = 12
    /// The most Chinese characters a heard or corrected word may have. A longer span is a
    /// phrase, not a name, and is never learned.
    static let maximumHanCount = 8
    /// Above this many character pairs the two texts are not compared character by
    /// character, and the whole changed span is judged as one edit.
    static let maximumComparison = 250_000

    /// One changed stretch: where it is in the pasted text and in the edited text.
    struct Hunk: Equatable, Sendable {
        var old: Range<Int>
        var new: Range<Int>
    }

    /// The fixes in a field that changed from `before` to `after` in one step, as tests and
    /// simple callers see it. The watcher follows the paste over many readings with
    /// PasteTracker instead.
    static func findings(pasted: String, before: String, after: String) -> [Finding] {
        guard var tracker = PasteTracker(pasted: pasted, field: before) else { return [] }
        tracker.update(to: after)
        return findings(pasted: pasted, edited: tracker.pasteNow)
    }

    /// What each separate edit that turned the pasted text into `edited` calls for, in the
    /// order of the text: a word to learn, or after a fix of one Chinese character, a word
    /// to offer. Edits with at least two unchanged characters between them, or a space or
    /// a punctuation mark, are judged on their own, so fixing a name and a particle in the
    /// same sentence learns the name only. An edit is skipped when it is a deletion or an
    /// addition, a rewrite, a change of case or word ending, one that only gives numbers
    /// other values, digits, grammar, too long, or a change that does not sound alike.
    static func findings(pasted: String, edited: String) -> [Finding] {
        locatedFindings(pasted: pasted, edited: edited).map(\.finding)
    }

    /// A finding and the span of the pasted text it covers, in characters. The watcher
    /// compares spans to tell that a later finding replaces an earlier one.
    struct Located: Equatable, Sendable {
        var span: Range<Int>
        var finding: Finding
    }

    /// The findings, as `findings(pasted:edited:)` gives them, with their spans. `replaced`
    /// holds the spans of the words Orra replaced in the pasted text. A fix in one of them
    /// that only gives numbers other values is left to `translate(_:pasted:replacements:)`,
    /// since it may put back what the speech model wrote, as Qwen3 to Qwen2 does after a
    /// pair of Qwen2 to Qwen3 that an earlier version learned.
    static func locatedFindings(pasted: String, edited editedText: String, replaced: [Range<Int>] = []) -> [Located] {
        let paste = Array(pasted)
        var edited = Array(editedText)
        guard !paste.isEmpty else { return [] }
        // Punctuation or spaces typed right after the paste, such as a closing period.
        while edited.count > paste.count, let last = edited.last, isSeparator(last), paste.last.map({ !isSeparator($0) }) ?? true {
            edited.removeLast()
        }
        guard edited != paste else { return [] }
        let hunks = joiningCaseChanges(hunks(paste, edited), paste, edited)
        var found: [Located] = []
        for (index, hunk) in hunks.enumerated() {
            // The unchanged text around the edit, up to the edits next to it, in the edited
            // text. A guessed word stays inside it.
            let lower = index > 0 ? hunks[index - 1].new.upperBound : 0
            let upper = index + 1 < hunks.count ? hunks[index + 1].new.lowerBound : edited.count
            let inReplacedWord = replaced.contains { $0.overlaps(hunk.old) }
            if let finding = judge(hunk, paste, edited, within: lower..<upper, inReplacedWord: inReplacedWord) {
                found.append(finding)
            }
        }
        return found
    }

    /// The separate edits between the two texts. Characters kept by the longest common
    /// subsequence split the changed span into edits. Edits closer than two characters
    /// without a space or punctuation between them are one edit, and a Latin word is taken
    /// whole, with its digits and joining marks, so KVLite-Nova and Qwen3 stay one word,
    /// and a letter typed into Ora or taken out of it changes the whole word. When less
    /// than half of the pasted text is kept, the text was rewritten, and the whole changed
    /// span is one edit.
    static func hunks(_ paste: [Character], _ edited: [Character]) -> [Hunk] {
        let (prefix, suffix) = commonEnds(paste, edited)
        let whole = Hunk(old: prefix..<(paste.count - suffix), new: prefix..<(edited.count - suffix))
        var hunks = [whole]
        let old = Array(paste[whole.old])
        let new = Array(edited[whole.new])
        if old.count * new.count <= maximumComparison {
            let kept = commonCharacters(old, new)
            if (prefix + suffix + kept.count) * 2 >= paste.count {
                hunks = []
                var position = (old: 0, new: 0)
                for match in kept + [(old: old.count, new: new.count)] {
                    if match.old > position.old || match.new > position.new {
                        hunks.append(Hunk(old: (prefix + position.old)..<(prefix + match.old),
                                          new: (prefix + position.new)..<(prefix + match.new)))
                    }
                    position = (match.old + 1, match.new + 1)
                }
            }
        }
        // Edits one plain character apart are one edit, as 力热吧 and 丽热巴 are. A grammar
        // swap such as 得 to 的 stays on its own, so it never becomes part of a word.
        var merged: [Hunk] = []
        for hunk in hunks {
            if let last = merged.last, !isGrammarSwap(last, paste, edited), !isGrammarSwap(hunk, paste, edited) {
                let gap = paste[last.old.upperBound..<hunk.old.lowerBound]
                if gap.count < 2, !gap.contains(where: isSeparator) {
                    merged[merged.count - 1] = Hunk(old: last.old.lowerBound..<hunk.old.upperBound,
                                                    new: last.new.lowerBound..<hunk.new.upperBound)
                    continue
                }
            }
            merged.append(hunk)
        }
        return wholeLatinWords(merged, paste, edited)
    }

    /// How many characters the two texts share at the start, and then at the end of what
    /// is left. PasteTracker uses it too.
    fileprivate static func commonEnds(_ a: [Character], _ b: [Character]) -> (prefix: Int, suffix: Int) {
        var prefix = 0
        while prefix < a.count, prefix < b.count, a[prefix] == b[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < a.count - prefix, suffix < b.count - prefix,
              a[a.count - 1 - suffix] == b[b.count - 1 - suffix] { suffix += 1 }
        return (prefix, suffix)
    }

    /// The positions of the characters both texts keep, as pairs of offsets, earliest
    /// first: a longest common subsequence.
    private static func commonCharacters(_ old: [Character], _ new: [Character]) -> [(old: Int, new: Int)] {
        let columns = new.count + 1
        // length[i * columns + j]: the longest common subsequence of old[i...] and new[j...].
        var length = [Int](repeating: 0, count: (old.count + 1) * columns)
        for i in stride(from: old.count - 1, through: 0, by: -1) {
            for j in stride(from: new.count - 1, through: 0, by: -1) {
                length[i * columns + j] = old[i] == new[j]
                    ? length[(i + 1) * columns + j + 1] + 1
                    : max(length[(i + 1) * columns + j], length[i * columns + j + 1])
            }
        }
        var kept: [(old: Int, new: Int)] = []
        var i = 0
        var j = 0
        while i < old.count, j < new.count {
            if old[i] == new[j] {
                kept.append((i, j))
                i += 1
                j += 1
            } else if length[(i + 1) * columns + j] >= length[i * columns + j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return kept
    }

    /// Widens each edit to the whole Latin words it touches, and joins edits that turn out
    /// to be in the same word.
    private static func wholeLatinWords(_ hunks: [Hunk], _ paste: [Character], _ edited: [Character]) -> [Hunk] {
        var hunks = hunks
        var joined = true
        while joined {
            joined = false
            for index in hunks.indices {
                let lower = index > 0 ? hunks[index - 1].old.upperBound : 0
                let upper = index + 1 < hunks.count ? hunks[index + 1].old.lowerBound : paste.count
                let hunk = hunks[index]
                let joins = joinsOrSplitsWords(hunk, paste, edited)
                var (oldStart, newStart, oldEnd, newEnd) = (hunk.old.lowerBound, hunk.new.lowerBound, hunk.old.upperBound, hunk.new.upperBound)
                while oldStart > lower, isNamePart(paste[oldStart - 1]),
                      joins || (oldStart < oldEnd && isNamePart(paste[oldStart])) || (newStart < newEnd && isNamePart(edited[newStart])) {
                    oldStart -= 1
                    newStart -= 1
                }
                while oldEnd < upper, isNamePart(paste[oldEnd]),
                      joins || (oldEnd > oldStart && isNamePart(paste[oldEnd - 1])) || (newEnd > newStart && isNamePart(edited[newEnd - 1])) {
                    oldEnd += 1
                    newEnd += 1
                }
                hunks[index] = Hunk(old: oldStart..<oldEnd, new: newStart..<newEnd)
            }
            var result: [Hunk] = []
            for hunk in hunks {
                if let last = result.last, last.old.upperBound == hunk.old.lowerBound,
                   endsInNamePart(last, paste, edited), startsWithNamePart(hunk, paste, edited) {
                    result[result.count - 1] = Hunk(old: last.old.lowerBound..<hunk.old.upperBound,
                                                    new: last.new.lowerBound..<hunk.new.upperBound)
                    joined = true
                } else {
                    result.append(hunk)
                }
            }
            hunks = result
        }
        return hunks
    }

    /// Whether the edit only takes out or puts in spaces between two name parts, such as
    /// read me to readme. Alone, the space says nothing, so the edit takes in the words on
    /// both sides. The space is between letters or digits, not after a sentence's period,
    /// so done. Then to done.Then is no name.
    private static func joinsOrSplitsWords(_ hunk: Hunk, _ paste: [Character], _ edited: [Character]) -> Bool {
        hunk.old.isEmpty != hunk.new.isEmpty
            && hunk.old.lowerBound > 0 && hunk.old.upperBound < paste.count
            && paste[hunk.old.lowerBound - 1].isASCIILetterOrDigit && paste[hunk.old.upperBound].isASCIILetterOrDigit
            && paste[hunk.old].allSatisfy(\.isWhitespace) && edited[hunk.new].allSatisfy(\.isWhitespace)
            && !edited[hunk.new].contains(where: \.isNewline)
    }

    /// Whether the edit ends in a name part. An edit that only deletes, such as the space
    /// in quen 3, ends where the edited text goes on before it.
    private static func endsInNamePart(_ hunk: Hunk, _ paste: [Character], _ edited: [Character]) -> Bool {
        let last = hunk.new.upperBound - 1
        return (!hunk.old.isEmpty && isNamePart(paste[hunk.old.upperBound - 1]))
            || (edited.indices.contains(last) && isNamePart(edited[last]))
    }

    /// Whether the edit starts with a name part. An edit that only deletes starts where the
    /// edited text goes on after it.
    private static func startsWithNamePart(_ hunk: Hunk, _ paste: [Character], _ edited: [Character]) -> Bool {
        let first = hunk.new.lowerBound
        return (!hunk.old.isEmpty && isNamePart(paste[hunk.old.lowerBound]))
            || (edited.indices.contains(first) && isNamePart(edited[first]))
    }

    /// A change of one Chinese character into another of its grammar group, such as 得 to 的.
    private static func isGrammarSwap(_ hunk: Hunk, _ paste: [Character], _ edited: [Character]) -> Bool {
        hunk.old.count == 1 && hunk.new.count == 1
            && OneCharacterFix.isGrammar(paste[hunk.old.lowerBound], edited[hunk.new.lowerBound])
    }

    /// Two Latin words fixed apart, with only spaces between them, where one only changed the
    /// case of its first letter, are one edit, so cloud code to Claude Code learns the name
    /// whole. Alone, the case change would be skipped.
    private static func joiningCaseChanges(_ hunks: [Hunk], _ paste: [Character], _ edited: [Character]) -> [Hunk] {
        func isLatinWord(_ hunk: Hunk) -> Bool {
            !hunk.old.isEmpty && !hunk.new.isEmpty
                && paste[hunk.old].allSatisfy(isNamePart) && edited[hunk.new].allSatisfy(isNamePart)
        }
        func changesCaseOnly(_ hunk: Hunk) -> Bool {
            differsOnlyInFirstLetterCase(String(paste[hunk.old]), String(edited[hunk.new]))
        }
        var result: [Hunk] = []
        for hunk in hunks {
            if let last = result.last, isLatinWord(last), isLatinWord(hunk), changesCaseOnly(last) || changesCaseOnly(hunk) {
                let gap = paste[last.old.upperBound..<hunk.old.lowerBound]
                if !gap.isEmpty, gap.allSatisfy({ $0 == " " }),
                   edited[last.new.upperBound..<hunk.new.lowerBound].elementsEqual(gap) {
                    result[result.count - 1] = Hunk(old: last.old.lowerBound..<hunk.old.upperBound,
                                                    new: last.new.lowerBound..<hunk.new.upperBound)
                    continue
                }
            }
            result.append(hunk)
        }
        return result
    }

    /// What one edit calls for. One changed Chinese character is too little to tell a name
    /// from grammar, such as 的 and 得, and the system cannot split an unknown name into
    /// words, so OneCharacterFix offers such a word to the user instead. An edit of Chinese
    /// characters only takes in the single characters around it, as the offered word does,
    /// so 通一千万 to 通义千问 learns the whole name although 通 did not change. A fix that
    /// only gives numbers other values is never learned, see `changesOnlyNumberValues(_:_:)`.
    /// In a word Orra replaced, `translate(_:pasted:replacements:)` checks that instead.
    private static func judge(_ hunk: Hunk, _ paste: [Character], _ edited: [Character], within bounds: Range<Int>, inReplacedWord: Bool) -> Located? {
        if hunk.old.count == 1, hunk.new.count == 1, paste[hunk.old.lowerBound].isHan, edited[hunk.new.lowerBound].isHan {
            return OneCharacterFix.located(paste: paste, edited: edited, at: hunk.old.lowerBound, hunk.new.lowerBound, within: bounds)
                .map { Located(span: $0.span, finding: .suggestion($0.suggestion)) }
        }
        let heard = String(paste[hunk.old]).trimmingCharacters(in: .whitespaces)
        let corrected = String(edited[hunk.new]).trimmingCharacters(in: .whitespaces)
        guard isWordLike(heard), isWordLike(corrected), fits(heard), fits(corrected),
              hanCount(heard) != 1, hanCount(corrected) != 1,
              !isGrammarOnly(heard, corrected),
              !differsOnlyInFirstLetterCase(heard, corrected),
              !differsOnlyInEnding(heard, corrected),
              inReplacedWord || !changesOnlyNumberValues(heard, corrected),
              SoundAlike.soundsAlike(heard, corrected) else { return nil }
        let bare = Located(span: hunk.old, finding: .word(Correction(heard: heard, corrected: corrected)))
        guard paste[hunk.old].allSatisfy(\.isHan), edited[hunk.new].allSatisfy(\.isHan) else { return bare }
        let word = OneCharacterFix.widen(hunk.new, in: edited, within: bounds)
        let old = (hunk.old.lowerBound - (hunk.new.lowerBound - word.lowerBound))..<(hunk.old.upperBound + (word.upperBound - hunk.new.upperBound))
        let wide = Correction(heard: String(paste[old]), corrected: String(edited[word]))
        // Widening must not make a span too long to learn.
        guard fits(wide.heard), fits(wide.corrected) else { return bare }
        return Located(span: old, finding: .word(wide))
    }

    /// 得对吗 and 的对嘛: the same characters but for grammar swaps, such as particles.
    private static func isGrammarOnly(_ heard: String, _ corrected: String) -> Bool {
        let a = Array(heard)
        let b = Array(corrected)
        guard a.count == b.count, a != b else { return false }
        return zip(a, b).allSatisfy { $0 == $1 || OneCharacterFix.isGrammar($0, $1) }
    }

    /// At most `maximumLength` characters, of which at most `maximumHanCount` Chinese.
    private static func fits(_ text: String) -> Bool {
        text.count <= maximumLength && hanCount(text) <= maximumHanCount
    }

    /// Letters, digits and the marks that join a name, as in KVLite-Nova, Node.js, GPT-4o.
    private static func isNamePart(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || "-_.+".contains(character))
    }

    /// apple and Apple: the start of a sentence, not a name. A name's own capitals, such as
    /// kvlite and KVLite, count.
    private static func differsOnlyInFirstLetterCase(_ first: String, _ second: String) -> Bool {
        guard first != second, first.lowercased() == second.lowercased() else { return first == second }
        return first.dropFirst() == second.dropFirst()
    }

    private static func hanCount(_ text: String) -> Int {
        text.filter(\.isHan).count
    }

    private static func isSeparator(_ character: Character) -> Bool {
        character.isWhitespace || character.isPunctuation || character.isSymbol
    }

    /// A word or a name: some letters, no punctuation but the marks that join a name, and
    /// no run of three digits or more, so codes, amounts and years are never kept. Names
    /// such as Qwen3 and GPT-4o pass. Chinese numerals such as 千 and 万 are letters here.
    private static func isWordLike(_ text: String) -> Bool {
        guard text.contains(where: \.isLetter), !text.contains(where: \.isNewline) else { return false }
        var digitRun = 0
        for character in text {
            let isDigit = character.unicodeScalars.contains { $0.properties.numericType == .decimal }
            digitRun = isDigit ? digitRun + 1 : 0
            if digitRun >= 3 { return false }
            if !isDigit, character.isPunctuation || character.isSymbol, !"-_.+".contains(character) { return false }
        }
        return true
    }

    /// cloud and clouds, work and worked: grammar, not a misheard word.
    private static func differsOnlyInEnding(_ first: String, _ second: String) -> Bool {
        let a = first.lowercased()
        let b = second.lowercased()
        let (short, long) = a.count <= b.count ? (a, b) : (b, a)
        guard long.hasPrefix(short) else { return false }
        return ["s", "es", "ed", "d", "ing", "'s", "er", "ly"].contains(String(long.dropFirst(short.count)))
    }

    /// Qwen2 and Qwen3, 四点 and 十点, 十四 and 四十, Windows十一 and Windows11: the same once
    /// the numbers are taken out of both, digits in any width, with a decimal point or a
    /// comma between two of them as in Qwen2.5, and Chinese numerals. Where the numerals
    /// differ, a space, a mark that joins a name or the case of a letter beside them is part
    /// of the change too, as in Qwen 2 and Qwen3, GPT4 and GPT-5, and qwen2 and Qwen3. Qwen 3
    /// and Qwen3 hold the same numeral, so they differ in more than numbers. Number words of
    /// other languages, such as two, do not count. Learning skips such a fix only when it
    /// also gives the numbers other values, see `changesOnlyNumberValues(_:_:)`. A fix of one
    /// Chinese character never offers a word when both are numerals, see OneCharacterFix:
    /// the only two of one value there, 二 and 两, do not sound alike anyway.
    static func changesOnlyNumbers(_ first: String, _ second: String) -> Bool {
        guard first != second else { return false }
        let a = numbersAndRest(first)
        let b = numbersAndRest(second)
        return a.rest == b.rest || (a.numbers != b.numbers && bare(a.rest) == bare(b.rest))
    }

    /// Whether a fix changes only numbers, see `changesOnlyNumbers(_:_:)`, and gives them
    /// other values, as Qwen2 to Qwen3, Qwen to Qwen3 and 十四 to 四十 do. Such a fix is never
    /// learned as a misheard word, even when the two sound alike, and a pair an earlier
    /// version kept from one never replaces: most often it changes what was said, and the
    /// pair would change that number in later dictations. A name that differs only in a
    /// numeral, such as 一郎 and 二郎, is left out too. Windows十一 to Windows11 and Qwen３ to
    /// Qwen3 write the same numbers another way, so a pair kept from them never changes what
    /// was said, and such a fix is judged by its sound as any other. A formal numeral, such
    /// as 陆 or 伍, counts as written, since it is a word or a surname too: a pair of 大六 to
    /// 大陆 would turn 大六岁 into 大陆岁.
    static func changesOnlyNumberValues(_ first: String, _ second: String) -> Bool {
        changesOnlyNumbers(first, second) && numberValues(first) != numberValues(second)
    }

    /// The numerals of a text, and the text without them.
    private static func numbersAndRest(_ text: String) -> (numbers: String, rest: String) {
        let characters = Array(text)
        var numbers = ""
        var rest = ""
        for (index, character) in characters.enumerated() {
            if isNumeral(character) || joinsDigits(at: index, in: characters) {
                numbers.append(character)
            } else {
                rest.append(character)
            }
        }
        return (numbers, rest)
    }

    /// The numbers of a text in order, each in ASCII digits where it reads as one number:
    /// 15 for １５, 15 and 十五, and 2026 for 二零二六, as the number rules read Chinese
    /// numerals. A run that is no one number, holds a formal numeral or mixes digits with
    /// Chinese numerals stays as written.
    private static func numberValues(_ text: String) -> [String] {
        let characters = Array(text)
        var values: [String] = []
        var start = 0
        while start < characters.count {
            guard isNumeral(characters[start]) else {
                start += 1
                continue
            }
            var end = start + 1
            while end < characters.count, isNumeral(characters[end]) || joinsDigits(at: end, in: characters) {
                end += 1
            }
            let run = characters[start..<end]
            if run.allSatisfy({ isDigit($0) || $0 == "." || $0 == "," }) {
                // A comma between two digits only groups them, as in 1,000.
                let digits = run.compactMap { character -> Character? in
                    character == "." ? "." : character.wholeNumberValue.map { Character(String($0)) }
                }
                values.append(String(digits))
            } else {
                values.append(NumberRules.digits(of: run) ?? String(run))
            }
            start = end
        }
        return values
    }

    /// Whether the character at `index` is a decimal point or a comma between two digits, as
    /// in 2.5 and 1,000.
    private static func joinsDigits(at index: Int, in characters: [Character]) -> Bool {
        (characters[index] == "." || characters[index] == ",")
            && index > 0 && index + 1 < characters.count
            && isDigit(characters[index - 1]) && isDigit(characters[index + 1])
    }

    /// The text without spaces and the marks that join a name, in lower case.
    private static func bare(_ text: String) -> String {
        text.filter { !$0.isWhitespace && !"-_.".contains($0) }.lowercased()
    }

    /// Chinese numerals, with the formal forms used for amounts, such as 壹 and 贰.
    private static let chineseNumerals: Set<Character> = Set("零〇一二两三四五六七八九十百千万亿壹贰叁肆伍陆柒捌玖拾佰仟")

    /// A digit in any width, such as 3 and ３, or a Chinese numeral.
    private static func isNumeral(_ character: Character) -> Bool {
        chineseNumerals.contains(character) || isDigit(character)
    }

    /// A digit in any width, such as 3 and ３.
    private static func isDigit(_ character: Character) -> Bool {
        character.unicodeScalars.contains { $0.properties.numericType == .decimal }
    }

    /// Whether a fix of a word Orra replaced only gives numbers other values, see
    /// `changesOnlyNumberValues(_:_:)`: from what the speech model wrote, or from the word
    /// Orra pasted while the pair kept would give the model's numbers other values. So a
    /// user who puts back the model's number in another writing, such as GPT-4 where the
    /// model wrote GPT4 and Orra pasted GPT-5, teaches a pair that stops the old one, and a
    /// fix that only writes the pasted number another way is judged as any other.
    private static func changesOnlyNumberValues(heard: String, pasted: String, corrected: String) -> Bool {
        changesOnlyNumberValues(heard, corrected)
            || (numberValues(heard) != numberValues(corrected) && changesOnlyNumberValues(pasted, corrected))
    }

}

nonisolated extension CorrectionFinder {
    /// What a fix in a paste with replacements teaches.
    enum Translation: Equatable, Sendable {
        /// A fix to judge as usual, with the heard spelling as the speech model wrote it.
        case finding(Finding)
        /// The user put back what the model wrote in place of these kept pairs.
        case reverted([Correction])
        /// Nothing to learn.
        case dropped
    }

    /// A fix seen in a paste where Orra replaced words, in terms of what the speech model
    /// wrote, so the pair learned is always the model's spelling and the user's word. A fix
    /// away from the replaced words stays as it is. A fix of a replaced word is learned with
    /// the model's spelling, and when it puts that spelling back, the pairs that replaced it
    /// are reported as reverted. A fix of part of a replaced word, or an offered word that
    /// takes in one, teaches nothing. Nor does a fix that only gives numbers other values,
    /// from the pasted word or from what the model wrote, unless it puts back the number the
    /// model wrote.
    static func translate(_ item: Located, pasted: [Character], replacements: [Replacement]) -> Translation {
        let touched = replacements.filter { $0.span.overlaps(item.span) }.sorted { $0.span.lowerBound < $1.span.lowerBound }
        guard !touched.isEmpty else { return .finding(item.finding) }
        guard case .word(let correction) = item.finding, item.span.upperBound <= pasted.count,
              touched.allSatisfy({ item.span.lowerBound <= $0.span.lowerBound && $0.span.upperBound <= item.span.upperBound })
        else { return .dropped }
        var heard = ""
        var position = item.span.lowerBound
        for replacement in touched {
            heard += String(pasted[position..<replacement.span.lowerBound]) + replacement.heard
            position = replacement.span.upperBound
        }
        heard += String(pasted[position..<item.span.upperBound])
        heard = heard.trimmingCharacters(in: .whitespaces)
        let corrected = correction.corrected
        if differsOnlyInFirstLetterCase(heard, corrected) {
            return .reverted(touched.map(\.pair))
        }
        guard isWordLike(heard), fits(heard), hanCount(heard) != 1, !differsOnlyInEnding(heard, corrected),
              !changesOnlyNumberValues(heard: heard, pasted: correction.heard, corrected: corrected),
              SoundAlike.soundsAlike(heard, corrected) else { return .dropped }
        return .finding(.word(Correction(heard: heard, corrected: corrected)))
    }
}

/// Follows where the pasted text is in a field while the user edits it. Each reading is
/// compared with the one before: an edit before the paste moves it, an edit after it leaves
/// it alone, and an edit inside it changes the pasted text. So typing or fixing other lines
/// in the same field does not lose the paste.
nonisolated struct PasteTracker: Equatable, Sendable {
    private(set) var field: [Character]
    private(set) var range: Range<Int>

    /// Nil when the pasted text is not in the field.
    init?(pasted: String, field text: String) {
        let paste = Array(pasted)
        let characters = Array(text)
        guard !paste.isEmpty, paste.count <= characters.count else { return nil }
        // Find the last match in linear time, including overlapping matches.
        var prefix = Array(repeating: 0, count: paste.count)
        var matched = 0
        for index in 1..<paste.count {
            while matched > 0 && paste[matched] != paste[index] {
                matched = prefix[matched - 1]
            }
            if paste[matched] == paste[index] { matched += 1 }
            prefix[index] = matched
        }
        matched = 0
        var last: Int?
        for (index, character) in characters.enumerated() {
            while matched > 0 && paste[matched] != character {
                matched = prefix[matched - 1]
            }
            if paste[matched] == character { matched += 1 }
            if matched == paste.count {
                last = index + 1 - paste.count
                matched = prefix[matched - 1]
            }
        }
        guard let start = last else { return nil }
        field = characters
        range = start..<(start + paste.count)
    }

    /// The pasted text as it is now.
    var pasteNow: String {
        String(field[range])
    }

    mutating func update(to text: String) {
        let new = Array(text)
        guard new != field else { return }
        let (prefix, suffix) = CorrectionFinder.commonEnds(field, new)
        let oldEnd = field.count - suffix
        let newEnd = new.count - suffix
        let shift = newEnd - oldEnd
        if oldEnd <= range.lowerBound {
            // Before the paste.
            range = (range.lowerBound + shift)..<(range.upperBound + shift)
        } else if prefix >= range.upperBound {
            // After the paste, a closing period typed right after it included.
        } else {
            // Inside the paste, or across its edge.
            let lower = min(range.lowerBound, prefix)
            let upper = max(range.upperBound + shift, newEnd)
            range = lower..<max(lower, min(upper, new.count))
        }
        field = new
    }
}

/// Whether two words sound alike, so a change between them fixes a misheard word rather
/// than changing what was said. Chinese is compared by its pinyin, from the system's
/// Mandarin to Latin transform, without tones.
nonisolated enum SoundAlike {
    static func sound(_ text: String) -> String {
        let latin = text.applyingTransform(.mandarinToLatin, reverse: false) ?? text
        let plain = latin.applyingTransform(.stripDiacritics, reverse: false) ?? latin
        return String(plain.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    /// Within one script: the same first sound, and an edit distance of at most 40% of the
    /// longer sound, so 明天 and 今天 or Monday and Sunday do not pass. Between Chinese and
    /// Latin text, such as 克劳德 and Claude, 60% and any first sound, since pinyin only
    /// roughly spells English. Within one script a second word that looks like a name also
    /// passes with the English key of the first, as Aura and Orra do. Words without a key,
    /// such as Chinese words and single letters, are compared by their sound alone, so
    /// 开会 and 十点 do not pass.
    static func soundsAlike(_ first: String, _ second: String) -> Bool {
        let a = Array(sound(first))
        let b = Array(sound(second))
        guard let firstA = a.first, let firstB = b.first else { return false }
        let crossesScripts = first.unicodeScalars.contains { $0.value >= 0x3400 } != second.unicodeScalars.contains { $0.value >= 0x3400 }
        if !crossesScripts, let key = consonants(first), key == consonants(second), looksLikeName(second) {
            return true
        }
        if !crossesScripts, firstA != firstB { return false }
        let limit = Double(max(a.count, b.count)) * (crossesScripts ? 0.6 : 0.4)
        return Double(editDistance(a, b)) <= limit
    }

    /// A rough English sound key: a first vowel as "a", the other vowels dropped and doubled
    /// letters taken once, so Aura and Orra, or cloud and Claude, give the same key. Nil for
    /// a key shorter than two letters, which says too little.
    static func consonants(_ text: String) -> String? {
        let vowels = Set("aeiou")
        var key = ""
        for letter in text.lowercased() where letter.isASCII && letter.isLetter {
            let mapped: Character
            if key.isEmpty {
                mapped = vowels.contains(letter) ? "a" : letter
            } else if vowels.contains(letter) {
                continue
            } else {
                mapped = letter
            }
            if key.last != mapped { key.append(mapped) }
        }
        return key.count >= 2 ? key : nil
    }

    /// A name rather than a plain word, such as Orra or Qwen3: a capital letter or an ASCII
    /// digit. Fixing form to from changes a word, and that is never learned this way. The
    /// key reads ASCII letters only, and a Latin name writes its digits in ASCII. Swift
    /// counts Chinese numerals such as 十 and 一 as numbers, but they are words.
    private static func looksLikeName(_ text: String) -> Bool {
        text.contains { $0.isUppercase || ($0.isASCII && $0.isNumber) }
    }
}

/// The corrections Orra saw, and whether each was learned, undone, or offered and declined. A pair stays seen
/// while its word could not be added, as when the vocabulary is at its cap of 5,000 words. Kept as a small
/// JSON file on this Mac. Holds the word pairs only, never the text around them.
nonisolated struct CorrectionStore: Codable, Equatable, Sendable {
    nonisolated enum State: String, Codable, Sendable {
        case seen
        case accepted
        case dismissed
        /// Offered after a fix of one Chinese character, and closed without adding it. The
        /// same pair is not offered again for 7 days, and its word may still be learned
        /// another way.
        case declined
    }

    struct Entry: Codable, Equatable, Sendable {
        var correction: Correction
        var count: Int
        var lastSeen: Date
        var state: State
    }

    static let window: TimeInterval = 7 * 24 * 60 * 60

    private(set) var entries: [Entry] = []

    /// Counts a correction. A count older than 7 days starts over, and pairs seen once and
    /// not again within 7 days are forgotten, as are pairs declined more than 7 days ago.
    mutating func record(_ correction: Correction, at date: Date) {
        entries.removeAll {
            ($0.state == .seen || $0.state == .declined) && $0.correction != correction
                && date.timeIntervalSince($0.lastSeen) > Self.window
        }
        if let index = entries.firstIndex(where: { $0.correction == correction }) {
            if date.timeIntervalSince(entries[index].lastSeen) > Self.window {
                entries[index].count = 0
            }
            entries[index].count += 1
            entries[index].lastSeen = date
        } else {
            entries.append(Entry(correction: correction, count: 1, lastSeen: date, state: .seen))
        }
    }

    /// Accepts the pairs for the word that were only seen so far, and gives them. Leaves the
    /// pairs the user undid alone.
    mutating func acceptSeen(of word: String) -> [Correction] {
        var accepted: [Correction] = []
        for index in entries.indices where entries[index].correction.corrected == word && entries[index].state == .seen {
            entries[index].state = .accepted
            accepted.append(entries[index].correction)
        }
        return accepted
    }

    /// Forgets a pair, unless the user undid or declined it. For a half typed fix that the
    /// finished one replaces.
    mutating func forget(_ correction: Correction) {
        entries.removeAll { $0.correction == correction && $0.state != .dismissed && $0.state != .declined }
    }

    /// The state of a pair, nil when it was not seen.
    func state(of correction: Correction) -> State? {
        entries.first { $0.correction == correction }?.state
    }

    /// Marks a pair the user was offered and did not add, so it is not offered again.
    mutating func decline(_ correction: Correction) {
        for index in entries.indices where entries[index].correction == correction && entries[index].state == .seen {
            entries[index].state = .declined
        }
    }

    /// Whether any pair for the word has this state.
    func has(_ state: State, for word: String) -> Bool {
        entries.contains { $0.correction.corrected == word && $0.state == state }
    }

    /// Forgets the accepted pairs of a word the user took out of the vocabulary, ignoring
    /// case as the vocabulary does, so the next fix learns it again. Pairs the user undid
    /// stay, so an undone word is still never learned again.
    mutating func forgetAccepted(of word: String) {
        let word = word.lowercased()
        entries.removeAll { $0.state == .accepted && $0.correction.corrected.lowercased() == word }
    }

    /// The pairs the user kept: learned on their own and not undone, or offered and added.
    var acceptedPairs: [Correction] {
        entries.filter { $0.state == .accepted }.map(\.correction)
    }

    /// The words that have accepted pairs.
    var acceptedWords: Set<String> {
        Set(entries.filter { $0.state == .accepted }.map(\.correction.corrected))
    }

    /// Marks the pairs as undone, so their word is not learned again. A pair no longer kept,
    /// as after the user took the word out of the vocabulary, is kept again as undone.
    mutating func dismiss(_ corrections: [Correction], at date: Date = Date()) {
        for index in entries.indices where corrections.contains(entries[index].correction) {
            entries[index].state = .dismissed
        }
        for correction in corrections where !entries.contains(where: { $0.correction == correction }) {
            entries.append(Entry(correction: correction, count: 1, lastSeen: date, state: .dismissed))
        }
    }

    mutating func removeAll() {
        entries = []
    }

    /// The stored pairs. A file that cannot be read is moved aside to corrections.json.bad,
    /// so learned and undone pairs are not lost by overwriting it.
    static func load(from url: URL) -> CorrectionStore {
        guard let data = try? Data(contentsOf: url) else { return CorrectionStore() }
        if let store = try? JSONDecoder().decode(CorrectionStore.self, from: data) {
            return store
        }
        let aside = url.appendingPathExtension("bad")
        try? FileManager.default.removeItem(at: aside)
        try? FileManager.default.moveItem(at: url, to: aside)
        return CorrectionStore()
    }

    func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}
