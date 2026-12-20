import AppKit
import Observation
import os
import SwiftUI
import UniformTypeIdentifiers

/// The state of Import Words, the sheet of Settings, Vocabulary: the text the user pasted
/// or the text of the file the user picked, the words found in it and the ones ticked.
/// All of it lives here, in memory, and goes with the sheet. Only the ticked words leave
/// it, when the user clicks Add. Nothing is read before the user pastes or picks a file,
/// and the text, the words and the file name are never logged or saved.
@Observable
final class VocabularyImportModel: Identifiable {
    enum Step: Equatable {
        /// The text box and Choose a Text File….
        case input
        /// The words are looked for.
        case finding
        /// The checklist.
        case choosing
    }

    /// The text the words are looked for in, which the text box shows and edits.
    var text = ""
    private(set) var step = Step.input
    /// Why the file gave no text, until another file is picked.
    private(set) var readProblem: VocabularyImport.ReadProblem?
    /// The start of the file picked last, when the file held more than
    /// `VocabularyImport.maximumCharacters` characters and the text box got only that.
    private var startOfLongFile: String?
    /// What Find Words found, nil before it and when the text holds no word.
    private(set) var found: VocabularyImport.Found?
    /// The ids of the ticked words.
    private(set) var ticked: Set<String> = []

    @ObservationIgnored private let vocabulary: () -> [VocabularyWord]
    @ObservationIgnored private let common: @Sendable () -> CommonWords
    /// The search under way, which Cancel stops.
    @ObservationIgnored private var finding: Task<Void, Never>?
    /// The read of the file picked last. Only it may set the text.
    @ObservationIgnored private var reading: Task<Void, Never>?

    /// - Parameters:
    ///   - vocabulary: The words of the vocabulary now.
    ///   - common: The common words ScreenNames tells rare terms by, read off the main
    ///     actor. Tests pass their own.
    init(vocabulary: @escaping () -> [VocabularyWord], common: @escaping @Sendable () -> CommonWords = { .installed }) {
        self.vocabulary = vocabulary
        self.common = common
    }

    /// True while the text box holds the start of a file that was longer than Orra reads,
    /// and not once the user changed that text.
    var fileWasCut: Bool {
        startOfLongFile != nil && startOfLongFile == text
    }

    /// Whether the text box holds anything to look in.
    var canFind: Bool {
        text.contains { !$0.isWhitespace }
    }

    /// Reads the file the user picked and puts its text in the text box, so the user sees
    /// what Orra read and can trim it. A file that cannot be read leaves the text as it
    /// was and says why. Returns the read, which tests wait for.
    @discardableResult
    func choose(_ url: URL) -> Task<Void, Never> {
        reading?.cancel()
        let task = Task { [weak self] in
            let result = await VocabularyImport.readInBackground(url)
            guard let self, !Task.isCancelled else { return }
            switch result {
            case .success(let read):
                // Cut where a pasted text is cut, so the box ends with no half of a word.
                let shown = VocabularyImport.start(of: read)
                text = shown
                startOfLongFile = shown.count < read.count ? shown : nil
                readProblem = nil
            case .failure(let problem):
                readProblem = problem
                startOfLongFile = nil
                Logger.vocabulary.notice("Import could not read the file: \(String(describing: problem), privacy: .public)")
            }
        }
        reading = task
        return task
    }

    /// Looks for the words of the text, read as `mode` or as the text looks, then shows
    /// the checklist with the words of a list ticked and the words of a document not, so
    /// nothing of a document is added that the user did not tick. Returns the search, which
    /// tests wait for.
    @discardableResult
    func findWords(as mode: VocabularyImport.Mode? = nil) -> Task<Void, Never>? {
        guard canFind else { return nil }
        finding?.cancel()
        step = .finding
        let (text, words, common) = (text, vocabulary(), common)
        let task = Task { [weak self] in
            let started = ContinuousClock.now
            let found = await VocabularyImport.findInBackground(in: text, as: mode, vocabulary: words, common: common)
            guard let self, !Task.isCancelled else { return }
            self.found = found
            ticked = found?.mode == .list ? Set(found?.candidates.map(\.id) ?? []) : []
            step = .choosing
            // Counts, the mode and the time. Never the text or a word.
            Logger.vocabulary.notice("Import read \(text.count, privacy: .public) characters as \(found.map { String(describing: $0.mode) } ?? "nothing", privacy: .public): \(found?.candidates.count ?? 0, privacy: .public) new, \(found?.known.count ?? 0, privacy: .public) known, in \(started.duration(to: .now), privacy: .public)")
        }
        finding = task
        return task
    }

    /// Stops the search and goes back to the text.
    func cancelFinding() {
        finding?.cancel()
        finding = nil
        step = .input
    }

    /// Back to the text box, with the text still in it.
    func back() {
        found = nil
        ticked = []
        step = .input
    }

    func isTicked(_ candidate: VocabularyImport.Candidate) -> Bool {
        ticked.contains(candidate.id)
    }

    func setTicked(_ candidate: VocabularyImport.Candidate, _ on: Bool) {
        if on {
            ticked.insert(candidate.id)
        } else {
            ticked.remove(candidate.id)
        }
    }

