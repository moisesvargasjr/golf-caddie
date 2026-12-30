import GRDB
import XCTest
@testable import GolfCaddie

/// Club yardages from tracked shots: the right club gets the distance, bad
/// shots don't move it, and the golfer's own number wins.
///
/// Not covered: the 60-second cache (it would need an injected clock).
@MainActor
final class ClubAveragesTests: XCTestCase {
    private var queue: DatabaseQueue!
    /// 0.001° of latitude ≈ 111 m ≈ 121.6 yd.
    private let step = 0.001

    override func setUpWithError() throws {
        queue = try TestDatabase.makeInMemory()
        TestDatabase.install(queue)
        ClubAverages.shared.invalidate()
    }

    override func tearDownWithError() throws {
        TestDatabase.restore()
        ClubAverages.shared.invalidate()
        queue = nil
    }

    /// A hole whose shots sit at `lats` (degrees), each hit with its club.
    private func seedHole(_ number: Int, _ shots: [(lat: Double?, club: String?)]) throws {
        let round = try TestDatabase.seedRound()
        let hole = try TestDatabase.seedHole(roundID: round.id, holeNumber: number)
        for (i, shot) in shots.enumerated() {
            try TestDatabase.seedShot(holeID: hole.id, sequence: i + 1, lat: shot.lat, lng: shot.lat.map { _ in 0 },
                                      club: shot.club, hadGPS: shot.lat != nil)
        }
    }

    private func club(_ id: String) throws -> Club { try XCTUnwrap(try ClubRepository.club(id: id)) }

    func testADistanceBelongsToTheClubThatHitIt() throws {
        for hole in 1...3 {
            // Driver goes two steps; the 7 iron from there goes one.
            try seedHole(hole, [(0, "driver"), (2 * step, "sevenIron"), (3 * step, "putter")])
        }
        XCTAssertEqual(try XCTUnwrap(ClubAverages.shared.estimate(for: "driver")).yards, 243, accuracy: 3)
        XCTAssertEqual(try XCTUnwrap(ClubAverages.shared.estimate(for: "sevenIron")).yards, 121, accuracy: 2)
        XCTAssertNil(ClubAverages.shared.estimate(for: "putter"), "putts have no yardage")
    }

    func testTooFewShotsGiveNoEstimate() throws {
        try seedHole(1, [(0, "driver"), (2 * step, "driver"), (4 * step, "putter")])
        XCTAssertNil(ClubAverages.shared.estimate(for: "driver"))
        XCTAssertEqual(ClubAverages.shared.yards(for: try club("driver")), 235, "falls back to the starting yardage")
    }

    func testAShotLoggedHundredsOfMilesAwayIsIgnored() throws {
        for hole in 1...3 { try seedHole(hole, [(0, "driver"), (2 * step, "putter")]) }
        try seedHole(4, [(0, "driver"), (6, "putter")])
        let estimate = try XCTUnwrap(ClubAverages.shared.estimate(for: "driver"))
        XCTAssertEqual(estimate.yards, 243, accuracy: 3)
        XCTAssertEqual(estimate.samples, 3)
    }

    func testShotsWithoutALocationAreSkipped() throws {
        for hole in 1...3 { try seedHole(hole, [(0, "driver"), (nil, "sevenIron"), (3 * step, "putter")]) }
        XCTAssertNil(ClubAverages.shared.estimate(for: "driver"))
        XCTAssertNil(ClubAverages.shared.estimate(for: "sevenIron"))
    }

    func testExcludedShotsDontCount() throws {
        for hole in 1...3 { try seedHole(hole, [(0, "driver"), (2 * step, "putter")]) }
        let ids = try queue.read { db in try Shot.filter(Column("club") == "driver").fetchAll(db).map(\.id) }
        try ShotRepository.setExcluded(ids, at: Date())
        XCTAssertNil(ClubAverages.shared.estimate(for: "driver"))
    }

    func testPracticeSwingsAndMishitsDontDragItDown() throws {
        let estimate = try XCTUnwrap(ClubAverages.estimate(
            distances: [1, 3, 8, 20, 95, 100, 104, 108, 110], kind: .iron))
        XCTAssertEqual(estimate.samples, 5)
        XCTAssertEqual(estimate.yards, 108)
    }

    func testNoBelievableDistances() {
        XCTAssertNil(ClubAverages.estimate(distances: [], kind: .wood))
        XCTAssertNil(ClubAverages.estimate(distances: [738_173, 751_589, 9_000], kind: .iron))
        XCTAssertNil(ClubAverages.estimate(distances: [5, 6, 7], kind: .putter))
    }

    func testTheGolfersOwnNumberWins() throws {
        for hole in 1...3 { try seedHole(hole, [(0, "driver"), (2 * step, "putter")]) }
        var driver = try club("driver")
        XCTAssertEqual(ClubAverages.shared.yards(for: driver), 243, accuracy: 3)
        driver.manualYards = 210
        try ClubRepository.save(driver)
        XCTAssertEqual(ClubAverages.shared.yards(for: try club("driver")), 210)
    }

    func testInvalidateForcesARecompute() throws {
        for hole in 1...3 { try seedHole(hole, [(0, "driver"), (step, "putter")]) }
        let first = try XCTUnwrap(ClubAverages.shared.estimate(for: "driver"))
        for hole in 4...9 { try seedHole(hole, [(0, "driver"), (2 * step, "putter")]) }
        XCTAssertEqual(ClubAverages.shared.estimate(for: "driver"), first, "cached")
        ClubAverages.shared.invalidate()
        XCTAssertGreaterThan(try XCTUnwrap(ClubAverages.shared.estimate(for: "driver")).yards, first.yards)
    }

    func testEditorHint() {
        let estimate = ClubAverages.Estimate(yards: 109, samples: 72)
        XCTAssertEqual(ClubYardageText.hint(usesOwn: false, estimate: nil),
                       "Used until this club has a few tracked shots.")
        XCTAssertEqual(ClubYardageText.hint(usesOwn: true, estimate: estimate),
                       "Your shots say 109 yards (72 shots). Your number is used instead.")
        XCTAssertEqual(ClubYardageText.hint(usesOwn: false, estimate: estimate),
                       "Your shots say 109 yards (72 shots), so that is used, not the number above.")
    }
}
