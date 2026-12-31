#if DEBUG
import CoreLocation
import Foundation

/// `-DebugForgotFinish 1` (with `-DebugStartRound 1 -DebugFreshRound 1`): plays
/// a made-up hole 1 without finishing it, then hole 2's first two shots, so the
/// round moves on by itself. For screenshots and the UI test.
@MainActor
enum DebugForgottenFinish {
    private static let courseId = "debug-forgotten-finish"
    private static let lng = -117.1
    private static let holes: [(tee: Double, green: Double)] = [(33.1000, 33.1030), (33.1036, 33.1066)]
    private static let swings: [(lat: Double, east: Double, club: String, minute: Double)] = [
        (33.1000, 0, "driver", 0), (33.1018, 0.0002, "sevenIron", 4), (33.1028, -0.0001, "lobWedge", 8),
        (33.1036, 0, "driver", 14), (33.1053, 0.0002, "nineIron", 18),
    ]

    static func play(on controller: RoundController) {
        do {
            for (i, hole) in holes.enumerated() {
                for (which, lat) in [(LocalAnchorRepository.AnchorKind.tee, hole.tee), (.green, hole.green)] {
                    try LocalAnchorRepository.setPoint(courseId: courseId, holeNumber: i + 1, which: which,
                                                       point: GeoPoint(lat: lat, lng: lng))
                }
            }
            controller.setCuratedCourseId(courseId)
            let start = Date().addingTimeInterval(-20 * 60)
            for swing in swings {
                try controller.ingestAutoShot(
                    at: CLLocationCoordinate2D(latitude: swing.lat, longitude: lng + swing.east), accuracy: 5,
                    club: try ClubRepository.club(id: swing.club), timestamp: start.addingTimeInterval(swing.minute * 60))
            }
        } catch {
            NSLog("[DebugForgottenFinish] failed: \(error)")
        }
    }
}
#endif
