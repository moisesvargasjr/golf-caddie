import CoreLocation
import MapKit
import UIKit

/// Camera, clock and content of `ReplayMap`. The order matters: the camera
/// moves first and the clock waits for it, because while MapKit animates a
/// camera, `convert` doesn't match what is on screen.
@MainActor
final class ReplayMapCoordinator: NSObject, MKMapViewDelegate {
    var parent: ReplayMap
    private weak var map: MKMapView?
    private let rig = HoleMapCameraRig()
    private let flightView = ReplayFlightView()
    private var link: CADisplayLink?
    private var lastTick: CFTimeInterval?

    /// What the camera was last sent to; see `CameraKey`.
    private var cameraKey: CameraKey?
    private var cameraIsMoving = false
    private var moveToken = 0
    /// The golfer moved the map: it stays theirs until the view changes.
    private var isUserFramed = false
    private var content = ReplayMapContent.empty

    /// The camera moves when this changes. A pan only survives changes of the
    /// free area and the shot, not another hole or view.
    private struct CameraKey: Equatable {
        let hole: Int
        let showsGreen: Bool
        let request: Int
        let size: CGSize
        let rect: CGRect?

        func isSameView(as other: CameraKey) -> Bool {
            hole == other.hole && request == other.request
        }
    }

    init(parent: ReplayMap) {
        self.parent = parent
        super.init()
    }

    // MARK: Lifecycle

    func install(on map: HoleMapView) {
        self.map = map
        flightView.frame = map.bounds
        flightView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        map.addSubview(flightView)
        map.onBoundsChange = { [weak self] map in self?.sync(map) }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func uninstall(from map: HoleMapView) {
        link?.invalidate()
        link = nil
        map.onBoundsChange = nil
        map.delegate = nil
    }

    func sync(_ map: MKMapView) {
        syncContent(map)
        syncCamera(map)
        drawFlight(map)
    }

    // MARK: Clock

    @objc private func tick(_ link: CADisplayLink) {
        guard let map else { return }
        let elapsed = lastTick.map { link.timestamp - $0 } ?? 0
        lastTick = link.timestamp
        guard !cameraIsMoving, map.window != nil else { return }
        let controller = parent.controller
        let before = controller.state
        controller.tick(elapsed)
        // Now, not on SwiftUI's next pass: a step that needs another view must
        // move the camera before its ball does.
        if controller.state != before { sync(map) } else { drawFlight(map) }
    }

    private func drawFlight(_ map: MKMapView) {
        let controller = parent.controller
        guard !cameraIsMoving, let progress = controller.flight else { return flightView.clear() }
        let balls = controller.movesInFlight.compactMap { move -> ReplayFlightView.Ball? in
            guard let event = controller.event(move), !event.isPutts, let from = event.from else { return nil }
            let start = map.convert(from, toPointTo: flightView)
            let end = event.to.map { map.convert($0, toPointTo: flightView) } ?? start
            return .init(player: move.player, start: start, end: end, parts: ReplayDash.parts(yards: Double(event.yards ?? 0),
                                                 isDashed: event.endIsApproximate))
        }
        flightView.show(balls, progress: progress)
    }

    // MARK: Camera

    private func syncCamera(_ map: MKMapView) {
        let controller = parent.controller, size = map.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let key = CameraKey(hole: controller.hole, showsGreen: controller.showsGreen,
                            request: controller.framingRequest,
                            size: size, rect: parent.unobstructedRect)
        guard key != cameraKey else { return }
        let last = cameraKey
        cameraKey = key
        if let last, last.isSameView(as: key), isUserFramed { return }
        isUserFramed = false
        guard let frame = frame(size: size) else { return }
        // The first view, and a changed window, are set at once.
        let animated = parent.animatesCamera && last != nil && last?.size == size
        animated ? glide(to: frame, on: map) : jump(to: frame, on: map)
    }

    private func frame(size: CGSize) -> HoleFrame? {
        let controller = parent.controller
        let points = controller.players.indices.flatMap { controller.replayHole($0)?.coordinates ?? [] }
        let rect = HoleFraming.usableRect(parent.unobstructedRect ?? CGRect(origin: .zero, size: size), in: size)
        let heading = HoleFraming.holeUpHeading(tee: controller.tee, green: controller.green, shots: points)
            .map { HoleFraming.screenHeading(holeUp: $0, freeRect: rect.size) } ?? 0
        if controller.showsGreen, let green = controller.green {
            return ReplayFraming.greenFrame(green: green, heading: heading, freeRect: rect, in: size)
        }
        return HoleFraming.fitHole(tee: controller.tee, green: controller.green, shots: points,
                                   unobstructedRect: rect, in: size, heading: heading)
    }

    private func jump(to frame: HoleFrame, on map: MKMapView) {
        moveToken += 1
        cameraIsMoving = false
        rig.jump(to: frame, on: map)
    }

    private func glide(to frame: HoleFrame, on map: MKMapView) {
        let fromWidth = (rig.metersPerPoint(map) ?? 0) * Double(map.bounds.width)
        guard let target = rig.camera(for: frame, on: map) else { return }
        moveToken += 1
        cameraIsMoving = true
        flightView.clear()
        let plan = HoleGlide.plan(from: map.camera, fromWidth: fromWidth, to: target,
                                  toWidth: frame.metersPerPoint * Double(map.bounds.width))
        run(plan.steps[...], token: moveToken, on: map, landingOn: frame)
    }

    private func run(_ steps: ArraySlice<HoleGlide.Step>, token: Int, on map: MKMapView, landingOn frame: HoleFrame) {
        guard let step = steps.first else {
            cameraIsMoving = false
            if !rig.landed(frame, on: map) { rig.correct(to: frame, on: map) }
            return drawFlight(map)
        }
        let camera = MKMapCamera(lookingAtCenter: step.center, fromDistance: step.distance, pitch: 0,
                                 heading: step.heading)
        let rest = steps.dropFirst()
        UIView.animate(withDuration: step.duration, delay: 0,
                       options: [rest.isEmpty ? .curveEaseOut : .curveEaseIn, .allowUserInteraction]) {
            map.setCamera(camera, animated: false)
        } completion: { [weak self, weak map] finished in
            guard let self, let map, token == self.moveToken else { return } // a newer move took over
            guard !self.isUserFramed else {
                self.cameraIsMoving = false // the golfer took the map
                return
            }
            self.run(finished ? rest : [], token: token, on: map, landingOn: frame)
        }
    }

    func mapView(_ mapView: MKMapView, regionWillChangeAnimated animated: Bool) {
        let recognizers = (mapView.gestureRecognizers ?? []) + mapView.subviews.flatMap { $0.gestureRecognizers ?? [] }
        if recognizers.contains(where: { $0.state == .began || $0.state == .changed }) { isUserFramed = true }
    }

    func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) { drawFlight(mapView) }

