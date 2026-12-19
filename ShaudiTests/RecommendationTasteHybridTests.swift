import Foundation
import XCTest
@testable import Shaudi

// Phase 3.2 gates: the persistent taste profile, the hybrid ranking signals and the playback gate.
// They run on the small synthetic bundle from RecommendationModelTests.swift.

// MARK: - Taste

final class RecommendationTasteTests: XCTestCase {
    private func store(_ directory: URL, bundle: RecommendationBundle?) -> RecommendationTasteStore {
        RecommendationTasteStore(fileURL: directory.appendingPathComponent("taste.json"), bundle: { bundle })
    }

    private func bundle() throws -> (RecommendationBundle, URL) {
        let directory = temporaryDirectory()
        let (manifest, _) = try SyntheticBundle.write(into: directory.appendingPathComponent("b"))
        return (try RecommendationBundle(directory: directory.appendingPathComponent("b"), manifest: manifest), directory)
    }

    func testFlaggedPlaybackSignalsAreIgnored() async throws {
        let (model, directory) = try bundle(); defer { try? FileManager.default.removeItem(at: directory) }
        let taste = store(directory, bundle: model)
        await taste.record(.lessLikeThis, artist: "Artist 1", hygiene: [.hadAudioInterruption])
        let events = await taste.eventCount
        XCTAssertEqual(events, 0)
        await taste.record(.strongListen, artist: "Artist 1")
        let live = await taste.eventCount
        XCTAssertEqual(live, 0, "plays and skips reach the profile from history, not from live events")

        let now = Date()
        func event(_ listened: TimeInterval, hygiene: ListeningHistorySignalHygiene = []) -> RecommendationListeningEvent {
            RecommendationListeningEvent(
                identity: SongIdentity(artist: "Artist 1", title: "T"), listenedDuration: listened, authoritativeDuration: 200,
                startedAt: now, completionOutcome: .manualNext, confirmedPlay: true, signalHygiene: hygiene, source: .recommendations
            )
        }
        await taste.rebuild(from: [event(8, hygiene: [.hadAudioInterruption]), event(8, hygiene: [.hadPlaybackError])], now: now)
        let none = await taste.snapshot().artists["artist 1"]
        XCTAssertNil(none, "skips caused by faults are not a judgement")
        await taste.rebuild(from: [event(8), event(6)], now: now)
        let negative = await taste.snapshot().artists["artist 1"]?.negative ?? 0
        XCTAssertGreaterThan(negative, 0.5)
    }

    func testTasteSurvivesRelaunchAndRebuildIsIdempotent() async throws {
        let (model, directory) = try bundle(); defer { try? FileManager.default.removeItem(at: directory) }
        let first = store(directory, bundle: model)
        let now = Date()
        let events = (0..<6).map { index in
            RecommendationListeningEvent(
                identity: SongIdentity(artist: "Artist \(index * 2)", title: "S\(index)"), listenedDuration: 190, authoritativeDuration: 200,
                startedAt: now.addingTimeInterval(-Double(index) * 86_400), completionOutcome: .naturalCompletion, confirmedPlay: true, source: .recommendations
            )
        }
        await first.rebuild(from: events, now: now)
        await first.rebuild(from: events, now: now)
        await first.record(.moreLikeThis, artist: "Artist 4")
        let liked = await first.snapshot().artists["artist 4"]?.explicit ?? 0
        XCTAssertGreaterThan(liked, 0, "an explicit More Like This registers at once")
        await first.flush()
        let before = await first.snapshot()

        let relaunched = store(directory, bundle: model)
        let after = await relaunched.snapshot()
        XCTAssertEqual(before, after)
        XCTAssertEqual(after.artists.count, 6)
        let vectors = await relaunched.vectors()
        XCTAssertNotNil(vectors)
        // Replaying the same history does not inflate evidence.
        await relaunched.rebuild(from: events, now: now)
        let again = await relaunched.snapshot().artists["artist 2"]?.history
        XCTAssertEqual(again ?? 0, before.artists["artist 2"]?.history ?? -1, accuracy: 1e-9)

        await relaunched.reset()
        let cleared = await relaunched.snapshot()
        XCTAssertTrue(cleared.artists.isEmpty)
    }

