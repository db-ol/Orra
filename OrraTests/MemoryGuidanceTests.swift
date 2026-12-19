import Foundation
import Testing
@testable import Orra

/// The notes in Settings about memory, see MemoryGuidance.
struct MemoryGuidanceTests {
    private static let gigabyte: UInt64 = 1 << 30

    /// A Mac with more than 16 GB reads no note anywhere.
    @Test(arguments: [18, 24, 32, 48, 64] as [UInt64])
    func aLargeMacGetsNoNote(_ gigabytes: UInt64) {
        #expect(MemoryGuidance.textModel(memory: gigabytes * Self.gigabyte) == nil)
        #expect(MemoryGuidance.speakTranslations(memory: gigabytes * Self.gigabyte) == nil)
    }

    /// A Mac with 8 GB reads what the cleanup model and the voice model cost.
    @Test func aSmallMacReadsWhatTheModelsCost() {
        #expect(MemoryGuidance.textModel(memory: 8 * Self.gigabyte) == "This Mac has 8 GB of memory. With cleanup, Polish or Translation on, Orra uses up to about 7 GB while you dictate, so other apps may slow down.")
        #expect(MemoryGuidance.speakTranslations(memory: 8 * Self.gigabyte) == "With Speak translations to others on, Orra uses up to about 9 GB of memory, and this Mac has 8 GB. Expect long waits, and other apps may stall.")
    }

    /// A Mac with 16 GB, where cleanup is on by default, reads only what the voice costs.
    @Test func aMediumMacReadsWhatTheVoiceCosts() {
        #expect(MemoryGuidance.textModel(memory: 16 * Self.gigabyte) == nil)
        #expect(MemoryGuidance.speakTranslations(memory: 16 * Self.gigabyte) == "With Speak translations to others on, Orra uses up to about 9 GB of this Mac's 16 GB of memory. Close the apps you do not need during a meeting.")
    }
}
