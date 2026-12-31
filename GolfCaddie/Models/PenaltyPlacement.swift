import CoreLocation
import Foundation

/// Where a penalty sits: the shot it was taken after, and its place on the
/// map. The one rule the shot list, the map and replay share.
enum PenaltyPlacement {
    /// The shot a penalty follows: the one it was given, else the last hit
    /// before it was logged. `shots` in playing order; nil when there are none.
    static func shot(for penalty: Penalty, in shots: [Shot]) -> Shot? {
        if let given = penalty.afterShotID, let shot = shots.first(where: { $0.id == given }) { return shot }
        // The latest hit, not the last filed: a watch swing can arrive late.
        let latest = shots.filter { $0.timestamp <= penalty.timestamp }.reduce(nil as Shot?) { best, shot in
            best.map { shot.timestamp >= $0.timestamp } ?? true ? shot : best
        }
        return latest ?? shots.first
    }

    /// `penalty` given to a shot. Its time moves there too, so it keeps its
    /// place if that shot is deleted, and Undo still means the last stroke.
    static func placed(_ penalty: Penalty, afterShot id: UUID, in shots: [Shot]) -> Penalty {
        guard let index = shots.firstIndex(where: { $0.id == id }) else { return penalty }
        var placed = penalty
        placed.afterShotID = id
        let start = shots[index].timestamp
        let gap = index + 1 < shots.count ? shots[index + 1].timestamp.timeIntervalSince(start) : 2
        placed.timestamp = start.addingTimeInterval(max(0, min(1, gap / 2)))
        return placed
    }

    /// Where the golfer put it; nil = not placed on the map.
    static func spot(_ penalty: Penalty) -> CLLocationCoordinate2D? {
        coordinate(penalty.latitude, penalty.longitude)
    }

    /// Where `shot`'s ball was lost, when one of its penalties says so.
    static func spot(after shot: Shot, penalties: [Penalty], shots: [Shot]) -> CLLocationCoordinate2D? {
        penalties.lazy.filter { Self.shot(for: $0, in: shots)?.id == shot.id }.compactMap { spot($0) }.first
    }

    // MARK: A guess, until it is placed

    /// Shares of the way to the shot's end; penalties after one shot spread out.
    private static let shares = [0.5, 0.35, 0.65]
    /// A shot hit again from about the same place says nothing of where the
    /// ball went.
    private static let rehitMeters = 25.0
    private static let longestGuessMeters = 180.0

    /// On the way from the shot to the next one, or towards the green after a
    /// rehit or the last shot. nil when the shot has no place, or nothing to
    /// head for.
    static func guess(for penalty: Penalty, penalties: [Penalty], shots: [Shot],
                      green: CLLocationCoordinate2D?) -> CLLocationCoordinate2D? {
        guard let shot = shot(for: penalty, in: shots), let from = coordinate(shot.latitude, shot.longitude),
              let index = shots.firstIndex(where: { $0.id == shot.id }) else { return nil }
        let next = shots.dropFirst(index + 1).lazy.compactMap { coordinate($0.latitude, $0.longitude) }.first
        let onward = next.flatMap { Distance.meters(from: from, to: $0) >= rehitMeters ? $0 : nil }
        guard let to = onward ?? green ?? next else { return nil }
        let siblings = penalties.filter { Self.shot(for: $0, in: shots)?.id == shot.id }
        let order = siblings.firstIndex { $0.id == penalty.id } ?? 0
        let meters = Distance.meters(from: from, to: to)
        let share = min(1, longestGuessMeters / max(meters, 1)) * shares[order % shares.count]
        return CLLocationCoordinate2D(latitude: from.latitude + (to.latitude - from.latitude) * share,
                                      longitude: from.longitude + (to.longitude - from.longitude) * share)
    }

    private static func coordinate(_ latitude: Double?, _ longitude: Double?) -> CLLocationCoordinate2D? {
        guard let latitude, let longitude else { return nil }
        let c = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        return CLLocationCoordinate2DIsValid(c) ? c : nil
    }
}