    func testTwoInterestsAreKeptApart() async throws {
        let (model, directory) = try bundle(); defer { try? FileManager.default.removeItem(at: directory) }
        let taste = store(directory, bundle: model)
        let now = Date()
        let events = (0..<24).map { index in
            RecommendationListeningEvent(
                identity: SongIdentity(artist: "Artist \(index)", title: "S\(index)"), listenedDuration: 190, authoritativeDuration: 200,
                startedAt: now, completionOutcome: .naturalCompletion, confirmedPlay: true, source: .recommendations
            )
        }
        await taste.rebuild(from: events, now: now)
        let vectorsOptional = await taste.vectors()
        let vectors = try XCTUnwrap(vectorsOptional)
        XCTAssertGreaterThanOrEqual(vectors.interests.count, 2)
        let a = model.unitVector(row: 0), b = model.unitVector(row: 1)
        func dot(_ x: [Float], _ y: [Float]) -> Float { zip(x, y).reduce(0) { $0 + $1.0 * $1.1 } }
        let best = vectors.interests.map { (dot($0.vector, a), dot($0.vector, b)) }
        XCTAssertTrue(best.contains { $0.0 > $0.1 + 0.3 } && best.contains { $0.1 > $0.0 + 0.3 })
    }
}

// MARK: - Hybrid layer

final class RecommendationHybridTests: XCTestCase {
    private func entry(_ row: Int) -> RecommendationPoolEntry {
        RecommendationPoolEntry(artist: "Artist \(row)", title: "Song \(row)", features: .init(relevance: 0.5))
    }

    private func setup(mode: RecommendationHybridMode = .hybrid, personal: Bool = true) async throws -> (RecommendationHybridProvider, RecommendationTasteStore, RecommendationBundle, URL) {
        let directory = temporaryDirectory()
        let (manifest, _) = try SyntheticBundle.write(into: directory.appendingPathComponent("b"))
        let model = try RecommendationBundle(directory: directory.appendingPathComponent("b"), manifest: manifest)
        let taste = RecommendationTasteStore(fileURL: directory.appendingPathComponent("taste.json"), bundle: { model })
        var provider = RecommendationHybridProvider(personal: personal)
        provider.mode = { mode }
        provider.bundle = { model }
        provider.taste = { await taste.vectors() }
        provider.allowsWork = { true }
        return (provider, taste, model, directory)
    }

    private func adjust(_ provider: RecommendationHybridProvider, seedRow: Int, steering: RecommendationSessionSteering = .init()) async -> RecommendationHybrid.Result? {
        await RecommendationHybrid.adjustments(
            pool: (10..<30).map { entry($0) }, artist: "Artist \(seedRow)", seedFeatures: .init(),
            seedArtistKeys: ["artist \(seedRow)"], steering: steering, provider: provider
        )
    }

    private func lovedClusterB(_ taste: RecommendationTasteStore) async {
        let now = Date()
        await taste.rebuild(from: stride(from: 1, to: 40, by: 2).map { row in
            RecommendationListeningEvent(identity: SongIdentity(artist: "Artist \(row)", title: "S"), listenedDuration: 190, authoritativeDuration: 200,
                startedAt: now, completionOutcome: .naturalCompletion, confirmedPlay: true, source: .recommendations)
        }, now: now)
    }

    func testSeedClosenessFavoursItsOwnNeighbourhoodAndStaysBounded() async throws {
        let (provider, _, _, directory) = try await setup(personal: false); defer { try? FileManager.default.removeItem(at: directory) }
        let optional = await adjust(provider, seedRow: 0)
        let result = try XCTUnwrap(optional)
        let same = (10..<30).filter { $0 % 2 == 0 }.compactMap { result.adjustments["artist \($0)"] }
        let other = (10..<30).filter { $0 % 2 == 1 }.compactMap { result.adjustments["artist \($0)"] }
        XCTAssertGreaterThan(same.min() ?? 0, other.max() ?? 0)
        XCTAssertTrue(result.adjustments.values.allSatisfy { abs($0) <= RecommendationHybridWeights.standard.seed + 1e-9 }, "bounded")
        XCTAssertTrue(result.taste.isEmpty && result.avoid.isEmpty, "playlists use the seed signal only")
        XCTAssertEqual(Set(result.adjustments.keys), Set((10..<30).map { "artist \($0)" }), "only artists already in the pool are scored: nothing is added or fetched")
    }

