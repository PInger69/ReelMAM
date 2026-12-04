import XCTest

final class ReviewAppUITests: XCTestCase {
    @MainActor func testSecureHostSelection() {
        let app = XCUIApplication()
        app.launchArguments = ["-samReviewHost", ""]
        app.launch()
        let field = app.textFields["Host address"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("http://studio.example.com\n")
        XCTAssertTrue(app.staticTexts["A secure HTTPS connection is required."].waitForExistence(timeout: 4))
    }

    @MainActor func testBundledSampleReview() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-samReviewHost", ""]
        app.launch()
        let web = app.webViews.firstMatch
        let tile = web.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Camera A - Colour bars.mp4")).firstMatch
        let listCell = web.staticTexts["Camera A - Colour bars.mp4"].firstMatch
        func openClip() {
            let sample = app.buttons["Try a sample project"]
            XCTAssertTrue(sample.waitForExistence(timeout: 5))
            sample.tap()
            XCTAssertTrue(tile.waitForExistence(timeout: 4) || listCell.waitForExistence(timeout: 5))
            (tile.exists ? tile : listCell).tap()
        }
        openClip()
        let high = web.switches["High"]
        XCTAssertTrue(high.waitForExistence(timeout: 6))
        if high.value as? String != "1" { high.tap() }
        let play = web.buttons["Play"].firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 5))
        play.tap()
        let moving = web.staticTexts.matching(NSPredicate(format: "label MATCHES %@", "00:00:(0[1-9]|10):[0-9]{2}")).firstMatch
        XCTAssertTrue(moving.waitForExistence(timeout: 9), "The inline sample must play and advance the clip timecode")
        let input=web.textFields["Tag this moment"]
        input.tap()
        let name = "Select " + String(UUID().uuidString.prefix(6))
        input.typeText(name)
        web.buttons["Add tag"].tap()
        XCTAssertTrue(web.staticTexts.matching(NSPredicate(format:"label CONTAINS %@", "Saved " + name)).firstMatch.waitForExistence(timeout: 6))
        app.terminate()
        app.launch()
        openClip()
        XCTAssertTrue(high.waitForExistence(timeout: 5))
        XCTAssertEqual(high.value as? String, "1")
        XCTAssertTrue(web.staticTexts.matching(NSPredicate(format:"label CONTAINS %@", name)).firstMatch.waitForExistence(timeout: 5))
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "SAM-Review-Offline"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Close sample"].tap()
        XCTAssertTrue(app.textFields["Host address"].waitForExistence(timeout: 3))
    }

    /// Optional integration exercise against the local S.A.M. test host and disposable email outbox.
    @MainActor func testHostAccountAndProjectReview() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let origin = env["SAM_REVIEW_TEST_HOST"], let outbox = env["SAM_REVIEW_TEST_OUTBOX"],
              let codeURL = URL(string: outbox), codeURL.host == "localhost" else {
            throw XCTSkip("Requires the isolated account UI fixture")
        }
        let app = XCUIApplication()
        app.launchArguments = ["-samReviewHost", origin]
        app.launch()
        let web = app.webViews.firstMatch
        let signIn = web.buttons["Already registered? Sign in"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 20))
        signIn.tap()
        let email = web.descendants(matching: .textField).firstMatch
        email.tap()
        email.typeText("owner@example.test")
        web.buttons["Email Me a Code"].tap()
        let verify = web.buttons["Verify and Sign In"]
        XCTAssertTrue(verify.waitForExistence(timeout: 8))
        let (data, _) = try await URLSession.shared.data(from: codeURL)
        let record = try JSONDecoder().decode([String:String].self, from:data)
        let code = try XCTUnwrap(record["code"])
        let codeField = web.textFields.matching(NSPredicate(format:"label CONTAINS[c] 'code'")).firstMatch
        XCTAssertTrue(codeField.waitForExistence(timeout: 5))
        codeField.tap()
        codeField.typeText(code)
        verify.tap()
        let clips = web.links.matching(NSPredicate(format:"label CONTAINS[c] 'Open clips'")).firstMatch
        XCTAssertTrue(clips.waitForExistence(timeout: 15))
        clips.tap()
        let row = web.buttons.matching(NSPredicate(format: "label CONTAINS %@", "review-fixture.mov")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let high = web.switches["High"]
        XCTAssertTrue(high.waitForExistence(timeout: 10))
        if high.value as? String != "1" { high.tap() }
        let input = web.textFields["Tag this moment"]
        input.tap()
        input.typeText("Mobile select")
        web.buttons["Add tag"].tap()
        let saved = web.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Saved Mobile select")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 10))
        web.buttons["‹ Back to clips"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        web.buttons["Filters"].tap()
        XCTAssertTrue(web.buttons["Clear filters"].waitForExistence(timeout: 3))
    }
}
