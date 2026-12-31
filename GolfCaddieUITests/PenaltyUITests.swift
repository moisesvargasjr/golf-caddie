import XCTest

/// A penalty on a finished hole of a made-up round: added after a shot, moved
/// to another, dragged to its spot and changed; then the shot list's + on a
/// wide window, and replay. Screenshots are attached in order.
final class PenaltyUITests: XCTestCase {
    private static let timeout: TimeInterval = 20

    override func setUpWithError() throws { continueAfterFailure = false }

    @MainActor
    func testPlaceAPenaltyOnTheMap() throws {
        let app = launch(["-DebugOpen", "course-map", "-DebugReviewHole", "7"])
        let add = app.buttons["round.addPenalty"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: Self.timeout))
        removeOldPenalties(app)

        add.tap()
        let position = app.staticTexts["round.penaltyQuestion.position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: Self.timeout))
        XCTAssertTrue(position.label.hasPrefix("AFTER SHOT 3"), position.label)
        app.buttons["round.penaltyQuestion.earlier"].firstMatch.tap()
        XCTAssertTrue(position.label.hasPrefix("AFTER SHOT 2"), position.label)
        snap("1-question")
        app.buttons["round.penaltyQuestion.water"].firstMatch.tap()

        let marker = marker(app)
        XCTAssertTrue(marker.waitForExistence(timeout: Self.timeout))
        XCTAssertTrue(marker.label.contains("not placed yet"), marker.label)
        snap("2-marker")

        // Press and drag it to the spot: it stays there, and no question opens.
        Thread.sleep(forTimeInterval: 3)
        let from = marker.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        from.press(forDuration: 0.8, thenDragTo: from.withOffset(CGVector(dx: 70, dy: 10)),
                   withVelocity: .slow, thenHoldForDuration: 0.3)
        snap("3-dragged")
        XCTAssertFalse(position.exists, "dragging isn't tapping")
        XCTAssertFalse(app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH 'Shot ' AND label ENDSWITH 'selected'")).firstMatch.exists, "nor does it pick a shot it overlaps")
        XCTAssertFalse(marker.label.contains("not placed yet"), marker.label)

        // Tap it: change its shot and kind.
        marker.tap()
        XCTAssertTrue(position.waitForExistence(timeout: Self.timeout))
        XCTAssertTrue(position.label.hasPrefix("AFTER SHOT 2"), position.label)
        app.buttons["round.penaltyQuestion.wrongBall"].firstMatch.tap()
        app.buttons["round.penaltyQuestion.earlier"].firstMatch.tap()
        XCTAssertTrue(position.label.hasPrefix("AFTER SHOT 1"), position.label)
        snap("4-change")
        app.buttons["round.penaltyQuestion.done"].firstMatch.tap()
        // The sheet lists it as well, for one that has no marker.
        add.tap()
        app.buttons["round.penalty.0"].firstMatch.tap()
        XCTAssertTrue(app.buttons["round.penaltyQuestion.remove"].firstMatch.waitForExistence(timeout: Self.timeout))
        app.buttons["round.penaltyQuestion.done"].firstMatch.tap()

        // The same round on a wide window lists it under shot 1.
        let wide = launch(["-DebugOpen", "course-map", "-DebugReviewHole", "7", "-DebugWindowSize", "951x669"])
        XCTAssertTrue(wide.buttons["round.penalty.0"].firstMatch.waitForExistence(timeout: Self.timeout))
        snap("5-list")
        wide.buttons["round.penaltyAfter.2"].firstMatch.tap()
        let widePosition = wide.staticTexts["round.penaltyQuestion.position"].firstMatch
        XCTAssertTrue(widePosition.waitForExistence(timeout: Self.timeout))
        XCTAssertTrue(widePosition.label.hasPrefix("AFTER SHOT 2"), widePosition.label)
        snap("6-between")

        let replay = launch(["-DebugOpen", "replay", "-DebugReviewHole", "7"])
        let next = replay.buttons["replay.next"].firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: Self.timeout))
        Thread.sleep(forTimeInterval: 2)
        next.tap()
        XCTAssertEqual(replay.staticTexts["replay.score.0"].firstMatch.label, "3 strokes so far", "1 + wrong ball")
        next.tap()
        snap("7-replay")
    }

    @MainActor
    private func launch(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = arguments + ["-DebugSeedBag", "1", "-DebugFreshRound", "1"]
        app.launch()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow While Using App"]
        if allow.waitForExistence(timeout: 1) { allow.tap() }
        return app
    }

    @MainActor
    private func marker(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["map.penalty"].firstMatch
    }

    /// The made-up round is kept between runs.
    @MainActor
    private func removeOldPenalties(_ app: XCUIApplication) {
        Thread.sleep(forTimeInterval: 3)
        for _ in 0..<3 where marker(app).exists {
            marker(app).tap()
            app.buttons["round.penaltyQuestion.remove"].firstMatch.tap()
            Thread.sleep(forTimeInterval: 1)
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
