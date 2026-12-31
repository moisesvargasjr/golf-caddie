import CoreLocation
import MapKit
import UIKit

/// What lies on the replay's map between frames, as values, so the map only
/// adds and removes what changed.
struct ReplayMapContent: Equatable {
    struct Point: Hashable {
        let latitude: Double
        let longitude: Double

        init(_ c: CLLocationCoordinate2D) { (latitude, longitude) = (c.latitude, c.longitude) }
        var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    }

    /// A finished shot.
    struct Line: Hashable {
        let hole: Int
        let player: Int
        let from: Point
        let to: Point
        let isDashed: Bool
    }

    struct Marker: Hashable {
        enum Kind: Hashable {
            case green
            /// Where a shot was hit from ("2", "A2") or the putts ("2 putts").
            case event(label: String, isPutts: Bool)
            /// Where a golfer's ball lies.
            case ball
            /// Where a ball was lost ("+1").
            case penalty(label: String)
        }

        let hole: Int
        let kind: Kind
        let player: Int
        let at: Point
        /// Two golfers: their markers sit either side of the spot.
        let isPaired: Bool
        let spoken: String
    }

    let lines: Set<Line>
    let markers: Set<Marker>

    static let empty = ReplayMapContent(lines: [], markers: [])

    @MainActor
    static func make(_ replay: ReplayController, units: Units) -> ReplayMapContent {
        let inFlight = Set(replay.movesInFlight)
        var lines: Set<Line> = [], markers: Set<Marker> = []
        if let green = replay.green {
            markers.insert(Marker(hole: replay.hole, kind: .green, player: 0, at: Point(green), isPaired: false,
                                  spoken: HoleMapAccessibility.greenLabel))
        }
        for player in replay.players.indices {
            let events = replay.replayHole(player)?.events ?? []
            let finished = replay.finishedEvents(player)
            let isPaired = replay.players.count > 1
            for (index, event) in events.enumerated() {
                let isMoving = inFlight.contains(ReplayMove(player: player, event: index))
                guard index < finished || isMoving, let from = event.from else { continue }
                markers.insert(Marker(hole: replay.hole,
                                      kind: .event(label: ReplayText.marker(event, player: isPaired ? player : nil),
                                                   isPutts: event.isPutts),
                                      player: player, at: Point(from), isPaired: isPaired,
                                      spoken: ReplayText.spoken(event, name: replay.players[player].name, units: units)))
                // On the ground as soon as the ball lands; the drawn one goes
                // away when the step ends, once MapKit has had time to draw.
                if let to = event.to, !event.isPutts, index < finished || replay.state.hasLanded {
                    lines.insert(Line(hole: replay.hole, player: player, from: Point(from), to: Point(to),
                                      isDashed: event.endIsApproximate))
                }
            }
            for penalty in replay.replayHole(player)?.penalties ?? [] where penalty.afterEvents <= finished {
                guard let spot = penalty.spot else { continue }
                markers.insert(Marker(hole: replay.hole, kind: .penalty(label: ReplayText.row(penalty)), player: player,
                                      at: Point(spot), isPaired: isPaired,
                                      spoken: ReplayText.spoken(penalty, name: replay.players[player].name)))
            }
            if let ball = ball(events, finished: finished, isMoving: inFlight.contains { $0.player == player }) {
                markers.insert(Marker(hole: replay.hole, kind: .ball, player: player, at: Point(ball),
                                      isPaired: isPaired, spoken: "\(replay.players[player].name)'s ball"))
            }
        }
        return ReplayMapContent(lines: lines, markers: markers)
    }

    /// Where the ball lies after `finished` events: the last known spot. None
    /// while it is in the air, or before the first shot.
    private static func ball(_ events: [ReplayEvent], finished: Int, isMoving: Bool) -> CLLocationCoordinate2D? {
        guard !isMoving, finished > 0, let last = events.prefix(finished).last, !last.isPutts else { return nil }
        return last.to
    }
}

