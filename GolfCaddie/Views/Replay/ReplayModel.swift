import CoreLocation
import Foundation

// Round replay (docs/REPLAY.md): what one golfer did on a hole, as the events
// playback shows. Pure; built from rows by `ReplayHoleBuilder`.

/// One golfer in a replay.
struct ReplayPlayer {
    let name: String
    let holes: [Int: ReplayHole]

    /// Strokes over every scored hole up to and including `hole`; nil when
    /// none has a score.
    func total(through hole: Int) -> Int? {
        let scores = holes.filter { $0.key <= hole }.compactMap(\.value.score)
        return scores.isEmpty ? nil : scores.reduce(0, +)
    }
}

struct ReplayHole {
    enum Status: Equatable {
        case tracked
        /// The score was typed in; its shots aren't shown.
        case handScored
        case notPlayed
        /// No row for this hole in the round.
        case missing
    }

    let number: Int
    let par: Int?
    let yards: Int?
    /// The scorecard's score; never counted here.
    let score: Int?
    let status: Status
    let events: [ReplayEvent]
    let penalties: [ReplayPenalty]

    /// Playback stops on it: a score to show or shots to play.
    var isPlayable: Bool { status != .notPlayed && (score != nil || !events.isEmpty) }

    /// Strokes once the first `count` events are finished, penalties included.
    func strokes(afterEvents count: Int) -> Int {
        guard count > 0 else { return 0 }
        return events.prefix(count).reduce(0) { $0 + $1.strokes }
            + penalties.filter { $0.afterEvents <= count }.reduce(0) { $0 + $1.strokes }
    }

    /// Everything on the hole with a place on the map.
    var coordinates: [CLLocationCoordinate2D] {
        events.flatMap { [$0.from, $0.to].compactMap { $0 } } + penalties.compactMap(\.spot)
    }
}

/// A full shot, or all of a hole's putts together.
struct ReplayEvent {
    enum Kind: Equatable {
        case shot(number: Int, club: String?)
        case putts(count: Int)
    }

    let kind: Kind
    /// Where it was hit from; nil when it has no location.
    let from: CLLocationCoordinate2D?
    /// Where it finished; nil when that isn't known.
    let to: CLLocationCoordinate2D?
    let yards: Int?
    /// `to` is the green or the first putt, not a tracked ball: drawn dashed.
    let endIsApproximate: Bool

    var strokes: Int {
        switch kind {
        case .shot: return 1
        case let .putts(count): return count
        }
    }

    var isPutts: Bool {
        if case .putts = kind { return true }
        return false
    }
}

struct ReplayPenalty {
    let name: String
    let strokes: Int
    /// Where the ball went; nil unless the golfer put it on the map.
    let spot: CLLocationCoordinate2D?
    /// It counts once this many events are finished.
    let afterEvents: Int
}

/// A hole's rows → what replay shows.
enum ReplayHoleBuilder {
    /// `shots` are the hole's counted shots (`ShotRepository.shotsForHole`
    /// leaves excluded ones out); `score` is the scorecard's.
    static func build(number: Int, hole: Hole?, shots: [Shot], penalties: [Penalty], score: Int?,
                      par: Int?, yards: Int?, green: CLLocationCoordinate2D?,
                      clubName: (String?) -> String?) -> ReplayHole {
        let status = status(of: hole)
        let ordered = status == .tracked ? shots.sorted { $0.sequenceNumber < $1.sequenceNumber } : []
        let full = ordered.filter { !$0.isPutt }, putts = ordered.filter(\.isPutt)
        let firstPutt = putts.lazy.compactMap(coordinate).first
        let events = fullShots(full, lastEnd: firstPutt ?? green, clubName: clubName,
                               penaltySpot: { PenaltyPlacement.spot(after: $0, penalties: penalties, shots: ordered) })
            + puttEvent(putts, at: firstPutt ?? green)
        return ReplayHole(number: number, par: par, yards: yards, score: score, status: status, events: events,
                          penalties: status == .tracked ? place(penalties, after: ordered, full: full) : [])
    }

    private static func status(of hole: Hole?) -> ReplayHole.Status {
        guard let hole else { return .missing }
        if hole.isNotPlayed { return .notPlayed }
        return hole.isHandScored ? .handScored : .tracked
    }

    /// Each shot ends where the next was hit, or where its ball was lost; the
    /// last at `lastEnd`.
    private static func fullShots(_ shots: [Shot], lastEnd: CLLocationCoordinate2D?,
                                  clubName: (String?) -> String?,
                                  penaltySpot: (Shot) -> CLLocationCoordinate2D?) -> [ReplayEvent] {
        shots.enumerated().map { index, shot in
            let isLast = index == shots.count - 1
            let from = coordinate(shot)
            let lost = penaltySpot(shot)
            let end = lost ?? (isLast ? lastEnd : coordinate(shots[index + 1]))
            let to = from == nil ? nil : end
            return ReplayEvent(kind: .shot(number: shot.sequenceNumber, club: clubName(shot.club)),
                               from: from, to: to, yards: yards(from, to),
                               endIsApproximate: isLast && lost == nil && to != nil)
        }
    }

    private static func puttEvent(_ putts: [Shot], at spot: CLLocationCoordinate2D?) -> [ReplayEvent] {
        guard !putts.isEmpty else { return [] }
        return [ReplayEvent(kind: .putts(count: putts.count), from: spot, to: spot, yards: nil,
                            endIsApproximate: true)]
    }

    /// Each after its shot's event; the putts are one event, the last.
    private static func place(_ penalties: [Penalty], after shots: [Shot], full: [Shot]) -> [ReplayPenalty] {
        penalties.sorted { $0.timestamp < $1.timestamp }.map { penalty in
            let shot = PenaltyPlacement.shot(for: penalty, in: shots)
            let index = shot.map { shot in full.firstIndex { $0.id == shot.id } ?? full.count } ?? 0
            return ReplayPenalty(name: penalty.type.displayName, strokes: penalty.strokeCount,
                                 spot: PenaltyPlacement.spot(penalty), afterEvents: index + 1)
        }
    }

    private static func yards(_ a: CLLocationCoordinate2D?, _ b: CLLocationCoordinate2D?) -> Int? {
        guard let a, let b else { return nil }
        return Int(Distance.yards(fromMeters: Distance.meters(from: a, to: b)).rounded())
    }

    private static func coordinate(_ shot: Shot) -> CLLocationCoordinate2D? {
        guard let lat = shot.latitude, let lng = shot.longitude else { return nil }
        let c = CLLocationCoordinate2D(latitude: lat, longitude: lng)
        return CLLocationCoordinate2DIsValid(c) ? c : nil
    }
}
