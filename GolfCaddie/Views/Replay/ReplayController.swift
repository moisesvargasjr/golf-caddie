import CoreLocation
import Foundation
import Observation

/// A replay in progress: who is in it, where playback is, and what the camera
/// should show. The map's display link drives `tick`; views read `state`,
/// which only changes when something on screen other than the ball does, so
/// SwiftUI isn't re-run every frame.
@MainActor
@Observable
final class ReplayController {
    /// `ReplayPlayback` without the clock.
    struct State: Equatable {
        let hole: Int
        let finishedSteps: Int
        let focusStep: Int?
        let isPlaying: Bool
        let isInFlight: Bool
        let hasLanded: Bool
        let isHoleDone: Bool
        let isAtEnd: Bool
        let speed: ReplaySpeed
    }

    private(set) var players: [ReplayPlayer]
    private(set) var order = ReplayOrder.together
    private(set) var state: State
    /// The steps of the hole on screen.
    private(set) var steps: [ReplayStep]
    private(set) var view = ReplayView.auto
    /// Bumped by a tap on Auto / Hole / Green and by another golfer, so the
    /// camera frames again, also after a pan, when the view hasn't changed.
    private(set) var framingRequest = 0

    let greens: [Int: CLLocationCoordinate2D]
    let tees: [Int: CLLocationCoordinate2D]
    @ObservationIgnored private let reducesMotion: Bool
    @ObservationIgnored private var playback: ReplayPlayback {
        didSet { publish(from: oldValue) }
    }

    init(players: [ReplayPlayer], tees: [Int: CLLocationCoordinate2D], greens: [Int: CLLocationCoordinate2D],
         hole: Int, reducesMotion: Bool = false) {
        self.players = players
        self.tees = tees
        self.greens = greens
        self.reducesMotion = reducesMotion
        let playback = Self.playback(players, order: .together, hole: hole, reducesMotion: reducesMotion)
        self.playback = playback
        state = Self.state(playback)
        steps = Self.steps(players, hole: playback.hole, order: .together)
    }

    // MARK: What is on screen

    var hole: Int { state.hole }
    var green: CLLocationCoordinate2D? { greens[state.hole] }
    var tee: CLLocationCoordinate2D? { tees[state.hole] }
    var holeBefore: Int? { playback.holeBefore }
    var holeAfter: Int? { playback.holeAfter }
    /// Progress of the balls in the air (not observed: read it per frame).
    var flight: Double? { playback.flight }

    func replayHole(_ player: Int) -> ReplayHole? {
        players.indices.contains(player) ? players[player].holes[state.hole] : nil
    }

    func event(_ move: ReplayMove) -> ReplayEvent? {
        guard let events = replayHole(move.player)?.events, events.indices.contains(move.event) else { return nil }
        return events[move.event]
    }

    /// Finished events of `player` on this hole.
    func finishedEvents(_ player: Int) -> Int {
        ReplayTimeline.finishedEvents(player: player, afterSteps: state.finishedSteps, in: steps)
    }

    /// The moves in the air; empty between shots.
    var movesInFlight: [ReplayMove] {
        state.isInFlight && steps.indices.contains(state.finishedSteps) ? steps[state.finishedSteps].moves : []
    }

    /// The event of `player` being looked at: in the air, else last finished.
    func currentEvent(_ player: Int) -> Int? {
        if let move = movesInFlight.first(where: { $0.player == player }) { return move.event }
        let finished = finishedEvents(player)
        return finished > 0 ? finished - 1 : nil
    }

    /// The camera belongs on the green rather than the whole hole.
    var showsGreen: Bool {
        switch view {
        case .hole: return false
        case .green: return green != nil
        case .auto:
            guard let focus = state.focusStep, steps.indices.contains(focus) else { return false }
            return ReplayFraming.startsNearGreen(steps[focus].moves.map { event($0)?.from }, green: green)
        }
    }

    // MARK: Actions

    func tick(_ seconds: TimeInterval) { playback = playback.advanced(by: seconds) }
    func togglePlay() { playback = playback.isPlaying ? playback.pausing() : playback.playing() }
    func pause() { playback = playback.pausing() }
    func next() { playback = playback.next() }
    func previous() { playback = playback.previous() }
    func open(hole: Int) { playback = playback.opening(hole) }
    func set(speed: ReplaySpeed) { playback = playback.at(speed) }

    func jump(to move: ReplayMove) {
        guard let step = ReplayTimeline.step(of: move, in: steps) else { return }
        playback = playback.jumping(toStep: step)
    }

    func set(view: ReplayView) {
        self.view = view
        framingRequest += 1
    }

    func set(order: ReplayOrder) {
        guard order != self.order else { return }
        self.order = order
        restart()
    }

    /// Adds, swaps or removes the second golfer.
    func compare(as name: String, with other: ReplayPlayer?) {
        players = players.prefix(1).map { ReplayPlayer(name: name, holes: $0.holes) } + [other].compactMap { $0 }
        if other == nil { order = .together }
        framingRequest += 1
        restart()
    }

    /// The steps changed: the hole on screen starts over.
    private func restart() {
        let hole = playback.hole, speed = playback.speed
        steps = Self.steps(players, hole: hole, order: order)
        playback = Self.playback(players, order: order, hole: hole, reducesMotion: reducesMotion).at(speed)
    }

    private func publish(from old: ReplayPlayback) {
        if playback.hole != old.hole { steps = Self.steps(players, hole: playback.hole, order: order) }
        let next = Self.state(playback)
        if next != state { state = next }
    }

    private static func state(_ p: ReplayPlayback) -> State {
        State(hole: p.hole, finishedSteps: p.finishedSteps, focusStep: p.focusStep, isPlaying: p.isPlaying,
              isInFlight: p.flight != nil, hasLanded: p.hasLanded, isHoleDone: p.isHoleDone, isAtEnd: p.isAtEnd,
              speed: p.speed)
    }

    private static func steps(_ players: [ReplayPlayer], hole: Int, order: ReplayOrder) -> [ReplayStep] {
        ReplayTimeline.steps(eventCounts: players.map { $0.holes[hole]?.events.count ?? 0 }, order: order)
    }

    private static func playback(_ players: [ReplayPlayer], order: ReplayOrder, hole: Int,
                                 reducesMotion: Bool) -> ReplayPlayback {
        let counts = ReplayTimeline.playableHoles(players).map { ($0, steps(players, hole: $0, order: order).count) }
        return ReplayPlayback(stepCounts: Dictionary(uniqueKeysWithValues: counts), hole: hole,
                              reducesMotion: reducesMotion)
    }
}
