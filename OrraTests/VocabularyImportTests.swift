import AppKit
import Foundation
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import Orra

/// Import Words: how a text is read as a list or as a document, which words come out of
/// it, how a file becomes text, and what the sheet does with them. The texts are made
/// here, the files in a temporary folder that each test removes, and no panel is shown.
/// The common words are those of ScreenNamesTests, so the document results do not depend
/// on a speech model on the Mac.
@MainActor
struct VocabularyImportTests {
    private nonisolated static let common = ScreenNamesTests.common

    private func find(_ text: String, as mode: VocabularyImport.Mode? = nil, vocabulary: [String] = [], common: CommonWords = common) -> VocabularyImport.Found? {
        VocabularyImport.find(in: text, as: mode, vocabulary: vocabularyWords(vocabulary), common: common)
    }

    private func words(_ found: VocabularyImport.Found?, in group: VocabularyImport.Group) -> [String] {
        found?.candidates.filter { $0.group == group }.map(\.text) ?? []
    }

    // MARK: Mode

    @Test func wordsOnLinesOrBetweenSeparatorsAreAList() {
        #expect(VocabularyImport.mode(of: "Thornsby Labs\n甄若岚\ngRPC") == .list)
        #expect(VocabularyImport.mode(of: "Thornsby Labs, 甄若岚, gRPC, QBR") == .list)
        #expect(VocabularyImport.mode(of: "甄若岚，欧阳澈、林悦；凌越") == .list)
        #expect(VocabularyImport.mode(of: "Name\tTeam\nKirsten Ahlgren\tLegal\n") == .list)
        #expect(VocabularyImport.mode(of: "- Quorvia\n* Velloria\n1. Tessaro\n2) Marrowind\n3、星澜科技") == .list)
        // A line of many words is still a list while each item is short enough.
        let long = (1...30).map { "Name\($0) Surname\($0)" }.joined(separator: ", ")
        #expect(long.count > Vocabulary.maximumLength)
        #expect(VocabularyImport.mode(of: long) == .list)
    }

    @Test func sentencesAndLongLinesAreADocument() {
        #expect(VocabularyImport.mode(of: "Kirsten Ahlgren from legal wants to read it.") == .document)
        #expect(VocabularyImport.mode(of: "Quorvia\nVelloria\nIs the beta open?") == .document)
        #expect(VocabularyImport.mode(of: "测试由甄若岚临时接手。") == .document)
        #expect(VocabularyImport.mode(of: "Quorvia\n" + String(repeating: "a", count: Vocabulary.maximumLength + 1)) == .document)
        #expect(VocabularyImport.mode(of: "这一行没有任何分隔符也没有句号但是它比一个词长得多所以它不可能是词库里的一个词它是一句话") == .document)
    }

    @Test func textWithNothingInItHasNoModeAndNoWords() {
        #expect(VocabularyImport.mode(of: "") == nil)
        #expect(VocabularyImport.mode(of: " \n\t\n  ") == nil)
        #expect(find("") == nil)
        #expect(find("  \n \n") == nil)
    }

    // MARK: List

    @Test func listItemsAreTrimmedOnceEachInTheOrderOfTheText() {
        let items = VocabularyImport.listItems(in: "  Thornsby Labs  \n\n- 甄若岚\n• gRPC\n12. QBR\n3) p99\n4、欧阳澈\nthornsby labs\n\"Kirsten Ahlgren\", “星澜科技”,'Velloria'\n王")
        #expect(items.words == ["Thornsby Labs", "甄若岚", "gRPC", "QBR", "p99", "欧阳澈", "Kirsten Ahlgren", "星澜科技", "Velloria", "王"])
        #expect(items.tooLong == 0)
    }

    @Test func aNumberThatBelongsToTheWordStays() {
        #expect(VocabularyImport.listItems(in: "3M\n1.5 Flash\n2026 plan\n-dash\n7zip").words == ["3M", "1.5 Flash", "2026 plan", "-dash", "7zip"])
    }

    @Test func whatIsNoWordIsLeftOutOfAList() {
        let long = String(repeating: "长", count: Vocabulary.maximumLength + 1)
        let items = VocabularyImport.listItems(in: "Quorvia\nkirsten@example.com\nhttps://example.com/page\n+1 415 555 0100\n2026-12-18\n\(long)\n\(long), Velloria\n,,\n\"\"")
        #expect(items.words == ["Quorvia", "Velloria"])
        // Only what was too long is counted, and it is never cut into a word.
        #expect(items.tooLong == 2)
        let exact = String(repeating: "a", count: Vocabulary.maximumLength)
        #expect(VocabularyImport.listItems(in: exact).words == [exact])
    }

