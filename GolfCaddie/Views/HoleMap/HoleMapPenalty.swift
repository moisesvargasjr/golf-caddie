import CoreLocation
import MapKit
import UIKit

/// A penalty on the round map.
struct HoleMapPenalty: Identifiable, Equatable {
    let id: UUID
    let coordinate: CLLocationCoordinate2D
    let strokes: Int
    /// "WATER".
    let title: String
    /// Not put on the map yet: drawn dashed, about where it happened.
    let isGuess: Bool
    let isSelected: Bool

    static func == (a: HoleMapPenalty, b: HoleMapPenalty) -> Bool {
        a.id == b.id && a.strokes == b.strokes && a.title == b.title && a.isGuess == b.isGuess
            && a.isSelected == b.isSelected && a.coordinate.latitude == b.coordinate.latitude
            && a.coordinate.longitude == b.coordinate.longitude
    }
}

final class HoleMapPenaltyAnnotation: NSObject, MKAnnotation {
    var penalty: HoleMapPenalty
    @objc dynamic var coordinate: CLLocationCoordinate2D
    var pinID: UUID { penalty.id }

    init(_ penalty: HoleMapPenalty) {
        self.penalty = penalty
        coordinate = penalty.coordinate
        super.init()
    }
}

extension HoleMapCoordinator {
    func syncPenalties(_ map: MKMapView) {
        let existing = map.annotations.compactMap { $0 as? HoleMapPenaltyAnnotation }
        let ids = Set(parent.penalties.map(\.id))
        let gone = existing.filter { !ids.contains($0.pinID) }
        if gone.contains(where: { $0.pinID == draggingPinID }) { abandonDrag() }
        map.removeAnnotations(gone)
        for penalty in parent.penalties {
            guard let annotation = existing.first(where: { $0.pinID == penalty.id }) else {
                map.addAnnotation(HoleMapPenaltyAnnotation(penalty))
                continue
            }
            // Never move it under the golfer's finger.
            guard annotation.penalty != penalty, draggingPinID != penalty.id else { continue }
            annotation.penalty = penalty
            if !Self.same(annotation.coordinate, penalty.coordinate) { annotation.coordinate = penalty.coordinate }
            (map.view(for: annotation) as? HoleMapPenaltyView)?
                .configure(penalty, isDraggable: parent.mode.allowsPinDrag)
        }
    }
}

/// Press-and-drag on a pin. The map's own gestures would otherwise recognise
/// first and cancel it.
final class PinPressRecognizer: UILongPressGestureRecognizer {
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
}

/// A penalty: a red square with its strokes ("+1") in a 44 pt tap target, what
/// it was underneath. Dashed until it is put on its spot. Moved by its own
/// press-and-drag, not MapKit's, which starts only once a pin is selected.
final class HoleMapPenaltyView: MKAnnotationView {
    static let reuseID = "HoleMapPenalty"
    private static let target: CGFloat = 44
    private static let boxSize: CGFloat = 26
    static let red = UIColor(red: 0xA6 / 255.0, green: 0x1E / 255.0, blue: 0x1E / 255.0, alpha: 1)

    enum DragPhase {
        case began, ended, cancelled
        /// Where the marker's middle belongs, in the map's coordinates.
        case moved(CGPoint)
    }

    /// Tapped (not pressed for a drag).
    var onTap: (UUID) -> Void = { _ in }
    var onDrag: (HoleMapPenaltyView, DragPhase) -> Void = { _, _ in }
    private static let pressSeconds = 0.25
    /// Less than this is a slow tap, not a drag.
    private static let dragSlop: CGFloat = 5
    private let press = PinPressRecognizer()
    /// From the finger to the marker's middle, so it doesn't jump.
    private var grip = CGSize.zero
    private var pressedAt = CGPoint.zero
    private var hasMoved = false
    private let box = UILabel()
    private let border = CAShapeLayer()
    private let kindLabel = UILabel()