    /// Ticks every word of the group that can be added, or none of them.
    func select(_ all: Bool, in group: VocabularyImport.Group) {
        let ids = candidates(in: group).map(\.id)
        if all {
            ticked.formUnion(ids)
        } else {
            ticked.subtract(ids)
        }
    }

    func candidates(in group: VocabularyImport.Group) -> [VocabularyImport.Candidate] {
        found?.candidates.filter { $0.group == group } ?? []
    }

    /// The ticked words in the order of the checklist, which Add adds.
    var chosen: [String] {
        found?.candidates.filter { ticked.contains($0.id) }.map(\.text) ?? []
    }

    /// How many more words the vocabulary takes.
    var room: Int {
        max(0, Vocabulary.maximumCount - vocabulary().count)
    }

    /// True when the vocabulary would hold more words after the import than the speech
    /// model gets, so some of the older words stop reaching it.
    var passesModelLimit: Bool {
        !ticked.isEmpty && vocabulary().count + ticked.count > Vocabulary.modelLimit
    }

    var canAdd: Bool {
        !ticked.isEmpty && ticked.count <= room
    }
}

/// The lines of Import Words that are built in code, apart from the view so tests can
/// check them.
enum VocabularyImportText {
    /// The line above the table of Settings, Vocabulary after an import.
    static func added(_ count: Int) -> String {
        count == 1 ? String(localized: "Added 1 word.") : String(localized: "Added \(count) words.")
    }

    /// The name of the Add button, with the number of ticked words.
    static func addButton(_ count: Int) -> String {
        switch count {
        case 0: String(localized: "Add Words")
        case 1: String(localized: "Add 1 Word")
        default: String(localized: "Add \(count) Words")
        }
    }

    static func selected(_ count: Int, of total: Int) -> String {
        String(localized: "\(count) of \(total) selected")
    }

    static func tooLong(_ count: Int) -> String {
        count == 1
            ? String(localized: "1 item was too long to be a word and was left out.")
            : String(localized: "\(count) items were too long to be a word and were left out.")
    }

    /// Shown while more words are ticked than the vocabulary takes.
    static func room(_ count: Int) -> String {
        switch count {
        case 0: String(localized: "Your vocabulary is full. Remove words before you add more.")
        case 1: String(localized: "Only 1 more word fits in your vocabulary. Choose fewer.")
        default: String(localized: "Only \(count) more words fit in your vocabulary. Choose fewer.")
        }
    }

    static func readProblem(_ problem: VocabularyImport.ReadProblem) -> String {
        switch problem {
        case .tooLarge: String(localized: "This file is too large. Choose a text file under 1 MB, or paste the part with the names.")
        case .notOnThisMac: String(localized: "This file is not on this Mac yet. Download it in Finder, then choose it again.")
        case .unreadable: String(localized: "Orra could not read this file as text. Open it, copy the words and paste them here.")
        }
    }

    static func title(of group: VocabularyImport.Group) -> String {
        switch group {
        case .words: String(localized: "Words")
        case .names: String(localized: "Names")
        case .terms: String(localized: "Other terms")
        }
    }
}

/// Import Words: paste a list or a document, or pick a text file, then tick the words to
/// add. `add` takes the ticked words in the order of the checklist, and the sheet closes.
struct VocabularyImportSheet: View {
    @Bindable var model: VocabularyImportModel
    let add: ([String]) -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch model.step {
            case .input: input
            case .finding: finding
            case .choosing: choosing
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    // MARK: The text

    @ViewBuilder private var input: some View {
        Text("Import Words")
            .font(.headline)
        Text("Paste a list of names and terms, or a document that holds them. Orra finds the words on this Mac and adds only the ones you choose. The text is not kept.")
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        TextEditor(text: $model.text)
            .font(.body)
            .autocorrectionDisabled()
            .scrollContentBackground(.hidden)
            .padding(6)
            .frame(height: 220)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
            .overlay(alignment: .topLeading) {
                if model.text.isEmpty {
                    Text("Paste text here")
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityLabel(Text("Paste text here"))
        if let problem = model.readProblem {
            note(VocabularyImportText.readProblem(problem), symbol: "exclamationmark.triangle")
        } else if model.fileWasCut {
            note(String(localized: "Orra read the first 100,000 characters."), symbol: "info.circle")
        }
        HStack {
            Button("Choose a Text File…", action: chooseFile)
            Spacer()
            Button("Cancel", role: .cancel, action: close)
                .keyboardShortcut(.cancelAction)
            Button("Find Words") {
                model.findWords()
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!model.canFind)
        }
    }

    @ViewBuilder private var finding: some View {
        Text("Import Words")
            .font(.headline)
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text("Finding words…")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 120)
        HStack {
            Spacer()
            Button("Cancel", role: .cancel) {
                model.cancelFinding()
            }
            .keyboardShortcut(.cancelAction)
        }
    }

    /// The open panel of Choose a Text File…, as a sheet of the window in front, which is
    /// this sheet. The file it gives is the only one Import Words reads.
    private func chooseFile() {
        let panel = Self.openPanel()
        let chosen: (NSApplication.ModalResponse) -> Void = { [model] response in
            guard response == .OK, let url = panel.url else { return }
            model.choose(url)
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: chosen)
        } else {
            panel.begin(completionHandler: chosen)
        }
    }

    /// The kinds of file Choose a Text File… offers: plain text, comma and tab separated
    /// text, and Markdown.
    static let fileTypes: [UTType] = [.plainText, .commaSeparatedText, .tabSeparatedText] + [UTType(filenameExtension: "md")].compactMap { $0 }

    /// The open panel of Choose a Text File…, for one text file. It hands over a file in
    /// iCloud Drive that is not on this Mac yet instead of having macOS download it, which
    /// it does by default, so `VocabularyImport.read(_:)` refuses it.
    static func openPanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = fileTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.canDownloadUbiquitousContents = false
        return panel
    }

