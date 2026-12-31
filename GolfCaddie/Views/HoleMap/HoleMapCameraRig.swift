import CoreLocation
import MapKit

/// Turns a `HoleFrame` into the camera that shows it on one live map. MapKit
/// doesn't document how camera distance relates to metres per point (it
/// depends on the view's height), nor that the camera's centre can be drawn
/// away from the view's centre, so both are measured on the map. Shared by the
/// round map and round replay.
@MainActor
final class HoleMapCameraRig {
    /// Measured on this map at this size: camera distance ÷ metres-per-point,
    /// and where the camera centre is drawn relative to the view's centre.
    private struct Calibration {
        let size: CGSize
        let factor: Double
        let centreOffset: CGVector
    }

    private var calibration: Calibration?
    var centreOffset: CGVector { calibration?.centreOffset ?? .zero }

    /// Calibrate only on a close, flat camera (far out the globe curves).
    private static let maxDistance: CLLocationDistance = 20_000
    private static let probeDistance: CLLocationDistance = 1_000

    /// The camera that shows `frame`; nil before the map can measure. Cached
    /// per view size. A map still on its whole-country opening camera is first
    /// moved close to `frame`, as that one is too curved to measure.
    func camera(for frame: HoleFrame, on map: MKMapView) -> MKMapCamera? {
        if calibration?.size != map.bounds.size {
            if map.camera.centerCoordinateDistance > Self.maxDistance {
                let probe = MKMapCamera(lookingAtCenter: frame.center, fromDistance: Self.probeDistance,
                                        pitch: 0, heading: frame.heading)
                map.setCamera(probe, animated: false)
            }
            guard measure(map) else { return nil }
        }
        guard let calibration else { return nil }
        return frame.recentered(forCameraCentreOffset: calibration.centreOffset, windowSize: map.bounds.size)
            .camera(distanceFactor: calibration.factor)
    }

    /// Shows `frame` at once, checking that the jump landed (the first
    /// measurement can come from a camera MapKit hadn't applied yet) and
    /// correcting it if not.
    func jump(to frame: HoleFrame, on map: MKMapView) {
        guard let camera = camera(for: frame, on: map) else { return }
        map.setCamera(camera, animated: false)
        for _ in 0..<2 where !landed(frame, on: map) { correct(to: frame, on: map) }
    }

    /// Re-measures and sets the camera again, without animation.
    func correct(to frame: HoleFrame, on map: MKMapView) {
        guard measure(map), let camera = camera(for: frame, on: map) else { return }
        map.setCamera(camera, animated: false)
    }

    /// Whether the map now shows `frame`: its centre at the view's centre and
    /// the expected scale (within a couple of points / percent).
    func landed(_ frame: HoleFrame, on map: MKMapView) -> Bool {
        let mid = CGPoint(x: map.bounds.midX, y: map.bounds.midY)
        let centre = map.convert(frame.center, toPointTo: map)
        guard abs(centre.x - mid.x) <= 2, abs(centre.y - mid.y) <= 2,
              let mpp = metersPerPoint(map) else { return false }
        return abs(mpp / frame.metersPerPoint - 1) <= 0.02
    }

    /// Measures again after the camera settled, when it is close enough.
    func cameraSettled(_ map: MKMapView) {
        if map.camera.centerCoordinateDistance <= Self.maxDistance { measure(map) }
    }

    @discardableResult
    private func measure(_ map: MKMapView) -> Bool {
        let size = map.bounds.size
        guard let metersPerPoint = metersPerPoint(map) else { return false }
        let distance = map.camera.centerCoordinateDistance
        guard distance > 0, distance.isFinite else { return false }
        let mid = CGPoint(x: map.bounds.midX, y: map.bounds.midY)
        let drawn = map.convert(map.camera.centerCoordinate, toPointTo: map)
        var offset = CGVector(dx: drawn.x - mid.x, dy: drawn.y - mid.y)
        if !offset.dx.isFinite || !offset.dy.isFinite || abs(offset.dx) > size.width / 2
            || abs(offset.dy) > size.height / 2 {
            offset = .zero
        }
        calibration = Calibration(size: size, factor: distance / metersPerPoint, centreOffset: offset)
        return true
    }

    /// Metres per point at the view's centre, horizontally (nil before the
    /// map can convert).
    func metersPerPoint(_ map: MKMapView) -> Double? {
        let size = map.bounds.size
        let step = min(100, size.width / 4)
        guard step >= 1, size.height >= 1 else { return nil }
        let mid = CGPoint(x: map.bounds.midX, y: map.bounds.midY)
        let a = map.convert(mid, toCoordinateFrom: map)
        let b = map.convert(CGPoint(x: mid.x + step, y: mid.y), toCoordinateFrom: map)
        guard CLLocationCoordinate2DIsValid(a), CLLocationCoordinate2DIsValid(b) else { return nil }
        let value = Distance.meters(from: a, to: b) / Double(step)
        return value > 0 && value.isFinite ? value : nil
    }
}
