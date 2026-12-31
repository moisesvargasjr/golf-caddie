import CoreLocation
@testable import GolfCaddie
import GRDB
import XCTest

/// Round replay over a real (in-memory) database: the scores are the card's,
/// what can be compared, the menu entry, and that replaying writes nothing.
/// Made-up course and shots.
@MainActor
final class ReplayLoaderTests: XCTestCase {
    private var queue: DatabaseQueue!
    private let courseId = "replay-course"
    private let t0 = Date(timeIntervalSince1970: 1_792_000_000)

    override func setUpWithError() throws {
        queue = try TestDatabase.makeInMemory()
        TestDatabase.install(queue)
        try TestDatabase.seedCuratedCourse(id: courseId, holes: (1...18).map { n in
            CuratedHole(number: n, par: 4, yards: 380, strokeIndex: nil,
                        teeAnchor: GeoPoint(lat: 10 + Double(n) * 0.01, lng: 20),
                        greenAnchor: GeoPoint(lat: 10.003 + Double(n) * 0.01, lng: 20))
        })
    }

    override func tearDown() {
        TestDatabase.restore()
        queue = nil
    }

    /// Hole 1 tracked (4 shots, a penalty, an excluded shot), 2 by hand, 3 not
    /// played, 4 with shots but never finished, 5 one shot from close in.
    @discardableResult
    private func playedRound(daysLater: Double = 0, course: String? = "replay-course") throws -> Round {
        let start = t0.addingTimeInterval(daysLater * 86_400)
        let round = try TestDatabase.seedRound(startedAt: start, endedAt: start.addingTimeInterval(14_400),
                                               courseName: "Made Up", curatedCourseId: course)
        let one = try TestDatabase.seedHole(roundID: round.id, holeNumber: 1, par: 4, confirmedAt: start)
        try TestDatabase.seedShot(holeID: one.id, sequence: 1, lat: 10.01, lng: 20, timestamp: start)
        try TestDatabase.seedShot(holeID: one.id, sequence: 2, lat: 10.0115, lng: 20, timestamp: start.addingTimeInterval(60))
        let extra = try TestDatabase.seedShot(holeID: one.id, sequence: 3, lat: 10.0118, lng: 20,
                                              timestamp: start.addingTimeInterval(70))
        try ShotRepository.setExcluded([extra.id], at: start)
        for n in 4...5 {
            var putt = try TestDatabase.seedShot(holeID: one.id, sequence: n, hadGPS: false,
                                                 timestamp: start.addingTimeInterval(Double(n) * 60))
            putt.isPutt = true
            try ShotRepository.update(putt)
        }
        try TestDatabase.seedPenalty(holeID: one.id, type: .water, timestamp: start.addingTimeInterval(65))
        try HoleRepository.setHandScore(roundID: round.id, holeNumber: 2, strokes: 6, putts: 2, at: start)
        try HoleRepository.setNotPlayed(true, roundID: round.id, holeNumbers: [3])
        let four = try TestDatabase.seedHole(roundID: round.id, holeNumber: 4, par: 4)
        try TestDatabase.seedShot(holeID: four.id, sequence: 1, lat: 10.04, lng: 20, timestamp: start)
        let five = try TestDatabase.seedHole(roundID: round.id, holeNumber: 5, par: 4, confirmedAt: start)
        try TestDatabase.seedShot(holeID: five.id, sequence: 1, lat: 10.0529, lng: 20, timestamp: start)
        return round
    }

    private func controller(_ round: Round, hole: Int = 1) throws -> ReplayController {
        try ReplayLoader.controller(round: round, hole: hole, reducesMotion: false)
    }

    // MARK: Scores

    func testEveryScoreAndTheTotalAreTheScorecards() throws {
        let round = try playedRound()
        let player = try ReplayLoader.player(round: round, name: "A")
        let card = try ScorecardLoader.load(round: round, curatedCourseId: courseId).model
        for column in card.columns {
            XCTAssertEqual(player.holes[column.number]?.score, column.score, "hole \(column.number)")
        }
        XCTAssertEqual(player.total(through: 18), card.total.score)
        XCTAssertEqual(player.holes[1]?.score, 5, "2 shots, 2 putts, 1 penalty; the excluded one is left out")
        XCTAssertEqual(player.holes[1]?.events.count, 3)
        XCTAssertEqual(player.holes[1]?.strokes(afterEvents: 3), 5)
        XCTAssertNil(player.holes[4]?.score, "never finished")
    }