    @Test func aListKeepsItsOrderAndNamesItsGroup() throws {
        let found = try #require(find("Thornsby Labs, 甄若岚\ngRPC"))
        #expect(found.mode == .list)
        #expect(found.candidates == [
            .init(text: "Thornsby Labs", group: .words),
            .init(text: "甄若岚", group: .words),
            .init(text: "gRPC", group: .words),
        ])
        #expect(found.known.isEmpty)
        #expect(!found.candidatesWereCut && !found.textWasCut)
    }

    // MARK: Document

    @Test func anEnglishDocumentGivesItsNamesBeforeItsOtherTerms() throws {
        let found = try #require(find("Hi Kristen,\n\nThanks for the Quorvia launch notes. Dana and I went through them this morning, and the beta can still open to the pilot group on schedule. Kirsten Ahlgren from legal wants to read the retention wording first. Teodor Halvik is handling the billing integration with Theodore Brandt on the vendor side."))
        #expect(found.mode == .document)
        let all = found.candidates.map(\.text)
        for name in ["Kirsten Ahlgren", "Teodor Halvik", "Theodore Brandt", "Quorvia"] {
            #expect(all.contains(name), "\(name) in \(all)")
        }
        // Words that start a sentence, a greeting and plain words are no candidates.
        for word in ["Hi", "Thanks", "Dana and I", "beta", "legal", "morning"] {
            #expect(!all.contains(word), "\(word) in \(all)")
        }
        let groups = found.candidates.map(\.group)
        #expect(!groups.contains(.words))
        #expect(groups == groups.sorted { ($0 == .names ? 0 : 1) < ($1 == .names ? 0 : 1) })
    }

    @Test func aChineseDocumentGivesNamesByOrrasOwnRules() throws {
        // The surname rule, not NLTagger, which finds no Chinese name on macOS 27.
        let found = try #require(find("Ines 你好，林悦那边已经确认了设计稿，凌越下周休假，测试由甄若岚临时接手。关于 gRPC 迁移，Tessaro scheduler 的 client 已经改完了。"))
        #expect(found.mode == .document)
        let names = words(found, in: .names)
        for name in ["林悦", "凌越", "甄若岚"] {
            #expect(names.contains(name), "\(name) in \(names)")
        }
        // English terms inside Chinese text are kept whole.
        let all = found.candidates.map(\.text)
        for term in ["gRPC", "Tessaro scheduler"] {
            #expect(all.contains(term), "\(term) in \(all)")
        }
    }

    @Test func numbersMenuPathsAndQuotedPhrasesAreNoNames() throws {
        let text = "打开“设置 → 听写”，再点“粘贴原文”。第 12 期纪要由甄若岚整理，《鹭岛周报》下周一发，参见 https://example.com/notes 或写信给 kirsten@example.com。按“按一下开始，再按一下结束”也可以。"
        let found = try #require(find(text))
        let all = found.candidates.map(\.text)
        // A number alone, a menu path, a sentence in quotation marks, a link and a mail
        // address are no words.
        for word in ["12", "设置 → 听写", "按一下开始，再按一下结束", "https", "example.com", "kirsten", "notes"] {
            #expect(!all.contains(word), "\(word) in \(all)")
        }
        #expect(all.allSatisfy(VocabularyImport.isWord))
        // The name of a button in quotation marks is offered, but not as a name.
        #expect(words(found, in: .terms).contains("粘贴原文"))
        let names = words(found, in: .names)
        #expect(names.contains("甄若岚") && names.contains("鹭岛周报"), "\(names)")
        #expect(VocabularyImport.isWord("Thornsby Labs") && VocabularyImport.isWord("O'Brien") && VocabularyImport.isWord("Qwen3-ASR") && VocabularyImport.isWord("AT&T") && VocabularyImport.isWord("Node.js"))
        #expect(!VocabularyImport.isWord("2026") && !VocabularyImport.isWord("3.05") && !VocabularyImport.isWord("a, b") && !VocabularyImport.isWord("转写文件…"))
    }

    /// Links and mail addresses go out of a document one run of visible ASCII characters
    /// at a time, so a long line without a space, as a key or a line of hex digits, costs
    /// no more than its length. Looked for in the whole text, a line of 100,000 letters
    /// took minutes.
    @Test func linksAndAddressesAreTakenOutRunByRun() throws {
        let text = "参见https://example.com/notes?page=2或写信给kirsten@example.com。Ask (teodor.halvik@example.co.uk), not Dana @ home, about gRPC://internal and a://b\nNo link here: 3 @ 4, a:/b, Node.js"
        #expect(VocabularyImport.withoutLinksAndAddresses(text) == "参见 或写信给 。Ask ( ), not Dana @ home, about   and  \nNo link here: 3 @ 4, a:/b, Node.js")
        // Text without either stays as it is, whatever its length.
        let plain = String(repeating: "deadbeef00", count: 10_000)
        #expect(VocabularyImport.withoutLinksAndAddresses(plain) == plain)
        #expect(VocabularyImport.withoutLinksAndAddresses("") == "")
        // A run too long to look through goes whole when it holds a link or an address.
        let long = String(repeating: "a", count: VocabularyImport.longestRunWithLink)
        #expect(VocabularyImport.withoutLinksAndAddresses("See \(long)@example.com now") == "See   now")
        #expect(VocabularyImport.withoutLinksAndAddresses("See \(long.dropLast(12))@example.com now") == "See   now")
        #expect(VocabularyImport.withoutLinksAndAddresses("See \(long)x now") == "See \(long)x now")
        // The longest text Orra reads, as one line of letters and as one of dotted pairs.
        for line in [String(repeating: "a", count: VocabularyImport.maximumCharacters), String(repeating: "ab.", count: VocabularyImport.maximumCharacters / 3)] {
            let found = try #require(find(line))
            #expect(found.mode == .document)
            #expect(found.candidates.count <= 1)
        }
    }

    @Test func aDocumentWithoutNamesOrTermsGivesNothingToAdd() throws {
        let found = try #require(find("See you there. Thanks for the update."))
        #expect(found.mode == .document)
        #expect(found.candidates.isEmpty && found.known.isEmpty)
    }

    @Test func countsAddUpOverBlocksAndTheMostFrequentComesFirst() throws {
        // Three paragraphs, each its own block: Velloria in all three, Quorvia in one.
        let paragraph = { (name: String) in "The \(name) contract is ready, and the team can read the \(name) summary this week." }
        let filler = String(repeating: "We keep the plan for the next week as it is. ", count: 40)
        let text = [paragraph("Quorvia") + " " + filler, paragraph("Velloria") + " " + filler, paragraph("Velloria") + " " + filler, paragraph("velloria")].joined(separator: "\n")
        #expect(VocabularyImport.blocks(of: text).count >= 3)
        let terms = try #require(VocabularyImport.documentTerms(in: text, common: Self.common)).map(\.text)
        #expect(terms == ["Velloria", "Quorvia"])
    }

    @Test func blocksAreCutAtLineBreaksAndHoldEveryCharacter() {
        let lines = (1...200).map { "Line \($0) names Kirsten Ahlgren and 甄若岚 again." }
        let blocks = VocabularyImport.blocks(of: lines.joined(separator: "\n"), length: 300)
        #expect(blocks.count > 10)
        #expect(blocks.allSatisfy { $0.count <= 300 })
        #expect(blocks.joined(separator: "\n") == lines.joined(separator: "\n"))
        // A line longer than a block is cut after a space or the end of a sentence, so a
        // word stays whole.
        let long = (1...100).map { "Marrowind gateway number \($0)." }.joined(separator: " ")
        let cut = VocabularyImport.blocks(of: long, length: 120)
        #expect(cut.allSatisfy { $0.count <= 120 })
        #expect(cut.joined() == long)
        #expect(cut.dropLast().allSatisfy { $0.last == " " || $0.last == "." })
        // A line without any place to cut is still cut, into blocks of the full length.
        #expect(VocabularyImport.blocks(of: String(repeating: "长", count: 250), length: 100).map(\.count) == [100, 100, 50])
        #expect(VocabularyImport.blocks(of: "\n\n").isEmpty)
    }

    @Test func aNameAtTheEndOfOneBlockAndTheStartOfTheNextIsFound() throws {
        let filler = String(repeating: "We keep the plan for the next week as it is. ", count: 43)
        let text = filler + "The review is with Kirsten Ahlgren\nTeodor Halvik wants to read the retention wording first, and the team agreed."
        let blocks = VocabularyImport.blocks(of: text)
        #expect(blocks.count == 2)
        #expect(blocks[0].hasSuffix("Kirsten Ahlgren") && blocks[1].hasPrefix("Teodor Halvik"))
        let terms = try #require(VocabularyImport.documentTerms(in: text, common: Self.common)).map(\.text)
        #expect(terms.contains("Kirsten Ahlgren") && terms.contains("Teodor Halvik"), "\(terms)")
    }

    @Test func withoutCommonWordsOnlyNamesAndCapitalizedTermsStay() throws {
        let text = "Quick update on the gRPC migration for the Tessaro scheduler. The eigenvalue solver in the planning service still calls the old REST endpoint, and p99 latency went up. 测试由甄若岚临时接手，大家抓紧整理文档。"
        let with = try #require(VocabularyImport.documentTerms(in: text, common: Self.common)).map(\.text)
        #expect(with.contains("eigenvalue"))
        let without = try #require(VocabularyImport.documentTerms(in: text, common: .none)).map(\.text)
        for term in ["gRPC", "REST", "p99", "甄若岚"] {
            #expect(without.contains(term), "\(term) in \(without)")
        }
        // Every lower case word and every Chinese word would count as rare, and every word
        // that starts a sentence as a term.
        for word in ["eigenvalue", "migration", "scheduler", "planning", "整理", "文档", "抓紧", "Quick", "The"] {
            #expect(!without.contains(word), "\(word) in \(without)")
        }
    }

    // MARK: Known words and limits

    @Test func wordsTheVocabularyHoldsAreSetApartIgnoringCase() throws {
        let found = try #require(find("Thornsby Labs\nGRPC\n甄若岚\nQBR", vocabulary: ["gRPC", "甄若岚", "Orra"]))
        #expect(found.candidates.map(\.text) == ["Thornsby Labs", "QBR"])
        // In the spelling found, which is never added.
        #expect(found.known.map(\.text) == ["GRPC", "甄若岚"])
        let document = try #require(find("Kirsten Ahlgren from legal wants to read the Quorvia retention wording first.", vocabulary: ["kirsten ahlgren"]))
        #expect(document.known.map(\.text) == ["Kirsten Ahlgren"])
        #expect(!document.candidates.map(\.text).contains("Kirsten Ahlgren"))
    }

    @Test func moreWordsThanTheChecklistShowsAreCutAndFlagged() throws {
        let many = (1...(VocabularyImport.maximumCandidates + 20)).map { "term\($0)" }
        let found = try #require(find(many.joined(separator: "\n"), vocabulary: ["term1", "term2"]))
        #expect(found.candidates.count == VocabularyImport.maximumCandidates)
        #expect(found.candidates.first?.text == "term3")
        #expect(found.candidatesWereCut)
        // Known words take no place among the ones that can be added.
        #expect(found.known.map(\.text) == ["term1", "term2"])
        let few = try #require(find(many.prefix(VocabularyImport.maximumCandidates).joined(separator: "\n")))
        #expect(few.candidates.count == VocabularyImport.maximumCandidates && !few.candidatesWereCut)
    }

    @Test func onlyTheStartOfAVeryLongTextIsRead() throws {
        let line = "Quorvia\n"
        let lines = VocabularyImport.maximumCharacters / line.count
        let text = String(repeating: line, count: lines) + "Velloria\n"
        let found = try #require(find(text))
        #expect(found.textWasCut)
        #expect(found.candidates.map(\.text) == ["Quorvia"])
        // The cut ends at a line break or a space, so it leaves no half of a word.
        let prose = String(repeating: "x", count: VocabularyImport.maximumCharacters - 4) + " Velloria and more"
        #expect(VocabularyImport.start(of: prose).hasSuffix("x "))
        #expect(VocabularyImport.start(of: "short") == "short")
        let whole = try #require(find(String(repeating: line, count: lines - 2) + "Velloria\n"))
        #expect(!whole.textWasCut)
        #expect(whole.candidates.map(\.text) == ["Quorvia", "Velloria"])
    }

    /// A long document of mixed Chinese and English comes back with its names, and a
    /// search whose task was cancelled gives nothing. No time limit, since a busy runner
    /// has none to promise. VocabularyImportMeasurementTests times it.
    @Test func aLongDocumentIsReadInBlocksAndACancelledSearchGivesNothing() async throws {
        let text = Self.longDocument(characters: VocabularyImport.maximumCharacters)
        #expect(text.count == VocabularyImport.maximumCharacters)
        let found = try #require(await VocabularyImport.findInBackground(in: text, as: nil, vocabulary: [], common: { Self.common }))
        #expect(found.mode == .document)
        let names = found.candidates.filter { $0.group == .names }.map(\.text)
        for name in ["Kirsten Ahlgren", "甄若岚", "Teodor Halvik"] {
            #expect(names.contains(name), "\(name) in \(names.prefix(20))")
        }
        let task = Task.detached { () -> VocabularyImport.Found? in
            withUnsafeCurrentTask { $0?.cancel() }
            return VocabularyImport.find(in: text, as: .document, vocabulary: [], common: Self.common)
        }
        #expect(await task.value == nil)
    }

    /// Paragraphs of an English mail and a Chinese status report with English terms, with a
    /// number in each so no two are the same, `characters` long.
    nonisolated static func longDocument(characters: Int) -> String {
        var text = ""
        var number = 1
        while true {
            var paragraph = "Hi Kristen,\nThanks for the Quorvia launch notes, round \(number). Kirsten Ahlgren from legal wants to read the retention wording first. Teodor Halvik is handling the billing integration with Theodore Brandt on the vendor side.\n"
            paragraph += "技术评审纪要第 \(number) 期\n本周完成了埋点方案的评审，覃思远负责的分库分表方案已经上线灰度。测试由甄若岚临时接手，Tessaro 的 backfill 任务太慢，林悦建议按租户做 sharding。\n"
            guard text.count + paragraph.count <= characters else { break }
            text += paragraph
            number += 1
        }
        // Whole paragraphs, then line breaks up to the length asked for.
        return text + String(repeating: "\n", count: characters - text.count)
    }

    // MARK: Decoding and reading

    @Test func textIsDecodedAsUTF8ThenUTF16ThenGB18030() throws {
        let text = "Thornsby Labs\n甄若岚\n"
        #expect(VocabularyImport.decode(Data(text.utf8)) == text)
        // With the byte order mark that Notepad writes.
        #expect(VocabularyImport.decode(Data([0xEF, 0xBB, 0xBF] + Array(text.utf8))) == text)
        #expect(VocabularyImport.decode(try #require(text.data(using: .utf16))) == text)
        #expect(VocabularyImport.decode(Data([0xFF, 0xFE]) + (try #require(text.data(using: .utf16LittleEndian)))) == text)
        #expect(VocabularyImport.decode(Data([0xFE, 0xFF]) + (try #require(text.data(using: .utf16BigEndian)))) == text)
        // 甄若岚 as Excel on a Chinese Windows system saves it.
        let gb: [UInt8] = [0xD5, 0xE7, 0xC8, 0xF4, 0xE1, 0xB0]
        #expect(VocabularyImport.decode(Data(Array("Thornsby Labs\n".utf8) + gb + [0x0A])) == text)
    }

    @Test func bytesThatAreNoTextAreRefused() {
        // The start of a PNG file, zeros, a lone lead byte, and white space alone.
        #expect(VocabularyImport.decode(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])) == nil)
        #expect(VocabularyImport.decode(Data(count: 64)) == nil)
        #expect(VocabularyImport.decode(Data([0x41, 0x42, 0xFF])) == nil)
        #expect(VocabularyImport.decode(Data("abc\u{FFFD}def".utf8)) == nil)
        #expect(VocabularyImport.decode(Data(" \n\t\r\n".utf8)) == nil)
        #expect(VocabularyImport.decode(Data()) == nil)
    }

    @Test func aFileIsReadOnlyWhenItIsATextFileOfThisMacUnderTheLimit() throws {
        let folder = try TestMedia.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let list = folder.appendingPathComponent("names.txt")
        try Data("Thornsby Labs\n甄若岚\n".utf8).write(to: list)
        #expect(try VocabularyImport.read(list) == "Thornsby Labs\n甄若岚\n")

        let exact = folder.appendingPathComponent("exact.txt")
        try Data(repeating: 0x61, count: VocabularyImport.maximumFileBytes).write(to: exact)
        #expect(try VocabularyImport.read(exact).count == VocabularyImport.maximumFileBytes)

        let large = folder.appendingPathComponent("large.txt")
        try Data(repeating: 0x61, count: VocabularyImport.maximumFileBytes + 1).write(to: large)
        #expect(throws: VocabularyImport.ReadProblem.tooLarge) { try VocabularyImport.read(large) }

        let image = folder.appendingPathComponent("image.txt")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00]).write(to: image)
        #expect(throws: VocabularyImport.ReadProblem.unreadable) { try VocabularyImport.read(image) }
        #expect(throws: VocabularyImport.ReadProblem.unreadable) { try VocabularyImport.read(folder) }
        #expect(throws: VocabularyImport.ReadProblem.unreadable) { try VocabularyImport.read(folder.appendingPathComponent("missing.txt")) }
    }

    /// Choose a Text File… offers one text file and hands over a file in iCloud Drive that
    /// is not on this Mac yet, which the read then refuses, instead of having macOS download
    /// it. The panel is made, never shown.
    @Test func theOpenPanelOffersOneTextFileAndHasMacOSDownloadNothing() {
        let panel = VocabularyImportSheet.openPanel()
        #expect(!panel.canDownloadUbiquitousContents)
        #expect(!panel.allowsMultipleSelection)
        #expect(!panel.canChooseDirectories)
        #expect(panel.canChooseFiles)
        let types = panel.allowedContentTypes
        #expect(types.contains(.plainText) && types.contains(.commaSeparatedText) && types.contains(.tabSeparatedText))
        for name in ["txt", "csv", "tsv", "md"] {
            let type = UTType(filenameExtension: name)
            #expect(type.map { type in types.contains { type.conforms(to: $0) } } == true, "\(name)")
        }
        // No document that needs a reader of its own, and no contacts.
        for name in ["docx", "xlsx", "pdf", "rtf", "html", "vcf", "png"] {
            let type = UTType(filenameExtension: name)
            #expect(type.map { type in types.contains { type.conforms(to: $0) } } == false, "\(name)")
        }
    }

    // MARK: The sheet

    private func model(vocabulary: [VocabularyWord] = []) -> VocabularyImportModel {
        VocabularyImportModel(vocabulary: { vocabulary }, common: { Self.common })
    }

    @Test func aListIsTickedWholeAndADocumentNotAtAll() async throws {
        let model = model(vocabulary: vocabularyWords("grpc"))
        #expect(!model.canFind && model.findWords() == nil)
        model.text = "Thornsby Labs\n甄若岚\ngRPC"
        #expect(model.canFind)
        await model.findWords()?.value
        #expect(model.step == .choosing)
        #expect(model.found?.mode == .list)
        #expect(model.chosen == ["Thornsby Labs", "甄若岚"])
        #expect(model.canAdd)
        model.select(false, in: .words)
        #expect(model.chosen.isEmpty && !model.canAdd)

        // The same text read as a document: nothing is ticked until the user ticks it.
        model.text = "Kirsten Ahlgren from legal wants to read the Quorvia retention wording first. The escrow terms are next."
        await model.findWords()?.value
        #expect(model.found?.mode == .document)
        #expect(!(model.found?.candidates.isEmpty ?? true))
        #expect(model.chosen.isEmpty && !model.canAdd)
        model.select(true, in: .names)
        let names = model.candidates(in: .names).map(\.text)
        #expect(names.contains("Kirsten Ahlgren"))
        #expect(model.chosen == names)
        // Read as List takes the same text again, where its one line is too long for a word.
        await model.findWords(as: .list)?.value
        #expect(model.found?.mode == .list)
        #expect(model.found?.candidates.isEmpty == true && model.found?.tooLong == 1)
        // Back keeps the text and drops what was found.
        model.back()
        #expect(model.step == .input && model.found == nil && model.chosen.isEmpty)
        #expect(model.text.hasPrefix("Kirsten Ahlgren"))
    }

    @Test func tickingFollowsTheUserAndAddTakesTheOrderOfTheChecklist() async throws {
        let model = model()
        model.text = "Velloria, Quorvia, Tessaro"
        await model.findWords()?.value
        let candidates = try #require(model.found?.candidates)
        model.setTicked(candidates[1], false)
        #expect(!model.isTicked(candidates[1]) && model.isTicked(candidates[0]))
        #expect(model.chosen == ["Velloria", "Tessaro"])
        model.setTicked(candidates[1], true)
        #expect(model.chosen == ["Velloria", "Quorvia", "Tessaro"])
    }

    @Test func theSheetWarnsPastTheModelLimitAndRefusesPastTheCap() async throws {
        let nearLimit = model(vocabulary: (0..<(Vocabulary.modelLimit - 1)).map { VocabularyWord("term\($0)", added: .distantPast) })
        nearLimit.text = "Velloria\nQuorvia"
        await nearLimit.findWords()?.value
        #expect(nearLimit.passesModelLimit && nearLimit.canAdd)
        let first = try #require(nearLimit.found?.candidates.first)
        nearLimit.setTicked(first, false)
        // 199 and 1 are the 200 the model takes.
        #expect(!nearLimit.passesModelLimit)
        nearLimit.select(false, in: .words)
        #expect(!nearLimit.passesModelLimit)

        let nearCap = model(vocabulary: (0..<(Vocabulary.maximumCount - 1)).map { VocabularyWord("term\($0)", added: .distantPast) })
        nearCap.text = "Velloria\nQuorvia"
        await nearCap.findWords()?.value
        #expect(nearCap.room == 1)
        #expect(nearCap.chosen.count == 2 && !nearCap.canAdd)
        nearCap.setTicked(try #require(nearCap.found?.candidates.first), false)
        #expect(nearCap.canAdd)
    }

    @Test func aFileGoesIntoTheTextBoxAndAProblemLeavesTheTextAlone() async throws {
        let folder = try TestMedia.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let list = folder.appendingPathComponent("names.csv")
        try Data("Thornsby Labs,甄若岚\n".utf8).write(to: list)
        let model = model()
        await model.choose(list).value
        #expect(model.text == "Thornsby Labs,甄若岚\n")
        #expect(model.readProblem == nil && !model.fileWasCut)

        let large = folder.appendingPathComponent("large.txt")
        try Data(repeating: 0x61, count: VocabularyImport.maximumFileBytes + 1).write(to: large)
        await model.choose(large).value
        #expect(model.readProblem == .tooLarge)
        #expect(model.text == "Thornsby Labs,甄若岚\n")

        // A file under the limit in bytes with more characters than are read.
        let long = folder.appendingPathComponent("long.txt")
        try Data(repeating: 0x61, count: VocabularyImport.maximumCharacters + 5).write(to: long)
        await model.choose(long).value
        #expect(model.readProblem == nil && model.fileWasCut)
        #expect(model.text.count == VocabularyImport.maximumCharacters)

        // A long file of sentences is cut after a whole word, as a pasted text is, and the
        // line about the cut holds until the user changes the text.
        let prose = folder.appendingPathComponent("prose.txt")
        try Data(String(repeating: "Teodor Halvik met Kirsten Ahlgren. ", count: 3_000).utf8).write(to: prose)
        await model.choose(prose).value
        #expect(model.fileWasCut)
        #expect(model.text.count < VocabularyImport.maximumCharacters && model.text.count > VocabularyImport.maximumCharacters - 200)
        #expect(model.text.hasSuffix("met Kirsten Ahlgren. "))
        await model.findWords()?.value
        #expect(model.found?.textWasCut == false && model.fileWasCut)
        #expect(model.found?.candidates.map(\.text).contains("Teodo") == false)
        model.back()
        model.text = "Quorvia"
        #expect(!model.fileWasCut)
        // A file Orra read whole says nothing of a cut.
        await model.choose(long).value
        #expect(model.fileWasCut)
        await model.choose(list).value
        #expect(!model.fileWasCut)
    }

    /// The lines built in code, and the numbers they name, which are the limits.
    @Test func theLinesNameTheCountsAndTheLimits() {
        #expect(VocabularyImportText.added(1) == "Added 1 word.")
        #expect(VocabularyImportText.added(12) == "Added 12 words.")
        #expect([0, 1, 12].map(VocabularyImportText.addButton) == ["Add Words", "Add 1 Word", "Add 12 Words"])
        #expect(VocabularyImportText.selected(12, of: 40) == "12 of 40 selected")
        #expect(VocabularyImportText.tooLong(1) == "1 item was too long to be a word and was left out.")
        #expect(VocabularyImportText.tooLong(3) == "3 items were too long to be a word and were left out.")
        #expect(VocabularyImportText.room(0) == "Your vocabulary is full. Remove words before you add more.")
        #expect(VocabularyImportText.room(1) == "Only 1 more word fits in your vocabulary. Choose fewer.")
        #expect(VocabularyImportText.room(7) == "Only 7 more words fit in your vocabulary. Choose fewer.")
        #expect(VocabularyImportText.readProblem(.tooLarge).contains("under 1 MB"))
        #expect(VocabularyImport.maximumFileBytes == 1_000_000)
        #expect(VocabularyImportText.readProblem(.notOnThisMac) == "This file is not on this Mac yet. Download it in Finder, then choose it again.")
        #expect(VocabularyImportText.readProblem(.unreadable) == "Orra could not read this file as text. Open it, copy the words and paste them here.")
        #expect([.words, .names, .terms].map(VocabularyImportText.title) == ["Words", "Names", "Other terms"])
        // The sheet's fixed lines say 200, 500 and 100,000.
        #expect(Vocabulary.modelLimit == 200)
        #expect(VocabularyImport.maximumCandidates == 500)
        #expect(VocabularyImport.maximumCharacters == 100_000)
    }

    // MARK: Pictures

    /// Renders the sheet in each of its states to a PNG, for a look at the layout in each
    /// language without running the app. Off unless ORRA_SETTINGS_SNAPSHOTS names a folder
    /// to write to, as for the settings pages. Run with -testLanguage zh-Hans, ja or es-419
    /// for the other languages.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ORRA_SETTINGS_SNAPSHOTS"] != nil))
    func renderEveryState() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ORRA_SETTINGS_SNAPSHOTS"] ?? NSTemporaryDirectory(), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let language = Bundle.main.preferredLocalizations.first ?? "en"

        let empty = model()
        try await render(empty, name: "\(language)-8-import-1-empty", to: folder)

        // A file that was too large, under a pasted list.
        let files = try TestMedia.folder()
        defer { try? FileManager.default.removeItem(at: files) }
        let large = files.appendingPathComponent("large.txt")
        try Data(repeating: 0x61, count: VocabularyImport.maximumFileBytes + 1).write(to: large)
        let list = model(vocabulary: vocabularyWords("gRPC", "Orra"))
        list.text = "Thornsby Labs\n甄若岚\nGRPC\nQuorvia, Velloria, Tessaro\n欧阳澈\n" + String(repeating: "长", count: 50)
        await list.choose(large).value
        try await render(list, name: "\(language)-8-import-2-text-and-problem", to: folder)
        // Read as a list, which the long line would otherwise make a document.
        await list.findWords(as: .list)?.value
        try await render(list, name: "\(language)-8-import-3-list", to: folder)

        // A document, with names ticked by hand and a vocabulary near the 200 the model takes.
        let document = model(vocabulary: (0..<(Vocabulary.modelLimit - 1)).map { VocabularyWord("term\($0)", added: .distantPast) })
        document.text = "Hi Kristen,\n\nThanks for the Quorvia launch notes. Kirsten Ahlgren from legal wants to read the retention wording first. Teodor Halvik is handling the billing integration with Theodore Brandt on the vendor side.\n\n技术评审纪要\n本周完成了埋点方案的评审，覃思远负责的分库分表方案已经上线灰度。测试由甄若岚临时接手，Tessaro 的 backfill 任务太慢，林悦建议按租户做 sharding。"
        await document.findWords()?.value
        try await render(document, name: "\(language)-8-import-4-document", to: folder)
        document.select(true, in: .names)
        try await render(document, name: "\(language)-8-import-5-document-names-ticked", to: folder)

        // Nothing found, every word known, and more ticked than fit.
        let nothing = model()
        nothing.text = "See you there. Thanks for the update."
        await nothing.findWords()?.value
        try await render(nothing, name: "\(language)-8-import-6-nothing-found", to: folder)
        let known = model(vocabulary: vocabularyWords("Quorvia", "甄若岚"))
        known.text = "Quorvia\n甄若岚"
        await known.findWords()?.value
        try await render(known, name: "\(language)-8-import-7-all-known", to: folder)
        let full = model(vocabulary: (0..<(Vocabulary.maximumCount - 1)).map { VocabularyWord("term\($0)", added: .distantPast) })
        full.text = "Quorvia\nVelloria\nTessaro"
        await full.findWords()?.value
        try await render(full, name: "\(language)-8-import-8-more-than-fit", to: folder)
    }

    /// The sheet as tall as its content, in a window that is never ordered front.
    private func render(_ model: VocabularyImportModel, name: String, to folder: URL) async throws {
        let view = VocabularyImportSheet(model: model, add: { _ in }, close: {})
            .background(Color(nsColor: .windowBackgroundColor))
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: hosting.fittingSize)
        let offscreen = NSWindow(contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false)
        offscreen.isReleasedWhenClosed = false
        offscreen.contentView = hosting
        for _ in 0..<12 {
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        offscreen.setContentSize(hosting.fittingSize)
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        let image = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: image)
        let png = try #require(image.representation(using: .png, properties: [:]))
        try png.write(to: folder.appendingPathComponent("\(name).png"))
        offscreen.close()
    }
}

