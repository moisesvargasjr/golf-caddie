import CoreLocation
import MapKit
import UIKit

/// MKMapView delegate + gestures + camera for `HoleMap`. Content sync
/// (pins, lines, badges) lives in `HoleMapCoordinator+Content.swift`.
@MainActor
final class HoleMapCoordinator: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate, HoleMapDriving {
    /// Latest inputs; replaced on every `updateUIView`.
    var parent: HoleMap
    weak var mapView: MKMapView?

    // Content sync state (see +Content).
    var lastMode: HoleMapMode?
    var lastTrailKey: String?
    var lastShotLineKey: String?
    var lastPlanKey: String?
    var lastPlanUser: CLLocationCoordinate2D?
    var lastCourseKey: String?
    var lastAimUserCoord: CLLocationCoordinate2D?
    var lastAimGreen: CLLocationCoordinate2D?
    /// The shot or penalty being dragged.
    var draggingPinID: UUID?
    private var dragOrigin: CLLocationCoordinate2D?

    // Framing state.
    private var lastHardFrameKey: String?
    private var lastSoftFrameKey: String?
    private var lastSizeKey: String?
    private var hasFramed = false
    private var lastFrameUserCoord: CLLocationCoordinate2D?
    /// The frame an animated reframe is gliding to; checked (and snapped
    /// if MapKit ended a few points off) when the animation ends.
    private var animatingTo: HoleFrame?
    private var loupeTracker: LoupeTracker?
    /// A glide is playing: region reports are mid-flight, don't act on them.
    private var isGliding = false
    /// Identifies the glide playing; an older one's completions are ignored.
    private var glideToken = 0
    /// Where the playing glide ends.
    private var glideTarget: HoleFrame?
    /// The hole (or "course") last framed, for deciding to glide.
    private var lastShown: String?
    private let rig = HoleMapCameraRig()

    private weak var tapRecognizer: UITapGestureRecognizer?
    private weak var pressRecognizer: UILongPressGestureRecognizer?

    /// Walking this far re-frames the live hole and redraws the aim line.
    static let walkReframeMeters: Double = 12
    static let longPressDuration: TimeInterval = 0.5

    init(parent: HoleMap) {
        self.parent = parent
        super.init()
    }

    // MARK: Lifecycle

    func install(on map: MKMapView) {
        mapView = map
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.delegate = self
        map.addGestureRecognizer(tap)
        tapRecognizer = tap
        let press = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        press.minimumPressDuration = Self.longPressDuration
        press.delegate = self
        map.addGestureRecognizer(press)
        pressRecognizer = press
        (map as? HoleMapView)?.onBoundsChange = { [weak self] map in
            self?.reframeIfNeeded(map)
        }
    }

    func uninstall(from map: MKMapView) {
        if parent.controller.driver === self { parent.controller.driver = nil }
        (map as? HoleMapView)?.onBoundsChange = nil
        map.delegate = nil
    }

    /// Called from `updateUIView`.
    func sync(_ map: MKMapView) {
        mapView = map
        if parent.controller.driver !== self { parent.controller.driver = self }
        let mode = parent.mode
        let modeChanged = lastMode != mode
        if modeChanged { enterMode(mode, on: map) }
        if mode == .course {
            syncCourse(map)
        } else {
            syncHoleContent(map)
        }
        lastMode = mode
        publishHoleUp()
        reframeIfNeeded(map)
    }

    // MARK: Framing