/// Dashes measured on the ground, as parts (0…1) of a line. MapKit's own dash
/// pattern is drawn from zoom tiles, so its size jumps with the zoom and
/// wouldn't match the line growing in the air.
enum ReplayDash {
    /// A dash and the gap after it.
    static let periodYards = 10.0
    static let dashShare = 0.6

    static func parts(yards: Double, isDashed: Bool) -> [ClosedRange<Double>] {
        guard isDashed else { return [0...1] }
        let count = max(1, (yards / periodYards).rounded())
        // Ends on a dash, so the line reaches its end.
        let period = 1 / (count - (1 - dashShare))
        return (0..<Int(count)).map { index in
            let start = Double(index) * period
            return start...min(1, start + period * dashShare)
        }
    }
}

final class ReplayLine: MKMultiPolyline {
    fileprivate(set) var model: ReplayMapContent.Line!
    fileprivate(set) var isOutline = false

    /// The dark outline and the coloured line over it.
    static func pair(_ model: ReplayMapContent.Line) -> [ReplayLine] {
        let from = MKMapPoint(model.from.coordinate), to = MKMapPoint(model.to.coordinate)
        let at = { (t: Double) in MKMapPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t) }
        let parts = ReplayDash.parts(yards: Distance.yards(fromMeters: from.distance(to: to)), isDashed: model.isDashed)
        return [true, false].map { isOutline in
            let line = ReplayLine(parts.map { MKPolyline(points: [at($0.lowerBound), at($0.upperBound)], count: 2) })
            line.model = model
            line.isOutline = isOutline
            return line
        }
    }
}

final class ReplayAnnotation: NSObject, MKAnnotation {
    let model: ReplayMapContent.Marker
    let coordinate: CLLocationCoordinate2D

    init(_ model: ReplayMapContent.Marker) {
        self.model = model
        coordinate = model.at.coordinate
        super.init()
    }
}

/// A numbered shot, the putts, a ball at rest or the flag.
final class ReplayMarkerView: MKAnnotationView {
    static let reuseID = "ReplayMarker"
    private static let height: CGFloat = 22
    private static let ballSize: CGFloat = 12
    private let label = UILabel()
    private let flag = UIImageView(image: UIImage(systemName: "flag.fill"))

    override init(annotation: (any MKAnnotation)?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        displayPriority = .required
        collisionMode = .none
        canShowCallout = false
        isUserInteractionEnabled = false
        label.textAlignment = .center
        label.font = .monospacedSystemFont(ofSize: 11, weight: .bold)
        label.textColor = ReplayColors.outline
        label.layer.borderWidth = 1.5
        label.layer.borderColor = ReplayColors.outline.cgColor
        label.layer.masksToBounds = true
        addSubview(label)
        flag.contentMode = .scaleAspectFit
        flag.tintColor = HoleMapColors.paper
        flag.layer.shadowColor = UIColor.black.cgColor
        flag.layer.shadowOpacity = 0.9
        flag.layer.shadowRadius = 2
        flag.layer.shadowOffset = .zero
        addSubview(flag)
        isAccessibilityElement = true
        accessibilityTraits = .staticText
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ model: ReplayMapContent.Marker) {
        accessibilityLabel = model.spoken
        label.isHidden = model.kind == .green
        flag.isHidden = model.kind != .green
        label.backgroundColor = ReplayColors.player(model.player)
        label.textColor = ReplayColors.outline
        centerOffset = .zero
        switch model.kind {
        case .green:
            zPriority = .min
            label.text = nil
            bounds.size = CGSize(width: 22, height: 22)
            flag.frame = bounds
            centerOffset = CGPoint(x: 8, y: -11) // the pole's foot on the spot
        case .ball:
            zPriority = .max
            label.text = nil
            size(width: Self.ballSize, height: Self.ballSize)
        case let .penalty(text):
            zPriority = .defaultUnselected
            label.text = text
            label.backgroundColor = HoleMapPenaltyView.red
            label.textColor = HoleMapColors.paper
            let fitted = label.sizeThatFits(CGSize(width: 160, height: Self.height)).width + 12
            size(width: fitted, height: Self.height)
            centerOffset = CGPoint(x: 0, y: -(Self.height / 2 + 8)) // over the ball
        case let .event(text, isPutts):
            zPriority = .defaultUnselected
            label.text = text
            let fitted = label.sizeThatFits(CGSize(width: 120, height: Self.height)).width + 10
            size(width: max(Self.height, fitted), height: Self.height)
            // Putts sit under the flag; a pair stands either side of the spot.
            let side = model.isPaired ? (model.player == 0 ? -1.0 : 1.0) * (bounds.width / 2 + 2) : 0
            centerOffset = CGPoint(x: side, y: isPutts ? 20 : 0)
        }
    }

