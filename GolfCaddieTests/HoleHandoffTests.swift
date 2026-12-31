import CoreLocation
@testable import GolfCaddie
import GRDB
import XCTest

/// Forgetting "Finish hole" and playing on: swings go to the hole they were
/// played on, and the hole left behind can still be finished. Made-up course:
/// holes run north, 0.001° of latitude ≈ 121 yd.
@MainActor
final class HoleHandoffTests: XCTestCase {
    private var queue: DatabaseQueue!
    private let t0 = Date(timeIntervalSince1970: 1_792_000_000)
    private let courseId = "handoff-course"
    private let green1 = 10.003, tee2 = 10.0036, green2 = 10.0066

    override func setUpWithError() throws {
        queue = try TestDatabase.makeInMemory()
        TestDatabase.install(queue)
    }

    override func tearDown() {
        TestDatabase.restore()
        queue = nil
    }

    private func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }
    private func spot(_ lat: Double) -> CLLocationCoordinate2D { .init(latitude: lat, longitude: -20) }

    private func startedRound(mode: RoundMode = .tracking) throws -> RoundController {
        func hole(_ n: Int, _ tee: Double, _ green: Double) -> CuratedHole {
            CuratedHole(number: n, par: 4, yards: nil, strokeIndex: nil,
                        teeAnchor: GeoPoint(lat: tee, lng: -20), greenAnchor: GeoPoint(lat: green, lng: -20))
        }
        try TestDatabase.seedCuratedCourse(id: courseId, holes: [
            hole(1, 10, green1), hole(2, tee2, green2), hole(3, 10.0072, 10.0100)])
        let controller = RoundController(location: LocationManager())
        try controller.startRound(mode: mode)
        controller.setCuratedCourseId(courseId)
        return controller
    }

    @discardableResult
    private func swing(_ c: RoundController, _ lat: Double, _ minutes: Double, putt: Bool = false) throws -> UUID {
        try c.ingestAutoShot(at: spot(lat), accuracy: 5, club: nil, timestamp: at(minutes),
                             source: putt ? .watchManual : .watchAuto, isPutt: putt)
    }

    private func shots(_ c: RoundController, _ hole: Int) throws -> [Shot] {
        let round = try XCTUnwrap(c.currentRound)
        guard let row = try HoleRepository.hole(forRound: round.id, number: hole) else { return [] }
        return try ShotRepository.shotsForHole(row.id)
    }

    /// Drive, approach, chip beside the green; no Finish hole.
    private func playHoleOne(_ c: RoundController) throws {
        try swing(c, 10.0, 0)
        try swing(c, 10.0018, 4)
        try swing(c, green1 - 0.0001, 8)
    }

    // MARK: - Noticing

    func testATeeShotOnTheNextHoleMovesTheRoundOn() throws {
        let c = try startedRound()
        try playHoleOne(c)
        try swing(c, tee2, 14)
        XCTAssertEqual(c.currentHole?.holeNumber, 2)
        XCTAssertEqual(try shots(c, 1).count, 3)
        XCTAssertEqual(try shots(c, 2).count, 1)
        XCTAssertEqual(c.lastAutoMove?.from, 1)
        XCTAssertEqual(c.lastAutoMove?.to, 2)
        XCTAssertEqual(c.unfinishedHoleNumber(), 1)
    }

    func testAMissedTeeShotIsBroughtAlongByTheNextSwing() throws {
        let c = try startedRound()
        try playHoleOne(c)
        // 30 s after the chip: too soon to count as a tee shot, so it is filed on hole 1.
        let tee = try swing(c, tee2, 8.5)
        XCTAssertEqual(c.currentHole?.holeNumber, 1)
        let approach = try swing(c, 10.0052, 13)
        XCTAssertEqual(c.currentHole?.holeNumber, 2)
        XCTAssertEqual(try shots(c, 1).count, 3)
        XCTAssertEqual(try shots(c, 2).map(\.id), [tee, approach])
        XCTAssertEqual(c.currentHoleShots.map(\.sequenceNumber), [1, 2])
    }

    func testChipsAroundTheGreenStayOnTheHole() throws {
        let c = try startedRound()
        try playHoleOne(c)
        // Over the green towards the next tee, still nearer this green.
        try swing(c, green1 + 0.00025, 11)
        XCTAssertEqual(c.currentHole?.holeNumber, 1)
        XCTAssertEqual(try shots(c, 1).count, 4)
    }

    func testNothingMovesBeforeTheGreenIsReached() throws {
        let c = try startedRound()
        try swing(c, 10.0, 0)
        try swing(c, tee2, 5) // flew the green
        XCTAssertEqual(c.currentHole?.holeNumber, 1)
    }

    func testCasualRoundsAreLeftAlone() throws {
        let c = try startedRound(mode: .casual)
        try playHoleOne(c)
        try swing(c, tee2, 14)
        XCTAssertEqual(c.currentHole?.holeNumber, 1)
        XCTAssertNil(c.unfinishedHoleNumber())
    }

    func testAHoleTheGolferWentBackToIsNotLeftAgain() throws {
        let c = try startedRound()
        try playHoleOne(c)
        try swing(c, tee2, 14)
        c.goToHole(1)
        try swing(c, tee2, 16)
        XCTAssertEqual(c.currentHole?.holeNumber, 1)
    }

    func testWithoutAGreenNothingIsMoved() {
        XCTAssertNil(HoleHandoff.misfiledShots(incoming: .init(coordinate: spot(11), timestamp: t0),
                                               shots: [], green: nil, nextTee: spot(11)))
        XCTAssertNil(HoleHandoff.misfiledShots(incoming: .init(coordinate: spot(11), timestamp: t0),
                                               shots: [], green: spot(10), nextTee: spot(11)))
    }

    func testALateApproachBehindItsOwnPuttsStaysOnTheHole() throws {
        let c = try startedRound()
        try swing(c, 10.0, 0)
        try swing(c, green1, 8, putt: true)
        try swing(c, green1, 8.5, putt: true)
        try swing(c, 10.0018, 4) // played before the putts, delivered after them
        try swing(c, green1 - 0.0001, 7)
        XCTAssertEqual(c.currentHole?.holeNumber, 1)
        XCTAssertEqual(try shots(c, 1).count, 5)
    }

    func testPuttsCaughtUpOnFromTheNextHoleDontPushTheRoundOnAgain() throws {
        let c = try startedRound()
        try playHoleOne(c)
        try swing(c, tee2, 14)
        try swing(c, tee2, 15, putt: true)
        try swing(c, tee2, 15.1, putt: true)
        try swing(c, 10.0052, 18)
        XCTAssertEqual(c.currentHole?.holeNumber, 2)
    }

    func testAfterTheLastHoleNothingMoves() throws {
        let c = try startedRound()
        try playHoleOne(c)
        let round = try XCTUnwrap(c.currentRound)
        for number in 2...18 {
            try HoleRepository.setHandScore(roundID: round.id, holeNumber: number, strokes: 4, putts: 2, at: t0)
        }
        try swing(c, 10.02, 30)
        XCTAssertEqual(c.currentHole?.holeNumber, 1, "every other hole is finished")
        XCTAssertEqual(try shots(c, 2).count, 0)
    }

    func testAHoleTheCourseDoesntHaveIsNeverNext() throws {
        let c = try startedRound() // three holes
        c.goToHole(3)
        try swing(c, 10.0072, 0)
        try swing(c, 10.0099, 5)
        try swing(c, 10.02, 30)
        XCTAssertEqual(c.currentHole?.holeNumber, 3)
    }

    func testAHoleMappedOnThePhoneCountsAsNext() throws {
        let c = try startedRound() // three holes in the catalog
        try TestDatabase.seedLocalAnchor(courseId: courseId, holeNumber: 4, tee: GeoPoint(lat: 10.0106, lng: -20))
        c.goToHole(3)
        try swing(c, 10.0072, 0)
        try swing(c, 10.0099, 5)
        try swing(c, 10.0106, 10)
        XCTAssertEqual(c.currentHole?.holeNumber, 4)
    }

    func testAPuttTappedWhileTheWatchStillShowedTheLeftHole() throws {
        let c = try startedRound()
        try playHoleOne(c)
        try swing(c, tee2, 14)
        c.onAutoLeftHole(1) { try? c.addPuttFromWatch() }
        XCTAssertEqual(try shots(c, 1).filter(\.isPutt).count, 1)
        XCTAssertEqual(c.currentHole?.holeNumber, 2)
        c.onAutoLeftHole(2) { try? c.addPuttFromWatch() }
        XCTAssertEqual(try shots(c, 2).filter(\.isPutt).count, 1)
    }

    // MARK: - Finishing it afterwards

    func testFinishingALeftHoleTouchesNoOtherHole() throws {
        let c = try startedRound()
        try playHoleOne(c)
        c.goToHole(3)
        try c.finishLeftHole(1, putts: 2, score: 5, teeShot: nil)
        XCTAssertEqual(c.currentHole?.holeNumber, 3)
        let round = try XCTUnwrap(c.currentRound)
        XCTAssertNil(try HoleRepository.hole(forRound: round.id, number: 2))
    }

    func testGoingBackByHandKeepsWhenTheHoleWasLeft() throws {
        let c = try startedRound()
        try playHoleOne(c)
        try swing(c, tee2, 14)
        c.goToHole(1)
        let one = try XCTUnwrap(c.currentHole)
        try c.finishHole(putts: 1, score: 4)
        XCTAssertEqual(try HoleRepository.hole(byID: one.id)?.confirmedAt, at(14))
        XCTAssertEqual(try shots(c, 1).last?.timestamp, at(14))
    }

    func testPlayingMoreOfALeftHoleFinishesItNow() throws {
        let c = try startedRound()
        try playHoleOne(c)
        try swing(c, tee2, 14)
        c.goToHole(1)
        let one = try XCTUnwrap(c.currentHole)
        try swing(c, green1, 20)
        try c.finishHole(putts: 0, score: 4)
        XCTAssertNotEqual(try HoleRepository.hole(byID: one.id)?.confirmedAt, at(14))
    }

    func testFinishingTheLeftHoleKeepsTheRoundWhereItIs() throws {
        let c = try startedRound()
        try playHoleOne(c)
        try swing(c, tee2, 14)
        try c.finishLeftHole(1, putts: 2, score: 5, teeShot: .fairway)
        XCTAssertEqual(c.currentHole?.holeNumber, 2)
        XCTAssertEqual(c.currentHoleShots.count, 1)
        XCTAssertNil(c.unfinishedHoleNumber())
        XCTAssertEqual(try shots(c, 1).count, 5)
        let round = try XCTUnwrap(c.currentRound)
        let one = try XCTUnwrap(try HoleRepository.hole(forRound: round.id, number: 1))
        XCTAssertEqual(one.confirmedAt, at(14), "ended when hole 2 began, not when its putts were added")
        XCTAssertEqual(one.teeShot, .fairway)
        XCTAssertThrowsError(try c.finishLeftHole(7, putts: 2, score: 4, teeShot: nil))
    }

    func testAWatchFinishForTheLeftHoleLandsOnIt() throws {
        let c = try startedRound()
        try playHoleOne(c)
        try swing(c, tee2, 14)
        c.returnToAutoLeftHole(2) // the hole being played: nothing to do
        XCTAssertEqual(c.currentHole?.holeNumber, 2)
        c.returnToAutoLeftHole(1)
        XCTAssertEqual(c.currentHole?.holeNumber, 1)
        try c.finishHole(putts: 1, score: 4)
        XCTAssertEqual(c.currentHole?.holeNumber, 2)
        XCTAssertEqual(try shots(c, 1).count, 4)
        XCTAssertEqual(try shots(c, 2).count, 1)
    }

    func testCommandCarriesTheHoleItWasTappedOn() throws {
        let sent = WatchToPhoneMessage.command(.advanceHole, hole: 7)
        XCTAssertEqual(try WatchToPhoneMessage.decode(sent.encoded()).command?.hole, 7)
    }

    // MARK: - Putting it right by hand

    func testMovingTheRestOfTheLiveHoleTakesTheRoundAlong() throws {
        let c = try startedRound()
        try swing(c, 10.0, 0)
        let second = try swing(c, 10.001, 5)
        try swing(c, 10.002, 9)
        try c.moveShots(from: second, andLater: true, toHole: 2)
        XCTAssertEqual(c.currentHole?.holeNumber, 2)
        XCTAssertEqual(c.currentHoleShots.count, 2)
        XCTAssertEqual(c.unfinishedHoleNumber(), 1)
    }

    func testMovingOneShotLeavesTheRoundWhereItIs() throws {
        let c = try startedRound()
        let first = try swing(c, 10.0, 0)
        try swing(c, 10.001, 5)
        try c.moveShots(from: first, andLater: false, toHole: 2)
        XCTAssertEqual(c.currentHole?.holeNumber, 1)
        XCTAssertEqual(c.currentHoleShots.map(\.sequenceNumber), [1])
        XCTAssertThrowsError(try c.moveShots(from: first, andLater: false, toHole: 2))
    }
}