    /// Hard change (hole, anchors, mode) always re-frames and turns
    /// auto-framing back on. Soft change (map size, unobstructed rect, a new
    /// live shot) re-frames only while auto-framing — animated, so the hole
    /// glides when auto-hide shows or hides the controls.
    private func reframeIfNeeded(_ map: MKMapView) {
        let size = "\(Int(map.bounds.width))x\(Int(map.bounds.height))"
        let rect = parent.unobstructedRect.map {
            "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width)),\(Int($0.height))"
        } ?? "-"
        let hard: String
        var soft = "\(size)|\(rect)"
        // What is on screen, for gliding: a hole with its tee and green, or the
        // course. nil while there is nothing to show yet.
        let shown: String?
        switch parent.mode {
        case .course:
            hard = "course|\(lastCourseKey ?? "")"
            shown = "course"
        case .live, .hole:
            hard = "\(parent.mode)|\(parent.holeID?.uuidString ?? "-")|"
                + "\(Self.key(parent.tee))|\(Self.key(parent.green))"
            if parent.mode == .live { soft += "|\(placedShots.count)" }
            shown = (parent.tee != nil || parent.green != nil) ? parent.holeID?.uuidString : nil
        }
        let hardChanged = hard != lastHardFrameKey
        guard hardChanged || soft != lastSoftFrameKey else { return }
        let sizeChanged = size != lastSizeKey
        lastHardFrameKey = hard
        lastSoftFrameKey = soft
        lastSizeKey = size

        let controller = parent.controller
        if hardChanged {
            Task { @MainActor in controller.mapDidStartAutoFraming() }
        } else if !controller.isAutoFraming {
            return
        }
        // After this layout pass, so the camera is fitted to the NEW bounds.
        // A new hole (or course ⇄ hole) glides there; a soft change eases.
        let animated = hasFramed && !sizeChanged
        // Only from one real view to another (hole → hole, course ⇄ hole): the
        // first hole after launch arrives while MapKit's opening move is still
        // playing, and a glide on top of it stalls.
        let glide = animated && hardChanged && lastShown != nil && shown != nil && shown != lastShown
        lastShown = shown
        Task { @MainActor [weak self, weak map] in
            guard let self, let map else { return }
            self.reframe(map, animated: animated, glide: glide)
        }
    }

    func reframe(_ map: MKMapView, animated: Bool, resettingHeading: Bool = false, glide: Bool = false) {
        let fallback = resettingHeading ? 0 : map.camera.heading
        let fromWidth = glide ? (metersPerPoint(map) ?? 0) * Double(map.bounds.width) : 0
        guard let frame = currentFrame(map, fallbackHeading: fallback),
              let target = rig.camera(for: frame, on: map) else { return }
        if parent.mode == .live { lastFrameUserCoord = userCoordinate(map) }
        hasFramed = true
        let size = map.bounds.size
        // Already gliding there: a second move would start from MapKit's
        // camera, which mid-glide is already the end, and stall the glide.
        if isGliding, let end = glideTarget, end.isClose(to: frame) { return }
        if glide {
            run(HoleGlide.plan(from: map.camera, fromWidth: fromWidth,
                               to: target, toWidth: frame.metersPerPoint * Double(size.width)),
                on: map, landingOn: frame)
            return
        }
        guard !animated else {
            map.setCamera(target, animated: true)
            animatingTo = frame
            logFrame(frame, map: map, animated: true)
            return
        }
        animatingTo = nil
        rig.jump(to: frame, on: map)
        logFrame(frame, map: map)
    }

    /// Plays a glide's steps as timed camera animations, then snaps the end
    /// onto `frame` (`settleAnimatedFrame`). MapKit reports the region change
    /// at the start of a UIView-animated camera move, with the end values, so
    /// the snap must wait for the last step's completion — settling on that
    /// early report is what made hole changes cut.
    private func run(_ glide: HoleGlide, on map: MKMapView, landingOn frame: HoleFrame) {
        var steps = glide.steps[...]
        animatingTo = nil
        isGliding = true
        glideToken &+= 1
        let token = glideToken
        glideTarget = frame
        func land() {
            isGliding = false
            glideTarget = nil
            animatingTo = frame
            settleAnimatedFrame(map)
        }
        func next() {
            guard let step = steps.popFirst() else { return land() }
            let camera = MKMapCamera(lookingAtCenter: step.center, fromDistance: step.distance,
                                     pitch: 0, heading: step.heading)
            UIView.animate(withDuration: step.duration, delay: 0,
                           options: [steps.isEmpty ? .curveEaseOut : .curveEaseIn, .allowUserInteraction]) {
                map.setCamera(camera, animated: false)
            } completion: { [weak self] finished in
                // A newer glide took over: it lands.
                guard let self, token == self.glideToken else { return }
                // A pan or pinch mid-glide stops it where the golfer took over.
                guard self.parent.controller.isAutoFraming else {
                    self.isGliding = false
                    self.glideTarget = nil
                    return
                }
                // Interrupted by something else (another camera move): land.
                finished ? next() : land()
            }
        }
        logFrame(frame, map: map, animated: true)
        next()
    }

