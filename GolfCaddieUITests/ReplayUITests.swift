import XCTest

/// Replay round with two made-up rounds on one course: play, step, compare,
/// zoom and pan. Screenshots are attached in order.
final class ReplayUITests: XCTestCase {
    private static let timeout: TimeInterval = 20

    override func setUpWithError() throws { continueAfterFailure = false }
    override func tearDown() { XCUIDevice.shared.orientation = .portrait }

    @MainActor
    func testReplayFromTheMenuThenCompare() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-DebugOpen", "replay", "-DebugSeedBag", "1", "-DebugFreshRound", "1",
                               "-DebugReviewHole", "5"]
        app.launch()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow While Using App"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }

        let title = app.descendants(matching: .any)["replay.hole"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: Self.timeout))
        XCTAssertTrue(title.label.contains("Hole 5"), title.label)

        // Out to the card and back in through its menu.
        app.buttons["replay.close"].firstMatch.tap()
        let menu = app.buttons["scorecard.roundActions"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: Self.timeout))
        menu.tap()
        app.buttons["Replay round"].firstMatch.tap()
        XCTAssertTrue(title.waitForExistence(timeout: Self.timeout))
        snap("1-start")

        // Step through the hole: the strokes count up.
        let next = app.buttons["replay.next"].firstMatch
        next.tap()
        snap("2-first-shot")
        XCTAssertEqual(app.staticTexts["replay.score.0"].firstMatch.label, "1 stroke so far")
        next.tap()
        app.buttons["replay.view.green"].firstMatch.tap()
        snap("3-green")
        app.buttons["replay.view.auto"].firstMatch.tap()

        // Mid-flight, panned: the ball stays on its line.
        for _ in 0..<3 { app.buttons["replay.nextHole"].firstMatch.tap() }
        XCTAssertTrue(title.label.contains("Hole 7"), title.label)
        Thread.sleep(forTimeInterval: 3)
        let play = app.buttons["replay.play"].firstMatch
        play.tap()
        Thread.sleep(forTimeInterval: 0.3)
        play.tap()
        XCTAssertEqual(play.label, "Play")
        snap("4-paused-in-flight")
        // Short, so the ball stays in the picture.
        let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 60, dy: -90)),
                     withVelocity: .slow, thenHoldForDuration: 0.2)
        snap("5-panned")

        let compare = app.buttons["replay.compare"].firstMatch
        if compare.exists { // needs a linked course on this simulator
            compare.tap()
            snap("6-compare-menu")
            app.buttons.matching(NSPredicate(format: "label CONTAINS ' · '")).allElementsBoundByIndex
                .last { $0.isHittable && !$0.identifier.hasPrefix("replay.") }?.tap()
            XCTAssertTrue(app.buttons["replay.order"].firstMatch.waitForExistence(timeout: Self.timeout))
            next.tap()
            next.tap()
            snap("7-two-rounds")
            app.buttons["replay.view.hole"].firstMatch.tap()
            play.tap()
            XCUIDevice.shared.orientation = .landscapeLeft
            snap("8-turned-while-playing")
        }
    }

    @MainActor
    private func snap(_ name: String) {
        Thread.sleep(forTimeInterval: 1.5)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
