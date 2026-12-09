import XCTest

/// Slice 16 native lane on device UI: the contextual paywall appears at Pro
/// entry points with the store's localized price, and never interrupts Live
/// or Finish. The stubbed product and scripted backend come from
/// `--pro-ui-test` launch arguments; no App Store or server is contacted.
final class ProPaywallUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    private func reveal(_ element: XCUIElement, app: XCUIApplication) {
        // Cook-detail branch, mirroring MealRecipeFlowsTests.reveal()'s
        // cook-content branch (and CommunityBenchmarksUITests' copy of
        // it): the meal detail carries a fixed shortcut bar in a bottom
        // safe-area inset, and the generic swipe loop below can stop
        // with the target parked under that bar — reported hittable,
        // but the tap lands on the bar, so for the finish button the
        // "Finish meal?" alert never appears at any wait. Servo on the
        // finite navigation bar and accept only a stop fully inside
        // the nav-to-quick-actions window.
        let cookScroll = app.scrollViews["cook-content"]
        let cookLog = app.buttons["meal-log"]
        if cookScroll.exists, cookLog.exists, cookLog.isHittable, cookLog.frame.minY.isFinite,
           let navigation = app.navigationBars.allElementsBoundByIndex.last(where: { $0.isHittable && $0.frame.minY.isFinite && $0.frame.width > 0 }) {
            for _ in 0..<18 {
                let top = navigation.frame.maxY + 10
                let bottom = cookLog.frame.minY - 20
                if element.waitForExistence(timeout: 1), element.isHittable,
                   element.frame.minY >= top, element.frame.maxY <= bottom { return }
                let down = element.exists && element.frame.minY < top
                let span = max(60, (bottom - top) * 0.55)
                let distance = element.exists ? (down ? top - element.frame.minY : element.frame.maxY - bottom) + 24 : span
                let travel = min(span, max(60, distance))
                let startY = down ? top + 24 : bottom - 24
                let endY = down ? startY + travel : startY - travel
                let origin = navigation.coordinate(withNormalizedOffset: .zero)
                let start = origin.withOffset(CGVector(dx: 32, dy: startY - navigation.frame.minY))
                let end = origin.withOffset(CGVector(dx: 32, dy: endY - navigation.frame.minY))
                start.press(forDuration: 0.01, thenDragTo: end)
            }
            XCTAssertTrue(element.exists && element.isHittable)
            return
        }
        for _ in 0..<12 {
            if element.waitForExistence(timeout: 1), element.isHittable { return }
            app.swipeUp()
        }
        XCTAssertTrue(element.exists && element.isHittable)
    }

    private func launch(extra: [String] = [], large: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-reset", "--ui-test-guide", "--pro-ui-test"] + extra + (large ? ["--screenshot-large-text"] : [])
        app.launch()
        return app
    }

    private func openPaywall(from entry: String, app: XCUIApplication) {
        let button = app.buttons[entry]
        reveal(button, app: app)
        button.tap()
        XCTAssertTrue(app.scrollViews["pro-paywall"].waitForExistence(timeout: 10))
    }

    private func closePaywall(app: XCUIApplication) {
        app.buttons["pro-paywall-close"].tap()
        XCTAssertFalse(app.scrollViews["pro-paywall"].waitForExistence(timeout: 2))
    }

    private func capture(_ name: String) { let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment) }

    private func assertNoProSurface(app: XCUIApplication) {
        for id in ["pro-paywall", "pro-loading", "pro-placeholder", "pro-analysis", "pro-curves", "pro-customization", "pro-more-hub", "pro-recap-scope", "pro-recap-preview", "pro-expired-fallback"] {
            XCTAssertFalse(app.scrollViews[id].exists, "no Pro surface may appear here: \(id)")
        }
    }

    func testPaywallShowsStorePriceLinksAndCloseAtEveryEntryPointAtBothTextSizes() {
        for large in [false, true] {
            let app = launch(extra: ["--pro-not-entitled"], large: large)
            app.tabBars.buttons["Insights"].tap()
            XCTAssertTrue(app.staticTexts["Finished cooks"].waitForExistence(timeout: 10))
            openPaywall(from: "pro-entry-analysis", app: app)
            let price = app.staticTexts["pro-price"]
            XCTAssertTrue(price.waitForExistence(timeout: 10))
            XCTAssertTrue(price.label.contains("$3.00"), "the price must come from the stubbed store product, not a hardcoded string")
            for id in ["pro-subscribe", "pro-restore"] {
                let element = app.buttons[id]
                reveal(element, app: app)
                XCTAssertTrue(element.exists)
            }
            for id in ["pro-manage", "pro-privacy", "pro-terms"] {
                let element = app.descendants(matching: .any)[id].firstMatch
                reveal(element, app: app)
                XCTAssertTrue(element.exists)
            }
            closePaywall(app: app)

            openPaywall(from: "pro-entry-curves", app: app)
            closePaywall(app: app)

            app.tabBars.buttons["More"].tap()
            let more = app.buttons["more-pro"]
            reveal(more, app: app)
            more.tap()
            XCTAssertTrue(app.scrollViews["pro-paywall"].waitForExistence(timeout: 10))
            closePaywall(app: app)

            app.tabBars.buttons["Meals"].tap()
            let guided = app.staticTexts["Guided meal"].firstMatch
            reveal(guided, app: app)
            guided.tap()
            let share = app.buttons["meal-sharing-draft"]
            reveal(share, app: app)
            share.tap()
            let preview = app.buttons["sharing-preview-card"]
            reveal(preview, app: app)
            preview.tap()
            XCTAssertTrue(app.descendants(matching: .any)["share-card-preview"].firstMatch.waitForExistence(timeout: 10))
            let themes = app.buttons["pro-entry-themes"]
            reveal(themes, app: app)
            themes.tap()
            XCTAssertTrue(app.scrollViews["pro-paywall"].waitForExistence(timeout: 10))
            closePaywall(app: app)
            app.terminate()
        }
    }

    func testSignedOutPaywallRequiresSignInAndOffersNoPurchaseAtBothTextSizes() {
        for large in [false, true] {
            let app = launch(extra: ["--pro-not-entitled", "--pro-signed-out"], large: large)
            app.tabBars.buttons["Insights"].tap()
            openPaywall(from: "pro-entry-analysis", app: app)
            XCTAssertTrue(app.staticTexts["pro-signin-required"].waitForExistence(timeout: 10))
            XCTAssertFalse(app.buttons["pro-subscribe"].exists)
            closePaywall(app: app)
            app.terminate()
        }
    }

    func testEntitledAccountOpensProWithNoSecondOfferAtBothTextSizes() {
        for large in [false, true] {
            let app = launch(extra: ["--pro-entitled"], large: large)
            app.tabBars.buttons["Insights"].tap()
            let button = app.buttons["pro-entry-analysis"]
            reveal(button, app: app)
            button.tap()
            XCTAssertTrue(app.scrollViews["pro-analysis"].waitForExistence(timeout: 10))
            XCTAssertFalse(app.scrollViews["pro-paywall"].exists)
            XCTAssertFalse(app.scrollViews["pro-placeholder"].exists)
            XCTAssertFalse(app.buttons["pro-subscribe"].exists)
            app.buttons["pro-close"].tap()
            app.terminate()
        }
    }

    func testExpiredAccountKeepsFreeFallbackAtBothTextSizes() {
        for large in [false, true] {
            let app = launch(extra: ["--pro-expired"], large: large)
            app.tabBars.buttons["Insights"].tap()
            XCTAssertTrue(app.staticTexts["Finished cooks"].waitForExistence(timeout: 10))
            let button = app.buttons["pro-entry-curves"]
            reveal(button, app: app)
            button.tap()
            XCTAssertTrue(app.scrollViews["pro-expired-fallback"].waitForExistence(timeout: 10))
            XCTAssertFalse(app.scrollViews["pro-placeholder"].exists)
            let resubscribe = app.buttons["pro-resubscribe"]
            reveal(resubscribe, app: app)
            resubscribe.tap()
            XCTAssertTrue(app.scrollViews["pro-paywall"].waitForExistence(timeout: 10))
            closePaywall(app: app)
            // The free Insights surface is intact behind the fallback.
            XCTAssertTrue(app.staticTexts["Finished cooks"].waitForExistence(timeout: 10))
            app.terminate()
        }
    }

    func testUnknownEntitlementShowsNeutralLoadingThenResolvesToThePaywallAtBothTextSizes() {
        for large in [false, true] {
            let app = launch(large: large)
            app.tabBars.buttons["Insights"].tap()
            let button = app.buttons["pro-entry-analysis"]
            reveal(button, app: app)
            button.tap()
            XCTAssertTrue(app.scrollViews["pro-loading"].waitForExistence(timeout: 10))
            XCTAssertFalse(app.scrollViews["pro-paywall"].exists)
            // Issue #327: the loading state is bounded — no paywall flash
            // while the check is briefly in flight, but with the status
            // still unknown the gate resolves to the paywall instead of
            // spinning on the loading state indefinitely.
            XCTAssertTrue(app.scrollViews["pro-paywall"].waitForExistence(timeout: 30))
            closePaywall(app: app)
            app.terminate()
        }
    }

    func testUnconfiguredProductShowsNoPriceAndNoPurchaseAtBothTextSizes() {
        for large in [false, true] {
            let app = launch(extra: ["--pro-not-entitled", "--pro-no-product"], large: large)
            app.tabBars.buttons["Insights"].tap()
            openPaywall(from: "pro-entry-analysis", app: app)
            XCTAssertTrue(app.staticTexts["pro-product-unavailable"].waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["pro-check-again"].exists)
            XCTAssertFalse(app.staticTexts["pro-price"].exists)
            XCTAssertFalse(app.buttons["pro-subscribe"].exists)
            closePaywall(app: app)
            app.terminate()
        }
    }

    /// Store tooling: the deterministic App Store review capture of the Pro
    /// paywall with the $3/month offer. Default text size only, fixed entry
    /// point; the online-store-paywall-capture lane retains this attachment
    /// as the subscription's review screenshot.
    func testPaywallReviewScreenshotCapture() {
        let app = launch(extra: ["--pro-not-entitled"])
        app.tabBars.buttons["Insights"].tap()
        XCTAssertTrue(app.staticTexts["Finished cooks"].waitForExistence(timeout: 10))
        openPaywall(from: "pro-entry-analysis", app: app)
        let price = app.staticTexts["pro-price"]
        XCTAssertTrue(price.waitForExistence(timeout: 10))
        XCTAssertTrue(price.label.contains("$3.00"), "the review capture must show the $3/month offer")
        let subscribe = app.buttons["pro-subscribe"]
        reveal(subscribe, app: app)
        XCTAssertTrue(subscribe.exists)
        capture("Native Pro paywall review screenshot")
        app.terminate()
    }

    func testLiveAndFinishNeverPresentThePaywallAtBothTextSizes() {
        for large in [false, true] {
            let app = XCUIApplication()
            app.launchArguments = ["--ui-test-reset", "--ui-test-empty"] + (large ? ["--screenshot-large-text"] : [])
            app.launch()
            let start = app.buttons["Start meal"]
            XCTAssertTrue(start.waitForExistence(timeout: 15))
            start.tap()
            app.buttons["start-meal-save"].tap()
            // Flowing Slice 2 (1.6): Finish lives in the cook menu now.
            XCTAssertTrue(app.buttons["cook-menu"].waitForExistence(timeout: 15))
            assertNoProSurface(app: app)
            app.buttons["cook-menu"].tap()
            let finish = app.buttons["finish-meal"]
            XCTAssertTrue(finish.waitForExistence(timeout: 10))
            finish.tap()
            // 20s, matching CommunityBenchmarksUITests' wait for this
            // same alert. (The menu removed the old failure mode — the
            // bottom-of-scroll finish button parking under the detail's
            // fixed shortcut bar — but 20s stays as parity headroom.)
            XCTAssertTrue(app.alerts["Finish meal?"].waitForExistence(timeout: 20))
            app.alerts.buttons["Finish meal"].tap()
            XCTAssertTrue(app.buttons["Leave without saving"].waitForExistence(timeout: 15))
            assertNoProSurface(app: app)
            app.buttons["Leave without saving"].tap()
            XCTAssertTrue(app.staticTexts["Finished"].waitForExistence(timeout: 10))
            assertNoProSurface(app: app)
            app.terminate()
        }
    }
}
