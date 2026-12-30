import CoreLocation
import XCTest
@testable import GolfCaddie

/// Round replay's pure half: a hole's rows → events (ReplayHoleBuilder), the
/// events of one or two golfers → steps (ReplayTimeline), and the clock that
/// plays them (ReplayPlayback). Coordinates are made up.
final class ReplayTimelineTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let green = CLLocationCoordinate2D(latitude: 10.004, longitude: 20)

    // MARK: Fixtures

    /// `step` × 0.001° north of the tee (about 121 yd each).
    private func spot(_ step: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: 10 + step * 0.001, longitude: 20)
    }

    private func hole(source: HoleScoreSource? = nil, hand: Int? = nil) -> Hole {
        Hole(id: UUID(), roundID: UUID(), holeNumber: 5, par: 4, confirmedAt: t0, scoreSource: source,
             handStrokes: hand)
    }

    private func shot(_ number: Int, at step: Double?, putt: Bool = false, club: String? = nil) -> Shot {
        let c = step.map(spot)
        return Shot(id: UUID(), holeID: UUID(), sequenceNumber: number,
                    timestamp: t0.addingTimeInterval(Double(number) * 60),
                    latitude: c?.latitude, longitude: c?.longitude, gpsAccuracy: 5, hadGPS: c != nil,
                    club: club, source: .button, notes: nil, isPutt: putt)
    }

    private func penalty(_ type: PenaltyType, after minutes: Double) -> Penalty {
        Penalty.make(holeID: UUID(), type: type, at: t0.addingTimeInterval(minutes * 60))
    }

    private func build(_ shots: [Shot], penalties: [Penalty] = [], hole: Hole? = nil, score: Int? = 4,
                       green: CLLocationCoordinate2D?? = nil) -> ReplayHole {
        ReplayHoleBuilder.build(number: 5, hole: hole ?? self.hole(), shots: shots, penalties: penalties,
                                score: score, par: 4, yards: 400,
                                green: green ?? self.green, clubName: { $0?.uppercased() })
    }

    private func assertSame(_ a: CLLocationCoordinate2D?, _ b: CLLocationCoordinate2D?,
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a?.latitude, b?.latitude, file: file, line: line)
        XCTAssertEqual(a?.longitude, b?.longitude, file: file, line: line)
    }

    // MARK: Rules 1–6, 8, 9: rows → events

    func testAShotEndsWhereTheNextOneWasHit() {
        let events = build([shot(1, at: 0, club: "dr"), shot(2, at: 2, club: "7i"), shot(3, at: 3.9, putt: true)]).events
        assertSame(events[0].from, spot(0))
        assertSame(events[0].to, spot(2))
        XCTAssertFalse(events[0].endIsApproximate)
        XCTAssertEqual(Double(events[0].yards ?? 0), 242, accuracy: 3)
        XCTAssertEqual(events[0].kind, .shot(number: 1, club: "DR"))
    }

    func testTheLastFullShotEndsAtTheFirstPuttWhenItIsPlaced() {
        let events = build([shot(1, at: 0), shot(2, at: 3.9, putt: true), shot(3, at: 3.95, putt: true)]).events
        assertSame(events[0].to, spot(3.9))
        XCTAssertTrue(events[0].endIsApproximate)
    }

    func testTheLastFullShotEndsAtTheGreenWhenThePuttIsNotPlaced() {
        let events = build([shot(1, at: 0), shot(2, at: nil, putt: true)]).events
        assertSame(events[0].to, green)
        XCTAssertTrue(events[0].endIsApproximate)
    }

    func testPuttsAreOneEventHoweverMany() {
        let events = build([shot(1, at: 0), shot(2, at: nil, putt: true), shot(3, at: nil, putt: true),
                            shot(4, at: nil, putt: true)]).events
        XCTAssertEqual(events.map(\.kind), [.shot(number: 1, club: nil), .putts(count: 3)])
        assertSame(events[1].from, green)
        XCTAssertNil(events[1].yards)
        XCTAssertEqual(events[1].strokes, 3)
    }

    func testAShotWithoutALocationCountsButDrawsNoLine() {
        let events = build([shot(1, at: 0), shot(2, at: nil), shot(3, at: 3)]).events
        XCTAssertEqual(events.count, 3)
        XCTAssertNil(events[0].to, "no line to it")
        XCTAssertNil(events[1].from)
        XCTAssertNil(events[1].to, "nor from it")
        XCTAssertNil(events[1].yards)
        XCTAssertEqual(events[1].strokes, 1)
    }

    func testNoGreenAnchorStopsTheLastShotAtItsOwnMarker() {
        let events = build([shot(1, at: 0), shot(2, at: 2), shot(3, at: nil, putt: true)], green: .some(nil)).events
        assertSame(events[1].from, spot(2))
        XCTAssertNil(events[1].to)
        XCTAssertNil(events[2].from, "putts have nowhere to be drawn")
    }

    func testPenaltiesSitInTheListAfterTheShotTheyFollowed() {
        let hole = build([shot(1, at: 0), shot(2, at: 1), shot(3, at: nil, putt: true)],
                         penalties: [penalty(.water, after: 1.5), penalty(.wrongBall, after: 0)], score: 6)
        XCTAssertEqual(hole.events.count, 3, "never an event")
        XCTAssertEqual(hole.penalties.map(\.afterEvents), [1, 1], "one logged before the first shot goes with it")
        XCTAssertEqual(hole.strokes(afterEvents: 0), 0)
        XCTAssertEqual(hole.strokes(afterEvents: 1), 4)
        XCTAssertEqual(hole.strokes(afterEvents: 3), 6, "every stroke counted at the end = the score")
    }

    func testHandScoredAndNotPlayedHoles() {
        let hand = build([], hole: hole(source: .hand, hand: 6), score: 6)
        XCTAssertEqual(hand.status, .handScored)
        XCTAssertEqual(hand.score, 6)
        XCTAssertTrue(hand.events.isEmpty)
        let kept = build([shot(1, at: 0)], hole: hole(source: .hand, hand: 6), score: 6)
        XCTAssertTrue(kept.events.isEmpty, "a typed score replaces whatever was tracked")
        XCTAssertEqual(build([], hole: hole(source: .notPlayed), score: nil).status, .notPlayed)
    }

    // MARK: Rule 7: steps

    private func moves(_ steps: [ReplayStep]) -> [[String]] {
        steps.map { $0.moves.map { ["A", "B"][$0.player] + "\($0.event + 1)" } }
    }

    func testTogetherMovesBothAtOnceThenTheLongerOneFinishes() {
        let steps = ReplayTimeline.steps(eventCounts: [3, 1], order: .together)
        XCTAssertEqual(moves(steps), [["A1", "B1"], ["A2"], ["A3"]])
    }

    func testAlternateTakesTurnsThenTheOtherFinishes() {
        let steps = ReplayTimeline.steps(eventCounts: [1, 3], order: .alternate)
        XCTAssertEqual(moves(steps), [["A1"], ["B1"], ["B2"], ["B3"]])
    }

    func testOnePlayerIsTheSameInEitherOrder() {
        for order in ReplayOrder.allCases {
            XCTAssertEqual(moves(ReplayTimeline.steps(eventCounts: [2], order: order)), [["A1"], ["A2"]])
        }
        XCTAssertTrue(ReplayTimeline.steps(eventCounts: [0, 0], order: .together).isEmpty)
    }

    func testFinishedEventsPerPlayer() {
        let steps = ReplayTimeline.steps(eventCounts: [2, 2], order: .alternate)
        XCTAssertEqual(ReplayTimeline.finishedEvents(player: 0, afterSteps: 3, in: steps), 2)
        XCTAssertEqual(ReplayTimeline.finishedEvents(player: 1, afterSteps: 3, in: steps), 1)
        XCTAssertEqual(ReplayTimeline.step(of: ReplayMove(player: 1, event: 1), in: steps), 3)
    }

    func testHolesNobodyPlayedAreSkipped() {
        let notPlayed = build([], hole: hole(source: .notPlayed), score: nil)
        let hand = build([], hole: hole(source: .hand, hand: 6), score: 6)
        let a = ReplayPlayer(name: "A", holes: [1: hand, 2: notPlayed, 3: notPlayed])
        let b = ReplayPlayer(name: "B", holes: [2: hand])
        XCTAssertEqual(ReplayTimeline.playableHoles([a]), [1])
        XCTAssertEqual(ReplayTimeline.playableHoles([a, b]), [1, 2], "one of them played it")
        XCTAssertEqual(a.total(through: 18), 6)
    }

    // MARK: The clock

    private func playback(_ counts: [Int: Int] = [1: 2, 3: 1], hole: Int = 1) -> ReplayPlayback {
        ReplayPlayback(stepCounts: counts, hole: hole)
    }

    /// Runs the clock like a display link would.
    private func run(_ start: ReplayPlayback, seconds: Double) -> ReplayPlayback {
        var now = start
        for _ in 0..<Int((seconds * 60).rounded(.up)) { now = now.advanced(by: 1.0 / 60) }
        return now
    }

    func testPlaysEveryHoleThenStops() {
        var now = playback().playing()
        var seen: [String] = []
        for _ in 0..<2_000 {
            now = now.advanced(by: 1.0 / 60)
            let at = "\(now.hole):\(now.finishedSteps)"
            if seen.last != at { seen.append(at) }
        }
        XCTAssertEqual(seen, ["1:0", "1:1", "1:2", "3:0", "3:1"])
        XCTAssertFalse(now.isPlaying)
        XCTAssertTrue(now.isAtEnd)
        XCTAssertEqual(now.playing().hole, 1, "Play at the end starts over")
    }

    func testABallLandsAtSixtyFivePercentThenRests() {
        let start = playback().playing()
        XCTAssertFalse(run(start, seconds: 1).hasLanded)
        let resting = run(start, seconds: 1.2)
        XCTAssertTrue(resting.hasLanded)
        XCTAssertEqual(resting.flight, 1)
        XCTAssertEqual(resting.finishedSteps, 0)
    }

    func testSpeedScalesTheClock() {
        XCTAssertEqual(run(playback().playing().at(.double), seconds: 0.9).finishedSteps, 1)
        XCTAssertEqual(run(playback().playing().at(.half), seconds: 3).finishedSteps, 0)
    }

    func testEasingIsSmoothstep() {
        XCTAssertEqual(ReplayTiming.eased(0), 0)
        XCTAssertEqual(ReplayTiming.eased(0.5), 0.5)
        XCTAssertEqual(ReplayTiming.eased(0.25), 0.15625, accuracy: 1e-9)
        XCTAssertEqual(ReplayTiming.eased(1), 1)
    }

    func testAHoleWithNoShotsIsShownThenPassed() {
        let start = playback([1: 0, 2: 1]).playing()
        XCTAssertEqual(run(start, seconds: 1.5).hole, 1)
        XCTAssertEqual(run(start, seconds: 1.9).hole, 2)
    }

    func testNextAndPreviousLandOnAFinishedShot() {
        let mid = run(playback().playing(), seconds: 2) // second shot in the air
        let next = mid.next()
        XCTAssertEqual([next.hole, next.finishedSteps], [1, 2])
        XCTAssertNil(next.flight)
        XCTAssertFalse(next.isPlaying)
        let over = next.next()
        XCTAssertEqual([over.hole, over.finishedSteps], [3, 1])
        XCTAssertEqual(over.next(), over, "nothing after the last shot")
        XCTAssertEqual([over.previous().hole, over.previous().finishedSteps], [1, 2])
        XCTAssertEqual(mid.previous().finishedSteps, 1, "back to the shot before the one in the air")
        XCTAssertEqual(mid.previous().previous().finishedSteps, 1, "the round's first shot is the first stop")
    }

    func testJumpingToAShotFinishesIt() {
        let there = playback().playing().jumping(toStep: 1)
        XCTAssertEqual(there.finishedSteps, 2)
        XCTAssertFalse(there.isPlaying)
        XCTAssertEqual(playback().jumping(toStep: 9), playback(), "no such shot")
    }

    func testFocusFollowsWhatIsHappening() {
        let start = playback()
        XCTAssertEqual(start.focusStep, 0)
        XCTAssertEqual(start.jumping(toStep: 0).focusStep, 0, "looking at the shot just finished")
        XCTAssertEqual(start.jumping(toStep: 0).playing().focusStep, 1)
        XCTAssertEqual(start.jumping(toStep: 1).playing().focusStep, 1, "holding on the last")
        XCTAssertNil(playback([1: 0]).focusStep)
    }

    func testReduceMotionShowsTheFinishedLineAtOnce() {
        let start = ReplayPlayback(stepCounts: [1: 1], hole: 1, reducesMotion: true).playing().advanced(by: 0.01)
        XCTAssertEqual(start.flight, 1)
        XCTAssertTrue(start.hasLanded)
    }
}
