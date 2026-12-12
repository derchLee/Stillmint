import XCTest

/// Phase-one calendar inspection only. Select no date until the owner reviews
/// the actual private calendar AX tree and authorizes a precise observed action.
final class StillmintDeviceDateRangeTests: XCTestCase {
    @MainActor func testD08InspectObservedEndDateCalendarOnly() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires the explicitly authorized physical device.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.upupdays.stillmint")
        app.activate()
        guard app.wait(for: .runningForeground, timeout: 15) else { throw ProbeFailure.unexpectedPage }
        let home = app.tabBars.buttons.matching(labels(["整理", "Organize"])).firstMatch
        guard home.waitForExistence(timeout: 8), home.isHittable else { throw ProbeFailure.unavailableControl }
        home.tap()
        guard app.navigationBars.matching(NSPredicate(format: "identifier IN %@", ["整理", "Organize"])).firstMatch.waitForExistence(timeout: 5) else {
            capture(app, "D08 calendar inspection requires known Organize root")
            throw XCTSkip("The known root page is not visible; no guessed back, close, or reset action.")
        }
        let entry = app.buttons["storageMap.dateArchive"]
        guard reveal(entry, app), entry.isEnabled else { throw ProbeFailure.unavailableControl }
        entry.tap()
        guard app.navigationBars.matching(NSPredicate(format: "identifier IN %@", ["按日期归档", "Archive by date"])).firstMatch.waitForExistence(timeout: 10) else { throw ProbeFailure.unexpectedPage }
        let query = app.buttons["archive.query"]
        guard reveal(query, app), query.isEnabled else { throw ProbeFailure.unavailableControl }
        query.tap()
        guard app.staticTexts["archive.selection"].waitForExistence(timeout: 30) else {
            capture(app, "D08 date inspection query unavailable")
            throw XCTSkip("No accessible date listing; no date or generation action performed.")
        }
        let endDate = app.datePickers["archive.endDate"]
        guard reveal(endDate, app), endDate.isEnabled else { throw ProbeFailure.unavailableControl }
        capture(app, "D08 exact end-date picker before inspection")
        endDate.tap()
        capture(app, "D08 actual calendar AX inspection only")
        print("D08_CALENDAR_INSPECTION_READY: no date chosen and no ZIP generated; await private AX review")
        // Keep this exact observed calendar open. No numeric-day guess, outside
        // tap, provider control, coordinate, or unobserved popup-close action.
        #endif
    }
    @MainActor func testD08ChangeObservedEndDateAndRequery() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires the explicitly authorized physical device.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.upupdays.stillmint")
        guard app.state == .runningForeground else { throw XCTSkip("Leave the observed calendar foreground; no activation or root navigation is allowed here.") }
        defer { capture(app, "D08 observed date continuation final state") }
        let monthButtons = app.buttons.matching(labels(["2026年11月"]))
        let monthTexts = app.staticTexts.matching(labels(["2026年11月"]))
        guard monthButtons.count + monthTexts.count == 1 else {
            capture(app, "D08 observed November 2026 month context unavailable")
            throw XCTSkip("The uniquely observed November 2026 context is required; no numeric-day guess.")
        }
        let dates = app.buttons.matching(labels(["11月28日 星期六"]))
        guard dates.count == 1, dates.firstMatch.isHittable else { throw ProbeFailure.unavailableControl }
        capture(app, "D08 observed November 28 before exact selection")
        dates.firstMatch.tap()
        capture(app, "D08 exact observed date selected")
        if dates.count > 0 || monthButtons.count > 0 || monthTexts.count > 0 {
            let dismiss = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ AND label == %@", "PopoverDismissRegion", "关闭弹出式窗口"))
            guard dismiss.count == 1, dismiss.firstMatch.isHittable else { throw ProbeFailure.unavailableControl }
            dismiss.firstMatch.tap()
        }
        let endDate = app.datePickers["archive.endDate"]
        guard endDate.waitForExistence(timeout: 5) else { throw ProbeFailure.unexpectedPage }
        let fullDatePattern = #"(?<!\d)2026(?:年|[-/.])11(?:月|[-/.])28日?(?!\d)"#
        var selectedDateValue = endDate.value as? String
        if selectedDateValue == nil {
            let actualDateChildren = endDate.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "日期选择器"))
            let fullValues = actualDateChildren.allElementsBoundByIndex.compactMap { $0.value as? String }.filter { $0.range(of: fullDatePattern, options: .regularExpression) != nil }
            if fullValues.count == 1 { selectedDateValue = fullValues[0] }
        }
        guard let value = selectedDateValue, value.range(of: fullDatePattern, options: .regularExpression) != nil else {
            capture(app, "D08 end-date value did not confirm full 2026-11-28")
            throw ProbeFailure.unexpectedPage
        }
        XCTAssertTrue(app.staticTexts["archive.dirty"].exists)
        XCTAssertFalse(app.buttons["archive.generate"].isEnabled)
        XCTAssertFalse(app.buttons["archive.details"].isEnabled)
        capture(app, "D08 changed dates disable old-range generation and details")
        let query = app.buttons["archive.query"]
        guard reveal(query, app), query.isEnabled else { throw ProbeFailure.unavailableControl }
        query.tap()
        let clean = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.staticTexts["archive.dirty"])
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: app.buttons["archive.query"])
        guard XCTWaiter.wait(for: [clean, ready], timeout: 30) == .completed else { throw ProbeFailure.unexpectedPage }
        let selection = app.staticTexts["archive.selection"]
        guard selection.waitForExistence(timeout: 5) else { throw ProbeFailure.unexpectedPage }
        let counts = selection.label.components(separatedBy: CharacterSet.decimalDigits.inverted).compactMap(Int.init)
        guard counts.count == 2, counts[0] == counts[1] else { throw ProbeFailure.unexpectedPage }
        if counts[0] == 0 { XCTAssertFalse(app.buttons["archive.generate"].isEnabled) }
        print("D08 observed date requery defaultSelected=\(counts[0]) total=\(counts[1]); no ZIP generation requested")
        capture(app, "D08 changed range explicitly queried and all candidates selected")
        let bar = app.navigationBars.matching(NSPredicate(format: "identifier IN %@", ["按日期归档", "Archive by date"])).firstMatch
        guard bar.exists else { throw ProbeFailure.unexpectedPage }
        let back = bar.buttons.matching(labels(["整理", "Organize", "返回", "Back"])).firstMatch
        guard back.exists && back.isHittable else { throw ProbeFailure.unavailableControl }
        back.tap()
        XCTAssertTrue(app.navigationBars.matching(NSPredicate(format: "identifier IN %@", ["整理", "Organize"])).firstMatch.waitForExistence(timeout: 8))
        #endif
    }
    private func labels(_ values: [String]) -> NSPredicate { NSCompoundPredicate(orPredicateWithSubpredicates: values.map { NSPredicate(format: "label == %@", $0) }) }
    @MainActor private func reveal(_ element: XCUIElement, _ app: XCUIApplication) -> Bool {
        for attempt in 0..<10 {
            let bar = app.navigationBars.firstMatch
            let footer = app.staticTexts["archive.footerSelection"]
            let bottom = footer.exists ? footer.frame.minY - 12 : app.tabBars.firstMatch.frame.minY - 8
            if element.exists && element.isHittable && element.frame.minY >= bar.frame.maxY + 4 && element.frame.maxY <= bottom { return true }
            if attempt < 3 { app.swipeDown() } else { app.swipeUp() }
        }
        return false
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let image = XCTAttachment(screenshot: app.screenshot()); image.name = name + " private screenshot"; image.lifetime = .keepAlways; add(image)
        let tree = XCTAttachment(string: app.debugDescription); tree.name = name + " private accessibility tree"; tree.lifetime = .keepAlways; add(tree)
    }
    private enum ProbeFailure: Error { case unexpectedPage, unavailableControl }
}
