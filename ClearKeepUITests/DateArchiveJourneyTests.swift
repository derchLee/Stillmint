import XCTest

final class DateArchiveJourneyTests: XCTestCase {
    @MainActor func testEnglishSharedSelectionAndOriginalZIP() { journey(language: "en", locale: "en_US", selected: "2 of 3 selected", counts: "2 items · 3 original resources") }
    @MainActor func testChineseSharedSelectionAndOriginalZIP() { journey(language: "zh-Hans", locale: "zh_CN", selected: "已选 2 / 3 项", counts: "2 个项目 · 3 个原始资源") }
    @MainActor func testArchiveAccessibilityLayout() throws {
        let app = launch(language: "en", locale: "en_US", extra: ["--e2e-accessibility-dark"])
        openArchive(app)
        tap(app.buttons["archive.query"], app: app)
        XCTAssertTrue(app.staticTexts["archive.selection"].waitForExistence(timeout: 5))
        tap(app.buttons["archive.details"], app: app)
        XCTAssertTrue(app.staticTexts["archive.detailSelection"].waitForExistence(timeout: 5))
        attach(app, name: "Archive 375 AX5 dark top")
        let first = app.buttons["archive.select.archive-fixture-1"]
        for _ in 0..<12 { if first.isHittable { break }; app.swipeUp() }
        XCTAssertEqual(first.value as? String, "Selected")
        XCTAssertTrue(first.label.contains("Item 1")); XCTAssertTrue(first.label.contains("Photo"))
        XCTAssertTrue(first.label.contains(String(Calendar.current.component(.year, from: Date()))))
        tap(first, app: app)
        XCTAssertEqual(first.value as? String, "Not selected")
        XCTAssertGreaterThanOrEqual(first.frame.height, 44)
        let button = app.buttons["archive.generate"]
        XCTAssertTrue(reveal(button, app: app))
        XCTAssertGreaterThanOrEqual(button.frame.height, 43.99)
        attach(app, name: "Archive 375 AX5 dark detail")
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .trait])
    }
    @MainActor func testMissingOriginalHighlightsExactItemAndRetryKeepsRemainingSelection() {
        let app = launch(language: "en", locale: "en_US", extra: ["--e2e-date-archive-missing"])
        openArchive(app)
        tap(app.buttons["archive.query"], app: app)
        XCTAssertTrue(app.staticTexts["archive.selection"].waitForExistence(timeout: 5))
        tap(app.buttons["archive.generate"], app: app)
        let message = app.staticTexts["archive.message"]
        XCTAssertTrue(message.waitForExistence(timeout: 15))
        XCTAssertTrue(message.label.contains("Item 2:"))
        XCTAssertFalse(app.staticTexts["archive.completed"].exists)
        XCTAssertEqual(app.staticTexts["archive.selection"].label, "3 of 3 selected")
        tap(app.buttons["archive.details"], app: app)
        let affected = app.staticTexts["archive.unavailable.archive-fixture-2"]
        XCTAssertTrue(affected.waitForExistence(timeout: 5))
        let second = app.buttons["archive.select.archive-fixture-2"]
        XCTAssertTrue(second.label.contains("Item 2"))
        tap(second, app: app)
        XCTAssertEqual(app.staticTexts["archive.detailSelection"].label, "2 of 3 selected")
        attach(app, name: "Missing original marks item 2")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertEqual(app.staticTexts["archive.selection"].label, "2 of 3 selected")
        tap(app.buttons["archive.generate"], app: app)
        XCTAssertTrue(app.staticTexts["archive.completed"].waitForExistence(timeout: 15))
        XCTAssertEqual(app.staticTexts["archive.resultCounts"].label, "2 items · 3 original resources")
    }
    @MainActor private func journey(language: String, locale: String, selected: String, counts: String) {
        let app = launch(language: language, locale: locale)
        openArchive(app)
        XCTAssertFalse(app.buttons["archive.generate"].isEnabled)
        tap(app.buttons["archive.query"], app: app)
        XCTAssertTrue(app.staticTexts["archive.selection"].waitForExistence(timeout: 5))
        tap(app.buttons["archive.details"], app: app)
        tap(app.buttons["archive.select.archive-fixture-2"], app: app)
        XCTAssertEqual(app.staticTexts["archive.detailSelection"].label, selected)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertEqual(app.staticTexts["archive.selection"].label, selected)
        attach(app, name: "Archive selection retained " + language)
        tap(app.buttons["archive.generate"], app: app)
        XCTAssertTrue(app.staticTexts["archive.completed"].waitForExistence(timeout: 15))
        XCTAssertEqual(app.staticTexts["archive.resultCounts"].label, counts)
        XCTAssertTrue(app.staticTexts["archive.filename"].label.hasSuffix(".zip"))
        attach(app, name: "Archive result " + language)
        tap(app.buttons["archive.contents"], app: app)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Synthetic.HEIC")).firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "archive-fixture-")).firstMatch.exists)
    }
    @MainActor private func launch(language: String, locale: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(\(language))", "-AppleLocale", locale, "--clearkeep-e2e", "--e2e-session-id", "date-archive-" + language, "--e2e-reset", "--e2e-date-archive"] + extra
        app.launch(); return app
    }
    @MainActor private func openArchive(_ app: XCUIApplication) { tap(app.buttons["storageMap.dateArchive"], app: app); XCTAssertTrue(app.buttons["archive.query"].waitForExistence(timeout: 5)) }
    @MainActor private func tap(_ element: XCUIElement, app: XCUIApplication) {
        guard reveal(element, app: app) else { XCTFail("Element not fully reachable: \(element)"); return }
        element.tap()
    }
    @MainActor private func reveal(_ element: XCUIElement, app: XCUIApplication) -> Bool {
        for _ in 0..<30 {
            let frame = element.frame
            let top = app.navigationBars.firstMatch.frame.maxY + 8
            let bottom = app.tabBars.firstMatch.frame.minY - 12
            if element.exists, element.isHittable, frame.minY >= top, frame.maxY <= bottom { return true }
            if element.exists, frame.minY < top { app.swipeDown() } else { app.swipeUp() }
        }
        return false
    }
    @MainActor private func attach(_ app: XCUIApplication, name: String) { let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot) }
}
