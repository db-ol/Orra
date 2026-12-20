import Foundation
import MLX
import os

/// What a Mac of each memory size gets, so Orra's peaks leave more to the user's apps on a
/// Mac with 16 GB or less. A Mac with more than 16 GB gets nothing here and behaves as
/// before.
///
/// Measured on an M5 Pro with 48 GB in a Release build on 2026-12-19, see
/// docs/asr-baseline.md and MemoryBudgetMeasurementTests: with the cache limit at 512 MB
/// in place of the speech model's 4 GB, the highest footprint during a dictation fell
/// from 4.75 to 4.09 GB with the speech model alone and from 8.34 to 7.07 GB with the
/// cleanup model, and the times of dictation, cleanup, translation and Polish stayed the
/// same. With the cache cleared after each spoken piece, the three models held 7.28 GB at
/// rest in place of 8.33 GB, and the first sound came after 0.033 s in place of 0.028 s.
/// Not measured on a Mac with 8 or 16 GB.
nonisolated struct MemoryBudget: Equatable, Sendable {
    /// The most MLX keeps of freed buffers for reuse, in bytes, nil to leave the limit to
    /// the speech model (4 GB at most, a quarter of the memory under 16 GB).
    var cacheLimit: Int?
    /// Whether MLX's cache is cleared after each spoken piece and after the voice model's
    /// unload. Without it the voice leaves up to 1 GB behind until the next dictation.
    var clearsCacheAfterSpeaking: Bool

    static func forSize(_ size: MacMemory.Size) -> MemoryBudget {
        switch size {
        case .small, .medium: MemoryBudget(cacheLimit: 512 << 20, clearsCacheAfterSpeaking: true)
        case .large: MemoryBudget(cacheLimit: nil, clearsCacheAfterSpeaking: false)
        }
    }

    /// The budget of this Mac.
    static let current = forSize(MacMemory.size)

    /// The limit to set when MLX's limit is `current`, nil to leave it. Only ever lower,
    /// so a tighter limit somebody else set stays.
    func loweredCacheLimit(from current: Int) -> Int? {
        guard let cacheLimit, cacheLimit < current else { return nil }
        return cacheLimit
    }

    /// Lowers MLX's buffer cache limit to this budget's. The limit is one for the process.
    /// The speech and cleanup engines call this before they load a model: speech-swift
    /// keeps a lower limit it finds (Qwen3ASRCacheLimitCoordinator takes the smaller of
    /// the caller's and its own), and VoiceCacheLimit puts back what it found. Any new
    /// code that sets `Memory.cacheLimit` must keep the smaller value too.
    func capCache(
        get: () -> Int = { Memory.cacheLimit },
        set: (Int) -> Void = { Memory.cacheLimit = $0 }
    ) {
        if let limit = loweredCacheLimit(from: get()) {
            set(limit)
            Logger.launch.notice("MLX buffer cache limit lowered to \(limit >> 20, privacy: .public) MB for a Mac with 16 GB of memory or less")
        }
    }

    /// What ExclusiveSynthesizer runs after a spoken piece and after an unload, while it
    /// still holds the model gate alone, nil for nothing.
    var cacheRelease: (@Sendable () -> Void)? {
        guard clearsCacheAfterSpeaking else { return nil }
        return { Memory.clearCache() }
    }
}
