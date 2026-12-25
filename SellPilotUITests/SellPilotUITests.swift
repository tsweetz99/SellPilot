import XCTest
final class SellPilotUITests: XCTestCase {
    func testCreatePublishAndPersistItem() {
        let app = XCUIApplication(); app.launchArguments = ["--ui-testing"]; app.launchEnvironment["SELLPILOT_TEST_STORE"] = UUID().uuidString; app.launch()
        app.buttons["sellSomething"].tap()
        XCTAssertTrue(app.buttons["demoPhoto"].waitForExistence(timeout: 5)); app.buttons["demoPhoto"].tap()
        tap("Analyze photos", in: app)
        XCTAssertTrue(app.textFields["productTitle"].waitForExistence(timeout: 5))
        app.textFields["productTitle"].tap(); app.textFields["productTitle"].typeText(" UI test")
        tap("See pricing", in: app); tap("Generate my listings", in: app)
        let ready = XCTAttachment(screenshot: app.screenshot()); ready.name = "Listing ready"; ready.lifetime = .keepAlways; add(ready)
        tap("markActive", in: app); app.buttons["Confirm published"].tap()
        app.terminate(); app.launch(); XCTAssertTrue(app.staticTexts["Active"].exists)
        let item = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "UI test")).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5)); item.tap()
        tap("Mark Sold", in: app)
        let price = app.alerts.textFields.firstMatch; XCTAssertTrue(price.waitForExistence(timeout: 5)); price.tap()
        let old = price.value as? String ?? ""
        price.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count) + "91")
        app.alerts.buttons["Save sale"].tap()
        // Saving is asynchronous. Wait for dismissal and the updated home card before killing the process.
        XCTAssertTrue(app.buttons["sellSomething"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Sold"].waitForExistence(timeout: 10))
        app.terminate(); app.launch(); XCTAssertTrue(app.staticTexts["Sold"].waitForExistence(timeout: 10)); XCTAssertFalse(app.staticTexts["Active"].exists)
        let home = XCTAttachment(screenshot: app.screenshot()); home.name = "Home after sale and relaunch"; home.lifetime = .keepAlways; add(home)
    }
    func testHomeTilesOpenTheMatchingList() {
        let app = XCUIApplication(); app.launchArguments = ["--ui-testing"]; app.launchEnvironment["SELLPILOT_TEST_STORE"] = UUID().uuidString; app.launch()
        let drafts = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "tile-Drafts")).firstMatch
        XCTAssertTrue(drafts.waitForExistence(timeout: 5)); drafts.tap()
        XCTAssertTrue(app.staticTexts["No drafts yet"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.segmentedControls.buttons["Drafts"].isSelected)
        app.tabBars.buttons["Home"].tap()
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "tile-Sold")).firstMatch.tap()
        XCTAssertTrue(app.staticTexts["No sold yet"].waitForExistence(timeout: 5))
    }
    /// Regression: refreshing prices from the Ready screen used to crash (the listing picker read a listing that had just been cleared).
    func testRefreshingPricesFromTheReadyScreenDoesNotCrash() {
        let app = XCUIApplication(); app.launchArguments = ["--ui-testing"]; app.launchEnvironment["SELLPILOT_TEST_STORE"] = UUID().uuidString; app.launch()
        app.buttons["sellSomething"].tap()
        XCTAssertTrue(app.buttons["demoPhoto"].waitForExistence(timeout: 5)); app.buttons["demoPhoto"].tap()
        tap("Analyze photos", in: app)
        XCTAssertTrue(app.textFields["productTitle"].waitForExistence(timeout: 5))
        tap("See pricing", in: app); tap("Generate my listings", in: app)
        tap("Refresh market prices", in: app)
        XCTAssertTrue(app.navigationBars["Price & places"].waitForExistence(timeout: 10), "the app should show Price & places after refreshing")
        let price = app.textFields["Asking price"]
        XCTAssertTrue(price.waitForExistence(timeout: 5)); price.tap(); price.typeText("1")
        tap("Generate my listings", in: app)
        XCTAssertTrue(app.navigationBars["Ready"].waitForExistence(timeout: 10))
    }
    /// Regression: the plans sheet opened from Settings used to close by itself a second or two later, when the prices and the
    /// seller's allowance finished loading. This runs the app with purchases live (not `--ui-testing`), so those loads happen.
    func testThePlansSheetOpenedFromSettingsStaysOpen() {
        let app = XCUIApplication(); app.launchArguments = ["--public-mode"]; app.launch()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 10)); app.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        let plans = app.buttons["seePlans"]
        for _ in 0..<6 where !(plans.exists && plans.isHittable) { app.swipeUp() }
        XCTAssertTrue(plans.waitForExistence(timeout: 5), "the See plans button is in Settings"); plans.tap()
        XCTAssertTrue(app.navigationBars["Plans"].waitForExistence(timeout: 5), "the plans sheet opens")
        RunLoop.current.run(until: Date().addingTimeInterval(8))
        XCTAssertTrue(app.navigationBars["Plans"].exists, "the plans sheet is still open after the prices and allowance have loaded")
    }
    /// The public app shows simple eBay settings; the developer fields (keys, sandbox, redirect name) are not there.
    func testPublicSettingsHideTheDeveloperFields() {
        let app = XCUIApplication(); app.launchArguments = ["--ui-testing", "--public-mode"]; app.launchEnvironment["SELLPILOT_TEST_STORE"] = UUID().uuidString; app.launch()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 5)); app.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        func reveal(_ element: XCUIElement) -> Bool { for _ in 0..<12 { if element.exists && element.isHittable { return true }; app.swipeUp() }; return element.exists }
        XCTAssertTrue(reveal(app.textFields["Ship-from ZIP code"]), "the ZIP code field is there")
        XCTAssertTrue(reveal(app.switches["Publish to eBay"]), "the publish switch is there")
        XCTAssertTrue(app.staticTexts["eBay"].exists || app.staticTexts["EBAY"].exists, "an eBay section")
        for developerOnly in ["eBay App ID", "eBay Cert ID", "Sandbox App ID", "Sandbox user token", "Anthropic API key (optional)", "Production redirect name (RuName)", "Token server URL (optional)"] {
            XCTAssertFalse(app.secureTextFields[developerOnly].exists || app.textFields[developerOnly].exists, "\(developerOnly) should not show in the public app")
        }
        XCTAssertFalse(app.switches["Publish to real eBay"].exists)
    }

    /// Scout: a photo with no barcode, identified on request, priced, a verdict for a store price, then "Sell this" opens a draft.
    func testScoutPricesAnItemAndTurnsItIntoADraft() {
        let app = XCUIApplication(); app.launchArguments = ["--ui-testing"]; app.launchEnvironment["SELLPILOT_TEST_STORE"] = UUID().uuidString; app.launch()
        XCTAssertTrue(app.buttons["openScout"].waitForExistence(timeout: 5)); app.buttons["openScout"].tap()
        XCTAssertTrue(app.buttons["scoutDemo"].waitForExistence(timeout: 5)); app.buttons["scoutDemo"].tap()
        XCTAssertTrue(app.buttons["scoutIdentify"].waitForExistence(timeout: 10), "no barcode, so photo identification is offered")
        XCTAssertTrue(app.staticTexts["No barcode found in this photo."].exists)
        app.buttons["scoutIdentify"].tap()
        XCTAssertTrue(app.staticTexts["scoutTitle"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["scoutSale"].exists)
        let cost = app.textFields["scoutCost"]
        for _ in 0..<6 where !(cost.exists && cost.isHittable) { app.swipeUp() }
        cost.tap(); cost.typeText("5")
        XCTAssertTrue(app.staticTexts["scoutVerdict"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["scoutVerdict"].label, "Worth it")
        let result = XCTAttachment(screenshot: app.screenshot()); result.name = "Scout result"; result.lifetime = .keepAlways; add(result)
        if app.keyboards.count > 0 { app.toolbars.buttons["Done"].firstMatch.tap() }
        tap("scoutSell", in: app)
        XCTAssertTrue(app.navigationBars["Confirm"].waitForExistence(timeout: 10), "the draft opens at Confirm")
        XCTAssertTrue(app.textFields["productTitle"].exists)
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(app.buttons["openScout"].waitForExistence(timeout: 5)); app.buttons["openScout"].tap()
        XCTAssertTrue(app.staticTexts["Recent scans"].waitForExistence(timeout: 5), "the scan is kept in the history")
    }
    private func tap(_ name: String, in app: XCUIApplication) {
        let button = app.buttons[name]
        for _ in 0..<30 { if button.exists && button.isHittable { button.tap(); return }; app.swipeUp() }
        XCTFail("Button unavailable: \(name)")
    }
}
