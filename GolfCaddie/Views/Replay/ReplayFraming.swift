import CoreLocation
import Foundation

/// What the replay camera shows.
enum ReplayView: String, CaseIterable {
    /// The hole, then the green once every ball starts near it.
    case auto, hole, green
}

/// The replay camera's own rules; the fitting is `HoleFraming`'s.
enum ReplayFraming {
    /// Auto goes to the green when every moving ball starts this close to it.
    static let nearGreenYards: Double = 36
    /// Across the free area in the green view (84 yd): a ball that starts
    /// `nearGreenYards` away is still in it.
    static let greenSpanMeters: Double = 84 * 0.9144

    static func startsNearGreen(_ starts: [CLLocationCoordinate2D?], green: CLLocationCoordinate2D?) -> Bool {
        guard let green, !starts.isEmpty else { return false }
        return starts.allSatisfy { start in
            guard let start else { return false }
            return Distance.yards(fromMeters: Distance.meters(from: start, to: green)) <= nearGreenYards
        }
    }

    static func greenFrame(green: CLLocationCoordinate2D, heading: CLLocationDirection,
                           freeRect: CGRect, in size: CGSize) -> HoleFrame? {
        HoleFraming.fit(points: [green], unobstructedRect: freeRect, in: size, heading: heading,
                        minimumSpan: greenSpanMeters)
    }
}
