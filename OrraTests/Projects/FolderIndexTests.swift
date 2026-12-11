import Foundation
import Synchronization
import Testing
@testable import Orra

/// The index of project folders, on files made in a temporary folder, with a database in a
/// temporary root, stand ins for the folder events, the dictation and text recognition, and
/// a sleep that only yields. The tests call the timer's tick themselves. No time decides a
/// result.
@MainActor
struct FolderIndexTests {
    /// The names of the files read, in order.
    final class Reads: Sendable {
        let names = Mutex<[String]>([])

        var all: [String] {
            names.withLock { $0 }
        }
    }

    /// Paths whose stat flags say dataless, for the walk.
    final class Dataless: Sendable {
        let paths = Mutex<Set<String>>([])

        func add(_ paths: [String]) {
            self.paths.withLock { $0.formUnion(paths) }
        }
    }

    /// Whether a dictation is under way, as EngineTurns says, and how often a worker asked.
    final class Dictation: Sendable {
        private let value = Mutex(false)
        private let asked = Mutex(0)

        var isOn: Bool {
            get {
                asked.withLock { $0 += 1 }
                return value.withLock { $0 }
            }
            set { value.withLock { $0 = newValue } }
        }

        var checks: Int {
            asked.withLock { $0 }
        }
    }

    /// Why recognition waits besides a dictation, as ProjectsRuntime would say, which a test
    /// changes.
    final class Pause: Sendable {
        private let value: Mutex<FolderIndex.RecognitionPause?>

        init(_ pause: FolderIndex.RecognitionPause? = nil) {
            value = Mutex(pause)
        }

        var now: FolderIndex.RecognitionPause? {
            get { value.withLock { $0 } }
            set { value.withLock { $0 = newValue } }
        }
    }

    /// The jobs text recognition got, in order.
    final class Jobs: Sendable {
        let all = Mutex<[RecognitionJob]>([])

        var names: [String] {
            all.withLock { $0.map(\.file.lastPathComponent) }
        }

        var count: Int {
            all.withLock { $0.count }
        }
    }

    /// Holds the reads that wait on it until the test opens it, and counts how many were in
    /// flight at once.
    final class Gate: Sendable {
        private struct State {
            var waiting: [CheckedContinuation<Void, Never>] = []
            var arrivals: [CheckedContinuation<Void, Never>] = []
            var isOpen = false
            var reading = 0
            var mostReading = 0
        }

        private let state = Mutex(State())

        var waiting: Int {
            state.withLock { $0.waiting.count }
        }

        /// The most reads in flight at once, from the start of a read to its end.
        var mostReading: Int {
            state.withLock { $0.mostReading }
        }

        /// Reads a file after waiting here, and counts it as in flight until it is read.
        func read(_ url: URL) async -> Result<FileTextResult, FileSkipReason> {
            state.withLock { state in
                state.reading += 1
                state.mostReading = max(state.mostReading, state.reading)
            }
            defer { state.withLock { $0.reading -= 1 } }
            await wait()
            return await FileTextExtractor().text(of: url)
        }

        func wait() async {
            await withCheckedContinuation { continuation in
                let arrivals = state.withLock { state -> [CheckedContinuation<Void, Never>]? in
                    guard !state.isOpen else { return nil }
                    state.waiting.append(continuation)
                    defer { state.arrivals = [] }
                    return state.arrivals
                }
                guard let arrivals else {
                    continuation.resume()
                    return
                }
                for arrival in arrivals {
                    arrival.resume()
                }
            }
        }

        /// Returns once a read waits.
        func untilARead() async {
            await withCheckedContinuation { continuation in
                let now = state.withLock { state in
                    guard state.waiting.isEmpty else { return true }
                    state.arrivals.append(continuation)
                    return false
                }
                if now {
                    continuation.resume()
                }
            }
        }

        func open() {
            let waiting = state.withLock { state in
                state.isOpen = true
                defer { state.waiting = [] }
                return state.waiting
            }
            for waiter in waiting {
                waiter.resume()
            }
        }
    }

    /// A project folder, a database and a FolderIndex with stand ins.
    @MainActor
    final class Fixture {
        let alpha = UUID()
        let beta = UUID()
        /// The project folder, at its real path, as the walk gives it.
        let folderURL: URL
        let storage: ProjectsStorage
        let database: ProjectsDatabase
        let reads = Reads()
        let jobs = Jobs()
        let dataless = Dataless()
        let dictation: Dictation
        let pause: Pause
        private(set) var index: FolderIndex!
        private let limits: FolderIndex.Limits
        private let reader: @Sendable (URL) async -> Result<FileTextResult, FileSkipReason>
        /// Called at each short sleep, such as a wait for a dictation.
        var onSleep: (() async -> Void)?
        private(set) var sleeps = 0
        private(set) var deliveries: [@Sendable (FolderEvents.Changes) -> Void] = []
        private(set) var watched: [[URL]] = []
        private(set) var watchedSince: [UInt64?] = []
        private(set) var stops = 0

        /// - Parameters:
        ///   - recognize: text recognition's stand in. Without one, recognition waits as in
        ///     Low Power Mode, so the files that wait for it stay as the sweep left them.
        ///   - before: makes the database before the index opens it, such as one an earlier
        ///     Orra wrote, given the project folder's path and the first project.
        init(
            limits: FolderIndex.Limits = FolderIndex.Limits(),
            dictation: Dictation = Dictation(),
            read: (@Sendable (URL) async -> Result<FileTextResult, FileSkipReason>)? = nil,
            recognize: FolderIndex.Recognize? = nil,
            pause: Pause = Pause(),
            before: ((ProjectsStorage, String, UUID) async throws -> Void)? = nil
        ) async throws {
            let made = FileManager.default.temporaryDirectory.appendingPathComponent("FolderIndexTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
            let real = try #require(made.path.withCString { realpath($0, nil) }.map { pointer in
                defer { free(pointer) }
                return String(cString: pointer)
            })
            folderURL = URL(fileURLWithPath: real + "/Alpha", isDirectory: true)
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            storage = ProjectsStorage(root: URL(fileURLWithPath: real + "/Support", isDirectory: true))
            try await before?(storage, folderURL.path, alpha)
            database = try await ProjectsDatabase.open(in: storage)
            self.dictation = dictation
            self.limits = limits
            reader = read ?? { await FileTextExtractor().text(of: $0) }
            if let recognize {
                self.pause = pause
                makeIndex(recognize: recognize)
            } else {
                self.pause = Pause(.lowPower)
                makeIndex { _, _ in
                    Issue.record("Recognition ran in a test without its stand in")
                    return .success(RecognitionResult())
                }
            }
        }

        /// A new index on the same database and folder, as after Orra started again.
        func restart(recognize: @escaping FolderIndex.Recognize) {
            index.stopAll()
            makeIndex(recognize: recognize)
        }

        private func makeIndex(recognize: @escaping FolderIndex.Recognize) {
            let reads = reads
            let jobs = jobs
            let dataless = dataless
            let dictation = dictation
            let pause = pause
            let reader = reader
            index = FolderIndex(
                database: database,
                isDictating: { dictation.isOn },
                limits: limits,
                walk: FolderWalk(flags: { path in
                    dataless.paths.withLock { $0.contains(path) } ? UInt32(SF_DATALESS) : FolderWalk.statFlags(path)
                }),
                readText: { url in
                    reads.names.withLock { $0.append(url.lastPathComponent) }
                    return await reader(url)
                },
                recognize: { job, mayGoOn in
                    jobs.all.withLock { $0.append(job) }
                    return await recognize(job, mayGoOn)
                },
                recognitionPause: { pause.now },
                sleep: { [weak self] duration in
                    if duration >= FolderIndex.sweepGap {
                        try await Task.sleep(for: duration)
                    } else {
                        await self?.slept()
                    }
                },
                watch: { [unowned self] folders, since, deliver in
                    self.deliveries.append(deliver)
                    self.watched.append(folders)
                    self.watchedSince.append(since)
                    return { [unowned self] in self.stops += 1 }
                })
        }

        var folder: String {
            folderURL.path
        }

        var dictating: Bool {
            get { dictation.isOn }
            set { dictation.isOn = newValue }
        }

        private func slept() async {
            sleeps += 1
            await onSleep?()
            await Task.yield()
        }

        func cleanUp() async {
            index.stopAll()
            await database.close()
            try? FileManager.default.removeItem(at: folderURL.deletingLastPathComponent())
        }

        /// Writes a file in the project folder, or at a path inside the temporary root.
        @discardableResult
        func write(_ name: String, _ text: String, modified: Date? = nil) throws -> URL {
            let url = URL(fileURLWithPath: name.hasPrefix("/") ? name : folder + "/" + name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            if let modified {
                try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
            }
            return url
        }

        /// Hands changes to the index as FolderEvents would, and waits until it took them in.
        func deliver(_ changes: FolderEvents.Changes) async {
            deliveries.last?(changes)
            for _ in 0..<1_000 where index.isIdle {
                await Task.yield()
            }
            await index.waitUntilIdle()
        }

        /// Ticks the timer, and waits until the sweeps it started are done.
        func tick() async {
            index.sweepChangedProjects()
            await index.waitUntilIdle()
        }

        /// Hands changes to the index and ticks the timer.
        func deliverAndTick(_ changes: FolderEvents.Changes) async {
            await deliver(changes)
            await tick()
        }

        func start(_ project: UUID? = nil, folders: [URL]? = nil) async {
            index.start(project: project ?? alpha, folders: folders ?? [folderURL])
            await index.waitUntilIdle()
        }

        func search(_ text: String, in projects: [UUID]? = nil) async throws -> [ChunkSearch.Hit] {
            try await ChunkSearch(database: database).search(text, in: projects)
        }

        func count(_ sql: String) async throws -> Int64 {
            try await database.run(sql).first?.first?.integer ?? -1
        }

        /// Every chunk has its row in the words table, and every chunk with Chinese its row
        /// in the trigram table, and nothing else is there. Every file with a folder has its
        /// name entry, and nothing else has one.
        func expectTablesAgree() async throws {
            #expect(try await count("SELECT count(*) FROM index_chunk_words") == count("SELECT count(*) FROM index_chunks"))
            #expect(try await count("SELECT count(*) FROM index_chunk_words WHERE rowid NOT IN (SELECT id FROM index_chunks)") == 0)
            #expect(try await count("SELECT count(*) FROM index_chunk_trigrams") == count("SELECT count(*) FROM index_chunks WHERE chinese = 1"))
            #expect(try await count("SELECT count(*) FROM index_chunk_trigrams WHERE rowid NOT IN (SELECT id FROM index_chunks)") == 0)
            #expect(try await count("SELECT count(*) FROM index_chunks WHERE file NOT IN (SELECT id FROM index_files)") == 0)
            #expect(try await count("SELECT count(*) FROM index_file_names") == count("SELECT count(*) FROM index_files WHERE folder IS NOT NULL"))
            #expect(try await count("SELECT count(*) FROM index_file_names WHERE rowid NOT IN (SELECT id FROM index_files WHERE folder IS NOT NULL)") == 0)
            #expect(try await count("SELECT count(*) FROM index_file_name_trigrams WHERE rowid NOT IN (SELECT rowid FROM index_file_names)") == 0)
            #expect(try await count("SELECT count(*) FROM index_recognition_pages WHERE file NOT IN (SELECT id FROM index_files)") == 0)
        }

        /// The names of the files FileNameSearch finds for a text, best first.
        func names(_ text: String, in projects: [UUID]? = nil) async throws -> [String] {
            try await FileNameSearch(database: database).search(text, in: projects).map(\.url.lastPathComponent)
        }

        /// The reason and the recognition mark of each row, by file name.
        func rows() async throws -> [String: (skip: String?, recognize: Int64)] {
            var rows: [String: (skip: String?, recognize: Int64)] = [:]
            for row in try await database.run("SELECT path, skip, recognize FROM index_files") {
                rows[URL(fileURLWithPath: row[0].text ?? "").lastPathComponent] = (row[1].text, row[2].integer ?? -1)
            }
            return rows
        }
    }

