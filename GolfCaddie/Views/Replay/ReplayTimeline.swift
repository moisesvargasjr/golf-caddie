import Foundation

/// How two golfers' shots are played.
enum ReplayOrder: String, CaseIterable {
    case together
    /// A1, B1, A2, B2 — turns, not "farthest away plays first".
    case alternate
}

/// One golfer's event (indexes into the replay's players and the hole's events).
struct ReplayMove: Hashable {
    let player: Int
    let event: Int
}

/// The moves that play at once.
struct ReplayStep: Equatable {
    let moves: [ReplayMove]
}

enum ReplayTimeline {
    /// `eventCounts`: events on the hole, per player.
    static func steps(eventCounts: [Int], order: ReplayOrder) -> [ReplayStep] {
        let rounds = (0..<(eventCounts.max() ?? 0)).map { event in
            eventCounts.indices.filter { event < eventCounts[$0] }.map { ReplayMove(player: $0, event: event) }
        }
        switch order {
        case .together: return rounds.map(ReplayStep.init)
        case .alternate: return rounds.flatMap { $0.map { ReplayStep(moves: [$0]) } }
        }
    }

    /// How many of `player`'s events are over once `count` steps are.
    static func finishedEvents(player: Int, afterSteps count: Int, in steps: [ReplayStep]) -> Int {
        steps.prefix(count).reduce(0) { $0 + $1.moves.filter { $0.player == player }.count }
    }

    static func step(of move: ReplayMove, in steps: [ReplayStep]) -> Int? {
        steps.firstIndex { $0.moves.contains(move) }
    }

    /// Holes playback stops on, in card order: someone has a score or shots.
    static func playableHoles(_ players: [ReplayPlayer]) -> [Int] {
        HoleScoring.holeRange.filter { number in players.contains { $0.holes[number]?.isPlayable == true } }
    }
}

enum ReplaySpeed: Double, CaseIterable {
    case half = 0.5, normal = 1, double = 2

    var title: String {
        switch self {
        case .half: return "½×"
        case .normal: return "1×"
        case .double: return "2×"
        }
    }
}

/// Playback values that felt right in the prototype.
enum ReplayTiming {
    static let step: TimeInterval = 1.7
    /// The ball moves for this part of a step, then rests.
    static let flightFraction = 0.65
    static let holeHold: TimeInterval = 1.8
    /// A longer frame gap (backgrounded, a stall) counts as this much.
    static let longestTick: TimeInterval = 0.1

    /// Smoothstep.
    static func eased(_ u: Double) -> Double {
        let u = min(max(u, 0), 1)
        return u * u * (3 - 2 * u)
    }
}

/// Where playback is. Pure value: every action and clock tick returns the
/// next one. A position is "this many steps of this hole are finished", plus
/// the time into the step (or end-of-hole hold) being played.
struct ReplayPlayback: Equatable {
    /// Steps per playable hole.
    private let stepCounts: [Int: Int]
    private let reducesMotion: Bool
    private(set) var hole: Int
    private(set) var finishedSteps = 0
    private(set) var elapsed: TimeInterval = 0
    private(set) var isPlaying = false
    private(set) var speed = ReplaySpeed.normal

    init(stepCounts: [Int: Int], hole: Int, reducesMotion: Bool = false) {
        self.stepCounts = stepCounts
        self.reducesMotion = reducesMotion
        let holes = stepCounts.keys.sorted()
        self.hole = holes.first { $0 >= hole } ?? holes.last ?? hole
    }

    var stepCount: Int { stepCounts[hole] ?? 0 }
    var isHoleDone: Bool { finishedSteps >= stepCount }
    var isAtEnd: Bool { isHoleDone && holeAfter == nil }
    var holeAfter: Int? { stepCounts.keys.filter { $0 > hole }.min() }
    var holeBefore: Int? { stepCounts.keys.filter { $0 < hole }.max() }

    /// Progress of the balls in the air, 0…1 (1 = landed, resting); nil
    /// between shots.
    var flight: Double? {
        guard !isHoleDone, elapsed > 0 else { return nil }
        guard !reducesMotion else { return 1 }
        return ReplayTiming.eased(elapsed / (ReplayTiming.step * ReplayTiming.flightFraction))
    }

    var hasLanded: Bool { (flight ?? 0) >= 1 }

    /// The step to look at: the one playing (or about to), else the one last
    /// finished. nil on a hole with none.
    var focusStep: Int? {
        guard stepCount > 0 else { return nil }
        let step = isPlaying || elapsed > 0 ? finishedSteps : finishedSteps - 1
        return min(max(step, 0), stepCount - 1)
    }

    // MARK: Clock

    func advanced(by seconds: TimeInterval) -> ReplayPlayback {
        guard isPlaying, seconds > 0 else { return self }
        let time = elapsed + min(seconds, ReplayTiming.longestTick) * speed.rawValue
        guard isHoleDone else {
            // The rest of the tick is dropped: the camera may move first.
            return time < ReplayTiming.step ? with { $0.elapsed = time }
                : with { $0.finishedSteps += 1; $0.elapsed = 0 }
        }
        guard time >= ReplayTiming.holeHold else { return with { $0.elapsed = time } }
        guard let next = holeAfter else { return paused(atSteps: finishedSteps) }
        return opening(next).with { $0.isPlaying = true }
    }

    // MARK: Actions

    /// Play; from the very end, the round starts over.
    func playing() -> ReplayPlayback {
        let start = isAtEnd ? opening(stepCounts.keys.min() ?? hole) : self
        return start.with { $0.isPlaying = !stepCounts.isEmpty }
    }

    func pausing() -> ReplayPlayback { with { $0.isPlaying = false } }

    func at(_ speed: ReplaySpeed) -> ReplayPlayback { with { $0.speed = speed } }

    /// The next finished shot: the one in the air or next up, else the next
    /// hole's first.
    func next() -> ReplayPlayback {
        if !isHoleDone { return paused(atSteps: finishedSteps + 1) }
        guard let next = holeAfter else { return paused(atSteps: finishedSteps) }
        let there = opening(next)
        return there.paused(atSteps: min(1, there.stepCount))
    }

    /// The finished shot before, back into the previous hole.
    func previous() -> ReplayPlayback {
        let target = !isHoleDone && elapsed > 0 ? finishedSteps : finishedSteps - 1
        if target >= 1 { return paused(atSteps: target) }
        guard let before = holeBefore else { return paused(atSteps: min(1, stepCount)) }
        let there = opening(before)
        return there.paused(atSteps: there.stepCount)
    }

    /// Finished on `step` of this hole; unchanged when there is no such step.
    func jumping(toStep step: Int) -> ReplayPlayback {
        (0..<stepCount).contains(step) ? paused(atSteps: step + 1) : self
    }

    /// `hole` from its first shot, paused; unchanged when it isn't playable.
    func opening(_ hole: Int) -> ReplayPlayback {
        guard stepCounts[hole] != nil else { return self }
        return with { $0.hole = hole }.paused(atSteps: 0)
    }

    private func paused(atSteps count: Int) -> ReplayPlayback {
        with { $0.finishedSteps = count; $0.elapsed = 0; $0.isPlaying = false }
    }

    private func with(_ change: (inout ReplayPlayback) -> Void) -> ReplayPlayback {
        var copy = self
        change(&copy)
        return copy
    }
}