    override init(annotation: (any MKAnnotation)?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        let side = Self.target
        frame = CGRect(x: 0, y: 0, width: side, height: side)
        clipsToBounds = false
        displayPriority = .required
        collisionMode = .none
        canShowCallout = false
        box.frame = CGRect(x: (side - Self.boxSize) / 2, y: (side - Self.boxSize) / 2,
                           width: Self.boxSize, height: Self.boxSize)
        box.textAlignment = .center
        box.font = .monospacedSystemFont(ofSize: 11, weight: .bold)
        addSubview(box)
        border.frame = box.bounds
        border.path = UIBezierPath(rect: box.bounds.insetBy(dx: 0.75, dy: 0.75)).cgPath
        border.fillColor = nil
        border.lineWidth = 1.5
        box.layer.addSublayer(border)
        kindLabel.font = .monospacedSystemFont(ofSize: 9, weight: .bold)
        kindLabel.textAlignment = .center
        kindLabel.textColor = Self.red
        kindLabel.backgroundColor = HoleMapColors.paper.withAlphaComponent(0.92)
        addSubview(kindLabel)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.35
        layer.shadowRadius = 2
        layer.shadowOffset = CGSize(width: 0, height: 1)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        press.minimumPressDuration = Self.pressSeconds
        press.addTarget(self, action: #selector(pressed))
        addGestureRecognizer(press)
        isAccessibilityElement = true
        accessibilityIdentifier = "map.penalty"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ penalty: HoleMapPenalty, isDraggable: Bool) {
        press.isEnabled = isDraggable
        // Under the shot pins, so one beside a shot doesn't take its taps.
        zPriority = penalty.isSelected ? .max : MKAnnotationViewZPriority(rawValue: 400)
        box.text = "+\(penalty.strokes)"
        // Solid once placed; paper with a dashed edge while it is a guess.
        let isSolid = !penalty.isGuess || penalty.isSelected
        box.backgroundColor = isSolid ? Self.red : HoleMapColors.paper.withAlphaComponent(0.85)
        box.textColor = isSolid ? HoleMapColors.paper : Self.red
        border.strokeColor = (isSolid ? HoleMapColors.paper : Self.red).cgColor
        border.lineDashPattern = penalty.isGuess ? [4, 3] : nil
        kindLabel.text = penalty.title
        let fitted = kindLabel.sizeThatFits(CGSize(width: 140, height: 20))
        kindLabel.frame = CGRect(x: (Self.target - fitted.width - 8) / 2, y: 38, width: fitted.width + 8, height: fitted.height + 2)
        accessibilityLabel = HoleMapAccessibility.penaltyLabel(title: penalty.title, strokes: penalty.strokes,
                                                              isGuess: penalty.isGuess)
        accessibilityHint = isDraggable ? "Double-tap to change it. Touch and hold, then drag, to place it."
            : "Double-tap to change it."
        accessibilityTraits = penalty.isSelected ? [.button, .selected] : .button
    }

    // MARK: Whose touch it is

    private var isTouched = false
    private var touchEndedAt = -Double.infinity
    /// MapKit selects a pin up to about this long after the finger lifts.
    private static let selectionLag = 0.5
    /// A touch on this marker is under way, or only just over.
    var hasTouch: Bool { isTouched || CACurrentMediaTime() - touchEndedAt < Self.selectionLag }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        isTouched = true
        super.touchesBegan(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        endTouch()
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        // A drag cancels the view's touch as it starts; the press ends it then.
        if press.state != .began, press.state != .changed { endTouch() }
        super.touchesCancelled(touches, with: event)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        isTouched = false
        touchEndedAt = -Double.infinity
    }

    private func endTouch() {
        isTouched = false
        touchEndedAt = CACurrentMediaTime()
    }

    @objc private func tapped() { (annotation as? HoleMapPenaltyAnnotation).map { onTap($0.pinID) } }

    @objc private func pressed() {
        if [.ended, .cancelled, .failed].contains(press.state) { endTouch() }
        guard let map = mapView else { return }
        let finger = press.location(in: map)
        switch press.state {
        case .began:
            let middle = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: map)
            pressedAt = finger
            hasMoved = false
            grip = CGSize(width: middle.x - finger.x, height: middle.y - finger.y)
            onDrag(self, .began)
        case .changed:
            hasMoved = hasMoved || hypot(finger.x - pressedAt.x, finger.y - pressedAt.y) > Self.dragSlop
            guard hasMoved else { return }
            onDrag(self, .moved(CGPoint(x: finger.x + grip.width, y: finger.y + grip.height)))
        case .ended:
            onDrag(self, hasMoved ? .ended : .cancelled)
            if !hasMoved { tapped() }
        case .cancelled, .failed:
            onDrag(self, .cancelled)
        default:
            break
        }
    }

    private var mapView: MKMapView? {
        var view = superview
        while let current = view, !(current is MKMapView) { view = current.superview }
        return view as? MKMapView
    }

    override func accessibilityActivate() -> Bool {
        tapped()
        return true
    }
}