/// Times Import Words on long texts and counts what it finds in documents. Off unless
/// ORRA_VOCABULARY_IMPORT_MEASURE names a folder for its report, vocabulary-import.txt,
/// which the test command passes as TEST_RUNNER_ORRA_VOCABULARY_IMPORT_MEASURE.
/// ORRA_VOCABULARY_IMPORT_DOCUMENTS may name text files, separated by colons, to read as
/// documents besides the made up text, such as notes of your own. The report holds counts,
/// times and the first candidates of each group, so pass only text you may show. Each text
/// is read with the common words of the speech model installed on this Mac, and with none,
/// as before the model is downloaded. CI never sets it.
///
///     xcodebuild ... -only-testing:OrraTests/VocabularyImportMeasurementTests \
///         TEST_RUNNER_ORRA_VOCABULARY_IMPORT_MEASURE=/tmp/orra-import test
struct VocabularyImportMeasurementTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ORRA_VOCABULARY_IMPORT_MEASURE"] != nil))
    func timeLongTextsAndCountCandidates() throws {
        let environment = ProcessInfo.processInfo.environment
        let folder = URL(fileURLWithPath: environment["ORRA_VOCABULARY_IMPORT_MEASURE"] ?? NSTemporaryDirectory(), isDirectory: true)
        let installed = CommonWords.installed
        var lines = ["Common words installed: \(installed.latin.count) Latin, \(installed.han.count) Han"]
        var texts: [(name: String, text: String)] = [10_000, 50_000, VocabularyImport.maximumCharacters].map {
            ("made up mixed text", VocabularyImportTests.longDocument(characters: $0))
        }
        for path in (environment["ORRA_VOCABULARY_IMPORT_DOCUMENTS"] ?? "").split(separator: ":") {
            let url = URL(fileURLWithPath: String(path))
            texts.append((url.lastPathComponent, try VocabularyImport.read(url)))
        }
        let clock = ContinuousClock()
        for (name, text) in texts {
            lines.append("")
            lines.append("\(name), \(text.count) characters, detected as \(VocabularyImport.mode(of: text).map { "\($0)" } ?? "nothing")")
            for (label, common) in [("installed", installed), ("none", CommonWords.none)] {
                var found: VocabularyImport.Found?
                let time = clock.measure { found = VocabularyImport.find(in: text, as: .document, vocabulary: [], common: common) }
                let names = found?.candidates.filter { $0.group == .names } ?? []
                let terms = found?.candidates.filter { $0.group == .terms } ?? []
                lines.append("  document, common words \(label): \(time), \(names.count) names, \(terms.count) other terms, cut at \(VocabularyImport.maximumCandidates): \(found?.candidatesWereCut ?? false)")
                lines.append("    names: \(names.prefix(60).map(\.text).joined(separator: " | "))")
                lines.append("    other terms: \(terms.prefix(80).map(\.text).joined(separator: " | "))")
            }
            var listed: VocabularyImport.Found?
            let time = clock.measure { listed = VocabularyImport.find(in: text, as: .list, vocabulary: [], common: .none) }
            lines.append("  list: \(time), \(listed?.candidates.count ?? 0) words, \(listed?.tooLong ?? 0) too long")
        }
        let report = lines.joined(separator: "\n")
        print(report)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try report.write(to: folder.appendingPathComponent("vocabulary-import.txt"), atomically: true, encoding: .utf8)
    }
}