    /// Runs `body` with a fixture, and cleans up before it returns, also after a failure.
    private func withFixture(
        limits: FolderIndex.Limits = FolderIndex.Limits(),
        dictation: Dictation = Dictation(),
        read: (@Sendable (URL) async -> Result<FileTextResult, FileSkipReason>)? = nil,
        recognize: FolderIndex.Recognize? = nil,
        pause: Pause = Pause(),
        before: ((ProjectsStorage, String, UUID) async throws -> Void)? = nil,
        _ body: (Fixture) async throws -> Void
    ) async throws {
        let fixture = try await Fixture(limits: limits, dictation: dictation, read: read, recognize: recognize, pause: pause, before: before)
        do {
            try await body(fixture)
        } catch {
            await fixture.cleanUp()
            throw error
        }
        await fixture.cleanUp()
    }

    @Test func indexesTheTextOfAFolderAndSearchFindsIt() async throws {
        try await withFixture { fixture in
            try fixture.write("合同.md", "# 付款\n\n合同付款条款需要确认。")
            try fixture.write("sub/notes.txt", "The print run is 500 calendars.")
            try fixture.write("budget.xlsx", "x")
            try fixture.write(".draft.md", "hidden")
            try fixture.write("empty.txt", "   \n")
            await fixture.start()

            #expect(fixture.reads.all.sorted() == ["budget.xlsx", "empty.txt", "notes.txt", "合同.md"])
            let report = try #require(fixture.index.reports[fixture.alpha])
            #expect(report.indexed == 2)
            #expect(report.chunks == 2)
            #expect(report.textBytes == Int64("# 付款\n\n合同付款条款需要确认。".utf8.count + "The print run is 500 calendars.".utf8.count))
            #expect(report.hiddenText == 0)
            // The files read without text are known by name, and the walk's skips are skipped.
            #expect(report.skipped == [.hidden: 1])
            #expect(report.nameOnly == 2)
            #expect(report.refusedFolders.isEmpty)
            #expect(!report.reachedFileLimit && !report.reachedTextLimit && !report.isIndexing)

            let hit = try #require(try await fixture.search("合同", in: [fixture.alpha]).first)
            #expect(hit.file.path == fixture.folder + "/合同.md")
            #expect(hit.heading == "付款")
            #expect(hit.project == fixture.alpha)
            #expect(try await fixture.search("calendars").map(\.file.lastPathComponent) == ["notes.txt"])
            // The file name counts as words of its chunks.
            #expect(try await fixture.search("notes").map(\.file.lastPathComponent) == ["notes.txt"])

            let skipped = try await fixture.index.skippedFiles(project: fixture.alpha)
            #expect(skipped.map(\.url.lastPathComponent) == ["budget.xlsx", "empty.txt"])
            #expect(skipped.map(\.reason) == [.unreadable, .noText])
            #expect(skipped[1].modified != nil)
            #expect(fixture.watchedSince == [nil])
            try await fixture.expectTablesAgree()
        }
    }

    /// Every chunk under a heading keeps it and finds its words. A heading as long as a
    /// heading may be is repeated in each chunk, and a far longer line stays text, so the
    /// index grows with the file and not with its square.
    @Test func longHeadingsKeepTheIndexInProportion() async throws {
        try await withFixture { fixture in
            let body = String(repeating: "The studio prints the calendar. ", count: 200)
            let heading = "# " + String(repeating: "plan ", count: 23) + "due"
            #expect(heading.count == TextChunker.maximumHeadingCharacters)
            let longest = heading + "\n\n" + body
            let tooLong = "# " + String(repeating: "word ", count: 2_000) + "\n\n" + body
            try fixture.write("longest.md", longest)
            try fixture.write("too-long.md", tooLong)
            await fixture.start()
            let chunks = try await fixture.count("SELECT count(*) FROM index_chunks")
            #expect(chunks > 20)
            #expect(try await fixture.count("SELECT count(*) FROM index_chunks WHERE heading IS NOT NULL") > 5)
            #expect(try await fixture.count("SELECT coalesce(sum(length(heading)), 0) FROM index_chunks") <= chunks * Int64(TextChunker.maximumHeadingCharacters))
            #expect(try await fixture.count("SELECT sum(length(words)) FROM index_chunk_words") <= Int64(longest.utf8.count + tooLong.utf8.count) * 3)
            try await fixture.expectTablesAgree()
        }
    }

    /// Changed folders are swept at the next tick, which reads only what changed and drops
    /// what is gone.
    @Test func aSweepAtTheNextTickReadsOnlyWhatChangedAndDropsWhatIsGone() async throws {
        try await withFixture { fixture in
            let old = Date(timeIntervalSince1970: 1_760_000_000)
            try fixture.write("合同.md", "合同付款条款需要确认。", modified: old)
            try fixture.write("notes.txt", "The print run is 500 calendars.", modified: old)
            try fixture.write("same.txt", "Lamps arrive on Friday.", modified: old)
            await fixture.start()
            #expect(fixture.reads.all.count == 3)

            try fixture.write("notes.txt", "The print run is 800 posters.", modified: old.addingTimeInterval(60))
            try fixture.write("new.md", "New brochure text.")
            try FileManager.default.removeItem(atPath: fixture.folder + "/合同.md")
            await fixture.deliver(FolderEvents.Changes(changed: [fixture.folder + "/notes.txt", fixture.folder + "/new.md"], lastEventID: 7))
            // Nothing is read before the tick.
            #expect(fixture.reads.all.count == 3)
            #expect(fixture.index.isIdle)

            await fixture.tick()
            #expect(fixture.reads.all.dropFirst(3).sorted() == ["new.md", "notes.txt"])
            #expect(try await fixture.search("合同").isEmpty)
            #expect(try await fixture.search("calendars").isEmpty)
            #expect(try await fixture.search("posters").count == 1)
            #expect(try await fixture.search("lamps").count == 1)
            #expect(fixture.index.reports[fixture.alpha]?.indexed == 3)
            try await fixture.expectTablesAgree()

            // A tick without changes sweeps nothing.
            await fixture.tick()
            #expect(fixture.reads.all.count == 5)
        }
    }

    /// A rename moves the file's row at once, so the file is not read again. A renamed folder
    /// moves the rows of its files.
    @Test func aRenameMovesTheRowWithoutReadingTheFileAgain() async throws {
        try await withFixture { fixture in
            try fixture.write("notes.txt", "The print run is 500 calendars.")
            try fixture.write("sub/plan.md", "灯具采购计划。")
            await fixture.start()
            #expect(fixture.reads.all.count == 2)

            try FileManager.default.moveItem(atPath: fixture.folder + "/notes.txt", toPath: fixture.folder + "/Print notes.txt")
            try FileManager.default.moveItem(atPath: fixture.folder + "/sub", toPath: fixture.folder + "/plans")
            await fixture.deliver(FolderEvents.Changes(renamed: [
                FolderEvents.Rename(from: fixture.folder + "/notes.txt", to: fixture.folder + "/Print notes.txt"),
                FolderEvents.Rename(from: fixture.folder + "/sub", to: fixture.folder + "/plans"),
            ]))
            #expect(try await fixture.search("calendars").map(\.file.path) == [fixture.folder + "/Print notes.txt"])
            #expect(try await fixture.search("灯具采购").map(\.file.path) == [fixture.folder + "/plans/plan.md"])

            await fixture.tick()
            #expect(fixture.reads.all.count == 2)
            #expect(try await fixture.count("SELECT count(*) FROM index_files") == 2)
            try await fixture.expectTablesAgree()
        }
    }

    /// The sheet that chooses files lists every file of the projects asked for, newest first,
    /// with what the index holds of it and never its text: text, text recognized alone, pages
    /// that wait for recognition, or a name only.
    @Test func listFilesGivesEveryProjectsFilesWithWhatTheIndexHoldsOfThem() async throws {
        try await withFixture(recognize: { job, _ in
            job.file.lastPathComponent == "sign.jpg" ? Self.recognized([(0, "Brass lamps for the lobby")]) : .failure(.unreadable)
        }) { fixture in
            let old = Date(timeIntervalSince1970: 1_760_000_000)
            try fixture.write("notes.txt", "The print run is 500 calendars.", modified: old)
            try fixture.write("sign.jpg", "x", modified: old.addingTimeInterval(60))
            try fixture.write("Drawings/plan.dwg", "x", modified: old.addingTimeInterval(120))
            await fixture.start()
            let beta = fixture.folderURL.deletingLastPathComponent().appendingPathComponent("Beta", isDirectory: true)
            try FileManager.default.createDirectory(at: beta, withIntermediateDirectories: true)
            try "Call notes.".write(to: beta.appendingPathComponent("call.md"), atomically: true, encoding: .utf8)
            await fixture.start(fixture.beta, folders: [beta])

            let listed = try await fixture.index.listFiles(projects: [fixture.alpha, fixture.beta])
            #expect(listed.map(\.url.lastPathComponent) == ["call.md", "plan.dwg", "sign.jpg", "notes.txt"])
            #expect(listed.map(\.reading) == [.text, .nameOnly, .recognizedText, .text])
            #expect(listed.map(\.project) == [fixture.beta, fixture.alpha, fixture.alpha, fixture.alpha])
            #expect(listed[1].url.path == fixture.folder + "/Drawings/plan.dwg")
            #expect(listed[3].modified == old && listed[3].size == Int64("The print run is 500 calendars.".utf8.count))
            #expect(try await fixture.index.listFiles(projects: [fixture.beta]).map(\.url.lastPathComponent) == ["call.md"])
            #expect(try await fixture.index.listFiles(projects: []).isEmpty)
        }
        // Without recognition, an image waits for it.
        try await withFixture { fixture in
            try fixture.write("sign.jpg", "x")
            await fixture.start()
            #expect(try await fixture.index.listFiles(projects: [fixture.alpha]).map(\.reading) == [.waitsForRecognition])
        }
    }

