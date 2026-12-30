import CoreLocation
import Foundation

/// "You forgot to finish the hole": spots a swing that belongs to the NEXT
/// hole while the round is still on the previous one, so it (and any swings
/// already misfiled after the green) can be filed where they were played.
///
/// Two signals, both only after the golfer has been at the current green:
/// - **tee**: the swing is at the next hole's tee, closer to it than to the
///   green just played, a minute or more after the last stroke;
/// - **far**: the swing is well away from the green just played. This catches
///   tee shots the first signal missed (other tee markers, no tee point).
///
/// Thresholds were replayed over 21 real rounds (2026-12-28): 2 false alarms in
/// about 1,220 swings, and 83% of simulated forgotten finishes caught within
/// three swings.
enum HoleHandoff {
    /// A stroke this close to the green means the golfer got there (yards).
    static let atGreenYards = 40.0
    static let nextTeeYards = 60.0
    static let farFromGreenYards = 90.0
    /// Misfiled strokes to bring along are at least this far from the old green.
    static let leftGreenYards = 60.0
    static let minimumTeeGap: TimeInterval = 60

    struct Swing {
        let coordinate: CLLocationCoordinate2D
        let timestamp: Date
    }

    /// nil = the swing belongs to the current hole. Otherwise the ids of
    /// strokes already on it that belong to the next hole too (often empty),
    /// in order.
    static func misfiledShots(incoming: Swing, shots: [Shot], green: CLLocationCoordinate2D?,
                              nextTee: CLLocationCoordinate2D?) -> [UUID]? {
        guard let green else { return nil }
        // Only strokes played before this swing say anything: a late delivery
        // from the watch can file the putts ahead of the approach.
        let earlier = shots.filter { $0.timestamp < incoming.timestamp }.sorted { $0.timestamp < $1.timestamp }
        guard let lastAtGreen = earlier.lastIndex(where: { isAtGreen($0, green: green) }),
              earlier.contains(where: { !$0.isPutt }) else { return nil }

        let fromGreen = yards(incoming.coordinate, green)
        let sinceLast = earlier.last.map { incoming.timestamp.timeIntervalSince($0.timestamp) } ?? 0
        let atNextTee = nextTee.map { tee in
            let fromTee = yards(incoming.coordinate, tee)
            return fromTee <= nextTeeYards && fromTee < fromGreen && sinceLast >= minimumTeeGap
        } ?? false
        guard atNextTee || fromGreen >= farFromGreenYards else { return nil }

        return earlier[(lastAtGreen + 1)...]
            .drop { shot in
                guard let at = coordinate(shot) else { return true }
                return yards(at, green) < leftGreenYards
            }
            .map(\.id)
    }

    private static func isAtGreen(_ shot: Shot, green: CLLocationCoordinate2D) -> Bool {
        // A putt logged somewhere else (caught up on from the next tee) isn't
        // on this green; one without a location is taken at its word.
        guard let at = coordinate(shot) else { return shot.isPutt }
        return yards(at, green) <= (shot.isPutt ? leftGreenYards : atGreenYards)
    }

    private static func coordinate(_ shot: Shot) -> CLLocationCoordinate2D? {
        guard let lat = shot.latitude, let lng = shot.longitude else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lng)
    }

    private static func yards(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        Distance.yards(fromMeters: Distance.meters(from: a, to: b))
    }
}
