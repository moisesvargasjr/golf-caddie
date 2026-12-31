import CoreLocation
import XCTest
@testable import GolfCaddie

/// Round replay's camera: the green view's span, when Auto goes there, and
/// that the framing every other map uses hasn't moved.
final class ReplayFramingTests: XCTestCase {
    private let window = CGSize(width: 400, height: 800)
    private let green = CLLocationCoordinate2D(latitude: 10, longitude: 20)

    private func north(yards: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: 10 + yards * 0.9144 / 111_195, longitude: 20)
    }

    func testTheDefaultMinimumSpanIsUnchanged() {
        let frame = HoleFraming.fit(points: [green], unobstructedRect: CGRect(origin: .zero, size: window),
                                    in: window, heading: 0)
        XCTAssertEqual(HoleFraming.minimumSpanMeters, 120)
        XCTAssertEqual(frame?.metersPerPoint ?? 0, 120 / Double(400 - 2 * HoleFraming.padding), accuracy: 1e-9)
    }

    func testTheGreenViewIsAbout84YardsAcross() {
        let frame = ReplayFraming.greenFrame(green: green, heading: 0,
                                             freeRect: CGRect(origin: .zero, size: window), in: window)
        let across = (frame?.metersPerPoint ?? 0) * Double(400 - 2 * HoleFraming.padding)
        XCTAssertEqual(Distance.yards(fromMeters: across), 84, accuracy: 0.5)
    }

    func testDashesCoverTheLineEndToEnd() {
        XCTAssertEqual(ReplayDash.parts(yards: 100, isDashed: false), [0...1])
        let parts = ReplayDash.parts(yards: 50, isDashed: true)
        XCTAssertEqual(parts.count, 5)
        XCTAssertEqual(parts.first?.lowerBound, 0)
        XCTAssertEqual(parts.last?.upperBound ?? 0, 1, accuracy: 1e-9)
        for (a, b) in zip(parts, parts.dropFirst()) { XCTAssertLessThan(a.upperBound, b.lowerBound) }
        XCTAssertEqual(ReplayDash.parts(yards: 2, isDashed: true), [0...1], "too short to dash")
    }

    func testAutoGoesToTheGreenOnlyWhenEveryBallStartsNearIt() {
        XCTAssertTrue(ReplayFraming.startsNearGreen([north(yards: 35), north(yards: 5)], green: green))
        XCTAssertFalse(ReplayFraming.startsNearGreen([north(yards: 35), north(yards: 40)], green: green))
        XCTAssertFalse(ReplayFraming.startsNearGreen([north(yards: 5), nil], green: green), "unknown isn't near")
        XCTAssertFalse(ReplayFraming.startsNearGreen([], green: green))
        XCTAssertFalse(ReplayFraming.startsNearGreen([north(yards: 5)], green: nil))
    }
}