    private func size(width: CGFloat, height: CGFloat) {
        bounds.size = CGSize(width: width, height: height)
        label.frame = bounds
        label.layer.cornerRadius = height / 2
    }
}

/// The balls in the air and the lines growing behind them, above the map.
final class ReplayFlightView: UIView {
    struct Ball {
        let player: Int
        let start: CGPoint
        let end: CGPoint
        /// The parts of the line that are drawn (`ReplayDash`).
        let parts: [ClosedRange<Double>]
    }

    static let lineWidth: CGFloat = 3.5
    static let outlineWidth: CGFloat = 6.5
    private static let ballRadius: CGFloat = 6
    /// How much bigger the ball looks halfway.
    private static let lift: CGFloat = 4

    private struct Layers {
        let outline = CAShapeLayer(), line = CAShapeLayer(), ball = CAShapeLayer()
        var all: [CAShapeLayer] { [outline, line, ball] }
    }

    private let layers = ReplayColors.players.map { _ in Layers() }

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        for (index, set) in layers.enumerated() {
            let color = ReplayColors.player(index).cgColor
            set.outline.strokeColor = ReplayColors.outline.cgColor
            set.outline.lineWidth = Self.outlineWidth
            set.line.strokeColor = color
            set.line.lineWidth = Self.lineWidth
            set.ball.fillColor = color
            set.ball.strokeColor = ReplayColors.outline.cgColor
            set.ball.lineWidth = 1.5
            set.all.forEach(layer.addSublayer)
        }
        // Balls over every line.
        layers.forEach { $0.ball.zPosition = 1 }
        clear()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ balls: [Ball], progress: Double) {
        withoutAnimation {
            for (index, set) in layers.enumerated() {
                let ball = balls.first { $0.player == index }
                set.all.forEach { $0.isHidden = ball == nil }
                if let ball { draw(ball, progress: progress, on: set) }
            }
        }
    }

    func clear() {
        withoutAnimation { layers.flatMap(\.all).forEach { $0.isHidden = true } }
    }

    private func draw(_ ball: Ball, progress: Double, on set: Layers) {
        let point = { (t: Double) in CGPoint(x: ball.start.x + (ball.end.x - ball.start.x) * t,
                                             y: ball.start.y + (ball.end.y - ball.start.y) * t) }
        let at = point(progress)
        let path = CGMutablePath()
        for part in ball.parts where part.lowerBound < progress {
            path.move(to: point(part.lowerBound))
            path.addLine(to: point(min(part.upperBound, progress)))
        }
        for line in [set.outline, set.line] {
            line.path = path
            line.lineCap = ball.parts.count > 1 ? .butt : .round
        }
        let radius = Self.ballRadius + Self.lift * sin(.pi * progress)
        set.ball.path = CGPath(ellipseIn: CGRect(x: at.x - radius, y: at.y - radius,
                                                 width: radius * 2, height: radius * 2), transform: nil)
    }

    private func withoutAnimation(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }
}
