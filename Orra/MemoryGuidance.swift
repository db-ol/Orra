import Foundation
import SwiftUI

/// The notes in Settings that say what Orra's models take of this Mac's memory, on a Mac
/// with 16 GB or less. A Mac with more gets none. The numbers are the highest footprints
/// measured with the models of this version, see docs/asr-baseline.md: about 7 GB during a
/// dictation with the speech model and the cleanup model, and about 9 GB while the voice
/// model speaks next to both. A change of model must change them, here and in the user
/// guides.
nonisolated enum MemoryGuidance {
    /// Under Clean Up Text on the Dictation page and on the Translation page, on a Mac
    /// with less than 16 GB: what cleanup, Polish and Translation cost, which share one
    /// model.
    static func textModel(memory: UInt64) -> String? {
        guard MacMemory.size(of: memory) == .small else { return nil }
        return String(localized: "This Mac has \(CleanupDefault.gigabytes(memory)) GB of memory. With cleanup, Polish or Translation on, Orra uses up to about 7 GB while you dictate, so other apps may slow down.")
    }

    /// Under Speak translations to others on the Meeting Interpretation page, on a Mac
    /// with 16 GB or less: what the voice model costs next to the two others.
    static func speakTranslations(memory: UInt64) -> String? {
        let gigabytes = CleanupDefault.gigabytes(memory)
        switch MacMemory.size(of: memory) {
        case .small:
            return String(localized: "With Speak translations to others on, Orra uses up to about 9 GB of memory, and this Mac has \(gigabytes) GB. Expect long waits, and other apps may stall.")
        case .medium:
            return String(localized: "With Speak translations to others on, Orra uses up to about 9 GB of this Mac's \(gigabytes) GB of memory. Close the apps you do not need during a meeting.")
        case .large:
            return nil
        }
    }
}

extension EnvironmentValues {
    /// The memory the pages of Settings go by for their notes. Tests pass other sizes.
    @Entry var macMemory: UInt64 = MacMemory.physical
}
