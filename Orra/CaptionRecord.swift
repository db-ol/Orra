import Foundation

/// What Save Captions… writes: the final sentences of the meeting as plain text with the
/// time each was heard, or as SubRip subtitles, each translation next to its original,
/// whatever the window shows. The contents are pure, so tests check them without a file.
/// Only CaptionWindow calls `write`, with the file the user picked in the save panel.
nonisolated enum CaptionRecord {
    static let formatKey = "captionSaveFormat"

    /// The format chosen last in the save panel, plain text while none was chosen.
    static func loadFormat(from defaults: UserDefaults = .standard) -> FileTranscript.Kind {
        defaults.string(forKey: formatKey) == FileTranscript.Kind.subtitles.pathExtension ? .subtitles : .text
    }

    static func saveFormat(_ kind: FileTranscript.Kind, to defaults: UserDefaults = .standard) {
        defaults.set(kind.pathExtension, forKey: formatKey)
    }

    /// The width of a time in front of a sentence, "[HH:mm:ss] ", by which a translation
    /// is indented under its original.
    static let timeWidth = 11

    /// The contents of a file of `kind`, ending with a line break. `limit`, the number of
    /// sentences captions keep, adds the note that the oldest were dropped to stay within
    /// it, and nil leaves it out. Times are written in `timeZone`.
    static func contents(of transcript: CaptionTranscript, droppedBeyond limit: Int?, as kind: FileTranscript.Kind, timeZone: TimeZone = .current) -> String {
        switch kind {
        case .text: text(of: transcript, droppedBeyond: limit, timeZone: timeZone)
        case .subtitles: subtitles(of: transcript)
        }
    }

    /// Plain text: a line with the date and the times of the first and the last sentence,
    /// then each sentence with the time it was heard in front of it, as [HH:mm:ss], and its
    /// translation under it. A blank line goes between sentences when any of them has a
    /// translation, and none when they are originals only.
    static func text(of transcript: CaptionTranscript, droppedBeyond limit: Int?, timeZone: TimeZone = .current) -> String {
        let calendar = gregorian(in: timeZone)
        var lines = [header(of: transcript, calendar: calendar)]
        if let limit {
            lines.append(String(localized: "Orra keeps the last \(limit) sentences."))
        }
        lines.append("")
        let bilingual = transcript.sentences.contains { $0.translatedText != nil }
        let blocks = transcript.sentences.map { sentence in
            let time = sentence.heardAt.map { "[\(clock($0, calendar: calendar))] " } ?? ""
            var block = time + sentence.original
            if let translation = sentence.translatedText {
                block += "\n" + String(repeating: " ", count: time.count) + translation
            }
            return block
        }
        lines.append(blocks.joined(separator: bilingual ? "\n\n" : "\n"))
        return lines.joined(separator: "\n") + "\n"
    }

    /// SubRip, timed by where each sentence starts and ends in the audio captions took
    /// in. Originals alone are laid out as Transcribe File lays out its segments. A
    /// sentence with a translation is one subtitle: the lines of its original, then those
    /// of its translation. Each subtitle shows for at least a second when the pause after
    /// it has the room, and never goes back in time.
    static func subtitles(of transcript: CaptionTranscript) -> String {
        let segments = transcript.sentences.map { FileTranscriptSegment(id: $0.id, start: $0.start, end: max($0.end, $0.start), text: $0.original) }
        guard transcript.sentences.contains(where: { $0.translatedText != nil }) else {
            return FileTranscript.contents(of: segments, as: .subtitles)
        }
        let list = zip(transcript.sentences, segments).flatMap { sentence, segment -> [FileTranscript.Subtitle] in
            guard let translation = sentence.translatedText else {
                return FileTranscript.subtitles(of: segment)
            }
            let lines = FileTranscript.lines(of: sentence.original) + FileTranscript.lines(of: translation)
            return lines.isEmpty ? [] : [FileTranscript.Subtitle(start: segment.start, end: segment.end, lines: lines)]
        }
        let body = FileTranscript.subRip(FileTranscript.lengthened(list))
        return body.isEmpty || body.hasSuffix("\n") ? body : body + "\n"
    }

    /// The name the save panel offers, such as "Captions 2026-12-10 14.03.txt", from the
    /// time of the first sentence. A dot between the hours and the minutes, since Finder
    /// shows a colon as a slash.
    static func suggestedName(start: Date, as kind: FileTranscript.Kind, timeZone: TimeZone = .current) -> String {
        let parts = gregorian(in: timeZone).dateComponents([.year, .month, .day, .hour, .minute], from: start)
        let stamp = String(format: "%04d-%02d-%02d %02d.%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0, parts.hour ?? 0, parts.minute ?? 0)
        return String(localized: "Captions \(stamp)") + "." + kind.pathExtension
    }

    /// Writes the contents to the file the user chose, at once or not at all. Throws when
    /// it cannot be written.
    static func write(_ transcript: CaptionTranscript, droppedBeyond limit: Int?, as kind: FileTranscript.Kind, to url: URL) throws {
        let data = Data(contents(of: transcript, droppedBeyond: limit, as: kind).utf8)
        try data.write(to: url, options: .atomic)
    }

    /// "Live Captions, 2026-12-10 14:03 to 14:41", with the second date only when the
    /// meeting went past midnight. Without times, "Live Captions" alone.
    private static func header(of transcript: CaptionTranscript, calendar: Calendar) -> String {
        let times = transcript.sentences.compactMap(\.heardAt)
        guard let first = times.min(), let last = times.max() else {
            return String(localized: "Live Captions")
        }
        let start = day(first, calendar: calendar) + " " + minute(first, calendar: calendar)
        let end = calendar.isDate(first, inSameDayAs: last) ? minute(last, calendar: calendar) : day(last, calendar: calendar) + " " + minute(last, calendar: calendar)
        return String(localized: "Live Captions, \(start) to \(end)")
    }

    private static func gregorian(in timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    /// yyyy-MM-dd, the same in every language.
    private static func day(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// HH:mm, on the 24 hour clock.
    private static func minute(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }

    /// HH:mm:ss, on the 24 hour clock, so the times line up and can be searched.
    private static func clock(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.hour, .minute, .second], from: date)
        return String(format: "%02d:%02d:%02d", parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    }
}
