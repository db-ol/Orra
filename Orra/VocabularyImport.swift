import Foundation

/// Finds the words of an import into the vocabulary, see VocabularyImportSheet: in the text
/// the user pasted into the sheet, or in the one text file the user picked there. Nothing
/// here keeps, saves or logs the text, a word or a file name, and nothing goes online.
///
/// A list, with one word on a line or several separated by commas, is split by the rules
/// below. A document goes through ScreenNames, the extractor of Use names on screen, which
/// finds names and rare terms in Chinese, English and mixed text on this Mac with no
/// language model. ScreenNames was written for a few hundred characters before a cursor
/// and compares every term of a text with every other, so a document is read in blocks of
/// `blockLength` characters.
///
/// Measured on 2026-12-19 on an M5 Pro in a Debug build while other builds ran, with the
/// common words of the installed speech model, see VocabularyImportMeasurementTests:
/// 100,000 characters of made up Chinese and English prose took 0.45 to 0.6 s as a
/// document and 0.02 s as a list. A real note of 60,000 characters took 0.6 to 0.8 s and
/// gave 11 names, 9 of them worth adding, and 489 other terms with many ordinary words
/// among them. So a document comes with nothing ticked, see VocabularyImportModel.
nonisolated enum VocabularyImport {
    /// How the text is read.
    enum Mode: Hashable, Sendable {
        /// Every line, or every item of a line with separators, is a word.
        case list
        /// Sentences, in which names and terms are looked for.
        case document
    }

    /// Where a word stands in the checklist.
    enum Group: Hashable, Sendable {
        /// The items of a list.
        case words
        /// The names of a document.
        case names
        /// The other terms of a document.
        case terms
    }

    /// A word that was found.
    struct Candidate: Identifiable, Equatable, Sendable {
        let text: String
        let group: Group

        /// The word ignoring case, as `VocabularyWord.id`.
        var id: String { text.lowercased() }
    }

    /// What was found in a text.
    struct Found: Equatable, Sendable {
        var mode: Mode
        /// The words that can be added, in the order of the checklist.
        var candidates: [Candidate] = []
        /// The words the vocabulary holds already, ignoring case, in the spelling found.
        var known: [Candidate] = []
        /// Items of a list that were too long to be a word.
        var tooLong = 0
        /// True when more than `maximumCandidates` words could be added and the rest was
        /// left out.
        var candidatesWereCut = false
        /// True when the text was longer than `maximumCharacters` and its end was not read.
        var textWasCut = false
    }

    /// A larger file is not read.
    static let maximumFileBytes = 1_000_000
    /// Only this many characters of a text are read.
    static let maximumCharacters = 100_000
    /// At most this many words that can be added are shown.
    static let maximumCandidates = 500
    /// A document is read in blocks of at most this many characters, cut at line breaks.
    static let blockLength = 2_000

    // MARK: Finding

    /// The words of the text, read as `mode` or as `mode(of:)` says, with the ones the
    /// vocabulary holds apart. Nil for text without a word in it, and when the task it
    /// runs in was cancelled.
    static func find(in text: String, as mode: Mode? = nil, vocabulary: [VocabularyWord], common: CommonWords) -> Found? {
        let read = start(of: text)
        guard let mode = mode ?? self.mode(of: read) else { return nil }
        var found = Found(mode: mode)
        found.textWasCut = read.count < text.count
        let all: [Candidate]
        switch mode {
        case .list:
            let items = listItems(in: read)
            all = items.words.map { Candidate(text: $0, group: .words) }
            found.tooLong = items.tooLong
        case .document:
            guard let terms = documentTerms(in: read, common: common) else { return nil }
            all = terms
        }
        let ids = Set(vocabulary.map(\.id))
        for candidate in all {
            if ids.contains(candidate.id) {
                found.known.append(candidate)
            } else if found.candidates.count < maximumCandidates {
                found.candidates.append(candidate)
            } else {
                found.candidatesWereCut = true
            }
        }
        return found
    }

    /// `find(in:as:vocabulary:common:)` off the main actor, since a long document takes a
    /// moment and the first use reads the common words.
    @concurrent
    static func findInBackground(in text: String, as mode: Mode?, vocabulary: [VocabularyWord], common: @Sendable () -> CommonWords) async -> Found? {
        find(in: text, as: mode, vocabulary: vocabulary, common: common())
    }

    /// The first `maximumCharacters` characters of the text, or all of it when it is no
    /// longer. A cut text ends at the last line break, white space or end of a sentence in
    /// its last 200 characters, so the cut leaves no half of a word as a candidate.
    static func start(of text: String) -> String {
        let read = text.prefix(maximumCharacters)
        guard read.endIndex < text.endIndex else { return String(read) }
        let tail = read.suffix(200)
        guard let end = tail.lastIndex(where: { $0.isWhitespace || sentenceEnds.contains($0) }) else { return String(read) }
        return String(read[...end])
    }

    // MARK: Mode

    /// The ends of a sentence, which no word of a list has.
    private static let sentenceEnds: Set<Character> = [".", "。", "!", "！", "?", "？"]

    /// What separates the words of a list on one line.
    private static let separators: Set<Character> = [",", "，", "、", ";", "；", "\t"]

    /// A list when every line holds words only: the line, or each item between its
    /// separators, has at most `Vocabulary.maximumLength` characters, and no line ends a
    /// sentence. A document otherwise. Nil for text with nothing on any line.
    static func mode(of text: String) -> Mode? {
        var hasLine = false
        for line in text.split(whereSeparator: \.isNewline) {
            let line = withoutBullet(line.trimmingCharacters(in: .whitespaces))
            guard let last = line.last else { continue }
            hasLine = true
            if sentenceEnds.contains(last) { return .document }
            let fits = line.split(whereSeparator: separators.contains).allSatisfy {
                $0.trimmingCharacters(in: .whitespaces).count <= Vocabulary.maximumLength
            }
            if !fits { return .document }
        }
        return hasLine ? .list : nil
    }

    // MARK: List

    /// The marks a list item may start with.
    private static let bullets: Set<Character> = ["-", "*", "•", "·", "‣", "▪", "◦", "–", "—"]

    /// The marks after the number of a numbered item.
    private static let numberEnds: Set<Character> = [".", ")", "、", "．", "）"]

    /// The line without the bullet or the number it starts with, as "- " or "12. ". A
    /// number counts only with its mark and a space after it, or with 、, so "3M" and
    /// "1.5 Flash" stay whole.
    static func withoutBullet(_ line: String) -> String {
        if let first = line.first, bullets.contains(first), line.dropFirst().first?.isWhitespace == true {
            return line.dropFirst().trimmingCharacters(in: .whitespaces)
        }
        let digits = line.prefix(while: \.isASCIIDigit)
        let rest = line.dropFirst(digits.count)
        if !digits.isEmpty, digits.count <= 4, let mark = rest.first, numberEnds.contains(mark) {
            let after = rest.dropFirst()
            if after.first?.isWhitespace == true || (mark == "、" && !after.isEmpty) {
                return after.trimmingCharacters(in: .whitespaces)
            }
        }
        return line
    }

    /// The quotes a spreadsheet or a writer puts around an item.
    private static let quotes = CharacterSet(charactersIn: "\"'“”‘’「」『』")

    /// The words of a list in the order of the text, each once ignoring case: every line
    /// without its bullet or number, split at the separators, each item without quotes
    /// around it and trimmed as a typed word is. An item longer than
    /// `Vocabulary.maximumLength` is left out and counted, not cut, since half a line is no
    /// word. So are a mail address, a link and an item without a letter, such as a phone
    /// number, which are not counted.
    static func listItems(in text: String) -> (words: [String], tooLong: Int) {
        var seen = Set<String>()
        var words: [String] = []
        var tooLong = 0
        for line in text.split(whereSeparator: \.isNewline) {
            let line = withoutBullet(line.trimmingCharacters(in: .whitespaces))
            for item in line.split(whereSeparator: separators.contains) {
                let item = item.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: quotes)
                    .trimmingCharacters(in: .whitespaces)
                guard !item.isEmpty else { continue }
                guard item.count <= Vocabulary.maximumLength else {
                    tooLong += 1
                    continue
                }
                guard let word = Vocabulary.cleaned(item), word.contains(where: \.isLetter),
                      !word.contains("@"), !word.contains("://"),
                      seen.insert(word.lowercased()).inserted else { continue }
                words.append(word)
            }
        }
        return (words, tooLong)
    }

    // MARK: Document

    /// The marks a word of a document may hold besides letters, digits and spaces. A term
    /// with any other mark, as a menu path with an arrow or a quoted sentence with a comma,
    /// is no word.
    private static let wordMarks: Set<Character> = ["-", "'", "’", ".", "&", "+", "/", "·"]

    /// Whether a term ScreenNames found can be a word of the vocabulary: with a letter,
    /// which a number alone has not, and with no mark but those of `wordMarks`.
    static func isWord(_ term: String) -> Bool {
        term.contains(where: \.isLetter)
            && term.allSatisfy { $0.isLetter || $0.isNumber || $0 == " " || wordMarks.contains($0) }
    }

    /// A link or a mail address, whose parts are no words.
    private static var linksAndAddresses: Regex<Substring> { /[A-Za-z][A-Za-z0-9+.\-]*:\/\/[\x21-\x7E]+|[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}/ }

    /// A longer run of visible ASCII characters with a link or a mail address in it is
    /// left out whole.
    static let longestRunWithLink = 500

    /// The text with a space in place of every link and mail address, which a document
    /// loses before its terms are looked for. Both are made of visible ASCII characters
    /// only, so they are looked for in each run of those that holds "://" or "@", and in
    /// no other text. Looking through the whole text took time with the square of the
    /// length of a run, 10 s for a line of 20,000 letters in a Debug build on 2026-12-19,
    /// and Cancel cannot stop that search. Run by run, 100,000 letters take 0.1 s.
    static func withoutLinksAndAddresses(_ text: String) -> String {
        var result = ""
        var run = ""
        func endRun() {
            if !run.contains("@"), !run.contains("://") {
                result += run
            } else if run.count <= longestRunWithLink {
                result += run.replacing(linksAndAddresses, with: " ")
            } else {
                result += " "
            }
            run = ""
        }
        for character in text {
            if let byte = character.asciiValue, byte > 0x20, byte < 0x7F {
                run.append(character)
            } else {
                endRun()
                result.append(character)
            }
        }
        endRun()
        return result
    }

    /// The names and the other terms of a document: the names first, then the other terms,
    /// each by how often they occur and then by where they first appear. A term found as a
    /// name in one block is a name. ScreenNames takes every short text in quotation marks
    /// for a name, which fits a title before a cursor. In a document quotation marks more
    /// often hold the name of a button or a phrase, so here a name that stands in “ ” in
    /// its block counts as another term. Without common words, as before the speech model
    /// is on this Mac, every word counts as rare to ScreenNames and every word that starts
    /// a sentence as a term, so then only names and Latin terms with a digit or with two
    /// capitals or more stay, as p99, gRPC or Thornsby Labs. Nil when the task was
    /// cancelled.
    static func documentTerms(in text: String, common: CommonWords) -> [Candidate]? {
        struct Term {
            var text: String
            var isName: Bool
            var count: Int
            let order: Int
        }
        let hasCommonWords = !common.latin.isEmpty || !common.han.isEmpty
        var terms: [String: Term] = [:]
        var order = 0
        for block in blocks(of: withoutLinksAndAddresses(text)) {
            if Task.isCancelled { return nil }
            let found = ScreenNames.rankedTerms(in: ScreenText(beforeCursor: block), common: common, limit: .max)
            // In the order of the block, so the order of first appearance holds over blocks.
            for term in found.sorted(by: { $0.lastPosition < $1.lastPosition }) {
                guard let word = Vocabulary.cleaned(term.text), isWord(word) else { continue }
                let isName = term.source == .name && !block.contains("“\(term.text)”")
                if !hasCommonWords, !isName {
                    let capitals = word.filter { $0.isASCII && $0.isUppercase }.count
                    guard word.contains(where: \.isASCIIDigit) || capitals >= 2 else { continue }
                }
                let key = word.lowercased()
                if var known = terms[key] {
                    known.count += term.count
                    known.isName = known.isName || isName
                    terms[key] = known
                } else {
                    terms[key] = Term(text: word, isName: isName, count: term.count, order: order)
                    order += 1
                }
            }
        }
        return terms.values
            .sorted { a, b in
                if a.isName != b.isName { return a.isName }
                if a.count != b.count { return a.count > b.count }
                return a.order < b.order
            }
            .map { Candidate(text: $0.text, group: $0.isName ? .names : .terms) }
    }

    /// The text in blocks of at most `length` characters, cut at line breaks, so no term
    /// is cut in two. A line longer than a block is cut after the last end of a sentence
    /// or space that fits, and anywhere only when it has neither.
    static func blocks(of text: String, length: Int = blockLength) -> [String] {
        var blocks: [String] = []
        var block = ""
        var blockCount = 0
        func flush() {
            if !block.isEmpty { blocks.append(block) }
            block = ""
            blockCount = 0
        }
        for line in text.split(whereSeparator: \.isNewline) {
            var rest = Array(line)
            while rest.count > length {
                flush()
                let head = rest[..<length]
                let cut = head.lastIndex { sentenceEnds.contains($0) || $0.isWhitespace || "，；,;".contains($0) }.map { $0 + 1 } ?? length
                blocks.append(String(rest[..<cut]))
                rest.removeFirst(cut)
            }
            guard !rest.isEmpty else { continue }
            if blockCount + rest.count + 1 > length { flush() }
            if !block.isEmpty {
                block.append("\n")
                blockCount += 1
            }
            block.append(contentsOf: rest)
            blockCount += rest.count
        }
        flush()
        return blocks
    }

    // MARK: Reading a file

    /// Why the file the user picked gave no text.
    enum ReadProblem: Error, Equatable, Sendable {
        /// Larger than `maximumFileBytes`.
        case tooLarge
        /// In iCloud Drive or with another file provider, and not on this Mac yet. Orra
        /// does not have macOS download it.
        case notOnThisMac
        /// A folder, a file that cannot be opened, or bytes that are no text.
        case unreadable
    }

    /// The text of the one file the user picked. Refuses a folder and a file that is not
    /// on this Mac yet before it opens anything, as Transcribe File does, and a file larger
    /// than `maximumFileBytes` by its size, without reading it. Reads at most one byte more
    /// than that, so a file that grows meanwhile is refused too.
    static func read(_ url: URL) throws(ReadProblem) -> String {
        switch FileAudioSource.problemBeforeOpening(url) {
        case .notOnThisMac?: throw .notOnThisMac
        case .some: throw .unreadable
        case nil: break
        }
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > maximumFileBytes {
            throw .tooLarge
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw .unreadable }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maximumFileBytes + 1) else { throw .unreadable }
        guard data.count <= maximumFileBytes else { throw .tooLarge }
        guard let text = decode(data) else { throw .unreadable }
        return text
    }

    /// `read(_:)` off the main actor, since a disk can be slow.
    @concurrent
    static func readInBackground(_ url: URL) async -> Result<String, ReadProblem> {
        do throws(ReadProblem) {
            return .success(try read(url))
        } catch {
            return .failure(error)
        }
    }

    /// The bytes as text: UTF-16 when they start with its byte order mark, else UTF-8, else
    /// GB 18030, which Excel on a Chinese Windows system saves a CSV file in. Nil for
    /// bytes that are none of them, for text with a replacement character or a control
    /// character other than a tab or a line break, as the bytes of an image have, and for
    /// text with nothing but white space.
    static func decode(_ data: Data) -> String? {
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let text: String?
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            text = String(data: data, encoding: .utf16)
        } else {
            text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: gb18030)
        }
        guard var text else { return nil }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        let isText = text.unicodeScalars.allSatisfy { scalar in
            scalar != "\u{FFFD}" && (scalar.value >= 0x20 && scalar.value != 0x7F || scalar == "\t" || scalar == "\n" || scalar == "\r" || scalar.value == 0x0C)
        }
        guard isText, text.contains(where: { !$0.isWhitespace }) else { return nil }
        return text
    }
}