    private func logFrame(_ frame: HoleFrame, map: MKMapView, animated: Bool = false) {
        #if DEBUG
        guard UserDefaults.standard.bool(forKey: "DebugMapFraming") else { return }
        let rect = unobstructedRectInMap(map)
        let tee = parent.tee.map { map.convert($0, toPointTo: map) }
        let green = parent.green.map { map.convert($0, toPointTo: map) }
        let message = "[HoleMap] animated=\(animated) bounds=\(map.bounds) rect=\(rect) mpp=\(frame.metersPerPoint) "
              + "measured=\(metersPerPoint(map) ?? -1) dist=\(map.camera.centerCoordinateDistance) "
              + "tee=\(tee.map { "\($0)" } ?? "-") green=\(green.map { "\($0)" } ?? "-") "
              + "offset=\(rig.centreOffset)"
        NSLog("%@", message)
        #endif
    }

    private func currentFrame(_ map: MKMapView, fallbackHeading: CLLocationDirection) -> HoleFrame? {
        let size = map.bounds.size
        guard size.width > 0, size.height > 0 else { return nil }
        let rect = unobstructedRectInMap(map)
        let heading = currentHoleUp() ?? fallbackHeading
        switch parent.mode {
        case .course:
            let points = selectedOutline()?.route ?? parent.courseHoles.flatMap(\.route)
            return HoleFraming.fit(points: points, unobstructedRect: rect, in: size, heading: heading)
        case .hole:
            return HoleFraming.fitHole(tee: parent.tee, green: parent.green, shots: shotCoordinates,
                                       unobstructedRect: rect, in: size, heading: heading)
        case .live:
            let points = [parent.tee].compactMap { $0 } + shotCoordinates
                + [parent.green, userCoordinate(map)].compactMap { $0 }
            return HoleFraming.fit(points: points, unobstructedRect: rect, in: size, heading: heading)
        }
    }

    /// Hole-up for what is on screen: the hole's tee → green; the course
    /// overview is north-up.
    func currentHoleUp() -> CLLocationDirection? {
        switch parent.mode {
        case .course:
            guard let hole = selectedOutline() else { return 0 }
            return hole.holeUpHeading ?? 0
        case .live, .hole:
            guard let holeUp = HoleFraming.holeUpHeading(tee: parent.tee, green: parent.green,
                                                         shots: shotCoordinates) else { return nil }
            guard let map = mapView else { return holeUp }
            return HoleFraming.screenHeading(holeUp: holeUp, freeRect: unobstructedRectInMap(map).size)
        }
    }

    private func selectedOutline() -> CourseHoleOutline? {
        guard let number = parent.controller.selectedHole else { return nil }
        return parent.courseHoles.first { $0.number == number }
    }

    private func publishHoleUp() {
        let holeUp = currentHoleUp()
        let controller = parent.controller
        guard holeUp != controller.holeUpHeading else { return }
        // Not during the SwiftUI update pass.
        Task { @MainActor in controller.mapDidUpdateHoleUp(holeUp) }
    }

    /// The unobstructed rect, already in the map's own coordinates (no
    /// UIWindow conversion: under DEBUG `-DebugWindowSize` the SwiftUI tree is
    /// scaled, so window coordinates don't match the map's bounds).
    private func unobstructedRectInMap(_ map: MKMapView) -> CGRect {
        let size = map.bounds.size
        guard let rect = parent.unobstructedRect else { return CGRect(origin: .zero, size: size) }
        return HoleFraming.usableRect(rect, in: size)
    }

    /// nil before the map can convert.
    func metersPerPoint(_ map: MKMapView) -> Double? { rig.metersPerPoint(map) }

    // MARK: HoleMapDriving

    func holeMapResetToHoleUp(animated: Bool) {
        guard let map = mapView else { return }
        reframe(map, animated: animated, resettingHeading: true)
    }

    func holeMapSelectHole(_ number: Int, animated: Bool) {
        guard let map = mapView else { return }
        publishHoleUp()
        reframe(map, animated: animated)
    }

    func holeMapShowWholeCourse(animated: Bool) {
        guard let map = mapView else { return }
        publishHoleUp()
        reframe(map, animated: animated, resettingHeading: true)
    }

