import CoreLocation
import Foundation
import GRDB

/// How far each club goes, worked out from the golfer's own shots. A shot's
/// distance runs from where it was hit to where the next one was hit, and
/// belongs to the club that hit it.
///
/// Logged shots are messy: a swing filed on the wrong hole or course gives
/// distances of hundreds of miles, and practice swings, chips and mishits give
/// a few yards. So impossible distances are dropped, then short ones, and the
/// answer is a good strike with the club (`percentile`), not the average.
@MainActor
final class ClubAverages {
    static let shared = ClubAverages()

    struct Estimate: Equatable {
        let yards: Int
        /// Shots the estimate rests on, after dropping the bad ones.
        let samples: Int
    }

    nonisolated static let minSamples = 3
    /// Shots under this share of the club's long ones are chips, mishits or
    /// practice swings.
    nonisolated static let shortShotShare = 0.4
    /// Matched the club actually played most often over 996 real shots.
    nonisolated static let percentile = 0.75
    private nonisolated static let longShotPercentile = 0.9

    private var cache: [String: Estimate]?
    private var lastComputeAt: Date?
    /// A round moves these little; a minute-old answer is fine in play.
    private let ttl: TimeInterval = 60

    /// nil when there are too few usable shots with the club.
    func estimate(for club: String) -> Estimate? {
        let isFresh = lastComputeAt.map { Date().timeIntervalSince($0) <= ttl } ?? false
        if let cache, isFresh { return cache[club] }
        do {
            let computed = try Self.compute()
            cache = computed
            lastComputeAt = Date()
            return computed[club]
        } catch {
            NSLog("[ClubAverages] couldn't read the shots: \(error)")
            return cache?[club]
        }
    }

    /// The yardage to show and suggest by: the golfer's own number, else what
    /// their shots say, else the club's starting yardage.
    func yards(for club: Club) -> Int {
        club.manualYards ?? estimate(for: club.id)?.yards ?? club.defaultYards
    }

    /// Force a recompute on the next query.
    func invalidate() {
        cache = nil
        lastComputeAt = nil
    }

    // MARK: - Working it out

    /// The farthest believable shot, yards. Beyond it the two shots weren't
    /// consecutive on the same hole.
    nonisolated static func longestBelievable(_ kind: ClubKind) -> Double {
        switch kind {
        case .wood: return 350
        case .hybrid: return 280
        case .iron: return 250
        case .wedge: return 170
        case .putter: return 0
        }
    }

    nonisolated static func estimate(distances: [Double], kind: ClubKind) -> Estimate? {
        let believable = distances.filter { $0 > 0 && $0 <= longestBelievable(kind) }.sorted()
        guard let long = value(at: longShotPercentile, in: believable) else { return nil }
        let solid = believable.filter { $0 >= long * shortShotShare }
        guard solid.count >= minSamples, let typical = value(at: percentile, in: solid) else { return nil }
        return Estimate(yards: Int(typical.rounded()), samples: solid.count)
    }

    private nonisolated static func value(at percentile: Double, in sorted: [Double]) -> Double? {
        sorted.isEmpty ? nil : sorted[Int(percentile * Double(sorted.count - 1))]
    }

    private static func compute() throws -> [String: Estimate] {
        let (shots, clubs) = try Database.shared.read { db in
            (try Shot.filter(Column("excludedAt") == nil)
                .order(Column("holeID"), Column("sequenceNumber")).fetchAll(db),
             try Club.fetchAll(db))
        }
        let kinds = Dictionary(uniqueKeysWithValues: clubs.map { ($0.id, $0.kind) })
        let samples = zip(shots, shots.dropFirst()).compactMap { shot, next -> (club: String, yards: Double)? in
            guard shot.holeID == next.holeID, !shot.isPutt, let club = shot.club,
                  let from = coordinate(shot), let to = coordinate(next) else { return nil }
            return (club, Distance.yards(fromMeters: Distance.meters(from: from, to: to)))
        }
        return Dictionary(grouping: samples, by: \.club).reduce(into: [:]) { result, entry in
            guard let kind = kinds[entry.key] else { return }
            result[entry.key] = estimate(distances: entry.value.map(\.yards), kind: kind)
        }
    }

    private static func coordinate(_ shot: Shot) -> CLLocationCoordinate2D? {
        guard let lat = shot.latitude, let lng = shot.longitude else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lng)
    }
}
