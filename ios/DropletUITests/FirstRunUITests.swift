import XCTest

/// Opens droplet on a fresh simulator (nothing paired) and checks the first-run screen.
final class FirstRunUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testFirstRunScreen() {
        let app = XCUIApplication()
        app.launch()

        let pair = app.buttons["Pair your first device"]
        XCTAssertTrue(pair.waitForExistence(timeout: 30), "the first-run screen didn't show")
        XCTAssertTrue(app.descendants(matching: .any)["brand"].exists, "no logo and name at the top")
        let heading = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Drop things between")).firstMatch
        XCTAssertTrue(heading.exists, "no heading")

        pair.tap()
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: pair)
        wait(for: [gone], timeout: 10)
    }
}
