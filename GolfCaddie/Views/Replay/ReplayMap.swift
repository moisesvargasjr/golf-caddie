import CoreLocation
import MapKit
import SwiftUI

/// Colours of the golfers in a replay. Never a score: the course map uses
/// amber for that, so the letters on the markers say who is who too.
enum ReplayColors {
    static let players = [UIColor(red: 1, green: 0xA0 / 255.0, blue: 0x3A / 255.0, alpha: 1),
                          UIColor(red: 0x5F / 255.0, green: 0xDC / 255.0, blue: 1, alpha: 1)]
    static let outline = UIColor(red: 0x10 / 255.0, green: 0x1C / 255.0, blue: 0x16 / 255.0, alpha: 0.9)

    static func player(_ index: Int) -> UIColor { players[index % players.count] }
}

/// Round replay's map: satellite from above, read-only. Finished shots are
/// overlays and annotations, which MapKit keeps on the ground; only the balls
/// in the air are drawn above the map, every display frame. Nothing here
/// writes to the round.
struct ReplayMap: UIViewRepresentable {
    let controller: ReplayController
    /// Read here so SwiftUI updates the map when they change.
    let state: ReplayController.State
    let framingRequest: Int
    /// Free area for framing, in the map's own coordinates; nil = the whole map.
    let unobstructedRect: CGRect?
    let units: Units
    let animatesCamera: Bool

    func makeCoordinator() -> ReplayMapCoordinator { ReplayMapCoordinator(parent: self) }

    func makeUIView(context: Context) -> HoleMapView {
        let map = HoleMapView()
        map.delegate = context.coordinator
        map.preferredConfiguration = MKImageryMapConfiguration()
        map.showsCompass = false
        map.showsScale = false
        map.isPitchEnabled = false // framing assumes a flat, top-down camera
        map.cameraZoomRange = MKMapView.CameraZoomRange(minCenterCoordinateDistance: HoleMapLoupe.closestDistance)
        context.coordinator.install(on: map)
        return map
    }

    func updateUIView(_ map: HoleMapView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.sync(map)
    }

    static func dismantleUIView(_ map: HoleMapView, coordinator: ReplayMapCoordinator) {
        coordinator.uninstall(from: map)
    }
}
