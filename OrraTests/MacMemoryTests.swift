import Foundation
import Testing
@testable import Orra

/// How Orra groups Macs by memory, and the test value that stands in for a smaller Mac.
struct MacMemoryTests {
    private static let gigabyte: UInt64 = 1 << 30

    /// Under 16 GB is small, a Mac of 16 GB is medium, and everything above is large. A
    /// Mac that reports a little less than its nominal size still counts as that size.
    @Test func macsAreSmallUnderSixteenGigabytesAndLargeAboveThem() {
        #expect(MacMemory.size(of: 8 * Self.gigabyte) == .small)
        #expect(MacMemory.size(of: 12 * Self.gigabyte) == .small)
        #expect(MacMemory.size(of: 16 * Self.gigabyte - 1) == .small)
        #expect(MacMemory.size(of: 16 * Self.gigabyte) == .medium)
        #expect(MacMemory.size(of: 16 * Self.gigabyte + 100_000_000) == .medium)
        for gigabytes: UInt64 in [18, 24, 32, 36, 48, 64, 128] {
            #expect(MacMemory.size(of: gigabytes * Self.gigabyte) == .large)
        }
    }

    /// The test value only lowers: one at or above the real memory is ignored, and so is
    /// one that is no number above 0.
    @Test func theTestValueOnlyLowersTheMemory() {
        let detected = 48 * Self.gigabyte
        #expect(MacMemory.physical(detected: detected, overrideGigabytes: nil) == detected)
        #expect(MacMemory.physical(detected: detected, overrideGigabytes: 8) == 8 * Self.gigabyte)
        #expect(MacMemory.physical(detected: detected, overrideGigabytes: 16) == 16 * Self.gigabyte)
        #expect(MacMemory.physical(detected: detected, overrideGigabytes: 47.5) < detected)
        for ignored in [48, 64, 1_000_000, 0, -8, Double.nan, Double.infinity] {
            #expect(MacMemory.physical(detected: detected, overrideGigabytes: ignored) == detected)
        }
        // A Mac with 8 GB cannot be made to look larger.
        #expect(MacMemory.physical(detected: 8 * Self.gigabyte, overrideGigabytes: 16) == 8 * Self.gigabyte)
    }

    /// The preference is read as a number or a string of one, and is nil without one.
    @Test func theTestValueIsReadFromItsPreference() throws {
        try withTestDefaults("memory") { defaults in
            #expect(MacMemory.savedOverride(in: defaults) == nil)
            defaults.set(8, forKey: MacMemory.overrideKey)
            #expect(MacMemory.savedOverride(in: defaults) == 8)
            defaults.set("16", forKey: MacMemory.overrideKey)
            #expect(MacMemory.savedOverride(in: defaults) == 16)
            defaults.set("small", forKey: MacMemory.overrideKey)
            #expect(MacMemory.physical(detected: 48 * Self.gigabyte, overrideGigabytes: MacMemory.savedOverride(in: defaults)) == 48 * Self.gigabyte)
        }
    }

    /// The copy of Orra that hosts the tests goes by the real memory, whatever is saved.
    @Test func theTestHostIgnoresTheTestValue() {
        #expect(MacMemory.physical == MacMemory.detected)
        #expect(!MacMemory.isOverridden)
    }
}
