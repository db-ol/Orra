import Foundation
import Synchronization
import Testing
@testable import Orra

/// What each memory size gets, see MemoryBudget.
struct MemoryBudgetTests {
    /// A Mac with more than 16 GB gets nothing: no cache limit of Orra's and no cache
    /// clear after a spoken piece. This is the check that such a Mac behaves as before.
    @Test func aLargeMacGetsNothing() {
        let large = MemoryBudget.forSize(.large)
        #expect(large == MemoryBudget(cacheLimit: nil, clearsCacheAfterSpeaking: false))
        #expect(large.cacheRelease == nil)
        #expect(large.loweredCacheLimit(from: 4 << 30) == nil)
        var sets: [Int] = []
        large.capCache(get: { 4 << 30 }, set: { sets.append($0) })
        #expect(sets.isEmpty)
    }

    /// A Mac with 16 GB or less gets a cache limit of 512 MB and the cache clear.
    @Test(arguments: [MacMemory.Size.small, .medium])
    func aMacWithSixteenGigabytesOrLessGetsALowerCacheLimit(_ size: MacMemory.Size) {
        let budget = MemoryBudget.forSize(size)
        #expect(budget == MemoryBudget(cacheLimit: 512 << 20, clearsCacheAfterSpeaking: true))
        #expect(budget.cacheRelease != nil)
    }

    /// The limit is only ever lowered, so a tighter one that is already set stays, and a
    /// second call changes nothing.
    @Test func theCacheLimitIsOnlyLowered() {
        let budget = MemoryBudget.forSize(.medium)
        var limit = 4 << 30
        var sets = 0
        budget.capCache(get: { limit }, set: { limit = $0; sets += 1 })
        #expect(limit == 512 << 20)
        budget.capCache(get: { limit }, set: { limit = $0; sets += 1 })
        #expect(sets == 1)
        limit = 128 << 20
        budget.capCache(get: { limit }, set: { limit = $0; sets += 1 })
        #expect(limit == 128 << 20)
        #expect(sets == 1)
    }

    /// The voice's own cap while it speaks keeps the lower limit and puts it back, see
    /// SharedLimitCap.
    @Test func theVoiceCapKeepsTheLowerLimit() {
        var cap = SharedLimitCap(cap: VoiceCacheLimit.cap)
        #expect(cap.begin(current: 512 << 20) == 512 << 20)
        #expect(cap.end() == 512 << 20)
    }
}

/// The cache release of ExclusiveSynthesizer: after each piece and after an unload, while
/// the gate is still held alone, see MemoryBudget.
@MainActor
struct VoiceCacheReleaseTests {
    /// What the gate looked like at each release.
    private final class Releases: Sendable {
        let seen = Mutex<[ModelGate.Snapshot]>([])
    }

    private let releases = Releases()
    private let gate = ModelGate()

    private func voice(_ inner: FakeSynthesizer, releases: Bool = true) -> ExclusiveSynthesizer {
        guard releases else { return ExclusiveSynthesizer(inner, gate: gate) }
        return ExclusiveSynthesizer(inner, gate: gate) { [gate, releases = self.releases] in
            releases.seen.withLock { $0.append(gate.snapshot) }
        }
    }

    /// Whether the gate was held alone at each release.
    private var held: [Bool] {
        releases.seen.withLock { $0.map(\.exclusive) }
    }

    @Test func theCacheIsReleasedOnceAfterEachPieceInsideTheGate() async throws {
        let voice = voice(FakeSynthesizer())
        var parts = 0
        for try await _ in voice.speak("We met at noon.", in: .english, voice: nil) {
            parts += 1
        }
        #expect(parts == 2)
        #expect(held == [true])
        for try await _ in voice.speak("See you then.", in: .english, voice: nil) {}
        #expect(held == [true, true])
        #expect(gate.snapshot == ModelGate.Snapshot())
    }

    /// A piece that fails gave its buffers back too.
    @Test func theCacheIsReleasedAfterAPieceThatFails() async {
        let inner = FakeSynthesizer()
        inner.failsSpeaking.withLock { $0 = true }
        let voice = voice(inner)
        await #expect(throws: TestError.self) {
            for try await _ in voice.speak("We met at noon.", in: .english, voice: nil) {}
        }
        #expect(held == [true])
        #expect(gate.snapshot == ModelGate.Snapshot())
    }

    @Test func theCacheIsReleasedAfterAnUnloadInsideTheGate() async {
        let inner = FakeSynthesizer()
        let voice = voice(inner)
        await voice.unload()
        #expect(inner.unloads.withLock { $0 } == 1)
        #expect(held == [true])
        #expect(gate.snapshot == ModelGate.Snapshot())
    }

    /// Without a release, as on a Mac with more than 16 GB, nothing runs.
    @Test func nothingIsReleasedWithoutARelease() async throws {
        let voice = voice(FakeSynthesizer(), releases: false)
        for try await _ in voice.speak("We met at noon.", in: .english, voice: nil) {}
        await voice.unload()
        #expect(held.isEmpty)
    }
}