    // MARK: Gestures

    @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        if let map = recognizer.view as? MKMapView, handlePlanTap(at: recognizer.location(in: map), on: map) {
            return
        }
        parent.onTapMap()
    }

    @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began, parent.mode != .course,
              let map = recognizer.view as? MKMapView else { return }
        let coordinate = map.convert(recognizer.location(in: map), toCoordinateFrom: map)
        guard CLLocationCoordinate2DIsValid(coordinate) else { return }
        parent.onLongPress(coordinate)
    }

    /// Touches on a pin or badge belong to MapKit (select / drag), not to the
    /// map-tap or hold-to-add recognizers.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var view: UIView? = touch.view
        while let current = view {
            if current is MKAnnotationView { return false }
            view = current.superview
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    /// A pan / pinch / rotate by the player (not our own tap / hold).
    private func isUserGesture(_ map: MKMapView) -> Bool {
        let ours: [UIGestureRecognizer?] = [tapRecognizer, pressRecognizer]
        let recognizers = (map.gestureRecognizers ?? []) + map.subviews.flatMap { $0.gestureRecognizers ?? [] }
        return recognizers.contains { recognizer in
            !ours.contains { $0 === recognizer } && (recognizer.state == .began || recognizer.state == .changed)
        }
    }

    // MARK: MKMapViewDelegate — camera

    func mapView(_ mapView: MKMapView, regionWillChangeAnimated animated: Bool) {
        if isUserGesture(mapView) {
            animatingTo = nil
            parent.controller.mapDidStopAutoFraming()
        }
    }

    func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) {
        parent.controller.mapDidRotate(to: mapView.camera.heading)
    }

    func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
        parent.controller.mapDidRotate(to: mapView.camera.heading)
        guard !isGliding else { return }
        rig.cameraSettled(mapView)
        settleAnimatedFrame(mapView)
    }

    /// An animated glide can end a few points off (MapKit eases the camera
    /// centre and the safe-area offset together): snap it onto the target.
    private func settleAnimatedFrame(_ map: MKMapView) {
        guard let target = animatingTo else { return }
        animatingTo = nil
        guard parent.controller.isAutoFraming, draggingPinID == nil, !isUserGesture(map),
              !rig.landed(target, on: map) else { return }
        rig.correct(to: target, on: map)
        logFrame(target, map: map)
    }

    func mapView(_ mapView: MKMapView, didUpdate userLocation: MKUserLocation) {
        guard parent.mode == .live else { return }
        syncAimLine(mapView)
        syncPlan(mapView)
        guard parent.controller.isAutoFraming, draggingPinID == nil,
              let here = userLocation.location?.coordinate, CLLocationCoordinate2DIsValid(here) else { return }
        if let last = lastFrameUserCoord, Distance.meters(from: last, to: here) < Self.walkReframeMeters { return }
        reframe(mapView, animated: true)
    }

    // MARK: MKMapViewDelegate — selection and drag

    func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
        guard let annotation = view.annotation else { return }
        // MapKit also selects a shot under the penalty marker being touched.
        let penalties = mapView.annotations.lazy.compactMap { $0 as? HoleMapPenaltyAnnotation }
        if penalties.contains(where: { (mapView.view(for: $0) as? HoleMapPenaltyView)?.hasTouch == true }) {
            Task { @MainActor [weak mapView] in mapView?.deselectAnnotation(annotation, animated: false) }
            return
        }
        if let shot = annotation as? HoleMapShotAnnotation {
            // Stays selected in MapKit (a deselect could cancel a drag that is
            // starting); `syncMapKitSelection` clears it when the screen does.
            parent.onSelectShot(shot.shotID)
            return
        }
        // It has its own tap and drag (`HoleMapPenaltyView`).
        if annotation is HoleMapPenaltyAnnotation {
            Task { @MainActor [weak mapView] in mapView?.deselectAnnotation(annotation, animated: false) }
            return
        }
        if let badge = annotation as? HoleMapBadgeAnnotation {
            parent.onSelectHole(badge.holeNumber)
        } else {
            parent.onTapMap() // "you" or the flag: just a tap on the map
        }
        // So the same badge can be tapped again.
        Task { @MainActor [weak mapView] in mapView?.deselectAnnotation(annotation, animated: false) }
    }

    func mapView(_ mapView: MKMapView, annotationView view: MKAnnotationView,
                 didChange newState: MKAnnotationView.DragState,
                 fromOldState oldState: MKAnnotationView.DragState) {
        guard let annotation = view.annotation as? HoleMapShotAnnotation else { return }
        switch newState {
        case .starting:
            draggingPinID = annotation.shotID
            dragOrigin = annotation.coordinate
            view.dragState = .dragging
            parent.onDragChanged(true)
            startLoupe(following: view, on: mapView)
        case .ending:
            let snapped = parent.snapper.snappedCoordinate(for: annotation.shot, droppedAt: annotation.coordinate)
            annotation.coordinate = snapped
            view.dragState = .none
            endDrag()
            parent.onMoveShot(annotation.shotID, snapped)
        case .canceling:
            if let dragOrigin { annotation.coordinate = dragOrigin }
            view.dragState = .none
            endDrag()
        default:
            break
        }
    }

    /// A penalty's marker, moved by its own press-and-drag.
    func dragPenalty(_ view: HoleMapPenaltyView, _ phase: HoleMapPenaltyView.DragPhase, on map: MKMapView) {
        guard let annotation = view.annotation as? HoleMapPenaltyAnnotation else { return }
        switch phase {
        case .began:
            draggingPinID = annotation.pinID
            dragOrigin = annotation.coordinate
            parent.onDragChanged(true)
            startLoupe(following: view, on: map)
        case let .moved(point):
            guard draggingPinID == annotation.pinID else { return }
            annotation.coordinate = map.convert(point, toCoordinateFrom: map)
        case .ended:
            guard draggingPinID == annotation.pinID else { return }
            endDrag()
            parent.onMovePenalty(annotation.pinID, annotation.coordinate)
        case .cancelled:
            guard draggingPinID == annotation.pinID else { return }
            if let dragOrigin { annotation.coordinate = dragOrigin }
            endDrag()
        }
    }

    /// The dragged pin left the map (undone on the watch, or the hole changed).
    /// Told to the screen after this update: it can't change state during one.
    func abandonDrag() {
        guard draggingPinID != nil else { return }
        draggingPinID = nil
        dragOrigin = nil
        loupeTracker?.stop()
        loupeTracker = nil
        Task { @MainActor [weak self] in self?.parent.onDragChanged(false) }
    }

    private func endDrag() {
        draggingPinID = nil
        dragOrigin = nil
        parent.onDragChanged(false)
        loupeTracker?.stop()
        loupeTracker = nil
    }

    /// Keeps the loupe on the dragged pin every frame (MapKit moves the pin
    /// view itself; its coordinate only updates when the drag ends).
    private func startLoupe(following view: MKAnnotationView, on map: MKMapView) {
        guard let host = map as? HoleMapView else { return }
        loupeTracker?.stop()
        loupeTracker = LoupeTracker(pin: view, host: host)
    }

    // MARK: Helpers

    func userCoordinate(_ map: MKMapView) -> CLLocationCoordinate2D? {
        guard map.showsUserLocation, let c = map.userLocation.location?.coordinate,
              CLLocationCoordinate2DIsValid(c) else { return nil }
        return c
    }

    static func key(_ c: CLLocationCoordinate2D?) -> String {
        guard let c else { return "-" }
        return String(format: "%.6f,%.6f", c.latitude, c.longitude)
    }
}

/// Drives `HoleMapLoupe` from a display link while a pin is dragged.
@MainActor
private final class LoupeTracker: NSObject {
    private weak var pin: MKAnnotationView?
    private weak var host: HoleMapView?
    private var link: CADisplayLink?

    init(pin: MKAnnotationView, host: HoleMapView) {
        self.pin = pin
        self.host = host
        super.init()
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        self.link = link
        tick()
    }

    @objc private func tick() {
        guard let pin, let host, let container = pin.superview else { return stop() }
        // Pin views live in MapKit's annotation container: convert to the map.
        host.loupe.show(at: container.convert(pin.center, to: host), in: host)
    }

    func stop() {
        link?.invalidate()
        link = nil
        host?.loupe.hide()
    }
}