    func testTasteIsScoredInTheAlsFactorSpaceSoNormsCount() async throws {
        let (provider, taste, model, directory) = try await setup(); defer { try? FileManager.default.removeItem(at: directory) }
        await lovedClusterB(taste)
        let optional = await adjust(provider, seedRow: 0)
        let result = try XCTUnwrap(optional)
        // Candidates in the loved cluster: norm 1.0 (rows 13, 17...) against norm 2.0 (rows 11, 15...).
        func mean(_ rows: [Int]) -> Double { rows.compactMap { result.taste["artist \($0)"] }.reduce(0, +) / Double(rows.count) }
        let small = (10..<30).filter { $0 % 4 == 1 }, large = (10..<30).filter { $0 % 4 == 3 }
        XCTAssertGreaterThan(mean(large), mean(small), "the stored norm is part of the ALS score")

        // The signal equals the best interest's dot with the stored factor, centred in the pool.
        let vectorsOptional = await taste.vectors()
        let vectors = try XCTUnwrap(vectorsOptional)
        func raw(_ row: Int) -> Double { vectors.interests.map { interest in Double(zip(interest.vector, model.scaledVector(row: row)).reduce(0) { $0 + $1.0 * $1.1 }) }.max() ?? 0 }
        let order = (10..<30).sorted { raw($0) < raw($1) }
        let signalOrder = (10..<30).sorted { (result.taste["artist \($0)"] ?? 0) < (result.taste["artist \($1)"] ?? 0) }
        XCTAssertEqual(order, signalOrder)
        XCTAssertEqual(model.scaledVector(row: 3).map { Double($0) }.enumerated().allSatisfy { abs($0.element - model.factor(row: 3)[$0.offset]) < 1e-5 }, true)
    }

    func testSignalsAreIndependentlyConfigurable() async throws {
        let (provider, taste, _, directory) = try await setup(); defer { try? FileManager.default.removeItem(at: directory) }
        await lovedClusterB(taste)
        var seedOnly = provider; seedOnly.weights = .init(seed: 0.14, taste: 0, avoid: 0)
        var tasteOnly = provider; tasteOnly.weights = .init(seed: 0, taste: 0.08, avoid: 0)
        var none = provider; none.weights = .init(seed: 0, taste: 0, avoid: 0)
        let a = await adjust(seedOnly, seedRow: 0), b = await adjust(tasteOnly, seedRow: 0), c = await adjust(none, seedRow: 0)
        let first = try XCTUnwrap(a), second = try XCTUnwrap(b), third = try XCTUnwrap(c)
        XCTAssertEqual(first.adjustments["artist 12"] ?? 9, 0.14 * (first.seed["artist 12"] ?? 0), accuracy: 1e-12)
        XCTAssertEqual(second.adjustments["artist 12"] ?? 9, 0.08 * (second.taste["artist 12"] ?? 0), accuracy: 1e-12)
        XCTAssertTrue(third.adjustments.values.allSatisfy { $0 == 0 })
    }

    func testOffModeMissingModelAndBusyDeviceLeaveRankingUntouched() async throws {
        let (provider, _, _, directory) = try await setup(); defer { try? FileManager.default.removeItem(at: directory) }
        var off = provider; off.mode = { .off }
        var missing = provider; missing.bundle = { nil }
        var busy = provider; busy.allowsWork = { false }
        for candidate in [off, missing, busy] {
            let result = await adjust(candidate, seedRow: 0)
            XCTAssertNil(result)
        }
    }

