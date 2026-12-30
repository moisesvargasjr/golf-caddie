import XCTest

/// The golfer played on without finishing hole 1: the round is on hole 2, hole
/// 1 can still be finished, and shots can be refiled on another hole.
final class ForgottenFinishUITests: XCTestCase {
    private static let timeout: TimeInterval = 20

    override func setUpWithError() throws { continueAfterFailure = false }
    override func tearDown() { XCUIDevice.shared.orientation = .portrait }

    @MainActor
    func testFinishTheLeftHoleThenMoveShots() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-DebugStartRound", "1", "-DebugFreshRound", "1", "-DebugSeedBag", "1",
                               "-DebugForgotFinish", "1", "-DebugAutoHide", "off"]
        app.launch()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow While Using App"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }

        let left = app.buttons["round.unfinishedHole"].firstMatch
        XCTAssertTrue(left.waitForExistence(timeout: Self.timeout), "nothing says hole 1 isn't finished")
        snap("1-live-hole-2")
        left.tap()

        let finish = app.buttons["round.finishHole"].firstMatch
        XCTAssertTrue(finish.waitForExistence(timeout: Self.timeout))
        XCTAssertTrue(finish.label.contains("1"), finish.label)
        snap("2-hole-1-to-finish")
        finish.tap()
        app.buttons["round.confirmFinish"].firstMatch.tap()
        XCTAssertTrue(left.waitForNonExistence(timeout: Self.timeout), "hole 1 is finished now")
        snap("3-back-on-hole-2")

        // The side panel lists the shots; pick the first and move both on.
        XCUIDevice.shared.orientation = .landscapeLeft
        let row = app.descendants(matching: .any)["round.shotList"].firstMatch.buttons.firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: Self.timeout))
        row.tap()
        let move = app.descendants(matching: .any)["round.moveShot"].firstMatch
        XCTAssertTrue(move.waitForExistence(timeout: Self.timeout))
        snap("4-shot-picked")
        move.tap()
        let both = app.buttons["This and later shots to hole 3"].firstMatch
        XCTAssertTrue(both.waitForExistence(timeout: Self.timeout))
        snap("5-move-menu")
        both.tap()
        XCUIDevice.shared.orientation = .portrait
        let title = app.descendants(matching: .any)["round.holeNumber"].firstMatch
        let onThree = expectation(for: NSPredicate(format: "label CONTAINS '3'"), evaluatedWith: title)
        wait(for: [onThree], timeout: Self.timeout)
        snap("6-now-on-hole-3")
    }

    @MainActor
    private func snap(_ name: String) {
        Thread.sleep(forTimeInterval: 1)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
