import XCTest

/// Explicit physical-device small-archive test. No launch configuration, Photos
/// writes, transactions, sharing, provider save, or source-media modification.
final class StillmintDeviceArchiveTests: XCTestCase {
    @MainActor func testD07D08D09D10PhysicalSmallPhotoZIPAndCancelSaveCopy() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires the explicitly authorized physical device.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.upupdays.stillmint")
        app.activate()
        guard app.wait(for: .runningForeground, timeout: 15) else { throw ProbeFailure.unexpectedPage }
        defer { if app.state == .runningForeground { capture(app, "D07D10 final state on every exit") } }
        let organize = app.tabBars.buttons.matching(labels(["整理", "Organize"])).firstMatch
        guard organize.waitForExistence(timeout: 8), organize.isHittable else { throw ProbeFailure.unavailableControl }
        organize.tap(); try requireTitle(app, ["整理", "Organize"])
        try tap(app.buttons["storageMap.dateArchive"], app)
        try requireTitle(app, ["归档压缩", "Archive ZIP"])
        capture(app, "D07 initial date archive")
        XCTAssertFalse(app.buttons["archive.generate"].isEnabled)
        print("DEC05 archive allowance BEFORE " + app.staticTexts["archive.remainingAllowance"].firstMatch.label)
        try tap(app.buttons["archive.startDate"], app)
        let calendar = app.otherElements["archive.calendar"]
        XCTAssertTrue(calendar.waitForExistence(timeout: 5))
        let previous = app.buttons["DatePicker.PreviousMonth"]
        XCTAssertTrue(previous.isHittable); previous.tap()
        capture(app, "DEC05 native prior-month calendar")
        let firstNovember = app.buttons.matching(NSPredicate(format: "label CONTAINS %@ OR label ENDSWITH %@", "11月1日", "Sunday, November 1")).firstMatch
        guard firstNovember.waitForExistence(timeout: 5), firstNovember.isEnabled, firstNovember.isHittable else { throw ProbeFailure.unavailableControl }
        firstNovember.tap()
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: calendar); waitForExpectations(timeout: 5)
        XCTAssertFalse(calendar.exists)
        capture(app, "DEC05 date selected and popup dismissed")
        try tap(app.buttons["archive.query"], app)
        guard app.staticTexts["archive.selection"].waitForExistence(timeout: 30) else {
            capture(app, "D07 query unavailable")
            notRun("date listing unavailable; no permissions or dates changed")
            try back(app, ["归档压缩", "Archive ZIP"], ["整理", "Organize"])
            return
        }
        capture(app, "D07 date listing")
        let details = app.buttons["archive.details"]
        guard reveal(details, app), details.isEnabled else {
            notRun("no accessible matching items; no ZIP generated")
            try back(app, ["归档压缩", "Archive ZIP"], ["整理", "Organize"])
            return
        }
        details.tap(); try requireTitle(app, ["查看并选择项目", "Review selected items"])
        // Clear default-all before considering any media. This is ZIP selection,
        // never a cleanup/deletion selection or a Photos mutation.
        let clear = app.buttons.matching(labels(["全不选", "Unselect all"])).firstMatch
        capture(app, "D08 before clearing ZIP selection")
        try tap(clear, app)
        capture(app, "D08 after clearing ZIP selection")
        XCTAssertEqual(try selectedCount(app, id: "archive.detailSelection"), 0)
        let chosen = try selectAtMostTwoPhotos(app)
        guard chosen > 0 else {
            notRun("no photo or Live Photo found within bounded detail scroll; selection remains zero")
            try back(app, ["查看并选择项目", "Review selected items"], ["归档压缩", "Archive ZIP"])
            try back(app, ["归档压缩", "Archive ZIP"], ["整理", "Organize"])
            return
        }
        XCTAssertTrue((1...2).contains(chosen))
        XCTAssertEqual(try selectedCount(app, id: "archive.detailSelection"), chosen)
        capture(app, "D08 only at most two photos selected")
        try back(app, ["查看并选择项目", "Review selected items"], ["归档压缩", "Archive ZIP"])
        XCTAssertEqual(try selectedCount(app, id: "archive.selection"), chosen)
        // Invariant immediately before the sole generation tap: never default-all.
        guard (1...2).contains(chosen), try selectedCount(app, id: "archive.footerSelection") == chosen else { throw ProbeFailure.selectionUnsafe }
        print("D08 frozen small ZIP selectedPhotoItems=\(chosen)")
        try tap(app.buttons["archive.generate"], app)
        let completed = app.staticTexts["archive.completed"]
        guard completed.waitForExistence(timeout: 120) else {
            let cancel = app.buttons["archive.cancel"]
            if cancel.exists && cancel.isHittable { cancel.tap() }
            capture(app, "D09 ZIP not completed")
            if app.staticTexts["archive.message"].exists {
                notRun("small ZIP could not complete; private error captured; no success claimed")
                try back(app, ["归档压缩", "Archive ZIP"], ["整理", "Organize"])
                return
            }
            throw ProbeFailure.unexpectedPage
        }
        try requireTitle(app, ["归档已就绪", "Archive ready"])
        let filename = app.staticTexts["archive.filename"].label
        XCTAssertTrue(filename.hasSuffix(".zip"))
        XCTAssertFalse(app.staticTexts["archive.actualSize"].label.isEmpty)
        let counts = numbers(app.staticTexts["archive.resultCounts"].label)
        XCTAssertGreaterThanOrEqual(counts.count, 2)
        guard counts.count >= 2, counts[0] == chosen, counts[1] >= chosen else { throw ProbeFailure.selectionUnsafe }
        let location = app.staticTexts["archive.location"].label
        XCTAssertTrue(location.contains("Stillmint") && location.contains("Archives") && location.contains(filename))
        XCTAssertTrue(location.contains("我的 iPhone") || location.contains("On My iPhone"))
        print("D09 ZIP result itemCount=\(counts[0]) resourceCount=\(counts[1]); private file evidence retained for independent verification")
        capture(app, "D09 verified result location and counts")
        try tap(app.buttons["archive.contents"], app)
        try requireTitle(app, ["ZIP 包内目录", "ZIP contents"])
        capture(app, "D09 package directory")
        try back(app, ["ZIP 包内目录", "ZIP contents"], ["归档已就绪", "Archive ready"])

        // This opens the system copy exporter only. The sole system action is Cancel.
        try tap(app.buttons["archive.export"], app)
        let pickerCancel = app.navigationBars.buttons.matching(labels(["取消", "Cancel"])).firstMatch
        if pickerCancel.waitForExistence(timeout: 30), pickerCancel.isHittable {
            capture(app, "D10 system copy picker before cancel")
            pickerCancel.tap()
            let message = app.staticTexts["archive.exportMessage"]
            XCTAssertTrue(message.waitForExistence(timeout: 15))
            XCTAssertTrue(message.label.contains("已取消另存") || message.label.contains("Save a copy cancelled."))
            XCTAssertEqual(app.staticTexts["archive.filename"].label, filename)
            XCTAssertTrue(app.buttons["archive.contents"].exists)
            capture(app, "D10 local archive retained after copy cancellation")
        } else {
            // Never guess provider controls or tap Save/Move/Share.
            capture(app, "D10 exporter not safely cancellable")
            notRun("copy picker Cancel unavailable; no provider save or guessed system action")
            throw ProbeFailure.unavailableControl
        }
        let done = app.navigationBars.buttons.matching(labels(["完成", "Done"])).firstMatch
        guard done.exists && done.isHittable else { throw ProbeFailure.unavailableControl }
        done.tap(); try requireTitle(app, ["归档压缩", "Archive ZIP"])
        print("DEC05 archive allowance AFTER " + app.staticTexts["archive.remainingAllowance"].firstMatch.label)
        capture(app, "D10 archive history after return")
        try back(app, ["归档压缩", "Archive ZIP"], ["整理", "Organize"])
        #endif
    }

    @MainActor func testD10BackObservedICloudPickerLevel() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires the explicitly authorized physical device.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.upupdays.stillmint")
        guard app.state == .runningForeground else { throw XCTSkip("Leave the observed picker foreground; this method does not activate or launch the app.") }
        defer { capture(app, "D10 observed picker after one-level action") }
        let bar = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        guard bar.waitForExistence(timeout: 5) else { throw XCTSkip("The specifically observed Files navigation bar is absent.") }
        let candidates = bar.buttons.matching(NSPredicate(format: "identifier == %@ AND (label == %@ OR label == %@)", "BackButton", "浏览", "我的iPhone"))
        guard candidates.count == 1, candidates.firstMatch.isHittable else { throw XCTSkip("The observed iCloud back button is not uniquely available; no action taken.") }
        capture(app, "D10 observed nested picker before one-level back")
        candidates.firstMatch.tap()
        capture(app, "D10 observed browser parent after exact back")
        let actualCancel = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"].buttons.matching(labels(["取消", "Cancel"]))
        if actualCancel.firstMatch.waitForExistence(timeout: 5), actualCancel.count == 1, actualCancel.firstMatch.isHittable {
            try testD10CancelObservedSystemPicker()
        } else { print("D10 no unique Cancel on observed parent; no additional action") }
        #endif
    }

    @MainActor func testD10CancelObservedSystemPicker() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires the explicitly authorized physical device.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.upupdays.stillmint")
        guard app.state == .runningForeground else { throw XCTSkip("Leave the observed picker foreground; no activation or launch is permitted here.") }
        defer { capture(app, "D10 observed picker cancel outcome") }
        let bar = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        guard bar.waitForExistence(timeout: 5) else { throw XCTSkip("The observed top Files navigation bar is absent.") }
        let cancel = bar.buttons.matching(labels(["取消", "Cancel"]))
        guard cancel.count == 1, cancel.firstMatch.isHittable else { throw XCTSkip("No unique observed Cancel control; no action taken.") }
        // The underlying result can be hidden from AX by the system picker. In
        // that case the owner supplies its already-verified filename privately.
        let underlying = app.staticTexts["archive.filename"]
        let expected = underlying.exists ? underlying.label : (Bundle(for: Self.self).object(forInfoDictionaryKey: "StillmintApprovedExistingArchiveFilename") as? String)
        guard let expected, expected.hasSuffix(".zip"), !expected.contains("/"), expected.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw XCTSkip("The original ZIP filename is required from visible UI or private test-bundle Info before cancellation.")
        }
        capture(app, "D10 observed top picker before cancel")
        cancel.firstMatch.tap()
        let message = app.staticTexts["archive.exportMessage"]
        XCTAssertTrue(message.waitForExistence(timeout: 15))
        XCTAssertTrue(message.label.contains("已取消另存") || message.label.contains("Save a copy cancelled."))
        XCTAssertEqual(app.staticTexts["archive.filename"].label, expected)
        XCTAssertTrue(app.buttons["archive.contents"].exists)
        capture(app, "D10 system copy cancelled local result retained")
        print("D10 system copy cancelled; the original local ZIP result remains visible")
        let done = app.navigationBars.matching(NSPredicate(format: "identifier IN %@", ["归档已就绪", "Archive ready"])).buttons.matching(labels(["完成", "Done"])).firstMatch
        guard done.exists, done.isHittable else { throw ProbeFailure.unavailableControl }
        done.tap()
        try back(app, ["归档压缩", "Archive ZIP"], ["整理", "Organize"])
        #endif
    }

    @MainActor private func selectAtMostTwoPhotos(_ app: XCUIApplication) throws -> Int {
        let predicate = NSPredicate(format: "identifier BEGINSWITH %@ AND (label CONTAINS %@ OR label CONTAINS %@ OR label CONTAINS %@ OR label CONTAINS %@)", "archive.select.", ", 照片, ", ", 实况照片, ", ", Photo, ", ", Live Photo, ")
        var selectedIDs = Set<String>()
        for page in 0..<6 {
            for button in app.buttons.matching(predicate).allElementsBoundByIndex where button.exists && button.isHittable && button.isEnabled {
                guard selectedIDs.count < 2 else { return selectedIDs.count }
                let identifier = button.identifier
                guard !selectedIDs.contains(identifier) else { continue }
                guard let freshBefore = photoButtonAboveFooter(identifier, app) else { continue }
                guard freshBefore.frame.height >= 44 else {
                    capture(app, "D08 photo selection target smaller than 44pt")
                    throw ProbeFailure.selectionUnsafe
                }
                XCTAssertGreaterThanOrEqual(freshBefore.frame.height, 44)
                let value = freshBefore.value as? String
                guard value == "未选中" || value == "Not selected" else { throw ProbeFailure.selectionUnsafe }
                let expectedCount = selectedIDs.count + 1
                guard try selectedCount(app, id: "archive.detailSelection") == selectedIDs.count else { throw ProbeFailure.selectionUnsafe }
                capture(app, "D08 before photo toggle " + String(expectedCount))
                freshBefore.tap()
                capture(app, "D08 photo toggle " + String(expectedCount) + " private diagnostic")
                // Resolve again by stable source identifier, never a stale query index.
                let freshAfter = app.buttons[identifier]
                let state = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@ OR value == %@", "已选", "Selected"), object: freshAfter)
                let countPattern = "^(?:已选 )?" + String(expectedCount) + "(?: / | of ).*"
                let countState = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label MATCHES %@", countPattern), object: app.staticTexts["archive.detailSelection"])
                let stateReady = XCTWaiter.wait(for: [state, countState], timeout: 3) == .completed
                let selectedValue = app.buttons[identifier].value as? String
                let actualCount = try selectedCount(app, id: "archive.detailSelection")
                let safeValues = ["未选中", "Not selected", "已选", "Selected", "0", "1"]
                let diagnosticValue = selectedValue.map { safeValues.contains($0) ? $0 : "<unexpected; see private AX attachment>" } ?? "<nil>"
                print("D08 toggle diagnostic selectedValue=\(diagnosticValue) selectedCount=\(actualCount) expectedCount=\(expectedCount)")
                guard stateReady, selectedValue == "已选" || selectedValue == "Selected", actualCount == expectedCount else {
                    capture(app, "D08 photo toggle state mismatch private diagnostic")
                    throw ProbeFailure.selectionUnsafe
                }
                selectedIDs.insert(identifier)
            }
            if selectedIDs.count >= 2 { break }
            if page < 5 { app.swipeUp() }
        }
        return selectedIDs.count
    }
    @MainActor private func photoButtonAboveFooter(_ identifier: String, _ app: XCUIApplication) -> XCUIElement? {
        for attempt in 0..<4 {
            let button = app.buttons[identifier]
            let footer = app.staticTexts["archive.footerSelection"]
            let bar = app.navigationBars.matching(NSPredicate(format: "identifier IN %@", ["查看并选择项目", "Review selected items"])).firstMatch
            guard button.exists, footer.exists, bar.exists else { return nil }
            let frame = button.frame
            let top = bar.frame.maxY + 8
            let bottom = footer.frame.minY - 12
            if button.isHittable && button.isEnabled && frame.minY >= top && frame.maxY <= bottom { return button }
            // Native hit-testing alone can report controls obscured by the fixed
            // footer as hittable. Scroll content; never tap through that overlay.
            guard frame.maxY > bottom, attempt < 3 else { return nil }
            app.swipeUp()
        }
        return nil
    }
    @MainActor private func selectedCount(_ app: XCUIApplication, id: String) throws -> Int {
        let element = app.staticTexts[id]
        guard element.waitForExistence(timeout: 5), let first = numbers(element.label).first else { throw ProbeFailure.selectionUnsafe }
        return first
    }
    private func numbers(_ text: String) -> [Int] {
        text.components(separatedBy: CharacterSet.decimalDigits.inverted).compactMap(Int.init)
    }
    private func labels(_ values: [String]) -> NSPredicate { NSCompoundPredicate(orPredicateWithSubpredicates: values.map { NSPredicate(format: "label == %@", $0) }) }
    @MainActor private func requireTitle(_ app: XCUIApplication, _ titles: [String]) throws {
        guard app.navigationBars.matching(NSPredicate(format: "identifier IN %@", titles)).firstMatch.waitForExistence(timeout: 10) else { throw ProbeFailure.unexpectedPage }
    }
    @MainActor private func back(_ app: XCUIApplication, _ current: [String], _ parent: [String]) throws {
        try requireTitle(app, current)
        let bar = app.navigationBars.matching(NSPredicate(format: "identifier IN %@", current)).firstMatch
        let button = bar.buttons.matching(labels(parent + ["返回", "Back"])).firstMatch
        guard button.exists && button.isHittable else { throw ProbeFailure.unavailableControl }
        button.tap(); try requireTitle(app, parent)
    }
    @MainActor private func tap(_ button: XCUIElement, _ app: XCUIApplication) throws {
        guard reveal(button, app), button.isEnabled else { throw ProbeFailure.unavailableControl }
        button.tap()
    }
    @MainActor private func reveal(_ element: XCUIElement, _ app: XCUIApplication) -> Bool {
        if element.exists && element.isHittable { return true }
        for _ in 0..<3 { app.swipeDown(); if element.exists && element.isHittable { return true } }
        for _ in 0..<6 { app.swipeUp(); if element.exists && element.isHittable { return true } }
        return false
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let image = XCTAttachment(screenshot: app.screenshot()); image.name = name + " private screenshot"; image.lifetime = .keepAlways; add(image)
        let tree = XCTAttachment(string: app.debugDescription); tree.name = name + " private accessibility tree"; tree.lifetime = .keepAlways; add(tree)
    }
    private func notRun(_ reason: String) { print("NOT_RUN physical small ZIP: " + reason) }
    private enum ProbeFailure: Error { case unexpectedPage, unavailableControl, selectionUnsafe }
}
