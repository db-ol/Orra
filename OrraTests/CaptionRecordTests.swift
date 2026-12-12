import AppKit
import Foundation
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import Orra

/// What Save Captions… writes: plain text with times and SubRip subtitles, each
/// translation with its original whatever the window shows, the name it offers, the save
/// panel without showing it, and the write itself.
struct CaptionRecordTests {
    private static let zone = TimeZone(identifier: "Asia/Shanghai")!

    /// 2026-12-10 at the time given, in Shanghai.
    private static func at(_ hour: Int, _ minute: Int, _ second: Int, day: Int = 10) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute, second: second))!
    }

    private static func sentence(_ id: Int, _ start: Double, _ end: Double, _ original: String, _ translation: CaptionSentence.Translation = .none, heard: Date? = nil, interim: Bool = false) -> CaptionSentence {
        var sentence = CaptionSentence(id: id, start: start, end: end, original: original, translation: translation, isInterim: interim)
        sentence.heardAt = heard
        return sentence
    }

    /// A translated sentence, a pending one, one without translation and one still heard.
    private let mixed = CaptionTranscript([
        sentence(1, 0, 2, "We should ship the beta on Friday.", .done("我们应该在周五发布测试版。"), heard: at(14, 3, 12)),
        sentence(2, 2, 4, "Can everyone review the notes by Thursday?", .pending, heard: at(14, 3, 20)),
        sentence(3, 4, 5, "这个我同意。", heard: at(14, 41, 2)),
        sentence(4, 5, 6, "so the next thing", heard: at(14, 41, 5), interim: true),
    ])

    // MARK: Plain text

    /// Chinese with full width punctuation, mixed Chinese and English, and Japanese are
    /// written as they were heard.
    @Test func originalsAloneAreOneSentenceALineWithTheirTimes() {
        let transcript = CaptionTranscript([
            Self.sentence(1, 0, 2, "Hello everyone.", heard: Self.at(9, 0, 5)),
            Self.sentence(2, 2, 3, "大家好，我们开始吧。", heard: Self.at(9, 0, 9)),
            Self.sentence(3, 3, 5, "这个 feature 下周上线（beta 版）。", heard: Self.at(9, 1, 0)),
            Self.sentence(4, 5, 6, "では、始めましょう。", heard: Self.at(9, 1, 4)),
        ])
        #expect(CaptionRecord.contents(of: transcript, droppedBeyond: nil, as: .text, timeZone: Self.zone) == """
        Live Captions, 2026-12-10 09:00 to 09:01

        [09:00:05] Hello everyone.
        [09:00:09] 大家好，我们开始吧。
        [09:01:00] 这个 feature 下周上线（beta 版）。
        [09:01:04] では、始めましょう。

        """)
    }

    /// Each translation goes under its original, lined up with it, with a blank line
    /// between sentences. A pending sentence and one without translation are saved as
    /// their original, and the line still being heard is left out.
    @Test func eachTranslationGoesUnderItsOriginal() {
        #expect(CaptionRecord.text(of: mixed, droppedBeyond: nil, timeZone: Self.zone) == """
        Live Captions, 2026-12-10 14:03 to 14:41

        [14:03:12] We should ship the beta on Friday.
                   我们应该在周五发布测试版。

        [14:03:20] Can everyone review the notes by Thursday?

        [14:41:02] 这个我同意。

        """)
        #expect(String(repeating: " ", count: CaptionRecord.timeWidth) == "           ")
    }

    /// Copy follows the window, the record does not: with Translated chosen, a copy holds
    /// the translation alone and the file still holds the original.
    @Test func theRecordKeepsTheOriginalWhateverTheWindowShows() {
        let copy = mixed.text(CaptionDisplayMode.translationOnly.copyContent)
        #expect(!copy.contains("We should ship the beta on Friday."))
        let text = CaptionRecord.text(of: mixed, droppedBeyond: nil, timeZone: Self.zone)
        #expect(text.contains("We should ship the beta on Friday."))
        #expect(text.contains("我们应该在周五发布测试版。"))
        #expect(!text.contains("so the next thing"))
    }

    @Test func aMeetingPastMidnightNamesBothDays() {
        let transcript = CaptionTranscript([
            Self.sentence(1, 0, 1, "Still here?", heard: Self.at(23, 50, 0)),
            Self.sentence(2, 1, 2, "Yes.", heard: Self.at(0, 20, 30, day: 11)),
        ])
        let text = CaptionRecord.text(of: transcript, droppedBeyond: nil, timeZone: Self.zone)
        #expect(text.hasPrefix("Live Captions, 2026-12-10 23:50 to 2026-12-11 00:20\n"))
        #expect(text.contains("[00:20:30] Yes."))
    }

    @Test func theFileSaysWhenTheOldestSentencesWereDropped() {
        let text = CaptionRecord.text(of: mixed, droppedBeyond: 10_000, timeZone: Self.zone)
        let lines = text.components(separatedBy: "\n")
        #expect(lines[1] == String(localized: "Orra keeps the last \(10_000) sentences."))
        #expect(lines[1].hasPrefix("Orra keeps the last 10"))
        #expect(lines[2].isEmpty)
    }

    @Test func sentencesWithoutTimesHaveNoneInFront() {
        let transcript = CaptionTranscript([Self.sentence(1, 0, 1, "Hello.", .done("你好。"))])
        #expect(CaptionRecord.text(of: transcript, droppedBeyond: nil, timeZone: Self.zone) == "Live Captions\n\nHello.\n你好。\n")
    }

    /// The times are of the time zone given, never of the Mac running the tests.
    @Test func timesFollowTheTimeZone() {
        let utc = CaptionRecord.text(of: mixed, droppedBeyond: nil, timeZone: TimeZone(identifier: "UTC")!)
        #expect(utc.hasPrefix("Live Captions, 2026-12-10 06:03 to 06:41\n"))
        #expect(utc.contains("[06:03:12] We should ship"))
    }

    // MARK: Subtitles

    /// Originals alone come out as Transcribe File writes its segments, long sentences split
    /// and short ones lengthened.
    @Test func originalsAloneAreLaidOutAsTranscribeFileLaysThemOut() {
        let long = String(repeating: "This sentence is long enough to need more than one subtitle. ", count: 3).trimmingCharacters(in: .whitespaces)
        let transcript = CaptionTranscript([
            Self.sentence(1, 0, 0.4, "Yes."),
            Self.sentence(2, 3, 12, long),
            Self.sentence(3, 12, 13.5, "这个我同意。"),
        ])
        let segments = transcript.sentences.map { FileTranscriptSegment(id: $0.id, start: $0.start, end: $0.end, text: $0.original) }
        #expect(CaptionRecord.subtitles(of: transcript) == FileTranscript.contents(of: segments, as: .subtitles))
        #expect(CaptionRecord.contents(of: transcript, droppedBeyond: 10, as: .subtitles).hasPrefix("1\n00:00:00,000 --> 00:00:01,000\nYes.\n"))
    }

    /// A translated sentence is one subtitle, its original's lines above its translation's.
    /// The numbers run on through sentences without translation, and a short one stays up
    /// for a second but never past the next start.
    @Test func eachTranslatedSentenceIsOneSubtitle() {
        let transcript = CaptionTranscript([
            Self.sentence(1, 0, 2, "We should ship the beta on Friday.", .done("我们应该在周五发布测试版。")),
            Self.sentence(2, 2, 2.3, "OK.", .done("好。")),
            Self.sentence(3, 2.8, 4, "这个我同意。", .pending),
        ])
        #expect(CaptionRecord.subtitles(of: transcript) == """
        1
        00:00:00,000 --> 00:00:02,000
        We should ship the beta on Friday.
        我们应该在周五发布测试版。

        2
        00:00:02,000 --> 00:00:02,800
        OK.
        好。

        3
        00:00:02,800 --> 00:00:04,000
        这个我同意。

        """)
    }

    @Test func aSentenceThatEndsBeforeItStartsNeverGoesBackInTime() {
        let transcript = CaptionTranscript([
            Self.sentence(1, 5, 4, "Odd.", .done("奇怪。")),
            Self.sentence(2, 8, 9, "Fine.", .done("好的。")),
        ])
        let text = CaptionRecord.subtitles(of: transcript)
        #expect(text.hasPrefix("1\n00:00:05,000 --> 00:00:06,000\nOdd.\n奇怪。\n"))
        #expect(text.contains("2\n00:00:08,000 --> 00:00:09,000\n"))
    }

    // MARK: Names, the format and the file

    @Test func theNameHasTheStartWithoutColons() {
        let start = Self.at(14, 3, 12)
        #expect(CaptionRecord.suggestedName(start: start, as: .text, timeZone: Self.zone) == "Captions 2026-12-10 14.03.txt")
        let subtitles = CaptionRecord.suggestedName(start: start, as: .subtitles, timeZone: Self.zone)
        #expect(subtitles == "Captions 2026-12-10 14.03.srt")
        #expect(!subtitles.contains(":") && !subtitles.contains("/") && !subtitles.hasPrefix("."))
    }

    @Test func theFormatChosenLastIsReadBack() throws {
        try withTestDefaults("caption-format") { defaults in
            #expect(CaptionRecord.loadFormat(from: defaults) == .text)
            CaptionRecord.saveFormat(.subtitles, to: defaults)
            #expect(CaptionRecord.loadFormat(from: defaults) == .subtitles)
            defaults.set("docx", forKey: CaptionRecord.formatKey)
            #expect(CaptionRecord.loadFormat(from: defaults) == .text)
        }
    }

    /// The save gets the sentences heard while its panel was open, and the note of dropped
    /// sentences once there is one. When captions started again meanwhile, it gets the
    /// meeting it was asked for, never the next one.
    @Test @MainActor func aSaveGetsTheMeetingItWasAskedFor() {
        let store = CaptionStore(limit: 2)
        func originals(_ meeting: CaptionStore.Meeting) -> [String] {
            meeting.transcript.sentences.map(\.original)
        }
        store.apply(CaptionSentence(id: 1, start: 0, end: 1, original: "Hello everyone.", translation: .none))
        let asked = store.meeting
        #expect(originals(asked) == ["Hello everyone."] && asked.droppedBeyond == nil)
        store.apply(CaptionSentence(id: 2, start: 1, end: 2, original: "Shall we start?", translation: .none))
        store.apply(CaptionSentence(id: 3, start: 2, end: 3, original: "Yes.", translation: .none))
        let saved = store.meeting(since: asked)
        #expect(originals(saved) == ["Shall we start?", "Yes."])
        #expect(saved.droppedBeyond == 2)

        store.startOver()
        store.apply(CaptionSentence(id: 1, start: 0, end: 1, original: "Next meeting.", translation: .none))
        #expect(originals(store.meeting(since: asked)) == ["Hello everyone."])
        #expect(originals(store.meeting(since: saved)) == ["Shall we start?", "Yes."])
        #expect(store.meeting(since: saved).droppedBeyond == 2)
        #expect(originals(store.meeting(since: store.meeting)) == ["Next meeting."])
    }

    /// A file written shows as the check mark of the Copy button, as a copy does.
    @Test @MainActor func aSaveCountsForTheCheckMark() {
        let captions = MeetingCaptions(
            systemAudio: SystemAudioSource(start: { _ in }, stop: {}, somethingPlays: { false }),
            engines: CaptionEngines(isSpeechReady: { true }, transcribe: { _, _ in "" }, canTranslate: { false }, target: { .chinese }, translate: { text, _ in text }, language: { .chinese })
        )
        #expect(captions.savedFiles == 0)
        captions.noteSaved()
        captions.noteSaved()
        #expect(captions.savedFiles == 2)
    }

    @Test func theFileIsWrittenAndAFolderThatIsNotThereFails() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CaptionRecordTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Captions.txt")
        try CaptionRecord.write(mixed, droppedBeyond: nil, as: .text, to: url)
        #expect(try String(contentsOf: url, encoding: .utf8) == CaptionRecord.contents(of: mixed, droppedBeyond: nil, as: .text))
        let missing = folder.appendingPathComponent("not there", isDirectory: true).appendingPathComponent("Captions.srt")
        #expect(throws: (any Error).self) {
            try CaptionRecord.write(mixed, droppedBeyond: nil, as: .subtitles, to: missing)
        }
    }

    /// The panel offers the name with the format's extension and type, asks for the
    /// others' consent, and changes both when another format is chosen. The panel is a
    /// stand in, since a real one needs the save panel service of macOS, which a busy CI
    /// runner did not answer in time: that panel kept nothing set on it, and the test
    /// failed after about 100 s.
    @Test @MainActor func theSavePanelOffersTheFormatAndAsksForConsent() {
        let panel = StandInSavePanel()
        let save = CaptionSavePanel(panel: panel, format: .subtitles, start: Self.at(14, 3, 12), timeZone: Self.zone)
        #expect(panel.nameFieldStringValue == "Captions 2026-12-10 14.03.srt")
        #expect(panel.allowedContentTypes.map(\.preferredFilenameExtension) == ["srt"])
        #expect(!panel.isExtensionHidden)
        #expect(panel.canCreateDirectories)
        // The caption window floats, and the panel shows above it.
        #expect(panel.level > NSWindow.Level.floating)
        #expect(panel.message == "The file keeps what was said, including other people's words. Ask them before you keep a record.")
        #expect(save.formatTitles == ["Plain Text (.txt)", "Subtitles (.srt)"])
        #expect(panel.accessoryView != nil)
        save.choose(.text)
        #expect(save.format == .text)
        #expect(panel.nameFieldStringValue == "Captions 2026-12-10 14.03.txt")
        #expect(panel.allowedContentTypes == [.plainText])
        // A name the user typed without an extension keeps its own dots.
        panel.nameFieldStringValue = "Team call 2.5"
        save.choose(.subtitles)
        #expect(panel.nameFieldStringValue == "Team call 2.5.srt")
        // An empty name gets the one offered, never a hidden file such as ".txt".
        panel.nameFieldStringValue = ""
        save.choose(.text)
        #expect(panel.nameFieldStringValue == "Captions 2026-12-10 14.03.txt")
    }
}

/// A save panel that only keeps what is set on it. Each value starts out different from
/// the one CaptionSavePanel sets, so a value it forgets to set fails the test. The name
/// starts as Untitled, as in NSSavePanel: an empty name would get the name offered from
/// choose(_:), and the test would miss a panel that init never names.
private final class StandInSavePanel: CaptionSavePanelFields {
    var nameFieldStringValue = "Untitled"
    var allowedContentTypes: [UTType] = []
    var canCreateDirectories = false
    var isExtensionHidden = true
    var level = NSWindow.Level.normal
    var message: String!
    var accessoryView: NSView?
}

/// The text size, the style and the times of the caption window, Fill Screen, and the time
/// each sentence came in.
struct CaptionLookTests {
    @Test func theLookStartsStandardWithoutTimesAndIsReadBack() throws {
        try withTestDefaults("caption-look") { defaults in
            #expect(CaptionLook.load(from: defaults) == CaptionLook(textSize: .standard, style: .standard, showsTimes: false))
            CaptionLook(textSize: .largest, style: .highContrast, showsTimes: true).save(to: defaults)
            #expect(CaptionLook.load(from: defaults) == CaptionLook(textSize: .largest, style: .highContrast, showsTimes: true))
            defaults.set("huge", forKey: CaptionTextSize.defaultsKey)
            defaults.set("sepia", forKey: CaptionStyle.defaultsKey)
            #expect(CaptionTextSize.load(from: defaults) == .standard)
            #expect(CaptionStyle.load(from: defaults) == .standard)
            #expect(CaptionTextSize.defaultsKey == "captionTextSize")
            #expect(CaptionStyle.defaultsKey == "captionStyle")
            #expect(CaptionLook.showsTimesKey == "captionShowsTimes")
        }
    }

    /// Standard keeps the fonts the window always had. The larger sizes grow the lines and
    /// the notes in step, the secondary lines about three quarters of the main ones.
    @Test @MainActor func eachSizeHasItsFonts() {
        #expect(CaptionTextSize.standard.mainFont == .title3)
        #expect(CaptionTextSize.standard.secondaryFont == .callout)
        #expect(CaptionTextSize.standard.noteFont == .callout)
        #expect(CaptionTextSize.large.mainPoints == 24)
        #expect(CaptionTextSize.large.secondaryPoints == 18)
        #expect(CaptionTextSize.large.notePoints == 16)
        #expect(CaptionTextSize.largest.mainPoints == 36)
        #expect(CaptionTextSize.largest.secondaryPoints == 27)
        #expect(CaptionTextSize.largest.notePoints == 20)
        #expect(CaptionTextSize.largest.mainFont == .system(size: 36))
        #expect(CaptionTextSize.allCases.map(\.lineSpacing) == [0, 0, 4])
    }

    @Test @MainActor func theWindowAndSettingsChangeTheSameLookAndSaveIt() {
        var saved: [CaptionLook] = []
        let captions = MeetingCaptions(
            systemAudio: SystemAudioSource(start: { _ in }, stop: {}, somethingPlays: { false }),
            engines: CaptionEngines(isSpeechReady: { true }, transcribe: { _, _ in "" }, canTranslate: { false }, target: { .chinese }, translate: { text, _ in text }, language: { .chinese }),
            saveLook: { saved.append($0) }
        )
        #expect(captions.look == CaptionLook())
        captions.setTextSize(.large)
        captions.setTextSize(.large)
        captions.setStyle(.highContrast)
        captions.setShowsTimes(true)
        #expect(captions.look == CaptionLook(textSize: .large, style: .highContrast, showsTimes: true))
        #expect(saved.count == 3)
        #expect(saved.last == captions.look)
    }

    /// A new sentence gets the time it came in, and its later lines, the final text and
    /// the translation, keep it. The previous meeting keeps its times.
    @Test @MainActor func eachSentenceKeepsTheTimeItCameIn() {
        var clock = Date(timeIntervalSince1970: 1_000)
        let store = CaptionStore(now: { clock })
        store.apply(CaptionSentence(id: 1, start: 0, end: 1, original: "so the", translation: .none, isInterim: true))
        clock = Date(timeIntervalSince1970: 1_002)
        store.apply(CaptionSentence(id: 1, start: 0, end: 2, original: "So the plan is fine.", translation: .pending))
        store.apply(CaptionSentence(id: 2, start: 2, end: 3, original: "Good.", translation: .none))
        clock = Date(timeIntervalSince1970: 1_005)
        store.apply(CaptionSentence(id: 1, start: 0, end: 2, original: "So the plan is fine.", translation: .done("所以计划没问题。")))
        #expect(store.sentences.map(\.heardAt) == [Date(timeIntervalSince1970: 1_000), Date(timeIntervalSince1970: 1_002)])
        store.startOver()
        #expect(store.previous.sentences.map(\.heardAt) == [Date(timeIntervalSince1970: 1_000), Date(timeIntervalSince1970: 1_002)])
        store.apply(CaptionSentence(id: 1, start: 0, end: 1, original: "Next meeting.", translation: .none))
        #expect(store.sentences.map(\.heardAt) == [Date(timeIntervalSince1970: 1_005)])
    }

    /// Fill Screen covers the visible frame without keeping it under the frame name, and
    /// going back restores the frame and the name. The panel is never shown, and its frame
    /// name is the test's own, removed afterwards.
    @Test @MainActor func fillScreenGoesBackToTheFrameAndTheNameItHad() {
        let name = "OrraTests.CaptionFill.\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: "NSWindow Frame \(name)") }
        let panel = NSPanel(contentRect: NSRect(x: 100, y: 120, width: 520, height: 260), styleMask: [.titled, .resizable, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.setFrameAutosaveName(name)
        let before = panel.frame
        let fill = CaptionFill(frameName: name)
        fill.end(panel)
        #expect(!fill.isOn && panel.frame == before)
        let visible = NSRect(x: 0, y: 40, width: 1512, height: 900)
        fill.fill(panel, into: visible)
        #expect(fill.isOn)
        #expect(panel.frame == visible)
        #expect(panel.frameAutosaveName.isEmpty)
        // A second fill keeps the frame to go back to.
        fill.fill(panel, into: NSRect(x: 0, y: 0, width: 800, height: 600))
        fill.end(panel)
        #expect(!fill.isOn)
        #expect(panel.frame == before)
        #expect(panel.frameAutosaveName == name)
    }

    /// Going back keeps the frame from before while a screen shows it, and otherwise puts
    /// that size in the middle of the screen the window is on, never larger than it.
    @Test func fillScreenGoesBackOnScreenAfterADisplayIsGone() {
        let laptop = NSRect(x: 0, y: 40, width: 1512, height: 900)
        let before = NSRect(x: 2000, y: 300, width: 520, height: 260)
        let external = NSRect(x: 1512, y: 0, width: 2560, height: 1400)
        #expect(CaptionFill.frameToRestore(before, visibleFrames: [laptop, external], current: external) == before)
        #expect(CaptionFill.frameToRestore(before, visibleFrames: [laptop], current: laptop) == NSRect(x: 496, y: 360, width: 520, height: 260))
        let wide = NSRect(x: 2000, y: 300, width: 2000, height: 1200)
        #expect(CaptionFill.frameToRestore(wide, visibleFrames: [laptop], current: laptop) == laptop)
        #expect(CaptionFill.frameToRestore(before, visibleFrames: [], current: nil) == before)
    }

    @Test func fillScreenWidensTheSides() {
        #expect(CaptionFill.extraMargin(width: 1500, filling: true) == 75)
        #expect(CaptionFill.extraMargin(width: 1500, filling: false) == 0)
    }
}