    // MARK: Content

    private func syncContent(_ map: MKMapView) {
        let next = ReplayMapContent.make(parent.controller, units: parent.units)
        guard next != content else { return }
        let stale = map.overlays.compactMap { $0 as? ReplayLine }.filter { !next.lines.contains($0.model) }
        map.removeOverlays(stale)
        for line in next.lines where !content.lines.contains(line) {
            map.addOverlays(ReplayLine.pair(line), level: .aboveLabels)
        }
        let old = map.annotations.compactMap { $0 as? ReplayAnnotation }
        map.removeAnnotations(old.filter { !next.markers.contains($0.model) })
        map.addAnnotations(next.markers.filter { !content.markers.contains($0) }.map(ReplayAnnotation.init))
        content = next
    }

    func mapView(_ mapView: MKMapView, rendererFor overlay: any MKOverlay) -> MKOverlayRenderer {
        guard let line = overlay as? ReplayLine else { return MKOverlayRenderer(overlay: overlay) }
        let renderer = MKMultiPolylineRenderer(multiPolyline: line)
        renderer.strokeColor = line.isOutline ? ReplayColors.outline : ReplayColors.player(line.model.player)
        renderer.lineWidth = line.isOutline ? ReplayFlightView.outlineWidth : ReplayFlightView.lineWidth
        renderer.lineCap = line.model.isDashed ? .butt : .round
        return renderer
    }

    func mapView(_ mapView: MKMapView, viewFor annotation: any MKAnnotation) -> MKAnnotationView? {
        guard let annotation = annotation as? ReplayAnnotation else { return nil }
        let view = (mapView.dequeueReusableAnnotationView(withIdentifier: ReplayMarkerView.reuseID)
            as? ReplayMarkerView) ?? ReplayMarkerView(annotation: annotation, reuseIdentifier: ReplayMarkerView.reuseID)
        view.annotation = annotation
        view.configure(annotation.model)
        return view
    }
}