    func testPlaybackEndsOnTheScoreAndSkipsTheHoleNotPlayed() throws {
        let replay = try controller(try playedRound())
        var holes: [Int] = []
        replay.togglePlay()
        for _ in 0..<6_000 where replay.state.isPlaying {
            if holes.last != replay.hole { holes.append(replay.hole) }
            replay.tick(1.0 / 60)
        }
        XCTAssertEqual(holes, [1, 2, 4, 5])
        XCTAssertTrue(replay.state.isAtEnd)
    }

    // MARK: Read only

    func testReplayingWritesNothing() throws {
        let round = try playedRound()
        try playedRound(daysLater: 7)
        let before = try queue.read { db in try Int.fetchOne(db, sql: "SELECT total_changes()") }
        let replay = try controller(round)
        let other = try XCTUnwrap(ReplayLoader.candidates(for: round).first)
        replay.compare(as: "A", with: try ReplayLoader.player(round: other.round, name: "B"))
        replay.togglePlay()
        for _ in 0..<600 { replay.tick(1.0 / 60) }
        replay.next()
        XCTAssertEqual(try queue.read { db in try Int.fetchOne(db, sql: "SELECT total_changes()") }, before)
    }

    // MARK: What is offered

    func testOnlyFinishedRoundsWithPlacedShotsCanBeReplayed() throws {
        let round = try playedRound()
        XCTAssertTrue(ReplayLoader.canReplay(round))
        var live = round
        live.endedAt = nil
        XCTAssertFalse(ReplayLoader.canReplay(live))
        var casual = round
        casual.mode = .casual
        XCTAssertFalse(ReplayLoader.canReplay(casual))
        let empty = try TestDatabase.seedRound(startedAt: t0, endedAt: t0, curatedCourseId: courseId)
        let hole = try TestDatabase.seedHole(roundID: empty.id, holeNumber: 1, confirmedAt: t0)
        try TestDatabase.seedShot(holeID: hole.id, sequence: 1, hadGPS: false)
        XCTAssertFalse(ReplayLoader.canReplay(empty), "no shot has a place")
    }

    func testComparesOnlyWithRoundsOnTheSameCourseNewestFirst() throws {
        let round = try playedRound()
        let later = try playedRound(daysLater: 7), latest = try playedRound(daysLater: 14)
        try playedRound(daysLater: 21, course: nil)
        XCTAssertEqual(try ReplayLoader.candidates(for: round).map(\.id), [latest.id, later.id])
        XCTAssertTrue(try ReplayLoader.candidates(for: try playedRound(course: nil)).isEmpty)
    }

    func testTheMenuOffersReplayOnlyWhenThereIsOne() throws {
        let round = try playedRound()
        func resolve(_ round: Round, _ hasReplay: Bool) -> Bool {
            RoundActionsAvailability.resolve(round: round, canResumeHere: false, liveRoundActive: false,
                                             linkedCourseName: nil, hasReplay: hasReplay).canReplay
        }
        XCTAssertTrue(resolve(round, true))
        XCTAssertFalse(resolve(round, false))
    }

    func testReplayIsItsOwnScreenNotTheReviewMap() {
        let route = FinishedRoundRoute.card.openingReplay(4)
        XCTAssertEqual(route.screen, .replay(4))
        XCTAssertFalse(route.showsMap)
        XCTAssertNil(route.reviewHole)
        XCTAssertEqual(route.backToCard(), .card)
        XCTAssertEqual(FinishedRoundRoute.card.openingReplay(19), .card)
    }

    // MARK: Two golfers, and the camera

    func testComparingRestartsTheHoleWithBothGolfers() throws {
        let round = try playedRound()
        let replay = try controller(round)
        replay.next()
        XCTAssertEqual(replay.finishedEvents(0), 1)
        replay.compare(as: "A", with: try ReplayLoader.player(round: try playedRound(daysLater: 7), name: "B"))
        XCTAssertEqual(replay.players.map(\.name), ["A", "B"])
        XCTAssertEqual(replay.state.finishedSteps, 0)
        XCTAssertEqual(replay.steps.count, 3)
        replay.set(order: .alternate)
        XCTAssertEqual(replay.steps.count, 6)
        replay.jump(to: ReplayMove(player: 1, event: 0))
        XCTAssertEqual([replay.finishedEvents(0), replay.finishedEvents(1)], [1, 1])
        replay.compare(as: "A", with: nil)
        XCTAssertEqual(replay.order, .together)
        XCTAssertEqual(replay.players.count, 1)
    }

    func testAutoShowsTheGreenForShotsFromCloseIn() throws {
        let replay = try controller(try playedRound())
        XCTAssertFalse(replay.showsGreen)
        replay.open(hole: 5)
        XCTAssertTrue(replay.showsGreen, "about 12 yd out")
        replay.set(view: .hole)
        XCTAssertFalse(replay.showsGreen)
        replay.set(view: .green)
        replay.open(hole: 1)
        XCTAssertTrue(replay.showsGreen)
    }