    /// The files the user chose for an email follow a rename of the file or of a folder above
    /// it, in the project whose folders moved only. An email that chose both the old and the
    /// new place keeps one of them.
    @Test func aRenameMovesTheChosenFilesOfItsProjectOnly() async throws {
        try await withFixture { fixture in
            try fixture.write("notes.txt", "The print run is 500 calendars.")
            try fixture.write("sub/plan.md", "灯具采购计划。")
            await fixture.start()
            let store = MailStore(database: fixture.database)
            try await store.add(project: fixture.alpha)
            try await store.add(project: fixture.beta)
            try await store.save([
                MailStore.Message(messageID: "a@test.example", date: .now, sender: MailStore.Person(address: "kim@quay.example"), text: "Plans", visibleText: "Plans"),
                MailStore.Message(messageID: "b@test.example", date: .now, sender: MailStore.Person(address: "kim@quay.example"), text: "Notes", visibleText: "Notes"),
            ], ownAddresses: [], at: .now)
            let folder = fixture.folder
            #expect(try await store.saveChosenFiles([
                MailStore.ChosenFile(project: fixture.alpha, path: folder + "/notes.txt"),
                MailStore.ChosenFile(project: fixture.alpha, path: folder + "/sub/plan.md"),
                // The same folder in another project, which saw no rename.
                MailStore.ChosenFile(project: fixture.beta, path: folder + "/sub/lamps.md"),
            ], for: "a@test.example"))
            #expect(try await store.saveChosenFiles([
                MailStore.ChosenFile(project: fixture.alpha, path: folder + "/notes.txt"),
                MailStore.ChosenFile(project: fixture.alpha, path: folder + "/Print notes.txt"),
            ], for: "b@test.example"))

            try FileManager.default.moveItem(atPath: folder + "/notes.txt", toPath: folder + "/Print notes.txt")
            try FileManager.default.moveItem(atPath: folder + "/sub", toPath: folder + "/plans")
            await fixture.deliver(FolderEvents.Changes(renamed: [
                FolderEvents.Rename(from: folder + "/notes.txt", to: folder + "/Print notes.txt"),
                FolderEvents.Rename(from: folder + "/sub", to: folder + "/plans"),
            ]))
            #expect(Set(try await store.chosenFiles(of: "a@test.example")) == [
                MailStore.ChosenFile(project: fixture.alpha, path: folder + "/Print notes.txt"),
                MailStore.ChosenFile(project: fixture.alpha, path: folder + "/plans/plan.md"),
                MailStore.ChosenFile(project: fixture.beta, path: folder + "/sub/lamps.md"),
            ])
            #expect(try await store.chosenFiles(of: "b@test.example") == [MailStore.ChosenFile(project: fixture.alpha, path: folder + "/Print notes.txt")])
            // A rename the index already took in still moves a choice left at the old place.
            #expect(try await store.saveChosenFiles([MailStore.ChosenFile(project: fixture.alpha, path: folder + "/plans/old.md")], for: "b@test.example"))
            await fixture.deliver(FolderEvents.Changes(renamed: [FolderEvents.Rename(from: folder + "/plans/old.md", to: folder + "/plans/new.md")]))
            #expect(try await store.chosenFiles(of: "b@test.example") == [MailStore.ChosenFile(project: fixture.alpha, path: folder + "/plans/new.md")])
        }
    }

    /// A rename a sweep already took in, such as one replayed from the stored event, finds
    /// nothing at its old path and leaves the new path as it is.
    @Test func aRenameWhoseOldPathHoldsNothingChangesNothing() async throws {
        try await withFixture { fixture in
            try fixture.write("notes.txt", "The print run is 500 calendars.")
            await fixture.start()
            await fixture.deliverAndTick(FolderEvents.Changes(renamed: [
                FolderEvents.Rename(from: fixture.folder + "/draft.txt", to: fixture.folder + "/notes.txt"),
            ]))
            #expect(fixture.reads.all == ["notes.txt"])
            #expect(try await fixture.search("calendars").count == 1)
        }
    }

    /// A removal drops the text at once, without waiting for the tick.
    @Test func aRemovalDropsTheTextAtOnce() async throws {
        try await withFixture { fixture in
            try fixture.write("notes.txt", "The print run is 500 calendars.")
            try fixture.write("sub/plan.md", "灯具采购计划。")
            try fixture.write("sub plan.md", "Lamps arrive on Friday.")
            await fixture.start()
            try FileManager.default.removeItem(atPath: fixture.folder + "/notes.txt")
            try FileManager.default.removeItem(atPath: fixture.folder + "/sub")
            await fixture.deliver(FolderEvents.Changes(removed: [fixture.folder + "/notes.txt", fixture.folder + "/sub"]))
            #expect(try await fixture.search("calendars").isEmpty)
            #expect(try await fixture.search("灯具采购").isEmpty)
            // A file whose name starts with the removed folder's name stays.
            #expect(try await fixture.search("lamps").count == 1)
            #expect(try await fixture.count("SELECT count(*) FROM index_files") == 1)
            try await fixture.expectTablesAgree()
        }
    }

    /// A file that took too long is kept with why and its modification date, so it is read
    /// again only once it changes.
    @Test func aSlowFileIsSkippedUntilItChanges() async throws {
        try await withFixture(read: { url in
            url.lastPathComponent == "slow.pdf" ? .failure(.tooSlow) : await FileTextExtractor().text(of: url)
        }) { fixture in
            let old = Date(timeIntervalSince1970: 1_760_000_000)
            try fixture.write("slow.pdf", "%PDF", modified: old)
            try fixture.write("notes.txt", "Calendars.")
            await fixture.start()
            #expect(fixture.reads.all.sorted() == ["notes.txt", "slow.pdf"])
            #expect(fixture.index.reports[fixture.alpha]?.skipped == [:])
            #expect(fixture.index.reports[fixture.alpha]?.nameOnly == 1)
            let skipped = try await fixture.index.skippedFiles(project: fixture.alpha)
            #expect(skipped == [FolderIndex.SkippedFile(url: URL(fileURLWithPath: fixture.folder + "/slow.pdf"), reason: .tooSlow, modified: old)])

            await fixture.deliverAndTick(FolderEvents.Changes(mustSweep: true))
            #expect(fixture.reads.all.count == 2)

            try FileManager.default.setAttributes([.modificationDate: old.addingTimeInterval(1)], ofItemAtPath: fixture.folder + "/slow.pdf")
            await fixture.deliverAndTick(FolderEvents.Changes(changed: [fixture.folder + "/slow.pdf"]))
            #expect(fixture.reads.all.count == 3)
            #expect(fixture.reads.all.last == "slow.pdf")
        }
    }

    /// No access can pass without a change to the file, so it is tried at every sweep and
    /// only counted.
    @Test func aFileWithoutAccessIsTriedAgain() async throws {
        try await withFixture(read: { url in
            url.lastPathComponent == "locked.txt" ? .failure(.noAccess) : await FileTextExtractor().text(of: url)
        }) { fixture in
            try fixture.write("locked.txt", "Secret.")
            await fixture.start()
            #expect(fixture.index.reports[fixture.alpha]?.skipped == [.noAccess: 1])
            #expect(try await fixture.count("SELECT count(*) FROM index_files") == 0)
            #expect(try await fixture.index.skippedFiles(project: fixture.alpha).map(\.reason) == [.noAccess])
            await fixture.deliverAndTick(FolderEvents.Changes(mustSweep: true))
            #expect(fixture.reads.all == ["locked.txt", "locked.txt"])
        }
    }

    @Test func itWaitsWhileADictationIsUnderWay() async throws {
        try await withFixture { fixture in
            try fixture.write("notes.txt", "Calendars.")
            fixture.dictating = true
            var readWhileDictating = false
            fixture.onSleep = { @MainActor [unowned fixture] in
                readWhileDictating = readWhileDictating || !fixture.reads.all.isEmpty
                if fixture.sleeps == 3 {
                    fixture.dictating = false
                }
            }
            await fixture.start()
            #expect(fixture.sleeps == 3)
            #expect(!readWhileDictating)
            #expect(fixture.reads.all == ["notes.txt"])
            #expect(fixture.index.reports[fixture.alpha]?.indexed == 1)
        }
    }

    /// The writes wait too: a dictation that starts while a file is read holds its chunks
    /// back until it ends.
    @Test func aDictationThatStartsDuringAReadHoldsTheWrite() async throws {
        let dictation = Dictation()
        try await withFixture(dictation: dictation, read: { url in
            dictation.isOn = true
            return await FileTextExtractor().text(of: url)
        }) { fixture in
            try fixture.write("notes.txt", "Calendars.")
            var chunksWhileDictating: Int64 = -1
            fixture.onSleep = { [unowned fixture] in
                chunksWhileDictating = (try? await fixture.count("SELECT count(*) FROM index_chunks")) ?? -1
                fixture.dictating = false
            }
            await fixture.start()
            #expect(fixture.sleeps == 1)
            #expect(chunksWhileDictating == 0)
            #expect(try await fixture.count("SELECT count(*) FROM index_chunks") == 1)
        }
    }

    /// Documents past the limit of files are known by name only, and found by it.
    @Test func aProjectHoldsAtMostItsFiles() async throws {
        try await withFixture(limits: FolderIndex.Limits(files: 2)) { fixture in
            for name in ["first.txt", "second.txt", "third.txt"] {
                try fixture.write(name, "Text of \(name).")
            }
            await fixture.start()
            let report = try #require(fixture.index.reports[fixture.alpha])
            #expect(report.indexed == 2)
            #expect(report.nameOnly == 1)
            #expect(report.reachedFileLimit)
            #expect(!report.reachedTextLimit && !report.reachedNameLimit)
            #expect(fixture.reads.all == ["first.txt", "second.txt"])
            #expect(try await fixture.names("third") == ["third.txt"])
            #expect(try await fixture.index.skippedFiles(project: fixture.alpha).isEmpty)
            try await fixture.expectTablesAgree()
        }
    }

    /// The new file that passes the text limit is the last new one read. A changed file's
    /// old text counts only until its new text replaces it.
    @Test func aProjectStopsReadingNewFilesPastItsText() async throws {
        try await withFixture(limits: FolderIndex.Limits(textBytes: 50)) { fixture in
            let old = Date(timeIntervalSince1970: 1_760_000_000)
            for name in ["a.txt", "b.txt"] {
                try fixture.write(name, "Twenty bytes of text", modified: old)
            }
            await fixture.start()
            #expect(fixture.reads.all == ["a.txt", "b.txt"])
            #expect(fixture.index.reports[fixture.alpha]?.reachedTextLimit == false)

            try fixture.write("a.txt", "Posters arrive today", modified: old.addingTimeInterval(60))
            for name in ["c.txt", "d.txt"] {
                try fixture.write(name, "Twenty bytes of text", modified: old)
            }
            await fixture.deliverAndTick(FolderEvents.Changes(changed: [fixture.folder + "/a.txt", fixture.folder + "/c.txt", fixture.folder + "/d.txt"]))
            // 20 bytes stay with b.txt and a.txt brings 20 again, so c.txt still fits and
            // passes the limit, and d.txt is known by name only.
            #expect(fixture.reads.all == ["a.txt", "b.txt", "a.txt", "c.txt"])
            let report = try #require(fixture.index.reports[fixture.alpha])
            #expect(report.indexed == 3)
            #expect(report.textBytes == 60)
            #expect(report.reachedTextLimit)
            #expect(report.nameOnly == 1)
            #expect(try await fixture.rows()["d.txt"]?.skip == "overFileLimit")
            let rowIDs = try await fixture.database.run("SELECT id FROM index_files ORDER BY id")

            // A later sweep reads nothing more and writes nothing again.
            await fixture.deliverAndTick(FolderEvents.Changes(mustSweep: true))
            #expect(fixture.reads.all.count == 4)
            #expect(try await fixture.database.run("SELECT id FROM index_files ORDER BY id") == rowIDs)
            try await fixture.expectTablesAgree()
        }
    }

    /// A file the index holds is read again when it changes, even when the files left as
    /// they are already pass the limit, so its old text never stays.
    @Test func aChangedFileIsReadAgainPastTheTextLimit() async throws {
        try await withFixture(limits: FolderIndex.Limits(textBytes: 30)) { fixture in
            let old = Date(timeIntervalSince1970: 1_760_000_000)
            let large = "Forty bytes of text that the index holds"
            try fixture.write("a.txt", "Lamps", modified: old)
            try fixture.write("b.txt", large, modified: old)
            await fixture.start()
            #expect(fixture.reads.all == ["a.txt", "b.txt"])

            try fixture.write("a.txt", "Posters", modified: old.addingTimeInterval(60))
            try fixture.write("c.txt", "Twenty bytes of text", modified: old)
            await fixture.deliverAndTick(FolderEvents.Changes(changed: [fixture.folder + "/a.txt", fixture.folder + "/c.txt"]))
            #expect(fixture.reads.all == ["a.txt", "b.txt", "a.txt"])
            #expect(try await fixture.search("posters").map(\.file.lastPathComponent) == ["a.txt"])
            #expect(try await fixture.search("lamps").isEmpty)
            let report = try #require(fixture.index.reports[fixture.alpha])
            #expect(report.textBytes == Int64("Posters".utf8.count + large.utf8.count))
            #expect(report.reachedTextLimit)
        }
    }

    @Test func filesThatHidTextAreCounted() async throws {
        try await withFixture(read: { url in
            guard url.lastPathComponent == "brief.txt" else { return await FileTextExtractor().text(of: url) }
            return .success(FileTextResult(pages: [.init(number: nil, text: "The print run is 500 calendars.")], hiddenRuns: 2, modified: .now, isCut: false))
        }) { fixture in
            try fixture.write("brief.txt", "x")
            try fixture.write("plain.txt", "Calendars too.")
            await fixture.start()
            #expect(fixture.index.reports[fixture.alpha]?.hiddenText == 1)
            #expect(try await fixture.index.filesWithHiddenText(project: fixture.alpha).map(\.lastPathComponent) == ["brief.txt"])
            let hits = try await fixture.search("calendars")
            #expect(Dictionary(uniqueKeysWithValues: hits.map { ($0.file.lastPathComponent, $0.fileHiddenRuns) }) == ["brief.txt": 2, "plain.txt": 0])
        }
    }

    /// What sorting and the explanation read of a project's files: the names of the files
    /// with text, and each with its date and the start of its text, never a skipped one.
    @Test func sortingAndTheExplanationReadTheFilesWithText() async throws {
        try await withFixture { fixture in
            let old = Date(timeIntervalSince1970: 1_760_000_000)
            try fixture.write("plan_v2.txt", "替代 v1\n\nThe print run is 500 calendars.", modified: old)
            try fixture.write("sub/合同.md", "合同付款条款需要确认。", modified: old)
            try fixture.write("budget.xlsx", "x")
            await fixture.start()
            #expect(try await fixture.index.fileNames(project: fixture.alpha) == ["plan_v2.txt", "合同.md"])
            let files = try await fixture.index.versionFiles(project: fixture.alpha)
            #expect(files.map(\.url.lastPathComponent) == ["plan_v2.txt", "合同.md"])
            #expect(files.first?.head.hasPrefix("替代 v1") == true)
            #expect(files.allSatisfy { abs($0.modified.timeIntervalSince(old)) < 1 })
            #expect(try await fixture.index.fileNames(project: UUID()).isEmpty)
        }
    }

    /// A file removed to save space cannot be read without a download, so its text stays.
    @Test func aFileNoLongerOnThisMacKeepsItsText() async throws {
        try await withFixture { fixture in
            let notes = try fixture.write("notes.txt", "The print run is 500 calendars.")
            await fixture.start()
            fixture.dataless.add([notes.path])
            await fixture.deliverAndTick(FolderEvents.Changes(mustSweep: true))
            #expect(try await fixture.search("calendars").count == 1)
            #expect(fixture.index.reports[fixture.alpha]?.skipped[.dataless] == 1)
            #expect(fixture.reads.all == ["notes.txt"])
        }
    }

    /// A folder removed to save space lists none of its files, and they keep their text. A
    /// file that is really gone does not.
    @Test func theFilesOfAFolderNoLongerOnThisMacKeepTheirText() async throws {
        try await withFixture { fixture in
            try fixture.write("sub/plan.md", "灯具采购计划。")
            try fixture.write("sub/deeper/notes.txt", "The print run is 500 calendars.")
            try fixture.write("gone.txt", "Lamps arrive on Friday.")
            await fixture.start()
            fixture.dataless.add([fixture.folder + "/sub"])
            try FileManager.default.removeItem(atPath: fixture.folder + "/gone.txt")
            await fixture.deliverAndTick(FolderEvents.Changes(mustSweep: true))
            #expect(try await fixture.search("灯具采购").count == 1)
            #expect(try await fixture.search("calendars").count == 1)
            #expect(try await fixture.search("lamps").isEmpty)
            #expect(fixture.reads.all.count == 3)
            #expect(fixture.index.reports[fixture.alpha]?.textBytes == Int64("灯具采购计划。".utf8.count + "The print run is 500 calendars.".utf8.count))
        }
    }

    /// The walk names at most `FolderWalk.maximumListedSkips` skipped files. Files not on
    /// this Mac past them keep their text too.
    @Test func filesNoLongerOnThisMacPastTheListedSkipsKeepTheirText() async throws {
        try await withFixture { fixture in
            // The walk takes the folders of a folder last name first, so these fill the list
            // of skips before it reaches the notes.
            var away: [String] = []
            for number in 0..<FolderWalk.maximumListedSkips {
                try away.append(fixture.write("b/away \(number).txt", "Away.").path)
            }
            fixture.dataless.add(away)
            try fixture.write("a/notes.txt", "The print run is 500 calendars.")
            await fixture.start()
            #expect(fixture.reads.all == ["notes.txt"])
            #expect(fixture.index.reports[fixture.alpha]?.skipped[.dataless] == FolderWalk.maximumListedSkips)

            fixture.dataless.add([fixture.folder + "/a/notes.txt"])
            await fixture.deliverAndTick(FolderEvents.Changes(mustSweep: true))
            #expect(fixture.index.reports[fixture.alpha]?.skipped[.dataless] == FolderWalk.maximumListedSkips + 1)
            #expect(try await fixture.search("calendars").count == 1)
        }
    }

    /// Added folders the walk refuses are reported and never watched. A missing folder is
    /// watched, so its files are seen once it appears.
    @Test func refusedAndRemovedFolders() async throws {
        try await withFixture { fixture in
            let second = URL(fileURLWithPath: fixture.folder + "/../Second", isDirectory: true).standardizedFileURL
            try fixture.write(second.path + "/plan.txt", "Lamps arrive on Friday.")
            try fixture.write("notes.txt", "Calendars.")
            let missing = URL(fileURLWithPath: fixture.folder + "/../Missing", isDirectory: true).standardizedFileURL
            // A folder named like Mail's data, such as one in a backup, made up for the test.
            let mailCopy = URL(fileURLWithPath: fixture.folder + "/../Backup/Library/Mail", isDirectory: true).standardizedFileURL
            try fixture.write(mailCopy.path + "/note.txt", "Posters.")
            await fixture.start(folders: [fixture.folderURL, second, missing, mailCopy])
            let report = try #require(fixture.index.reports[fixture.alpha])
            #expect(report.indexed == 2)
            #expect(report.refusedFolders == [missing: .notAFolder, mailCopy: .mailData])
            #expect(fixture.watched == [[fixture.folderURL, second, missing]])
            #expect(!fixture.reads.all.contains("note.txt"))

            // Without the second folder, its files leave the index.
            await fixture.start(folders: [fixture.folderURL])
            #expect(try await fixture.search("lamps").isEmpty)
            #expect(fixture.index.reports[fixture.alpha]?.indexed == 1)
            #expect(fixture.stops == 1)
            try await fixture.expectTablesAgree()
        }
    }

    @Test func theLastEventIsKeptForTheNextStart() async throws {
        try await withFixture { fixture in
            try fixture.write("notes.txt", "Calendars.")
            await fixture.start()
            await fixture.deliver(FolderEvents.Changes(changed: [fixture.folder + "/notes.txt"], lastEventID: 4_242))
            fixture.index.stop(project: fixture.alpha)
            #expect(fixture.stops == 1)
            #expect(fixture.index.reports[fixture.alpha] == nil)
            await fixture.start()
            #expect(fixture.watchedSince == [nil, 4_242])
        }
    }

    /// Stopping keeps what the index holds. Forgetting a project removes all of it, and
    /// nothing of the other projects.
    @Test func stopKeepsTheIndexAndForgetRemovesIt() async throws {
        try await withFixture { fixture in
            try fixture.write("notes.txt", "灯具采购合同已经签好。")
            let other = URL(fileURLWithPath: fixture.folder + "/../Other", isDirectory: true).standardizedFileURL
            try fixture.write(other.path + "/plan.txt", "灯具采购合同还在谈。")
            await fixture.start(fixture.alpha)
            await fixture.start(fixture.beta, folders: [other])
            #expect(try await fixture.search("灯具采购").count == 2)

            fixture.index.stop(project: fixture.alpha)
            #expect(try await fixture.search("灯具采购", in: [fixture.alpha]).count == 1)

            try await fixture.index.forget(project: fixture.beta)
            #expect(try await fixture.search("灯具采购", in: [fixture.beta]).isEmpty)
            #expect(try await fixture.search("灯具采购", in: [fixture.alpha]).count == 1)
            #expect(try await fixture.count("SELECT count(*) FROM index_files WHERE project = '\(fixture.beta.uuidString)'") == 0)
            try await fixture.expectTablesAgree()
            #expect(fixture.index.isIdle)
        }
    }

    /// Forgetting a project while one of its files is read waits for that file, without
    /// polling, even when the task that forgets is cancelled, and then removes all of it.
    @Test func forgetWaitsForTheFileBeingRead() async throws {
        let gate = Gate()
        try await withFixture(read: { url in
            if url.lastPathComponent == "slow.txt" {
                await gate.wait()
            }
            return await FileTextExtractor().text(of: url)
        }) { fixture in
            try fixture.write("notes.txt", "Calendars.")
            try fixture.write("slow.txt", "Posters.")
            fixture.index.start(project: fixture.alpha, folders: [fixture.folderURL])
            await gate.untilARead()

            let forgetting = Task { try await fixture.index.forget(project: fixture.alpha) }
            forgetting.cancel()
            for _ in 0..<100 {
                await Task.yield()
            }
            gate.open()
            try await forgetting.value
            #expect(fixture.sleeps == 0)
            #expect(try await fixture.count("SELECT count(*) FROM index_files") == 0)
            #expect(try await fixture.count("SELECT count(*) FROM index_chunks") == 0)
            try await fixture.expectTablesAgree()
        }
    }

    /// A project started again right after its stop waits until the stopped worker left its
    /// file, so only one worker reads at a time.
    @Test func aWorkerStartedAgainWaitsForTheStoppedOne() async throws {
        let gate = Gate()
        let dictation = Dictation()
        try await withFixture(dictation: dictation, read: { url in
            await gate.read(url)
        }) { fixture in
            try fixture.write("slow.txt", "Posters.")
            fixture.index.start(project: fixture.alpha, folders: [fixture.folderURL])
            await gate.untilARead()
            let checks = dictation.checks
            fixture.index.stop(project: fixture.alpha)
            fixture.index.start(project: fixture.alpha, folders: [fixture.folderURL])
            for _ in 0..<100 {
                await Task.yield()
            }
            // A worker asks about the dictation first, on the main actor, so one that does
            // not wait for the stopped worker asks within these yields.
            #expect(dictation.checks == checks)
            #expect(gate.waiting == 1)
            gate.open()
            await fixture.index.waitUntilIdle()
            #expect(gate.mostReading == 1)
            #expect(fixture.reads.all == ["slow.txt", "slow.txt"])
            #expect(try await fixture.count("SELECT count(*) FROM index_files") == 1)
            #expect(fixture.index.isIdle)
        }
    }

    // MARK: Every file by name

    /// Every file gets a row and a name entry: documents are read, images wait for
    /// recognition, and every other kind is known by its name, without being opened.
    @Test func everyFileIsFoundByItsNameAndFolder() async throws {
        try await withFixture { fixture in
            try fixture.write("notes.txt", "The print run is 500 calendars.")
            try fixture.write("plan-v2.dwg", "drawing")
            try fixture.write("backup.zip", "zip")
            try fixture.write("IMG_2041.jpg", "photo")
            try fixture.write("图纸/大厅灯具布置.dwg", "drawing")
            try fixture.write("Drawings/Lobby/site.dxf", "drawing")
            await fixture.start()
            #expect(fixture.reads.all == ["notes.txt"])
            let report = try #require(fixture.index.reports[fixture.alpha])
            #expect(report.indexed == 1)
            #expect(report.nameOnly == 4)
            let rows = try await fixture.rows()
            #expect(rows["IMG_2041.jpg"]?.skip == "waitsForRecognition" && rows["IMG_2041.jpg"]?.recognize == 1)
            #expect(rows["plan-v2.dwg"]?.skip == "unsupportedFormat" && rows["plan-v2.dwg"]?.recognize == 0)
            #expect(rows["backup.zip"]?.skip == "archive")
            #expect(rows["notes.txt"].map { $0.skip == nil && $0.recognize == 0 } == true)
            #expect(try await fixture.names("plan v2") == ["plan-v2.dwg"])
            #expect(try await fixture.names("dwg").sorted() == ["plan-v2.dwg", "大厅灯具布置.dwg"])
            #expect(try await fixture.names("图纸") == ["大厅灯具布置.dwg"])
            #expect(try await fixture.names("灯具布置") == ["大厅灯具布置.dwg"])
            #expect(try await fixture.names("lobby") == ["site.dxf"])
            #expect(try await fixture.names("2041") == ["IMG_2041.jpg"])
            #expect(try await fixture.names("notes") == ["notes.txt"])
            #expect(try await fixture.names("plan", in: [fixture.beta]).isEmpty)
            // A name gives no passage, and sorting compares the names of documents only.
            #expect(try await fixture.search("dwg").isEmpty)
            #expect(try await fixture.index.fileNames(project: fixture.alpha) == ["notes.txt"])
            // Reasons the page only counts stay out of the list of skipped files.
            #expect(try await fixture.index.skippedFiles(project: fixture.alpha).isEmpty)
            try await fixture.expectTablesAgree()

            // A sweep with nothing new writes nothing again.
            let rowIDs = try await fixture.database.run("SELECT id FROM index_files ORDER BY id")
            await fixture.deliverAndTick(FolderEvents.Changes(mustSweep: true))
            #expect(try await fixture.database.run("SELECT id FROM index_files ORDER BY id") == rowIDs)
            #expect(fixture.reads.all == ["notes.txt"])
        }
    }

    /// Past the limit of names, the files are left out, and the walk goes on for documents.
    @Test func aProjectListsAtMostItsNames() async throws {
        try await withFixture(limits: FolderIndex.Limits(files: 1, names: 2)) { fixture in
            // The walk takes them in the order of their names.
            for name in ["lobby.dwg", "plan.dwg", "site.dwg"] {
                try fixture.write(name, "drawing")
            }
            try fixture.write("notes.txt", "Calendars.")
            await fixture.start()
            let report = try #require(fixture.index.reports[fixture.alpha])
            #expect(report.indexed == 1)
            #expect(report.nameOnly == 2)
            #expect(report.reachedNameLimit && !report.reachedFileLimit)
            #expect(try await fixture.names("lobby") == ["lobby.dwg"])
            #expect(try await fixture.names("plan") == ["plan.dwg"])
            #expect(try await fixture.names("site").isEmpty)
        }
    }

    /// Images take the room the documents leave, newest first, and the rest are known by
    /// name. An image the index holds keeps its place, one with text whatever the room, and
    /// an image past the limit takes room that comes free.
    @Test func imagesTakeTheRoomTheDocumentsLeave() async throws {
        try await withFixture(limits: FolderIndex.Limits(files: 3)) { fixture in
            let old = Date(timeIntervalSince1970: 1_760_000_000)
            try fixture.write("a.txt", "First document.", modified: old)
            try fixture.write("b.txt", "Second document.", modified: old)
            for (name, seconds) in [("older.jpg", 10.0), ("newest.png", 30), ("middle.heic", 20)] {
                try fixture.write(name, "image", modified: old.addingTimeInterval(seconds))
            }
            await fixture.start()
            var rows = try await fixture.rows()
            #expect(rows["newest.png"]?.skip == "waitsForRecognition")
            #expect(rows["middle.heic"]?.skip == "overFileLimit" && rows["older.jpg"]?.skip == "overFileLimit")
            #expect(fixture.index.reports[fixture.alpha]?.reachedFileLimit == true)
            #expect(fixture.index.reports[fixture.alpha]?.nameOnly == 2)

            // Room comes free, and the newest image past the limit takes it.
            try FileManager.default.removeItem(atPath: fixture.folder + "/b.txt")
            await fixture.deliverAndTick(FolderEvents.Changes(removed: [fixture.folder + "/b.txt"]))
            rows = try await fixture.rows()
            #expect(rows["newest.png"]?.skip == "waitsForRecognition" && rows["middle.heic"]?.skip == "waitsForRecognition")
            #expect(rows["older.jpg"]?.skip == "overFileLimit")

            // Documents take the room back. An image with text keeps it, and one that waits
            // gives its place up.
            try await fixture.database.run("UPDATE index_files SET skip = NULL, recognize = 0 WHERE path LIKE '%/middle.heic'")
            try fixture.write("b.txt", "Second document.", modified: old)
            try fixture.write("c.txt", "Third document.", modified: old)
            await fixture.deliverAndTick(FolderEvents.Changes(changed: [fixture.folder + "/b.txt", fixture.folder + "/c.txt"]))
            rows = try await fixture.rows()
            #expect(rows["middle.heic"].map { $0.skip == nil } == true)
            #expect(rows["newest.png"]?.skip == "overFileLimit" && rows["older.jpg"]?.skip == "overFileLimit")
            #expect(fixture.reads.all.allSatisfy { $0.hasSuffix(".txt") })
            try await fixture.expectTablesAgree()
        }
    }

    /// A rename moves a named file's row at once and drops its name entry, which the next
    /// sweep writes again with the new name and folder, without reading the file. A removal
    /// drops both.
    @Test func renamedAndRemovedFilesKeepTheirNamesRight() async throws {
        try await withFixture { fixture in
            try fixture.write("plan.dwg", "drawing")
            try fixture.write("old/site.dwg", "drawing")
            await fixture.start()
            #expect(try await fixture.names("plan") == ["plan.dwg"])
            try FileManager.default.createDirectory(atPath: fixture.folder + "/Lobby", withIntermediateDirectories: true)
            try FileManager.default.moveItem(atPath: fixture.folder + "/plan.dwg", toPath: fixture.folder + "/Lobby/lamps.dwg")
            try FileManager.default.moveItem(atPath: fixture.folder + "/old", toPath: fixture.folder + "/new")
            await fixture.deliver(FolderEvents.Changes(renamed: [
                FolderEvents.Rename(from: fixture.folder + "/plan.dwg", to: fixture.folder + "/Lobby/lamps.dwg"),
                FolderEvents.Rename(from: fixture.folder + "/old", to: fixture.folder + "/new"),
            ]))
            #expect(try await fixture.names("plan").isEmpty)
            #expect(try await fixture.count("SELECT count(*) FROM index_files") == 2)
            await fixture.tick()
            #expect(try await fixture.names("lamps") == ["lamps.dwg"])
            #expect(try await fixture.names("lobby") == ["lamps.dwg"])
            #expect(try await fixture.names("new") == ["site.dwg"])
            #expect(try await fixture.count("SELECT count(*) FROM index_files") == 2)
            try await fixture.expectTablesAgree()

            try FileManager.default.removeItem(atPath: fixture.folder + "/new")
            await fixture.deliver(FolderEvents.Changes(removed: [fixture.folder + "/new"]))
            #expect(try await fixture.names("site").isEmpty)
            #expect(try await fixture.count("SELECT count(*) FROM index_files") == 1)
            try await fixture.expectTablesAgree()
        }
    }

    /// A PDF without a text layer waits for recognition, and a PDF with pages without one
    /// keeps its text and waits for those pages. Sheets and recognized text keep their marks
    /// in the chunks search finds.
    @Test func pagesWithoutTextWaitForRecognition() async throws {
        try await withFixture(read: { url in
            let modified = Date(timeIntervalSince1970: 1_760_000_000)
            switch url.lastPathComponent {
            case "scan.pdf":
                return .success(FileTextResult(pages: [], hiddenRuns: 0, modified: modified, isCut: false, pagesWithoutText: [1, 2]))
            case "mixed.pdf":
                return .success(FileTextResult(
                    pages: [.init(number: 1, text: "Quote for the lobby lamps.")], hiddenRuns: 0, modified: modified, isCut: false, pagesWithoutText: [2]))
            case "budget.xlsx":
                return .success(FileTextResult(
                    pages: [.init(number: nil, text: "# Lamps: Item | Qty\n| Lobby lamps | 12 |", sheet: "Lamps", isStandAlone: true)],
                    hiddenRuns: 0, modified: modified, isCut: false))
            case "read.pdf":
                return .success(FileTextResult(
                    pages: [.init(number: 3, text: "Recognized brass lamps.", isRecognized: true)], hiddenRuns: 0, modified: modified, isCut: false))
            default:
                return await FileTextExtractor().text(of: url)
            }
        }) { fixture in
            for name in ["scan.pdf", "mixed.pdf", "budget.xlsx", "read.pdf"] {
                try fixture.write(name, "x")
            }
            await fixture.start()
            let rows = try await fixture.rows()
            #expect(rows["scan.pdf"]?.skip == "waitsForRecognition" && rows["scan.pdf"]?.recognize == 1)
            #expect(rows["mixed.pdf"].map { $0.skip == nil && $0.recognize == 1 } == true)
            #expect(rows["budget.xlsx"].map { $0.skip == nil && $0.recognize == 0 } == true)
            let report = try #require(fixture.index.reports[fixture.alpha])
            #expect(report.indexed == 3)
            #expect(report.nameOnly == 0)
            #expect(try await fixture.index.skippedFiles(project: fixture.alpha).isEmpty)
            let sheet = try #require(try await fixture.search("lobby lamps 12").first { $0.file.lastPathComponent == "budget.xlsx" })
            #expect(sheet.sheet == "Lamps")
            #expect(sheet.heading == "Lamps: Item | Qty")
            #expect(!sheet.recognized)
            let recognized = try #require(try await fixture.search("brass").first)
            #expect(recognized.recognized && recognized.page == 3 && recognized.sheet == nil)
            try await fixture.expectTablesAgree()
        }
    }

    /// An index 0.6.0 wrote moves to step 6: its PDFs wait for recognition, among them a
    /// scan it held as without text, which only recognition looks at. The first sweep reads
    /// none of the files 0.6.0 read, writes the names of all, and adds the files 0.6.0 did not
    /// list.
    @Test func anIndexFromBeforeNamesGetsThemWithoutReadingItsFilesAgain() async throws {
        let old = Date(timeIntervalSince1970: 1_760_000_000)
        try await withFixture(before: { storage, folder, project in
            let database = try await ProjectsDatabase.open(in: storage, migrations: Array(ProjectsDatabase.migrations.prefix(5)))
            for (name, text, skip) in [("report.pdf", "The print run is 500 calendars.", nil), ("scan.pdf", "", "noText"), ("brief.docx", "灯具采购合同已经签好。", nil)] as [(String, String, String?)] {
                let path = folder + "/" + name
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
                try Data("file \(name)".utf8).write(to: URL(fileURLWithPath: path))
                try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: path)
                let size = Int64("file \(name)".utf8.count)
                try await database.transaction { database in
                    try database.run(
                        "INSERT INTO index_files (project, path, size, modified, skip, hidden_runs, text_bytes, chunks) VALUES (?, ?, ?, ?, ?, 0, ?, ?)",
                        [.text(project.uuidString), .text(path), .integer(size), .real(old.timeIntervalSince1970), skip.map { .text($0) } ?? .null,
                         .integer(Int64(text.utf8.count)), .integer(text.isEmpty ? 0 : 1)])
                    guard !text.isEmpty else { return }
                    let file = database.lastInsertedRow
                    try database.run(
                        "INSERT INTO index_chunks (file, project, page, heading, modified, text, chinese) VALUES (?, ?, NULL, NULL, ?, ?, ?)",
                        [.integer(file), .text(project.uuidString), .real(old.timeIntervalSince1970), .text(text), .integer(ChunkSearch.hasChinese(text) ? 1 : 0)])
                    let chunk = database.lastInsertedRow
                    try database.run(
                        "INSERT INTO index_chunk_words (rowid, name, words) VALUES (?, ?, ?)",
                        [.integer(chunk), .text(ChunkSearch.indexedWords((name as NSString).deletingPathExtension)), .text(ChunkSearch.indexedWords(text))])
                    if ChunkSearch.hasChinese(text) {
                        try database.run(
                            "INSERT INTO index_chunk_trigrams (rowid, name, text) VALUES (?, ?, ?)",
                            [.integer(chunk), .text((name as NSString).deletingPathExtension), .text(text)])
                    }
                }
            }
            await database.close()
        }) { fixture in
            try fixture.write("plan.dwg", "drawing")
            try fixture.write("photo.jpg", "photo")
            await fixture.start()
            #expect(fixture.reads.all.isEmpty)
            let rows = try await fixture.rows()
            #expect(rows["report.pdf"].map { $0.skip == nil && $0.recognize == 1 } == true)
            #expect(rows["scan.pdf"].map { $0.skip == "waitsForRecognition" && $0.recognize == 1 } == true)
            #expect(rows["brief.docx"].map { $0.skip == nil && $0.recognize == 0 } == true)
            #expect(rows["plan.dwg"]?.skip == "unsupportedFormat")
            #expect(rows["photo.jpg"]?.skip == "waitsForRecognition")
            #expect(try await fixture.count("SELECT count(*) FROM index_files WHERE folder IS NULL") == 0)
            #expect(try await fixture.names("report") == ["report.pdf"])
            #expect(try await fixture.names("scan") == ["scan.pdf"])
            #expect(try await fixture.search("calendars").map(\.file.lastPathComponent) == ["report.pdf"])
            #expect(try await fixture.search("灯具采购").map(\.file.lastPathComponent) == ["brief.docx"])
            let report = try #require(fixture.index.reports[fixture.alpha])
            #expect(report.indexed == 2)
            #expect(report.nameOnly == 1)
            try await fixture.expectTablesAgree()
        }
    }

    // MARK: Text recognition

    /// What a stand in for recognition gives back: the pages tried, with their text or none
    /// for a blank page, an image of one frame as page 0.
    private nonisolated static func recognized(_ tried: [(page: Int, text: String?)], isDone: Bool = true, hiddenRuns: Int = 0) -> Result<RecognitionResult, FileSkipReason> {
        var result = RecognitionResult(hiddenRuns: hiddenRuns, isDone: isDone)
        for (page, text) in tried {
            result.tried[page] = text == nil ? .blank : .text
            if let text {
                result.pages.append(FileTextResult.Page(number: page == 0 ? nil : page, text: text, isRecognized: true))
            }
        }
        return .success(result)
    }

    /// The pages recognition tried for a file, with how each went, without the mark of a job
    /// under way.
    private func triedPages(_ name: String, _ fixture: Fixture) async throws -> [Int: String] {
        var pages: [Int: String] = [:]
        for row in try await fixture.database.run(
            "SELECT p.page, p.outcome FROM index_recognition_pages p JOIN index_files f ON f.id = p.file WHERE f.path LIKE ? AND p.page >= 0",
            [.text("%/" + name)]) {
            pages[Int(row[0].integer ?? -1)] = row[1].text
        }
        return pages
    }

    /// A read of PDFs as the sweep gives them: a scan without a text layer, and a PDF with
    /// text and one page without, by name. Any other file is read as it is.
    private nonisolated static func readingScans(_ scans: [String: [Int]], withText: [String: [Int]] = [:]) -> @Sendable (URL) async -> Result<FileTextResult, FileSkipReason> {
        { url in
            let modified = Date(timeIntervalSince1970: 1_760_000_000)
            if let pages = scans[url.lastPathComponent] {
                return .success(FileTextResult(pages: [], hiddenRuns: 0, modified: modified, isCut: false, pagesWithoutText: pages))
            }
            if let pages = withText[url.lastPathComponent] {
                return .success(FileTextResult(
                    pages: [.init(number: 1, text: "Quote for the lobby lamps.")], hiddenRuns: 0, modified: modified, isCut: false, pagesWithoutText: pages))
            }
            return await FileTextExtractor().text(of: url)
        }
    }

    /// Recognition starts once the sweep read the documents, PDFs first and the newest
    /// first, then images. Recognized text is found by search, marked as recognized, with
    /// its page, and the pages tried are kept with how they went. A later sweep reads
    /// nothing again and recognizes nothing again.
    @Test func recognitionReadsWhatWaitsOnceTheSweepIsDone() async throws {
        let order = Mutex<[String]>([])
        let read = Self.readingScans(["scan.pdf": [1, 2]], withText: ["mixed.pdf": [2]])
        try await withFixture(read: { url in
            order.withLock { $0.append("read " + url.lastPathComponent) }
            return await read(url)
        }, recognize: { job, _ in
            order.withLock { $0.append("recognize " + job.file.lastPathComponent) }
            switch job.file.lastPathComponent {
            case "scan.pdf": return Self.recognized([(1, "灯具报价单 HR-558120"), (2, nil)])
            case "mixed.pdf": return Self.recognized([(2, "Recognized delivery in week 47")])
            default: return Self.recognized([(0, "Brass lamps for the lobby")])
            }
        }) { fixture in
            let old = Date(timeIntervalSince1970: 1_760_000_000)
            try fixture.write("notes.txt", "The print run is 500 calendars.", modified: old)
            try fixture.write("scan.pdf", "x", modified: old)
            try fixture.write("mixed.pdf", "x", modified: old.addingTimeInterval(60))
            try fixture.write("sign.jpg", "x", modified: old.addingTimeInterval(120))
            await fixture.start()
            #expect(order.withLock { $0 }.suffix(3) == ["recognize mixed.pdf", "recognize scan.pdf", "recognize sign.jpg"])
            #expect(order.withLock { $0 }.prefix(3).allSatisfy { $0.hasPrefix("read ") })
            #expect(fixture.jobs.all.withLock { $0 }.allSatisfy { $0.done.isEmpty && $0.pages == FolderIndex.recognitionPages })
            let rows = try await fixture.rows()
            #expect(rows.values.allSatisfy { $0.skip == nil && $0.recognize == 0 })

            let sign = try #require(try await fixture.search("brass").first)
            #expect(sign.file.lastPathComponent == "sign.jpg" && sign.recognized && sign.page == nil)
            let mixed = try #require(try await fixture.search("delivery").first)
            #expect(mixed.file.lastPathComponent == "mixed.pdf" && mixed.recognized && mixed.page == 2)
            let scan = try #require(try await fixture.search("报价单").first)
            #expect(scan.file.lastPathComponent == "scan.pdf" && scan.recognized && scan.page == 1)
            #expect(try await fixture.search("lobby lamps").first.map { !$0.recognized } == true)
            #expect(try await triedPages("scan.pdf", fixture) == [1: "text", 2: "blank"])
            #expect(try await triedPages("sign.jpg", fixture) == [0: "text"])

            let report = try #require(fixture.index.reports[fixture.alpha])
            #expect(report.indexed == 4 && report.nameOnly == 0)
            #expect(report.recognitionLeft == 0 && report.recognitionPause == nil && !report.isIndexing)
            try await fixture.expectTablesAgree()

            await fixture.deliverAndTick(FolderEvents.Changes(mustSweep: true))
            #expect(fixture.jobs.count == 3)
            #expect(fixture.reads.all.count == 3)
        }
    }

    /// Blank pages are kept as tried, so a scan whose pages hold nothing moves on and ends as
    /// holding no text, and an image without text says so. Neither is recognized again.
    @Test func blankPagesAreKeptSoTheFileMovesOn() async throws {
        try await withFixture(read: Self.readingScans(["scan.pdf": [1, 2, 3]]), recognize: { job, _ in
            switch (job.file.lastPathComponent, job.done) {
            case ("scan.pdf", []): Self.recognized([(1, nil), (2, nil)], isDone: false)
            case ("scan.pdf", [1, 2]): Self.recognized([(3, nil)])
            case ("photo.jpg", []): Self.recognized([(0, nil)])
            default: .failure(.unreadable)
            }
        }) { fixture in
            try fixture.write("scan.pdf", "x")
            try fixture.write("photo.jpg", "x")
            await fixture.start()
            #expect(fixture.jobs.names == ["scan.pdf", "scan.pdf", "photo.jpg"])
            let rows = try await fixture.rows()
            #expect(rows["scan.pdf"].map { $0.skip == "noText" && $0.recognize == 0 } == true)
            #expect(rows["photo.jpg"].map { $0.skip == "imageWithoutText" && $0.recognize == 0 } == true)
            #expect(try await triedPages("scan.pdf", fixture) == [1: "blank", 2: "blank", 3: "blank"])
            let report = try #require(fixture.index.reports[fixture.alpha])
            #expect(report.indexed == 0 && report.nameOnly == 2 && report.recognitionLeft == 0)
            // A scan without text is worth telling, an image without text is only counted.
            #expect(try await fixture.index.skippedFiles(project: fixture.alpha).map(\.reason) == [.noText])
            await fixture.deliverAndTick(FolderEvents.Changes(mustSweep: true))
            #expect(fixture.jobs.count == 3)
        }
    }

    /// A page that ran out of time is kept as timed out and the file moves on. A file whose
    /// every page ran out of time is too slow, and one that has text keeps it.
    @Test func timedOutPagesAreKeptAndATooSlowFileStopsWaiting() async throws {
        try await withFixture(read: Self.readingScans(["scan.pdf": [1, 2]], withText: ["mixed.pdf": [2]]), recognize: { job, _ in
            switch job.file.lastPathComponent {
            case "scan.pdf":
                var result = RecognitionResult(isDone: true)
                result.tried = [1: .timedOut, 2: .text]
                result.pages = [FileTextResult.Page(number: 2, text: "Lamps arrive in week 47", isRecognized: true)]
                return .success(result)
            default: return .failure(.tooSlow)
            }
        }) { fixture in
            for name in ["scan.pdf", "mixed.pdf", "slow.png"] {
                try fixture.write(name, "x")
            }
            await fixture.start()
            let rows = try await fixture.rows()
            #expect(rows["scan.pdf"].map { $0.skip == nil && $0.recognize == 0 } == true)
            #expect(try await triedPages("scan.pdf", fixture) == [1: "timedOut", 2: "text"])
            #expect(rows["mixed.pdf"].map { $0.skip == nil && $0.recognize == 0 } == true)
            #expect(rows["slow.png"].map { $0.skip == "tooSlow" && $0.recognize == 0 } == true)
            #expect(try await fixture.index.skippedFiles(project: fixture.alpha).map(\.url.lastPathComponent) == ["slow.png"])
            #expect(try await fixture.search("lamps").map(\.file.lastPathComponent).contains("scan.pdf"))
            #expect(fixture.index.reports[fixture.alpha]?.indexed == 2)
        }
    }

    /// A file none of whose pages could be read, such as an image whose data is broken, is
    /// unreadable and listed with why, also when its pages failed in two jobs. A scan with a
    /// blank page among its failed ones holds no text.
    @Test func aFileWhosePagesAllFailedIsUnreadable() async throws {
        try await withFixture(read: Self.readingScans(["broken.pdf": [1, 2], "scan.pdf": [1, 2]]), recognize: { job, _ in
            var result = RecognitionResult(isDone: true)
            switch (job.file.lastPathComponent, job.done) {
            case ("broken.pdf", []):
                result.tried = [1: .failed]
                result.isDone = false
            case ("broken.pdf", _): result.tried = [2: .failed]
            case ("scan.pdf", _): result.tried = [1: .blank, 2: .failed]
            default: result.tried = [0: .failed]
            }
            return .success(result)
        }) { fixture in
            for name in ["broken.pdf", "scan.pdf", "photo.jpg"] {
                try fixture.write(name, "x")
            }
            await fixture.start()
            #expect(fixture.jobs.names.sorted() == ["broken.pdf", "broken.pdf", "photo.jpg", "scan.pdf"])
            let rows = try await fixture.rows()
            #expect(rows["broken.pdf"].map { $0.skip == "unreadable" && $0.recognize == 0 } == true)
            #expect(rows["photo.jpg"].map { $0.skip == "unreadable" && $0.recognize == 0 } == true)
            #expect(rows["scan.pdf"].map { $0.skip == "noText" && $0.recognize == 0 } == true)
            let skipped = try await fixture.index.skippedFiles(project: fixture.alpha)
            #expect(skipped.map(\.url.lastPathComponent) == ["broken.pdf", "photo.jpg", "scan.pdf"])
            #expect(skipped.map(\.reason) == [.unreadable, .unreadable, .noText])
            let report = try #require(fixture.index.reports[fixture.alpha])
            #expect(report.indexed == 0 && report.nameOnly == 3 && report.recognitionLeft == 0)
        }
    }

    /// The pages tried are kept as each job ends, so after a restart recognition goes on
    /// where it stopped. The page under way at the stop was not kept and is read again.
    @Test func aRestartGoesOnWhereRecognitionStopped() async throws {
        let hold = TextRecognitionTests.Hold()
        try await withFixture(read: Self.readingScans(["scan.pdf": [1, 2, 3, 4, 5]]), recognize: { job, _ in
            guard job.done.isEmpty else {
                // The second job runs until Orra quits.
                await hold.untilCancelled()
                return .success(RecognitionResult())
            }
            return Self.recognized([(1, "Page one of the scan"), (2, nil)], isDone: false)
        }) { fixture in
            try fixture.write("scan.pdf", "x")
            fixture.index.start(project: fixture.alpha, folders: [fixture.folderURL])
            await hold.untilBegun()
            #expect(try await triedPages("scan.pdf", fixture) == [1: "text", 2: "blank"])

            fixture.restart { job, _ in
                job.done == [1, 2] ? Self.recognized([(3, "Page three"), (4, nil), (5, "Page five")]) : .failure(.unreadable)
            }
            #expect(hold.cancelled == 1)
            await fixture.start()
            #expect(fixture.jobs.all.withLock { $0.map(\.done) } == [[], [1, 2], [1, 2]])
            #expect(fixture.reads.all == ["scan.pdf"])
            #expect(try await triedPages("scan.pdf", fixture) == [1: "text", 2: "blank", 3: "text", 4: "blank", 5: "text"])
            let rows = try await fixture.rows()
            #expect(rows["scan.pdf"].map { $0.skip == nil && $0.recognize == 0 } == true)
            #expect(try await fixture.search("page").map(\.page).sorted { ($0 ?? 0) < ($1 ?? 0) } == [1, 3, 5])
            // The job the stop ended, and the one after the restart, took their marks away.
            #expect(try await fixture.count("SELECT count(*) FROM index_recognition_pages WHERE page < 0") == 0)
            try await fixture.expectTablesAgree()
        }
    }

    /// The press of a key stops the page under way, which is read again once the dictation
    /// ends, and nothing is written while it runs.
    @Test func aKeyPressStopsThePageUnderWayWhichIsReadAgain() async throws {
        let hold = TextRecognitionTests.Hold()
        let dictation = Dictation()
        try await withFixture(dictation: dictation, recognize: { job, _ in
            if hold.cancelled == 0 {
                await hold.untilCancelled()
                return .success(RecognitionResult())
            }
            return Self.recognized([(0, "Brass lamps")])
        }) { fixture in
            try fixture.write("sign.png", "x")
            fixture.index.start(project: fixture.alpha, folders: [fixture.folderURL])
            await hold.untilBegun()
            fixture.dictating = true
            fixture.index.interruptRecognition()
            var chunksWhileDictating: Int64 = -1
            fixture.onSleep = { [unowned fixture] in
                chunksWhileDictating = max(chunksWhileDictating, (try? await fixture.count("SELECT count(*) FROM index_chunks")) ?? -1)
                if fixture.sleeps == 3 {
                    fixture.dictating = false
                }
            }
            // The page holds until it is stopped, so if the key press did not stop it, this
            // wait fails.
            let idle = Task { await fixture.index.waitUntilIdle() }
            try await waitUntilEnded(idle)
            #expect(hold.cancelled == 1)
            #expect(chunksWhileDictating == 0)
            #expect(fixture.jobs.all.withLock { $0.map(\.done) } == [[], []])
            #expect(try await fixture.search("brass").count == 1)
            #expect(try await triedPages("sign.png", fixture) == [0: "text"])
        }
    }

    /// Each pause holds recognition before its first page. A short one only delays it,
    /// without a word on the page. A lasting one ends the pass, the page says why, and the
    /// next tick of the timer after it ends goes on.
    @Test(arguments: [FolderIndex.RecognitionPause.captions, .request, .memory, .lowPower, .heat])
    func eachPauseHoldsRecognition(_ reason: FolderIndex.RecognitionPause) async throws {
        let pause = Pause(reason)
        let pausedAtAJob = Mutex(false)
        try await withFixture(recognize: { _, mayGoOn in
            pausedAtAJob.withLock { $0 = $0 || pause.now != nil }
            return await mayGoOn() ? Self.recognized([(0, "Brass lamps")]) : .success(RecognitionResult())
        }, pause: pause) { fixture in
            try fixture.write("sign.png", "x")
            if reason.isLasting {
                await fixture.start()
                #expect(fixture.jobs.count == 0)
                #expect(fixture.index.reports[fixture.alpha]?.recognitionPause == reason)
                #expect(fixture.index.reports[fixture.alpha]?.recognitionLeft == 1)
                pause.now = nil
                await fixture.tick()
            } else {
                fixture.onSleep = { [unowned fixture] in
                    if fixture.sleeps == 3 {
                        pause.now = nil
                    }
                }
                await fixture.start()
                #expect(fixture.sleeps >= 3)
            }
            #expect(!pausedAtAJob.withLock { $0 })
            #expect(fixture.jobs.count == 1)
            let report = try #require(fixture.index.reports[fixture.alpha])
            #expect(report.recognitionLeft == 0 && report.recognitionPause == nil && report.indexed == 1)
        }
    }

    /// The job asks before every page whether it may go on, so a change of the folders that
    /// comes between two pages, here a rename, or a pause that begins then, ends the job
    /// there. The page it read is kept, the change is taken in or the pause passes, and the
    /// next job goes on with the pages left, at the file's new path after a rename.
    @Test(arguments: [true, false])
    func aJobStopsBetweenPagesForAChangeOrAPause(renames: Bool) async throws {
        let gate = Gate()
        let answers = Mutex<[Bool]>([])
        let pause = Pause()
        try await withFixture(read: Self.readingScans(["scan.pdf": [1, 2, 3]]), recognize: { job, mayGoOn in
            guard job.done.isEmpty else { return Self.recognized([(2, "Page two"), (3, "Page three")]) }
            guard await mayGoOn() else { return .success(RecognitionResult()) }
            // Page 1 is read. The test changes the folder or starts a pause before page 2.
            await gate.wait()
            let mayRead = await mayGoOn()
            answers.withLock { $0.append(mayRead) }
            return mayRead
                ? Self.recognized([(1, "Page one"), (2, "Page two"), (3, "Page three")])
                : Self.recognized([(1, "Page one")], isDone: false)
        }, pause: pause) { fixture in
            try fixture.write("scan.pdf", "x")
            fixture.onSleep = { [unowned fixture] in
                if fixture.sleeps == 2 {
                    pause.now = nil
                }
            }
            fixture.index.start(project: fixture.alpha, folders: [fixture.folderURL])
            await gate.untilARead()
            if renames {
                try FileManager.default.moveItem(atPath: fixture.folder + "/scan.pdf", toPath: fixture.folder + "/quote.pdf")
                // The index takes the change in on the main actor before the job asks again,
                // since that comes after it.
                fixture.deliveries.last?(FolderEvents.Changes(renamed: [
                    FolderEvents.Rename(from: fixture.folder + "/scan.pdf", to: fixture.folder + "/quote.pdf"),
                ]))
            } else {
                pause.now = .captions
            }
            gate.open()
            await fixture.index.waitUntilIdle()
            let name = renames ? "quote.pdf" : "scan.pdf"
            #expect(answers.withLock { $0 } == [false])
            #expect(fixture.jobs.all.withLock { $0.map(\.done) } == [[], [1]])
            #expect(fixture.jobs.names == ["scan.pdf", name])
            #expect(fixture.reads.all == ["scan.pdf"])
            #expect(try await triedPages(name, fixture) == [1: "text", 2: "text", 3: "text"])
            #expect(try await fixture.rows()[name].map { $0.skip == nil && $0.recognize == 0 } == true)
            try await fixture.expectTablesAgree()
        }
    }

    /// A pause that begins during a page stops that page within a poll of the clock, and the
    /// page is read again after the pause.
    @Test func aPauseThatBeginsDuringAPageStopsIt() async throws {
        let hold = TextRecognitionTests.Hold()
        let pause = Pause()
        try await withFixture(recognize: { _, _ in
            if hold.cancelled == 0 {
                await hold.untilCancelled()
                return .success(RecognitionResult())
            }
            return Self.recognized([(0, "Brass lamps")])
        }, pause: pause) { fixture in
            try fixture.write("sign.png", "x")
            fixture.onSleep = { [unowned fixture] in
                if fixture.sleeps == 2 {
                    pause.now = nil
                }
            }
            fixture.index.start(project: fixture.alpha, folders: [fixture.folderURL])
            await hold.untilBegun()
            pause.now = .captions
            // The page holds until it is stopped, so if the pause did not stop it, this wait
            // fails.
            let idle = Task { await fixture.index.waitUntilIdle() }
            try await waitUntilEnded(idle)
            #expect(hold.cancelled == 1)
            #expect(fixture.jobs.count == 2)
            #expect(try await fixture.search("brass").count == 1)
        }
    }

    /// A file that changed after the sweep gives nothing, and waits for the sweep that reads
    /// it again. Its new version starts with no page tried.
    @Test func aFileThatChangedWaitsForTheNextSweep() async throws {
        try await withFixture(recognize: { job, _ in
            job.size == 1 ? .success(RecognitionResult(fileChanged: true)) : Self.recognized([(0, "Brass lamps")])
        }) { fixture in
            let old = Date(timeIntervalSince1970: 1_760_000_000)
            try fixture.write("sign.png", "x", modified: old)
            await fixture.start()
            #expect(fixture.jobs.count == 1)
            #expect(try await fixture.rows()["sign.png"]?.skip == "waitsForRecognition")
            #expect(fixture.index.reports[fixture.alpha]?.recognitionLeft == 0)
            #expect(fixture.index.isIdle)

            try fixture.write("sign.png", "new picture", modified: old.addingTimeInterval(60))
            await fixture.deliverAndTick(FolderEvents.Changes(changed: [fixture.folder + "/sign.png"]))
            #expect(fixture.jobs.all.withLock { $0.map(\.size) } == [1, 11])
            #expect(try await fixture.rows()["sign.png"].map { $0.skip == nil && $0.recognize == 0 } == true)
            #expect(try await triedPages("sign.png", fixture) == [0: "text"])
            try await fixture.expectTablesAgree()
        }
    }

    /// A file recognition cannot read now, such as one without access, waits for the next
    /// sweep, and the counts of what waits leave it out until then. An image is listed with
    /// why. A PDF whose text the index holds counts among the files with text, as before, and
    /// not as skipped too.
    @Test func aFileThatCannotBeReadNowWaitsForTheNextSweep() async throws {
        try await withFixture(read: Self.readingScans([:], withText: ["mixed.pdf": [2]]), recognize: { _, _ in .failure(.noAccess) }) { fixture in
            try fixture.write("sign.png", "x")
            try fixture.write("mixed.pdf", "x")
            await fixture.start()
            #expect(fixture.jobs.names == ["mixed.pdf", "sign.png"])
            let rows = try await fixture.rows()
            #expect(rows["sign.png"]?.skip == "waitsForRecognition")
            #expect(rows["mixed.pdf"].map { $0.skip == nil && $0.recognize == 1 } == true)
            let report = try #require(fixture.index.reports[fixture.alpha])
            #expect(report.skipped == [.noAccess: 1] && report.recognitionLeft == 0)
            #expect(report.indexed == 1 && report.nameOnly == 0)
            let skipped = try await fixture.index.skippedFiles(project: fixture.alpha)
            #expect(skipped.map(\.url.lastPathComponent) == ["sign.png"] && skipped.map(\.reason) == [.noAccess])
            await fixture.tick()
            #expect(fixture.jobs.count == 2)
            await fixture.deliverAndTick(FolderEvents.Changes(mustSweep: true))
            #expect(fixture.jobs.count == 4)
        }
    }

    /// A result that cannot be written, as on a full disk, leaves its file until the next
    /// sweep, so the pass never reads the same file again and again. So does a mark of a job
    /// that cannot be written, and then the job does not run.
    @Test func aResultThatCannotBeWrittenWaitsForTheNextSweep() async throws {
        try await withFixture(recognize: { _, _ in Self.recognized([(0, "Brass lamps")]) }) { fixture in
            let pages = "CREATE TRIGGER refuse BEFORE INSERT ON index_recognition_pages WHEN NEW.page >= 0 BEGIN SELECT RAISE(ABORT, 'refused'); END"
            try await fixture.database.run(pages)
            try fixture.write("sign.png", "x")
            await fixture.start()
            #expect(fixture.jobs.count == 1)
            #expect(try await fixture.rows()["sign.png"]?.skip == "waitsForRecognition")
            #expect(try await fixture.search("brass").isEmpty)
            #expect(fixture.index.reports[fixture.alpha]?.recognitionLeft == 0)
            #expect(try await fixture.count("SELECT count(*) FROM index_recognition_pages") == 0)

            try await fixture.database.run("DROP TRIGGER refuse")
            try await fixture.database.run(pages.replacingOccurrences(of: "NEW.page >= 0", with: "NEW.page < 0"))
            await fixture.deliverAndTick(FolderEvents.Changes(mustSweep: true))
            #expect(fixture.jobs.count == 1)
            #expect(fixture.index.reports[fixture.alpha]?.recognitionLeft == 0)

            try await fixture.database.run("DROP TRIGGER refuse")
            await fixture.deliverAndTick(FolderEvents.Changes(mustSweep: true))
            #expect(fixture.jobs.count == 2)
            #expect(try await fixture.search("brass").count == 1)
            #expect(try await triedPages("sign.png", fixture) == [0: "text"])
        }
    }

    /// A job is marked under way from before it opens its file until it ends, so a job that
    /// never ends, as when reading the file ends Orra, leaves its mark. A file with such a
    /// mark is read once more, marked again, and one whose last two jobs did not end is given
    /// up as unreadable without being read, so a file that ends Orra is not read at every
    /// launch. It stays unreadable through the sweeps that follow, until it changes, and its
    /// new version is read like any file. The marks of the jobs that ended are gone.
    @Test func aFileWhoseJobsDidNotEndIsReadOnceMoreAndThenGivenUp() async throws {
        let database = Mutex<ProjectsDatabase?>(nil)
        let marks = Mutex<[String: [String]]>([:])
        let pause = Pause(.lowPower)
        try await withFixture(read: Self.readingScans(["scan.pdf": [1]]), recognize: { job, _ in
            if let database = database.withLock({ $0 }) {
                let rows = (try? await database.run(
                    "SELECT p.outcome FROM index_recognition_pages p JOIN index_files f ON f.id = p.file WHERE p.page = ? AND f.path = ?",
                    [.integer(Int64(FolderIndex.jobMarkPage)), .text(job.file.path)])) ?? []
                let outcomes = rows.compactMap { $0.first?.text }
                marks.withLock { $0[job.file.lastPathComponent] = outcomes }
            }
            return Self.recognized([(job.kind == .pdf ? 1 : 0, "Brass lamps")])
        }, pause: pause) { fixture in
            database.withLock { $0 = fixture.database }
            for name in ["scan.pdf", "sign.png", "photo.jpg"] {
                try fixture.write(name, "x")
            }
            // Recognition waits, as in Low Power Mode, while the marks of jobs that did not
            // end are written as such jobs leave them.
            await fixture.start()
            for (name, mark) in [("scan.pdf", FolderIndex.JobMark.underWay), ("photo.jpg", .underWayAgain)] {
                try await fixture.database.run(
                    "INSERT INTO index_recognition_pages (file, page, size, modified, outcome) SELECT id, ?, size, modified, ? FROM index_files WHERE path = ?",
                    [.integer(Int64(FolderIndex.jobMarkPage)), .text(mark.rawValue), .text(fixture.folder + "/" + name)])
            }
            pause.now = nil
            await fixture.tick()
            #expect(fixture.jobs.names == ["scan.pdf", "sign.png"])
            #expect(marks.withLock { $0 } == ["scan.pdf": [FolderIndex.JobMark.underWayAgain.rawValue], "sign.png": [FolderIndex.JobMark.underWay.rawValue]])
            let rows = try await fixture.rows()
            #expect(rows["scan.pdf"].map { $0.skip == nil && $0.recognize == 0 } == true)
            #expect(rows["sign.png"].map { $0.skip == nil && $0.recognize == 0 } == true)
            #expect(rows["photo.jpg"].map { $0.skip == "unreadable" && $0.recognize == 0 } == true)
            #expect(try await triedPages("scan.pdf", fixture) == [1: "text"])
            #expect(try await triedPages("sign.png", fixture) == [0: "text"])
            // Only the mark of the file given up stays.
            #expect(try await fixture.count("SELECT count(*) FROM index_recognition_pages WHERE page < 0") == 1)
            #expect(try await fixture.index.skippedFiles(project: fixture.alpha).map(\.reason) == [.unreadable])
            try await fixture.expectTablesAgree()

            // A sweep leaves the file given up as it is.
            await fixture.deliverAndTick(FolderEvents.Changes(mustSweep: true))
            #expect(fixture.jobs.names == ["scan.pdf", "sign.png"])
            #expect(try await fixture.rows()["photo.jpg"].map { $0.skip == "unreadable" && $0.recognize == 0 } == true)

            // Once it changes, its new version is read, and its old mark no longer counts.
            try fixture.write("photo.jpg", "a new photo")
            await fixture.deliverAndTick(FolderEvents.Changes(changed: [fixture.folder + "/photo.jpg"]))
            #expect(fixture.jobs.names == ["scan.pdf", "sign.png", "photo.jpg"])
            #expect(marks.withLock { $0["photo.jpg"] } == [FolderIndex.JobMark.underWay.rawValue])
            #expect(try await fixture.rows()["photo.jpg"].map { $0.skip == nil && $0.recognize == 0 } == true)
            #expect(try await triedPages("photo.jpg", fixture) == [0: "text"])
            #expect(try await fixture.count("SELECT count(*) FROM index_recognition_pages WHERE page < 0") == 0)
            #expect(try await fixture.index.skippedFiles(project: fixture.alpha).isEmpty)
            try await fixture.expectTablesAgree()
        }
    }

    /// Forgetting a project while a page of it is read stops that page, waits for it, and
    /// removes everything, the pages tried included.
    @Test func forgetStopsThePageUnderWayAndRemovesAll() async throws {
        let hold = TextRecognitionTests.Hold()
        try await withFixture(read: Self.readingScans(["scan.pdf": [1, 2, 3]]), recognize: { job, _ in
            guard job.done.isEmpty else {
                await hold.untilCancelled()
                return .success(RecognitionResult())
            }
            return Self.recognized([(1, "Page one")], isDone: false)
        }) { fixture in
            try fixture.write("scan.pdf", "x")
            fixture.index.start(project: fixture.alpha, folders: [fixture.folderURL])
            await hold.untilBegun()
            // The page holds until it is stopped, so if the forget waited for it without
            // stopping it, this wait fails.
            let forgetting = Task { try await fixture.index.forget(project: fixture.alpha) }
            try await waitUntilEnded(forgetting)
            try await forgetting.value
            #expect(hold.cancelled == 1)
            #expect(try await fixture.count("SELECT count(*) FROM index_files") == 0)
            #expect(try await fixture.count("SELECT count(*) FROM index_recognition_pages") == 0)
            try await fixture.expectTablesAgree()
            #expect(fixture.index.isIdle)
        }
    }

    /// Once a project's text reaches its limit, recognition of the project stops, and the
    /// page says the limit was reached rather than counting what waits.
    @Test func theTextLimitStopsRecognition() async throws {
        try await withFixture(limits: FolderIndex.Limits(textBytes: 20), recognize: { _, _ in Self.recognized([(0, "Brass lamps")]) }) { fixture in
            try fixture.write("notes.txt", "The print run is 500 calendars.")
            try fixture.write("sign.png", "x")
            await fixture.start()
            #expect(fixture.jobs.count == 0)
            let report = try #require(fixture.index.reports[fixture.alpha])
            #expect(report.reachedTextLimit && report.recognitionLeft == 0)
            #expect(try await fixture.rows()["sign.png"]?.skip == "waitsForRecognition")
        }
    }
}
