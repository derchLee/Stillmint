import XCTest

/// Explicitly selected, separately gated single-save and new-output archive
/// methods. Private selectors/proofs live only in the signed test bundle Info.
final class StillmintDeviceSingleSaveTests: XCTestCase {
    @MainActor func testD12SingleApprovedFullSaveAfterFreshHDRPreviewProof() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires the explicitly authorized physical device.")
        #else
        continueAfterFailure = false
        let bundle = Bundle(for: Self.self)
        let sourceID = try privateID("StillmintApprovedExistingVideoSourceID")
        guard bundle.object(forInfoDictionaryKey: "StillmintApprovedLatestPreviewHDRVerified") as? Bool == true,
              (bundle.object(forInfoDictionaryKey: "StillmintApprovedExpectedFreeBefore") as? NSNumber)?.intValue == 7 else {
            throw XCTSkip("Owner must bind the fresh verified Main10/HLG sample to this source and approve exactly one save with free count 7.")
        }
        let app = try home()
        try tap(app.buttons["storageMap.compression"], app)
        try title(app, ["视频压缩", "Video compression"])
        try tap(app.buttons["videos.open." + sourceID], app)
        try title(app, ["压缩视频", "Compress video"])
        let allowance = app.staticTexts["compression.remainingAllowance"]
        guard firstNumber(allowance.label) == 7 else { throw ProbeFailure.unsafeState }
        let savedCards = app.staticTexts.matching(labels(["已保存并核验 · 两份都保留", "Saved and verified · Keep both"]))
        let cardsBefore = savedCards.count
        let message = app.descendants(matching: .any)["compression.message"].firstMatch
        let priorMessage = message.exists ? message.label : nil
        let failedBefore = app.staticTexts.matching(identifier: "compression.failedSizes").count
        let save = app.buttons.matching(identifier: "compression.save")
        guard save.count == 1 else { throw ProbeFailure.unsafeState }
        try ensureVisible(save.firstMatch, app)
        guard save.firstMatch.isEnabled, firstNumber(allowance.label) == 7 else { throw ProbeFailure.unsafeState }
        capture(app, "D12 immediately before the single approved full save")
        // Sole full-save invocation. No loop, retry, second save, review-original,
        // purchase, restore, or deletion control exists in this method.
        save.firstMatch.tap()
        print("D12_SINGLE_SAVE_TAPPED_ONCE expectedFreeBefore=7 expectedFreeAfter=6")
        let deadline = Date().addingTimeInterval(180)
        var completed = false
        while Date() < deadline {
            let free = firstNumber(allowance.label)
            let newCards = savedCards.count
            if free == 6 && newCards == cardsBefore + 1 { completed = true; break }
            if let free, free < 6 { capture(app, "D12 unexpected additional quota change"); throw ProbeFailure.unsafeState }
            let failedNow = app.staticTexts.matching(identifier: "compression.failedSizes").count
            if failedNow > failedBefore || message.exists && message.label != priorMessage && app.buttons["compression.save"].exists {
                capture(app, "D12 single save failure; no retry")
                print("D12_SINGLE_SAVE_FAILED no second attempt was made")
                throw ProbeFailure.saveFailed
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        capture(app, "D12 single-save final actual UI")
        guard completed else { throw ProbeFailure.saveFailed }
        XCTAssertEqual(firstNumber(allowance.label), 6)
        XCTAssertEqual(savedCards.count, cardsBefore + 1)
        print("D12_SINGLE_SAVE_UI_VERIFIED freeBefore=7 freeAfter=6 additionalVerifiedCards=1; owner must bind the new output identity independently")
        try back(app, ["压缩视频", "Compress video"], ["视频压缩", "Video compression"])
        try back(app, ["视频压缩", "Video compression"], ["整理", "Organize"])
        #endif
    }

    /// Draft second stage. Execute only after the owner separately approves this
    /// route and injects the actually saved new output identity, never a source.
    @MainActor func testD12ArchiveOnlyTheSeparatelyApprovedNewSavedOutput() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires the explicitly authorized physical device.")
        #else
        continueAfterFailure = false
        guard Bundle(for: Self.self).object(forInfoDictionaryKey: "StillmintApprovedNewSavedOutputArchive") as? Bool == true else {
            throw XCTSkip("This separate exact-new-output archive route requires explicit owner approval.")
        }
        let outputID = try privateID("StillmintApprovedNewSavedOutputID")
        let app = try home()
        try tap(app.buttons["storageMap.dateArchive"], app)
        try title(app, ["按日期归档", "Archive by date"])
        try tap(app.buttons["archive.query"], app)
        guard app.staticTexts["archive.selection"].waitForExistence(timeout: 30) else { throw XCTSkip("The current date query is unavailable. No ZIP was generated.") }
        try tap(app.buttons["archive.details"], app)
        try title(app, ["查看并选择项目", "Review selected items"])
        try tap(app.buttons.matching(labels(["全不选", "Unselect all"])).firstMatch, app)
        guard firstNumber(app.staticTexts["archive.detailSelection"].label) == 0 else { throw ProbeFailure.unsafeState }
        let output = app.buttons["archive.select." + outputID]
        do { try ensureVisible(output, app) }
        catch {
            capture(app, "D12 exact newly saved output not in current range")
            throw XCTSkip("The exact approved new output is not safely available in this range; no different video or guessed date was chosen.")
        }
        guard output.label.contains(", 视频, ") || output.label.contains(", Video, "), output.frame.height >= 44,
              ["未选中", "Not selected"].contains(output.value as? String ?? "") else { throw ProbeFailure.unsafeState }
        output.tap()
        let selection = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@ OR value == %@", "已选", "Selected"), object: app.buttons["archive.select." + outputID])
        guard XCTWaiter.wait(for: [selection], timeout: 3) == .completed,
              firstNumber(app.staticTexts["archive.detailSelection"].label) == 1 else { throw ProbeFailure.unsafeState }
        capture(app, "D12 only the exact newly saved video selected")
        try back(app, ["查看并选择项目", "Review selected items"], ["按日期归档", "Archive by date"])
        guard firstNumber(app.staticTexts["archive.selection"].label) == 1,
              firstNumber(app.staticTexts["archive.footerSelection"].label) == 1 else { throw ProbeFailure.unsafeState }
        try tap(app.buttons["archive.generate"], app)
        guard app.staticTexts["archive.completed"].waitForExistence(timeout: 120) else {
            let cancel = app.buttons["archive.cancel"]
            if cancel.exists && cancel.isHittable { cancel.tap() }
            capture(app, "D12 exact-new-output archive not completed")
            throw ProbeFailure.saveFailed
        }
        try title(app, ["归档已就绪", "Archive ready"])
        guard firstNumber(app.staticTexts["archive.resultCounts"].label) == 1 else { throw ProbeFailure.unsafeState }
        XCTAssertTrue(app.staticTexts["archive.filename"].label.hasSuffix(".zip"))
        capture(app, "D12 exact-new-output ZIP result")
        try tap(app.buttons["archive.contents"], app)
        try title(app, ["ZIP 包内目录", "ZIP contents"])
        capture(app, "D12 exact-new-output ZIP resource list")
        try back(app, ["ZIP 包内目录", "ZIP contents"], ["归档已就绪", "Archive ready"])
        let done = app.navigationBars.buttons.matching(labels(["完成", "Done"])).firstMatch
        guard done.exists && done.isHittable else { throw ProbeFailure.unavailableControl }
        done.tap(); try title(app, ["按日期归档", "Archive by date"])
        try back(app, ["按日期归档", "Archive by date"], ["整理", "Organize"])
        print("D12 exact newly saved output archived as one selected item; no external export or additional Photos save")
        #endif
    }
    private func privateID(_ key: String) throws -> String {
        guard let value = Bundle(for: Self.self).object(forInfoDictionaryKey: key) as? String,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, value.count <= 256,
              value.rangeOfCharacter(from: .controlCharacters) == nil else { throw XCTSkip("A private owner-approved exact asset identity is required in the signed test bundle.") }
        return value
    }
    private func firstNumber(_ text: String) -> Int? { text.components(separatedBy: CharacterSet.decimalDigits.inverted).compactMap(Int.init).first }
    @MainActor private func home() throws -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "com.upupdays.stillmint"); app.activate()
        guard app.wait(for: .runningForeground, timeout: 15) else { throw ProbeFailure.unexpectedPage }
        let tab = app.tabBars.buttons.matching(labels(["整理", "Organize"])).firstMatch
        guard tab.waitForExistence(timeout: 8), tab.isHittable else { throw ProbeFailure.unavailableControl }
        tab.tap(); try title(app, ["整理", "Organize"]); return app
    }
    private func labels(_ values: [String]) -> NSPredicate { NSCompoundPredicate(orPredicateWithSubpredicates: values.map { NSPredicate(format: "label == %@", $0) }) }
    @MainActor private func title(_ app: XCUIApplication, _ names: [String]) throws {
        guard app.navigationBars.matching(NSPredicate(format: "identifier IN %@", names)).firstMatch.waitForExistence(timeout: 10) else { throw ProbeFailure.unexpectedPage }
    }
    @MainActor private func back(_ app: XCUIApplication, _ current: [String], _ parent: [String]) throws {
        try title(app, current)
        let button = app.navigationBars.matching(NSPredicate(format: "identifier IN %@", current)).firstMatch.buttons.matching(labels(parent + ["返回", "Back"])).firstMatch
        guard button.exists && button.isHittable else { throw ProbeFailure.unavailableControl }
        button.tap(); try title(app, parent)
    }
    @MainActor private func tap(_ element: XCUIElement, _ app: XCUIApplication) throws { try ensureVisible(element, app); guard element.isEnabled else { throw ProbeFailure.unavailableControl }; element.tap() }
    @MainActor private func ensureVisible(_ element: XCUIElement, _ app: XCUIApplication) throws {
        for _ in 0..<14 {
            let top = app.navigationBars.firstMatch.frame.maxY + 8
            let footer = app.staticTexts["archive.footerSelection"]
            let tabs = app.tabBars.firstMatch
            let targetID = element.exists ? element.identifier : ""
            let bottom = footer.exists && targetID != "archive.generate" ? footer.frame.minY - 12 : (tabs.exists ? tabs.frame.minY - 8 : app.frame.maxY - 30)
            if element.exists {
                let frame = element.frame
                if element.isHittable && frame.minY >= top && frame.maxY <= bottom { return }
                if frame.minY < top { app.swipeDown() }
                else if frame.maxY > bottom { app.swipeUp() }
                else { throw ProbeFailure.unavailableControl }
            } else { app.swipeUp() }
        }
        throw ProbeFailure.unavailableControl
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name + " private screenshot"; shot.lifetime = .keepAlways; add(shot)
        let tree = XCTAttachment(string: app.debugDescription); tree.name = name + " private accessibility tree"; tree.lifetime = .keepAlways; add(tree)
    }
    private enum ProbeFailure: Error { case unsafeState, unexpectedPage, unavailableControl, saveFailed }
}