    // MARK: On the map

    func testTheMapShowsFinishedShotsAndTheBall() throws {
        let replay = try controller(try playedRound())
        var content = ReplayMapContent.make(replay, units: .yards)
        XCTAssertTrue(content.lines.isEmpty)
        XCTAssertEqual(content.markers.map(\.kind), [.green])
        replay.next()
        replay.next()
        content = ReplayMapContent.make(replay, units: .yards)
        XCTAssertEqual(content.lines.count, 2)
        XCTAssertEqual(content.lines.filter(\.isDashed).count, 1, "only the last full shot's end is a guess")
        XCTAssertEqual(content.markers.filter { $0.kind == .ball }.count, 1)
    }

    // MARK: Words

    func testWords() throws {
        let hole = try XCTUnwrap(try ReplayLoader.player(round: try playedRound(), name: "Oct 14").holes[1])
        XCTAssertEqual(ReplayText.row(hole.events[0], units: .yards), "1 · 181 YD")
        XCTAssertTrue(ReplayText.row(hole.events[1], units: .yards).contains("~"))
        XCTAssertEqual(ReplayText.row(hole.events[2], units: .yards), "2 PUTTS")
        XCTAssertEqual(ReplayText.marker(hole.events[0], player: nil), "1")
        XCTAssertEqual(ReplayText.marker(hole.events[0], player: 1), "B1")
        XCTAssertEqual(ReplayText.row(try XCTUnwrap(hole.penalties.first)), "+1 WATER")
        XCTAssertEqual(ReplayText.spoken(hole.events[0], name: "Oct 14", units: .yards), "Oct 14, shot 1, 181 yards")
        XCTAssertEqual(ReplayText.caption(par: 4, yards: 380, units: .yards), "PAR 4 · 380 YD")
    }

    func testRoundsAreNamedByDateWithTheYearOnlyWhenNeeded() {
        func round(_ days: Double) -> Round {
            Round(id: UUID(), startedAt: t0.addingTimeInterval(days * 86_400), endedAt: nil, courseName: nil, notes: nil)
        }
        XCTAssertFalse(ReplayText.names([round(0), round(7)])[0].contains("20"))
        let far = ReplayText.names([round(0), round(365)])
        XCTAssertTrue(far[0].hasSuffix("2026"), far[0])
        XCTAssertTrue(far[1].hasSuffix("2027"), far[1])
        XCTAssertEqual(Set(ReplayText.names([round(0), round(0.1), round(9)])).count, 3)
    }

    // MARK: Found in review

    func testTheMenusScoreIsTheReplaysTotal() throws {
        let round = try playedRound()
        try playedRound(daysLater: 7) // hole 4 has a shot but was never finished
        let title = try XCTUnwrap(ReplayLoader.candidates(for: round).first).title
        XCTAssertTrue(title.hasSuffix(" · 12"), title)
    }

    func testSwappingTheOtherRoundFramesAgain() throws {
        let round = try playedRound()
        let replay = try controller(round)
        replay.compare(as: "A", with: try ReplayLoader.player(round: try playedRound(daysLater: 7), name: "B"))
        let before = replay.framingRequest
        replay.compare(as: "A", with: try ReplayLoader.player(round: try playedRound(daysLater: 9), name: "C"))
        XCTAssertNotEqual(replay.framingRequest, before)
    }

    func testTheLastShotEndsAtTheFirstPuttThatHasAPlace() throws {
        let hole = Hole(id: UUID(), roundID: UUID(), holeNumber: 1, par: 4, confirmedAt: t0)
        func shot(_ n: Int, _ lat: Double?, isPutt: Bool) -> Shot {
            var shot = Shot(id: UUID(), holeID: hole.id, sequenceNumber: n, timestamp: t0.addingTimeInterval(Double(n)),
                            latitude: lat, longitude: lat.map { _ in 20 }, gpsAccuracy: nil, hadGPS: lat != nil,
                            club: nil, source: .button, notes: nil)
            shot.isPutt = isPutt
            return shot
        }
        let built = ReplayHoleBuilder.build(
            number: 1, hole: hole, shots: [shot(1, 10, isPutt: false), shot(2, nil, isPutt: true), shot(3, 10.002, isPutt: true)],
            penalties: [], score: 3, par: 4, yards: nil, green: nil, clubName: { $0 })
        XCTAssertEqual(built.events.first?.to?.latitude ?? 0, 10.002, accuracy: 1e-9)
    }
}
