import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Orra

struct ProblemReportTests {
    private static let facts = ProblemReport.Facts(
        version: "0.1.1",
        build: "7",
        macOS: "macOS 26.0 (25A354)",
        model: "Mac15,6",
        chip: "Apple M3 Pro",
        memoryBytes: 36_000_000_000,
        preferredLanguages: ["zh-Hans-CN", "en-US"],
        interfaceLanguage: "zh-Hans",
        speechModel: "aufklarer/Qwen3-ASR-1.7B-MLX-8bit",
        speechModelBytes: 2_470_000_000,
        speechModelState: "installed, loaded",
        microphoneAccess: "granted",
        accessibilityTrusted: true,
        talkKeyActive: true,
        talkKey: "fn",
        microphone: "System default (MacBook Pro Microphone)",
        dictationLanguage: "Chinese",
        translateInto: "Automatic",
        captionsShow: "originalAndTranslation",
        captionsListenTo: "microphone",
        translateCaptionsInto: "Chinese (default)",
        settings: [.init(name: "Sounds", on: true), .init(name: "Show in Dock", on: false), .init(name: "Clean up with a local model", on: true)],
        cleanupModelState: "installed, loaded",
        vocabularyCount: 12,
        learnedPairCount: 3
    )

    @Test func redactsTheHomeFolderAndTheNames() {
        let text = """
        Could not open /Users/jane/Library/Application Support/io.github.db-ol.Orra/Models
        Jane Doe’s AirPods on JANE-MBP, user jane, Janet stays
        """
        let redacted = ProblemReport.redact(text, home: "/Users/jane", userNames: ["jane", "Jane Doe", "Jane", "Doe"], computerName: "JANE-MBP")
        #expect(redacted == """
        Could not open ~/Library/Application Support/io.github.db-ol.Orra/Models
        <user>’s AirPods on <computer>, user <user>, Janet stays
        """)
    }

    @Test func redactsNamesNextToChineseCharacters() {
        let text = "Microphone: Jane Doe的AirPods Pro, 田傲然的AirPods, 张伟的 iPhone 麦克风, Janet的AirPods"
        let redacted = ProblemReport.redact(text, home: "/Users/jane", userNames: ["jane", "Jane Doe", "田傲然", "张伟"], computerName: nil)
        #expect(redacted == "Microphone: <user>的AirPods Pro, <user>的AirPods, <user>的 iPhone 麦克风, Janet的AirPods")
    }

    /// Every letter of the Hangul script, jamo too, counts as a word boundary and makes a
    /// name of two letters long enough, as \p{Hangul} has them.
    @Test func redactsNamesNextToHangulAndJamo() {
        let text = "Microphone: 민준의 AirPods, Jane\u{314B}\u{314B}, \u{314B}\u{314B}Jane, \u{FFBE}Jane\u{FFBE}, \u{3141}\u{3148}의 iPhone, Janet의 AirPods"
        let redacted = ProblemReport.redact(text, home: "/Users/jane", userNames: ["Jane", "민준", "\u{3141}\u{3148}"], computerName: nil)
        #expect(redacted == "Microphone: <user>의 AirPods, <user>\u{314B}\u{314B}, \u{314B}\u{314B}<user>, \u{FFBE}<user>\u{FFBE}, <user>의 iPhone, Janet의 AirPods")
    }

    @Test func redactsNamePartsInTheMicrophoneOnly() {
        var facts = Self.facts
        facts.microphone = "Mark的AirPods Pro, Mark’s iPhone"
        let redacted = ProblemReport.redactDeviceNames(facts, nameParts: ["Mark", "Lee"])
        #expect(redacted.microphone == "<user>的AirPods Pro, <user>’s iPhone")
        // The rest of the report keeps ordinary words that are also a name part.
        let report = ProblemReport.redact("Will mark the Mac", home: "/Users/mark", userNames: ["mark", "Mark Will"], computerName: nil)
        #expect(report == "Will <user> the Mac")
    }

    @Test func leavesShortNamesAndOtherPathsAlone() {
        let text = "/Users/joe/file and /Users/jo, /Users/jo/x, jo"
        let redacted = ProblemReport.redact(text, home: "/Users/jo/", userNames: ["jo"], computerName: nil)
        // A short name matches too much, and the home folder of another user stays.
        #expect(redacted == "/Users/joe/file and ~, ~/x, jo")
    }

    @Test func reportHoldsTheFactsAndCountsOnly() {
        let created = Date(timeIntervalSince1970: 1_791_000_000)
        let report = ProblemReport.format(
            Self.facts,
            log: ["line one", "line two"],
            logSource: "log store",
            crashReports: [.init(name: "Orra-2026-10-09-120000.ips", contents: "{\"crash\":1}")],
            created: created
        )
        #expect(report.contains("Version: 0.1.1 (7)"))
        #expect(report.contains("macOS: macOS 26.0 (25A354)"))
        #expect(report.contains("Model: Mac15,6"))
        #expect(report.contains("Chip: Apple M3 Pro"))
        #expect(report.contains("Memory: 36.0 GB"))
        #expect(report.contains("Preferred languages: zh-Hans-CN, en-US"))
        #expect(report.contains("Folder size: 2.5 GB"))
        #expect(report.contains("Accessibility: granted"))
        #expect(report.contains("Talk key: fn"))
        #expect(report.contains("Dictation language: Chinese\nTranslate into: Automatic\nLive Captions show: originalAndTranslation\nLive Captions listen to: microphone\nTranslate captions into: Chinese (default)"))
        #expect(report.contains("Clean up with a local model: on"))
        #expect(report.contains("Cleanup model: installed, loaded"))
        #expect(report.contains("Sounds: on"))
        #expect(report.contains("Show in Dock: off"))
        #expect(report.contains("Vocabulary: 12 words"))
        #expect(report.contains("Learned word pairs: 3"))
        #expect(report.contains("## Log, last hour (log store)\nline one\nline two"))
        #expect(report.contains("### Orra-2026-10-09-120000.ips\n{\"crash\":1}"))
    }

    /// While the test value of MacMemory is in effect, the memory line names the Mac's
    /// memory and the memory Orra acts on.
    @Test func reportNamesTheMemoryTestValue() {
        var facts = Self.facts
        facts.memoryOverrideBytes = 8_000_000_000
        let report = ProblemReport.format(facts, log: [], logSource: "log store", crashReports: [], created: Date(timeIntervalSince1970: 1_791_000_000))
        #expect(report.contains("Memory: 36.0 GB (test override: Orra acts as on 8.0 GB)\n"))
    }

    /// The language settings with their values: Translate into and the caption target as
    /// saved, what each acts as for the dictation language when that differs, and whether
    /// the caption target was picked or is the default.
    @Test func reportNamesTheLanguageSettings() {
        #expect(ProblemReport.describe(.automatic, for: .chinese) == "Automatic")
        #expect(ProblemReport.describe(.english, for: .japanese) == "English")
        #expect(ProblemReport.describe(.japanese, for: .japanese) == "Japanese")
        #expect(ProblemReport.describe(.japanese, for: .chinese) == "Japanese, acts as Automatic")
        #expect(ProblemReport.describe(captionTarget: .chinese, picked: true, for: .chinese) == "Chinese")
        #expect(ProblemReport.describe(captionTarget: .english, picked: false, for: .spanish) == "English (default)")
        #expect(ProblemReport.describe(captionTarget: .japanese, picked: true, for: .chinese) == "Japanese, acts as Chinese")
        #expect(ProblemReport.describe(captionTarget: .spanish, picked: false, for: .japanese) == "Spanish (default), acts as Japanese")
    }

    /// One line for Projects, on or off, with counts only. A build that hides Projects has
    /// no line.
    @Test func theProjectsLineSaysOnOrOffWithCountsOnly() {
        var facts = Self.facts
        func report() -> String {
            ProblemReport.format(facts, log: [], logSource: "log store", crashReports: [], created: Date())
        }
        #expect(!report().contains("Projects"))
        facts.projects = ProblemReport.ProjectsFacts(isOn: false)
        #expect(report().contains("Learned word pairs: 3\nProjects: off\n"))
        facts.projects = ProblemReport.ProjectsFacts(isOn: true)
        #expect(report().contains("Projects: on, counts not read\n"))
        facts.projects?.counts = ProblemReport.ProjectsCounts(projects: 5, emails: 105, files: 47)
        #expect(report().contains("Projects: on, 5 projects, 105 emails, 47 files\n"))
    }

    @Test func reportKeepsTheNewestLogLines() {
        let log = (1...(ProblemReport.maximumLogLines + 5)).map { "line \($0)" }
        let report = ProblemReport.format(Self.facts, log: log, logSource: "log show", crashReports: [], created: Date())
        #expect(report.contains("5 older lines left out."))
        #expect(!report.contains("line 5\n"))
        #expect(report.contains("line 6\n"))
        #expect(report.contains("None."))
    }

    @Test func picksRecentOrraCrashReports() {
        let now = Date(timeIntervalSince1970: 1_791_000_000)
        let day: TimeInterval = 24 * 60 * 60
        let files: [(name: String, modified: Date)] = [
            ("Orra-a.ips", now.addingTimeInterval(-1 * day)),
            ("Orra-b.ips", now.addingTimeInterval(-2 * day)),
            ("Orra-c.ips", now.addingTimeInterval(-3 * day)),
            ("Orra-d.ips", now.addingTimeInterval(-0.5 * day)),
            ("Orra-old.ips", now.addingTimeInterval(-8 * day)),
            ("Safari-x.ips", now),
            ("Orra-e.diag", now),
        ]
        #expect(ProblemReport.crashReportNames(files, now: now) == ["Orra-d.ips", "Orra-a.ips", "Orra-b.ips"])
    }

    @Test func fileNameCarriesTheDate() {
        let date = Date(timeIntervalSince1970: 1_791_000_000)
        #expect(ProblemReport.fileName(for: date, timeZone: TimeZone(identifier: "UTC")!) == "Orra-Report-2026-10-03-040000.txt")
    }

    private static func value(_ name: String, in url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }

    private static func issue(title: String = "", _ text: String) -> ProblemReport.Issue {
        ProblemReport.issue(title: title, whatHappened: text, version: "0.1.1 (7)", macOS: "macOS 26.0 (25A354)", mac: "Mac15,6 Apple M3 Pro")
    }

    @Test func issueURLFillsTheFormFields() {
        let issue = ProblemReport.issue(title: "Hotkey & paste", whatHappened: "Held fn+Space.\nNothing pasted.", version: "0.1.1 (7)", macOS: "macOS 26.0 (25A354)", mac: "Mac15,6 Apple M3+Pro&x")
        #expect(!issue.wasCut)
        #expect(issue.url.absoluteString == "https://github.com/db-ol/Orra/issues/new?template=bug_report.yml&title=Hotkey%20%26%20paste&what-happened=Held%20fn%2BSpace.%0ANothing%20pasted.&version=0.1.1%20%287%29&macos=macOS%2026.0%20%2825A354%29&mac=Mac15%2C6%20Apple%20M3%2BPro%26x")
        #expect(Self.value("mac", in: issue.url) == "Mac15,6 Apple M3+Pro&x")
        #expect(Self.value("what-happened", in: issue.url) == "Held fn+Space.\nNothing pasted.")
    }

    @Test func titleComesFromTheFirstLineWhenEmpty() {
        let issue = Self.issue("  按住 fn 键没有反应 🙁\n第二行")
        #expect(Self.value("title", in: issue.url) == "按住 fn 键没有反应 🙁")
        // Text pasted with Windows line breaks, where \r\n is one Character.
        let crlf = Self.issue("First line\r\nSecond line")
        #expect(Self.value("title", in: crlf.url) == "First line")
        #expect(Self.value("what-happened", in: issue.url) == "按住 fn 键没有反应 🙁\n第二行")
        let long = Self.issue(title: String(repeating: "word ", count: 100), "Text")
        let title = Self.value("title", in: long.url) ?? ""
        #expect(title.count == ProblemReport.maximumTitleLength)
        #expect(title.hasSuffix("word…"))
        let emoji = Self.issue(title: String(repeating: "👨‍👩‍👧", count: 100), "Text")
        let emojiTitle = Self.value("title", in: emoji.url) ?? ""
        #expect(ProblemReport.encode(emojiTitle).count <= ProblemReport.maximumEncodedTitleLength)
        #expect(emojiTitle.hasSuffix("👨‍👩‍👧…"))
        #expect(emojiTitle.count > 10)
    }

    @Test func emptyTextLeavesTheFieldsOut() {
        let issue = Self.issue("  \n ")
        #expect(issue.url.absoluteString == "https://github.com/db-ol/Orra/issues/new?template=bug_report.yml&version=0.1.1%20%287%29&macos=macOS%2026.0%20%2825A354%29&mac=Mac15%2C6%20Apple%20M3%20Pro")
    }

    /// Whether `url` fits both the link limit and the sign in link limit.
    private static func fits(_ url: String) -> Bool {
        url.count <= ProblemReport.maximumIssueURLLength
            && ProblemReport.signInPage.count + ProblemReport.encode(url).count <= ProblemReport.maximumSignInLinkLength
    }

    @Test(arguments: [
        String(repeating: "The talk key did nothing. ", count: 400),
        String(repeating: "按住说话键以后没有任何反应，", count: 400),
        String(repeating: "👨‍👩‍👧🎙️", count: 400),
        String(repeating: "a中😀", count: 900),
        // Short enough for the link, too long for the sign in link.
        String(repeating: "中", count: 600),
        String(repeating: "👋", count: 420),
    ])
    func longTextIsCutToFitTheLink(_ text: String) throws {
        let issue = Self.issue(text)
        #expect(issue.wasCut)
        #expect(issue.url.absoluteString.count <= ProblemReport.maximumIssueURLLength)
        #expect(ProblemReport.signInLink(for: issue.url).count <= ProblemReport.maximumSignInLinkLength)
        let field = try #require(Self.value("what-happened", in: issue.url))
        #expect(field.hasSuffix(ProblemReport.cutMarker))
        let start = String(field.dropLast(ProblemReport.cutMarker.count))
        #expect(start.count > 50)
        #expect(text.hasPrefix(start))
        // Whole characters only: the start ends where a character of the text ends.
        #expect(Array(text).starts(with: Array(start)))
        // One more character would not fit.
        let next = Array(text)[start.count]
        let longer = issue.url.absoluteString.replacing(
            "what-happened=" + ProblemReport.encode(field),
            with: "what-happened=" + ProblemReport.encode(start + String(next) + ProblemReport.cutMarker)
        )
        #expect(!Self.fits(longer) || next.isWhitespace)
    }

    @Test func signInLinkIsTheOneGitHubSendsTo() throws {
        // On 2026-10-10 GitHub answered this link with a 302 to exactly this sign in link.
        let issue = try #require(URL(string: "https://github.com/db-ol/Orra/issues/new?template=bug_report.yml&title=T&what-happened=%E4%B8%AD"))
        #expect(ProblemReport.signInLink(for: issue) == "https://github.com/login?return_to=https%3A%2F%2Fgithub.com%2Fdb-ol%2FOrra%2Fissues%2Fnew%3Ftemplate%3Dbug_report.yml%26title%3DT%26what-happened%3D%25E4%25B8%25AD")
    }

    @Test func percentEncodingMakesChineseAndEmojiLonger() {
        #expect(ProblemReport.encode("a").count == 1)
        #expect(ProblemReport.encode("中").count == 9)
        #expect(ProblemReport.encode("😀").count == 12)
        #expect(ProblemReport.encode("👨‍👩‍👧").count == 54)
        // 1,000 Chinese characters are short as text but too long for the link.
        let issue = Self.issue(String(repeating: "中", count: 1000))
        #expect(issue.wasCut)
        // 600 fit the link, but not the sign in link, where every % becomes %25.
        let signIn = Self.issue(title: "T", String(repeating: "中", count: 600))
        #expect(signIn.url.absoluteString.count < ProblemReport.maximumIssueURLLength)
        #expect(signIn.wasCut)
        let short = Self.issue(title: "T", String(repeating: "中", count: 400))
        #expect(!short.wasCut)
        #expect(ProblemReport.signInLink(for: short.url).count <= ProblemReport.maximumSignInLinkLength)
    }

    @Test func textThatFitsExactlyIsNotCut() {
        let empty = Self.issue(title: "T", "x").url.absoluteString.count - 1
        let room = ProblemReport.maximumIssueURLLength - empty
        let fits = Self.issue(title: "T", String(repeating: "x", count: room))
        #expect(!fits.wasCut)
        #expect(fits.url.absoluteString.count == ProblemReport.maximumIssueURLLength)
        #expect(Self.issue(title: "T", String(repeating: "x", count: room + 1)).wasCut)
    }

    @Test func textThatFitsTheSignInLinkExactlyIsNotCut() {
        let empty = ProblemReport.signInLink(for: Self.issue(title: "T", "x").url).count - 1
        // In the sign in link, 中 is 9 characters once encoded and 6 more for its three %.
        let room = (ProblemReport.maximumSignInLinkLength - empty) / 15
        let fits = Self.issue(title: "T", String(repeating: "中", count: room))
        #expect(!fits.wasCut)
        #expect(ProblemReport.signInLink(for: fits.url).count > ProblemReport.maximumSignInLinkLength - 15)
        #expect(Self.issue(title: "T", String(repeating: "中", count: room + 1)).wasCut)
    }

    @Test func cutKeepsNothingWhenEvenTheMarkerDoesNotFit() {
        // The marker alone is longer than 300 characters once encoded.
        let issue = ProblemReport.issue(title: "T", whatHappened: String(repeating: "x", count: 200), version: "1", macOS: "26", mac: "Mac", maximumLength: 300)
        #expect(issue.wasCut)
        #expect(Self.value("what-happened", in: issue.url) == "")
    }

    @Test func issueFormHasTheFieldsTheURLFills() throws {
        let url = SourceTree.root.appendingPathComponent(".github/ISSUE_TEMPLATE/bug_report.yml")
        let form = try String(contentsOf: url, encoding: .utf8)
        for id in ["what-happened", "version", "macos", "mac"] {
            #expect(form.contains("    id: \(id)\n"), "\(id)")
        }
    }

    /// The form asks where the problem happened, with Projects (Preview), and asks reports
    /// about Projects to leave out mail, as Report a Problem does in a build that shows
    /// Projects. The field stays optional, since the link Orra builds does not fill it.
    @Test func issueFormAsksForProjectsReportsWithoutMail() throws {
        let url = SourceTree.root.appendingPathComponent(".github/ISSUE_TEMPLATE/bug_report.yml")
        let form = try String(contentsOf: url, encoding: .utf8)
        #expect(form.contains("    id: area\n"))
        #expect(form.contains("Projects (Preview)"))
        #expect(form.contains("leave out mail text, names, email addresses and screenshots of mail"))
    }

    /// Renders Report a Problem with the line about Projects into a PNG file, for a look at
    /// the layout without running the app. Off unless ORRA_SETTINGS_SNAPSHOTS names a
    /// folder, as for SettingsPageTests.renderEveryTab(). CI never sets it. The report is
    /// never written, so the view shows it as being made.
    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ORRA_SETTINGS_SNAPSHOTS"] != nil))
    func renderTheReportWindow() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ORRA_SETTINGS_SNAPSHOTS"] ?? NSTemporaryDirectory(), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let language = Bundle.main.preferredLocalizations.first ?? "en"
        let models = FileManager.default.temporaryDirectory.appendingPathComponent("ProblemReportTests-\(UUID().uuidString)", isDirectory: true)
        let view = ReportView(reporter: ProblemReporter(facts: { Self.facts }, modelFolder: models), showsProjects: true)
        let size = NSSize(width: 580, height: 620)
        let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        // A window that is never ordered front, so the view appears without showing.
        let offscreen = NSWindow(contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false)
        offscreen.isReleasedWhenClosed = false
        offscreen.contentView = hosting
        for _ in 0..<20 {
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        let image = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: image)
        let png = try #require(image.representation(using: .png, properties: [:]))
        try png.write(to: folder.appendingPathComponent("\(language)-report-window.png"))
        offscreen.close()
    }
}
