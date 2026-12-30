import CoreLocation
import Foundation

/// Reads rounds for a replay. Reads only: replaying never writes. Synchronous
/// GRDB reads — call from `onAppear` or a button action, never a `.task`.
@MainActor
enum ReplayLoader {
    /// Another finished round of the golfer's on the same course.
    struct Candidate: Identifiable {
        let round: Round
        /// "OCT 23 · 79".
        let title: String
        var id: UUID { round.id }
    }

    /// Something to play: a finished, tracked round with a placed full shot.
    static func canReplay(_ round: Round) -> Bool {
        guard round.endedAt != nil, round.mode != .casual else { return false }
        return ((try? ShotRepository.shotsForRound(round.id)) ?? [])
            .contains { !$0.isPutt && $0.latitude != nil && $0.longitude != nil }
    }

    /// Hole by hole, with the scores the scorecard shows (`ScorecardModel`).
    static func player(round: Round, name: String) throws -> ReplayPlayer {
        let inputs = try HoleRepository.holesForRound(round.id).map { hole in
            (hole: hole, shots: try ShotRepository.shotsForHole(hole.id),
             penalties: try PenaltyRepository.penaltiesForHole(hole.id))
        }
        let course = try round.curatedCourseId.flatMap { try CourseDataRepository.course(byId: $0) }
        let locals = try round.curatedCourseId.map { try LocalAnchorRepository.anchorsForCourse($0) } ?? []
        let card = ScorecardModel.build(
            holes: inputs.map { .init(hole: $0.hole, shots: $0.shots, penaltyStrokes: $0.penalties.totalStrokes) },
            course: course, localAnchors: Dictionary(locals.map { ($0.holeNumber, $0) }, uniquingKeysWith: { a, _ in a }),
            startingHole: round.startingHole)
        let greens = HoleAnchorTable.load(courseId: round.curatedCourseId).byHole
        let holes = card.columns.map { column in
            let input = inputs.first { $0.hole.holeNumber == column.number }
            return ReplayHoleBuilder.build(
                number: column.number, hole: input?.hole, shots: input?.shots ?? [], penalties: input?.penalties ?? [],
                score: column.score, par: column.par, yards: column.yards, green: greens[column.number]?.green,
                clubName: { ClubCatalog.shared.shortName(id: $0) })
        }
        return ReplayPlayer(name: name, holes: Dictionary(uniqueKeysWithValues: holes.map { ($0.number, $0) }))
    }

    static func controller(round: Round, hole: Int, reducesMotion: Bool) throws -> ReplayController {
        let anchors = HoleAnchorTable.load(courseId: round.curatedCourseId).byHole
        return ReplayController(players: [try player(round: round, name: ReviewText.dateText(round.startedAt))],
                                tees: anchors.compactMapValues(\.tee), greens: anchors.compactMapValues(\.green),
                                hole: hole, reducesMotion: reducesMotion)
    }

    /// Rounds to compare with, newest first. None without a linked course:
    /// the two have to share holes.
    static func candidates(for round: Round) throws -> [Candidate] {
        guard let course = round.curatedCourseId else { return [] }
        let others = try RoundRepository.allRounds()
            .filter { $0.id != round.id && $0.curatedCourseId == course && canReplay($0) }
            .sorted { $0.startedAt > $1.startedAt }
        let names = ReplayText.names(others + [round])
        return try zip(others, names).map { other, name in
            // The replay's own total, so the menu never disagrees with it.
            let total = try player(round: other, name: name).total(through: HoleScoring.holeRange.upperBound)
            return Candidate(round: other, title: name + (total.map { " · \($0)" } ?? ""))
        }
    }
}
