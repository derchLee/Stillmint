import XCTest

/// Synthetic simulator journeys only. Never launches fixture/reset arguments on a phone.
final class CatalogPresentationTests: XCTestCase {
    @MainActor func testGridListNavigationAndPendingSelectionStayShared() throws {
        let app = try launch(extra: ["--e2e-candidate-workspace"])
        tap(app.buttons["storageMap.photos"], in: app)
        let grid = app.buttons["photos.catalog.layout.grid"]
        XCTAssertTrue(grid.waitForExistence(timeout: 5)); XCTAssertTrue(grid.isSelected)
        tap(app.buttons["photos.catalog.layout.list"], in: app)
        XCTAssertTrue(app.buttons["photos.catalog.layout.list"].isSelected)
        tap(app.buttons["storageMap.category.Similar photos"], in: app)
        XCTAssertTrue(app.buttons["review.layout.grid"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["review.layout.grid"].isSelected)
        tap(app.buttons["review.group.qa-candidate-group"], in: app)
        tap(app.buttons["review.select.candidate-b"], in: app)
        let selected = app.staticTexts["review.selectionCount"].label
        XCTAssertTrue(selected.contains("1 selected"))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap(app.buttons["review.layout.list"], in: app)
        XCTAssertTrue(app.buttons["review.layout.list"].isSelected)
        XCTAssertEqual(app.staticTexts["review.selectionCount"].label, selected)
        tap(app.buttons["review.layout.grid"], in: app)
        XCTAssertEqual(app.staticTexts["review.selectionCount"].label, selected)
        tap(app.buttons["review.group.qa-candidate-group"], in: app)
        XCTAssertTrue(app.buttons["review.select.candidate-b"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["review.selectionCount"].label, selected)
        XCTAssertTrue(app.staticTexts["review.retained.candidate-a"].exists)
    }

    @MainActor func testVideoCatalogBothLayoutsOpenSameDetails() throws {
        let app = try launch()
        tap(app.buttons["storageMap.compression"], in: app)
        XCTAssertTrue(app.buttons["videoCompression.layout.grid"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["videoCompression.layout.grid"].isSelected)
        tap(app.buttons["videoCompression.layout.list"], in: app)
        tap(app.buttons["videos.open.video"], in: app)
        XCTAssertTrue(app.buttons["compression.preview"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["videoCompression.layout.list"].isSelected)
        tap(app.buttons["videoCompression.layout.grid"], in: app)
        tap(app.buttons["videos.open.video"], in: app)
        XCTAssertTrue(app.buttons["compression.preview"].waitForExistence(timeout: 5))
    }

    @MainActor func testArchiveCalendarTapCurrentDayDismissesImmediately() throws {
        let app = try launch(extra: ["--e2e-date-archive"])
        tap(app.buttons["storageMap.dateArchive"], in: app)
        tap(app.buttons["archive.startDate"], in: app)
        XCTAssertTrue(app.otherElements["archive.calendar"].waitForExistence(timeout: 5))
        attach(app, "Start date native calendar")
        var calendar = Calendar.current
        calendar.timeZone = TimeZone.current
        let first = calendar.date(from: calendar.dateComponents([.year, .month], from: Date()))!
        try choose(first, in: app)
        XCTAssertTrue(app.buttons["archive.startDate"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.otherElements["archive.calendar"].exists, "Selecting the currently displayed start day must dismiss, even without a value change")
        tap(app.buttons["archive.startDate"], in: app)
        let later = calendar.date(byAdding: .day, value: 1, to: Date())!
        try choose(later, in: app)
        let format = DateFormatter(); format.locale = Locale(identifier: "en_US"); format.dateFormat = "MMMM d"
        XCTAssertTrue((app.buttons["archive.endDate"].value as? String ?? "").contains(format.string(from: later)))
        XCTAssertTrue(app.staticTexts["archive.message"].label.contains("End date moved"))
        tap(app.buttons["archive.endDate"], in: app)
        let earlier = day(Date(), in: app)
        XCTAssertFalse(earlier.isEnabled, "End date before start must be disabled in the native calendar")
        attach(app, "End date earlier days disabled")
        try choose(later, in: app)
        XCTAssertFalse(app.otherElements["archive.calendar"].exists)
        tap(app.buttons["archive.endDate"], in: app)
        let nextMonth = app.buttons["DatePicker.NextMonth"]
        XCTAssertTrue(nextMonth.isHittable); nextMonth.tap()
        XCTAssertTrue(app.otherElements["archive.calendar"].exists, "Browsing months must not commit a day or dismiss")
        app.navigationBars.buttons["Cancel"].tap()
        XCTAssertFalse(app.otherElements["archive.calendar"].exists)

    }
    @MainActor private func day(_ date: Date, in app: XCUIApplication) -> XCUIElement {
        let format = DateFormatter(); format.locale = Locale(identifier: "en_US"); format.dateFormat = "EEEE, MMMM d"
        return app.buttons.matching(NSPredicate(format: "label ENDSWITH %@", format.string(from: date))).firstMatch
    }
    @MainActor private func choose(_ date: Date, in app: XCUIApplication) throws {
        let button = day(date, in: app)
        XCTAssertTrue(button.waitForExistence(timeout: 5)); XCTAssertTrue(button.isEnabled); XCTAssertTrue(button.isHittable)
        button.tap()
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: app.otherElements["archive.calendar"])
        waitForExpectations(timeout: 5)
    }
    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot()); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
    @MainActor private func launch(extra: [String] = []) throws -> XCUIApplication {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Catalog fixture regression runs only on simulator; use the separate no-argument physical regression.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "--clearkeep-e2e", "--e2e-session-id", "catalog-presentation-" + UUID().uuidString, "--e2e-reset"] + extra
        app.launch()
        XCTAssertTrue(app.buttons["storageMap.photos"].waitForExistence(timeout: 10))
        return app
        #endif
    }

    @MainActor private func tap(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<12 {
            let frame = element.frame
            let navigationBottom = app.navigationBars.firstMatch.frame.maxY + 8
            let tabTop = app.tabBars.firstMatch.frame.minY
            let footer = app.otherElements["review.footer"]
            let bottom = footer.exists ? min(tabTop, footer.frame.minY) - 12 : tabTop - 12
            if element.exists, element.isHittable, frame.minY >= navigationBottom, frame.maxY <= bottom {
                XCTAssertGreaterThanOrEqual(frame.height, 43.99)
                element.tap(); return
            }
            if element.exists, frame.minY < navigationBottom { app.swipeDown() }
            else { app.swipeUp() }
        }
        XCTFail("Control was not fully reachable inside safe content: \(element.identifier)")
    }
}