    func testEveryKindOfAudioCriticalMomentStopsOptionalWork() {
        defer { RecommendationPlaybackActivity.reset() }
        let provider = RecommendationHybridProvider()
        for reason in RecommendationPlaybackActivity.Reason.allCases {
            RecommendationPlaybackActivity.reset()
            RecommendationPlaybackActivity.begin(reason)
            XCTAssertTrue(RecommendationPlaybackActivity.isAudioCritical, "\(reason)")
            XCTAssertFalse(provider.allowsWork(), "\(reason) must defer model work")
            RecommendationPlaybackActivity.end(reason)
            XCTAssertFalse(RecommendationPlaybackActivity.isAudioCritical, "\(reason) ends")
        }
        // A missed "finished" event cannot leave it stuck: every reason is a lease.
        RecommendationPlaybackActivity.begin(.seeking, now: Date().addingTimeInterval(-10))
        XCTAssertFalse(RecommendationPlaybackActivity.isAudioCritical)
        RecommendationPlaybackActivity.begin(.buffering)
        RecommendationPlaybackActivity.begin(.seeking)
        RecommendationPlaybackActivity.end(.buffering)
        XCTAssertTrue(RecommendationPlaybackActivity.isAudioCritical, "reasons are independent")
    }

    func testBundleInstallStandsDownWhenPlaybackNeedsTheDevice() async throws {
        let work = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: work) }
        let source = work.appendingPathComponent("source")
        let (manifest, _) = try SyntheticBundle.write(into: source)
        let built = try SyntheticBundle.archive(of: source, manifest: manifest)
        let manager = RecommendationBundleManager(root: work.appendingPathComponent("root"), environment: .init(
            isNetworkUnmetered: { true }, allowsHeavyWork: { false }, session: { URLSession(configuration: .ephemeral) }))
        do {
            try await manager.install(archive: built.archive, manifest: built.manifest, manifestData: built.manifestData)
            XCTFail("a busy device must abandon the install")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: work.appendingPathComponent("root/staging").path))
        let none = await manager.activeBundle()
        XCTAssertNil(none)
    }

    func testSessionSteeringAndSeedOutweighLongTermTaste() async throws {
        let (provider, taste, _, directory) = try await setup(); defer { try? FileManager.default.removeItem(at: directory) }
        await lovedClusterB(taste)   // the listener has loved cluster B for a long time...
        for row in [1, 3, 5, 7] { await taste.record(.moreLikeThis, artist: "Artist \(row)") }

        // ...but this Radio session starts from an A artist.
        let optional = await adjust(provider, seedRow: 0)
        let seeded = try XCTUnwrap(optional)
        let a = (10..<30).filter { $0 % 2 == 0 }.compactMap { seeded.adjustments["artist \($0)"] }
        let b = (10..<30).filter { $0 % 2 == 1 }.compactMap { seeded.adjustments["artist \($0)"] }
        XCTAssertGreaterThan(a.reduce(0, +) / Double(a.count), b.reduce(0, +) / Double(b.count), "the session's seed wins over general taste")

        // The same taste does not touch a playlist, whose vibe is its own.
        var playlist = provider; playlist.personal = false
        let withoutOptional = await adjust(playlist, seedRow: 0)
        let withoutTaste = try XCTUnwrap(withoutOptional)
        let lean = (10..<30).filter { $0 % 2 == 1 }.map { (seeded.adjustments["artist \($0)"] ?? 0) - (withoutTaste.adjustments["artist \($0)"] ?? 0) }
        XCTAssertGreaterThan(lean.reduce(0, +) / Double(lean.count), 0, "radio leans toward the listener's taste a little")
        XCTAssertLessThanOrEqual(lean.max() ?? 0, RecommendationHybridWeights.standard.taste + 1e-9)
    }

    func testTasteWeighsLessOnceTheSessionHasSteering() async throws {
        let (provider, taste, _, directory) = try await setup(); defer { try? FileManager.default.removeItem(at: directory) }
        await lovedClusterB(taste)
        var steered = RecommendationSessionSteering()
        steered.record(.strongListen, features: nil, artistKey: "artist 2")
        let n = await adjust(provider, seedRow: 0), s = await adjust(provider, seedRow: 0, steering: steered)
        let neutral = try XCTUnwrap(n), withSteering = try XCTUnwrap(s)
        func lean(_ r: RecommendationHybrid.Result) -> Double {
            let odd = (10..<30).filter { $0 % 2 == 1 }.compactMap { (r.adjustments["artist \($0)"] ?? 0) - 0.14 * (r.seed["artist \($0)"] ?? 0) }
            return odd.reduce(0, +) / Double(odd.count)
        }
        XCTAssertLessThan(abs(lean(withSteering)), abs(lean(neutral)) + 1e-9)
    }
}