    // MARK: The checklist

    @ViewBuilder private var choosing: some View {
        Text("Choose Words to Add")
            .font(.headline)
        if let found = model.found, !found.candidates.isEmpty || !found.known.isEmpty {
            readAs(found.mode)
            Text("Choose the names and terms you say. A short list works best, and names that sound alike can be mixed up.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            List {
                ForEach([VocabularyImport.Group.words, .names, .terms], id: \.self) { group in
                    let candidates = model.candidates(in: group)
                    if !candidates.isEmpty {
                        Section {
                            ForEach(candidates) { candidate in
                                Toggle(isOn: Binding(
                                    get: { model.isTicked(candidate) },
                                    set: { model.setTicked(candidate, $0) }
                                )) {
                                    Text(verbatim: candidate.text)
                                }
                                .toggleStyle(.checkbox)
                            }
                        } header: {
                            header(of: group)
                        }
                    }
                }
                if !found.known.isEmpty {
                    Section("Already in your vocabulary") {
                        ForEach(found.known) { candidate in
                            Toggle(isOn: .constant(true)) {
                                Text(verbatim: candidate.text)
                            }
                            .toggleStyle(.checkbox)
                            .disabled(true)
                        }
                    }
                }
            }
            .listStyle(.bordered)
            .frame(height: 260)
            notes(found)
        } else {
            if let mode = model.found?.mode {
                readAs(mode)
            }
            Text("No names or terms found. Paste a list with one word per line, or add words one at a time in Vocabulary.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 80, alignment: .leading)
        }
        HStack {
            Button("Back") {
                model.back()
            }
            Spacer()
            Button("Cancel", role: .cancel, action: close)
                .keyboardShortcut(.cancelAction)
            Button(VocabularyImportText.addButton(model.ticked.count)) {
                add(model.chosen)
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!model.canAdd)
        }
    }

    /// Read as, with the mode the text was read in. The other mode reads the same text
    /// again.
    private func readAs(_ mode: VocabularyImport.Mode) -> some View {
        HStack(spacing: 8) {
            Text("Read as")
            Picker("Read as", selection: Binding(
                get: { mode },
                set: { model.findWords(as: $0) }
            )) {
                Text("List").tag(VocabularyImport.Mode.list)
                Text("Document").tag(VocabularyImport.Mode.document)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
        .help(Text("List takes every line or comma separated item as a word. Document looks for names and terms in sentences."))
    }

    /// The name of a group with Select All and Select None for its words.
    private func header(of group: VocabularyImport.Group) -> some View {
        HStack(spacing: 10) {
            Text(verbatim: VocabularyImportText.title(of: group))
            Spacer()
            Button("Select All") {
                model.select(true, in: group)
            }
            Button("Select None") {
                model.select(false, in: group)
            }
        }
        .buttonStyle(.link)
        .font(.subheadline)
    }

    /// The count of ticked words and what the user should know before adding them.
    @ViewBuilder private func notes(_ found: VocabularyImport.Found) -> some View {
        if found.candidates.isEmpty {
            Text("Every word found is already in your vocabulary.")
                .foregroundStyle(.secondary)
        } else {
            Text(verbatim: VocabularyImportText.selected(model.ticked.count, of: found.candidates.count))
                .foregroundStyle(.secondary)
        }
        if model.ticked.count > model.room {
            note(VocabularyImportText.room(model.room), symbol: "exclamationmark.triangle")
        } else if model.passesModelLimit {
            note(String(localized: "Your vocabulary will hold more than 200 words. Orra gives the speech model the 200 added or used most recently, so some of your older words will no longer reach it."), symbol: "exclamationmark.triangle")
        }
        if found.candidatesWereCut {
            note(String(localized: "Orra found many words and shows 500 of them."), symbol: "info.circle")
        }
        if found.textWasCut || model.fileWasCut {
            note(String(localized: "Orra read the first 100,000 characters."), symbol: "info.circle")
        }
        if found.tooLong > 0 {
            note(VocabularyImportText.tooLong(found.tooLong), symbol: "info.circle")
        }
    }

    private func note(_ text: String, symbol: String) -> some View {
        Label {
            Text(verbatim: text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol)
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
}
