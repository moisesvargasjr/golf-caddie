import CoreLocation
@testable import GolfCaddie
import GRDB
import XCTest

/// Where penalties sit between shots and on the map: the shared rule, the
/// writes for live and past holes, and what happens when shots change.
@MainActor
final class PenaltyPlacementTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_792_000_000)
    private var queue: DatabaseQueue!
    private var round: Round!
    private var hole: Hole!
    private var shots: [Shot] = []

    override func setUpWithError() throws {
        queue = try TestDatabase.makeInMemory()
        TestDatabase.install(queue)
        round = try TestDatabase.seedRound(startedAt: t0, endedAt: t0.addingTimeInterval(9_000))
        hole = try TestDatabase.seedHole(roundID: round.id, holeNumber: 1, par: 4, confirmedAt: t0)
        shots = try (1...4).map { n in
            var shot = try TestDatabase.seedShot(holeID: hole.id, sequence: n, lat: 10 + Double(n) * 0.001, lng: 20,
                                                 timestamp: t0.addingTimeInterval(Double(n) * 60))
            shot.isPutt = n == 4
            try ShotRepository.update(shot)
            return shot
        }
    }

    override func tearDown() {
        TestDatabase.restore()
        queue = nil
    }

    private func penalty(at seconds: Double, after id: UUID? = nil) -> Penalty {
        var penalty = Penalty.make(holeID: hole.id, type: .water, at: t0.addingTimeInterval(seconds))
        penalty.afterShotID = id
        return penalty
    }

    private func session() -> HoleSession { HoleSession(hole: hole, live: nil) }

    private func follows(_ session: HoleSession) throws -> UUID? {
        PenaltyPlacement.shot(for: try XCTUnwrap(session.penalties.first), in: session.shots)?.id
    }

    // MARK: The rule

    func testFollowsItsShotElseTheOneHitBeforeIt() {
        let p = PenaltyPlacement.self
        XCTAssertEqual(p.shot(for: penalty(at: 130), in: shots)?.id, shots[1].id)
        XCTAssertEqual(p.shot(for: penalty(at: 0), in: shots)?.id, shots[0].id, "never before the first shot")
        XCTAssertEqual(p.shot(for: penalty(at: 999, after: shots[1].id), in: shots)?.id, shots[1].id)
        XCTAssertEqual(p.shot(for: penalty(at: 65, after: UUID()), in: shots)?.id, shots[0].id, "its shot is gone")
        XCTAssertNil(p.shot(for: penalty(at: 65), in: []))
        // A swing the watch delivered late is filed last, but was hit earlier.
        var late = shots
        late[3].timestamp = t0.addingTimeInterval(90)
        XCTAssertEqual(p.shot(for: penalty(at: 200), in: late)?.id, shots[2].id)
    }

    func testGuessIsBetweenTheTwoShotsAndTowardsTheGreenAfterARehit() throws {
        let water = penalty(at: 70), second = penalty(at: 71)
        let green = CLLocationCoordinate2D(latitude: 10.0111, longitude: 20)
        let guess = try XCTUnwrap(PenaltyPlacement.guess(for: water, penalties: [water, second], shots: shots, green: green))
        XCTAssertEqual(guess.latitude, 10.0015, accuracy: 1e-6)
        let other = try XCTUnwrap(PenaltyPlacement.guess(for: second, penalties: [water, second], shots: shots, green: green))
        XCTAssertNotEqual(other.latitude, guess.latitude, "two after one shot don't cover each other")

        var rehit = shots
        rehit[1].latitude = shots[0].latitude
        let lost = try XCTUnwrap(PenaltyPlacement.guess(for: water, penalties: [water], shots: rehit, green: green))
        XCTAssertGreaterThan(lost.latitude, 10.0015)
        XCTAssertLessThan(lost.latitude, 10.0111)

        var unplaced = shots
        unplaced[0].latitude = nil
        XCTAssertNil(PenaltyPlacement.guess(for: water, penalties: [water], shots: unplaced, green: green))
    }

    // MARK: A finished hole

    func testAddedLaterItGoesAfterTheShotAsked() throws {
        let session = session()
        try session.addPenalty(.water, afterShot: shots[0].id)
        XCTAssertEqual(try follows(session), shots[0].id)
        XCTAssertEqual(session.score, 5)
        XCTAssertLessThan(try XCTUnwrap(session.penalties.first).timestamp, shots[1].timestamp)
    }

    func testAddedLaterWithoutAShotItFollowsTheLastFullShot() throws {
        let session = session()
        try session.addPenalty(.water)
        XCTAssertEqual(try follows(session), shots[2].id, "not the putt")
    }

    func testMovingItRetypingItAndPlacingItKeepTheRest() throws {
        let session = session()
        try session.addPenalty(.water, afterShot: shots[0].id)
        let id = try XCTUnwrap(session.penalties.first).id
        try session.movePenalty(id, to: CLLocationCoordinate2D(latitude: 10.0013, longitude: 20.0004))
        try session.movePenalty(id, afterShot: shots[2].id)
        try session.setPenaltyType(.wrongBall, forPenalty: id)
        let penalty = try XCTUnwrap(PenaltyRepository.penaltiesForHole(hole.id).first)
        XCTAssertEqual(penalty.afterShotID, shots[2].id)
        XCTAssertEqual(penalty.type, .wrongBall)
        XCTAssertEqual(penalty.strokeCount, 2)
        XCTAssertEqual(try XCTUnwrap(PenaltyPlacement.spot(penalty)).latitude, 10.0013, accuracy: 1e-9)
        XCTAssertThrowsError(try session.movePenalty(UUID(), afterShot: shots[0].id))
    }

    // MARK: When the shots change

    func testDeletingItsShotLeavesItInPlace() throws {
        let session = session()
        try session.addPenalty(.water, afterShot: shots[1].id)
        try session.deleteShot(shots[1].id)
        XCTAssertEqual(try XCTUnwrap(session.penalties.first).afterShotID, shots[0].id, "the shot before takes it")
        XCTAssertEqual(try follows(session), shots[0].id)
        XCTAssertEqual(session.score, 4)
    }

    func testAShotAddedInBetweenDoesNotTakeIt() throws {
        let session = session()
        try session.addPenalty(.water, afterShot: shots[0].id)
        try session.insertShot(at: CLLocationCoordinate2D(latitude: 10.0015, longitude: 20))
        XCTAssertEqual(session.shots.count, 5)
        XCTAssertEqual(try follows(session), shots[0].id)
    }

    /// Logged while playing, a penalty names no shot: its time decides.
    func testLoggedInPlayItKeepsItsShotWhenOneIsAddedAfterIt() throws {
        try PenaltyRepository.insert(penalty(at: 170)) // 10 s before shot 3
        let session = session()
        XCTAssertEqual(try follows(session), shots[1].id)
        try session.insertShot(at: CLLocationCoordinate2D(latitude: 10.0025, longitude: 20))
        XCTAssertEqual(session.shots.count, 5)
        XCTAssertEqual(try follows(session), shots[1].id)
    }

    func testLoggedInPlayItGoesWithItsShotToAnotherHole() throws {
        try PenaltyRepository.insert(penalty(at: 190))
        try PenaltyRepository.insert(penalty(at: 70))
        let session = session()
        try session.moveShots(from: shots[2].id, andLater: false, toHole: 2)
        XCTAssertEqual(try follows(session), shots[0].id)
        XCTAssertEqual(session.penalties.count, 1)
        let two = try XCTUnwrap(HoleRepository.hole(forRound: round.id, number: 2))
        XCTAssertEqual(try PenaltyRepository.penaltiesForHole(two.id).map(\.afterShotID), [shots[2].id])
    }

    /// Finish gives the strokes it fills in one shared time.
    func testDeletingAFilledInShotLeavesItsPenaltyAfterTheShotBefore() throws {
        for shot in shots.dropFirst(2) {
            var same = shot
            same.timestamp = shots[3].timestamp
            try ShotRepository.update(same)
        }
        let session = session()
        try session.addPenalty(.water, afterShot: shots[2].id)
        try session.deleteShot(shots[2].id)
        XCTAssertEqual(try follows(session), shots[1].id, "not the putt")
    }

    func testItGoesWithItsShotToAnotherHole() throws {
        let session = session()
        try session.addPenalty(.water, afterShot: shots[2].id)
        try session.addPenalty(.other, afterShot: shots[0].id)
        try session.moveShots(from: shots[2].id, andLater: false, toHole: 2)
        XCTAssertEqual(session.penalties.map(\.type), [.other])
        let two = try XCTUnwrap(HoleRepository.hole(forRound: round.id, number: 2))
        XCTAssertEqual(try PenaltyRepository.penaltiesForHole(two.id).map(\.type), [.water])
        try session.moveShots(from: shots[1].id, andLater: true, toHole: 3)
        XCTAssertEqual(session.penalties.map(\.type), [.other], "its shot stayed")
    }

    // MARK: The live hole

    func testLivePenaltyFollowsTheLastShotAndCanBeMoved() throws {
        let controller = RoundController(location: LocationManager())
        try controller.startRound(startingHole: 1)
        for n in 1...2 {
            try controller.ingestAutoShot(at: CLLocationCoordinate2D(latitude: 10 + Double(n) * 0.001, longitude: 20),
                                          accuracy: 5, club: nil, timestamp: Date().addingTimeInterval(Double(n - 4) * 60))
        }
        let live = HoleSession(roundID: try XCTUnwrap(controller.currentHole).roundID, holeNumber: 1, live: controller)
        try live.addPenalty(.water)
        XCTAssertEqual(try follows(live), live.shots[1].id)
        XCTAssertNil(try XCTUnwrap(live.penalties.first).afterShotID, "time decides until the golfer does")
        let id = try XCTUnwrap(live.penalties.first).id
        try live.movePenalty(id, afterShot: live.shots[0].id)
        XCTAssertEqual(try follows(live), live.shots[0].id)
        // Its shot is deleted, then the penalty is edited again.
        try live.deleteShot(live.shots[0].id)
        try live.setPenaltyType(.obOrLost, forPenalty: id)
        XCTAssertEqual(live.penalties.map(\.type), [.obOrLost])
        XCTAssertEqual(live.score, 2)
        try controller.undoLastAction()
        XCTAssertEqual(live.shots.count, 0, "undo takes the last stroke, not the earlier penalty")
    }

    // MARK: Replay

    func testReplayFliesToWhereTheBallWasLost() throws {
        let session = session()
        try session.addPenalty(.water, afterShot: shots[0].id)
        func build() -> ReplayHole {
            ReplayHoleBuilder.build(number: 1, hole: hole, shots: session.shots, penalties: session.penalties, score: 5,
                                    par: 4, yards: nil, green: nil, clubName: { $0 })
        }
        XCTAssertEqual(build().penalties.map(\.afterEvents), [1])
        XCTAssertEqual(try XCTUnwrap(build().events[0].to).latitude, 10.002, accuracy: 1e-9, "not placed: to the next shot")
        try session.movePenalty(try XCTUnwrap(session.penalties.first).id,
                                to: CLLocationCoordinate2D(latitude: 10.0018, longitude: 20.001))
        let placed = build()
        XCTAssertEqual(try XCTUnwrap(placed.events[0].to).longitude, 20.001, accuracy: 1e-9)
        XCTAssertFalse(placed.events[0].endIsApproximate)
        XCTAssertEqual(try XCTUnwrap(placed.events[1].from).latitude, 10.002, accuracy: 1e-9, "then the drop")
        XCTAssertEqual(placed.strokes(afterEvents: placed.events.count), 5)
    }
}
