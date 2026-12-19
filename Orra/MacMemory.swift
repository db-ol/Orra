import Foundation

/// This Mac's memory, for everything Orra decides by it: what the welcome window downloads
/// and turns on, whether Projects is offered and when it pauses for the voice, the notes
/// in Settings, and what MemoryBudget gives each size.
///
/// A test value can stand in for the memory macOS reports, to see on a large Mac what a
/// small one gets:
/// `defaults write io.github.db-ol.Orra debugMemoryGigabytes 8`, then start Orra again.
/// It only lowers. A value above the real memory, or one that is not a number above 0, is
/// ignored, so it can never switch a limit off. It takes no memory away: memory pressure,
/// swap and slow loads need a real small Mac. The launch log and the problem report name
/// it while it is in effect.
nonisolated enum MacMemory {
    static let overrideKey = "debugMemoryGigabytes"

    /// How Orra groups Macs by memory.
    enum Size: Equatable, Sendable, CaseIterable {
        /// Under 16 GB, such as 8 GB.
        case small
        /// 16 GB.
        case medium
        /// More than 16 GB.
        case large
    }

    /// The memory macOS reports, in bytes.
    static let detected = ProcessInfo.processInfo.physicalMemory

    /// The memory Orra goes by, in bytes: `detected`, or the test value when one is set.
    /// Read once, so every part of Orra sees the same size until it quits. The copy of
    /// Orra that hosts the tests ignores the test value, so a value left behind changes no
    /// test.
    static let physical = physical(
        detected: detected,
        overrideGigabytes: AppDelegate.isHostedByXcode ? nil : savedOverride(in: .standard)
    )

    /// Whether a test value is in effect.
    static var isOverridden: Bool {
        physical != detected
    }

    static var size: Size {
        size(of: physical)
    }

    /// The test value as saved, a number or a string of one, nil without one.
    static func savedOverride(in defaults: UserDefaults) -> Double? {
        guard defaults.object(forKey: overrideKey) != nil else { return nil }
        return defaults.double(forKey: overrideKey)
    }

    /// `detected`, or the test value in bytes when it is above 0 and below `detected`.
    static func physical(detected: UInt64, overrideGigabytes: Double?) -> UInt64 {
        guard let overrideGigabytes, overrideGigabytes.isFinite, overrideGigabytes > 0 else { return detected }
        let bytes = overrideGigabytes * Double(1 << 30)
        guard bytes < Double(detected) else { return detected }
        return UInt64(bytes)
    }

    /// Small under 16 GB, the bar of CleanupDefault. Medium for a Mac that About This Mac
    /// shows as 16 GB. Large above.
    static func size(of bytes: UInt64) -> Size {
        if !CleanupDefault.hasEnoughMemory(bytes) {
            return .small
        }
        return CleanupDefault.gigabytes(bytes) == 16 ? .medium : .large
    }
}
