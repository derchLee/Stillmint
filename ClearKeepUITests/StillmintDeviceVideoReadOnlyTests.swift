import XCTest

/// Separate explicitly selected real-device checks. The owner injects an existing
/// approved source ID into this test bundle's Info.plist, never into the app.
final class StillmintDeviceVideoReadOnlyTests: XCTestCase {
    @MainActor func testD11PhysicalApprovedExistingVideoFreePreviewOnly() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires the explicitly authorized physical device.")
        #else
        continueAfterFailure = false
        let sourceID = try approvedSourceID()
        let app = try openApprovedVideo(sourceID)
        let allowance = app.staticTexts["compression.remainingAllowance"]
        let allowanceBefore = allowance.exists ? allowance.label : nil
        capture(app, "D11 approved source before free preview")
        let preview = app.buttons["compression.preview"]
        guard reveal(preview, app), preview.isEnabled else {
            notRun("free preview is unavailable; no full save or other action attempted")
            try returnHome(app); return
        }
        // The production page defaults to Balanced. Do not change the picker.
        preview.tap()
        let sample = app.staticTexts.matching(labels(["样片大小不能用于衡量整段视频可节省的空间。", "Sample size does not measure whole-video savings."])).firstMatch
        let error = app.descendants(matching: .any)["compression.message"].firstMatch
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            if sample.exists || error.exists && app.buttons["compression.preview"].exists { break }
            Thread.sleep(forTimeInterval: 0.25)
        }
        if sample.exists {
            guard reveal(sample, app) else {
                capture(app, "D11 sample exists but could not be brought safely into view")
                throw ProbeFailure.unavailableControl
            }
            print("D11_SAMPLE_READY")
            capture(app, "D11 actual visible free sample ready")
            // Owner copies only this app-owned temporary sample during this
            // bounded evidence window. This runner never reads media bytes.
            Thread.sleep(forTimeInterval: 30)
            print("D11 sample evidence window ended; leaving page for production cleanup")
        } else {
            let cancel = app.buttons.matching(labels(["取消当前导出", "Cancel current export"])).firstMatch
            if cancel.exists && cancel.isHittable { cancel.tap() }
            capture(app, "D11 free preview unavailable or timed out")
            notRun("successful free sample unavailable; private error or timeout captured")
        }
        if let allowanceBefore { XCTAssertEqual(allowance.label, allowanceBefore, "Free preview must not consume an allowance.") }
        // Production onDisappear pauses playback, discards its own sample, and
        // cancels the preview action. No source media is removed or replaced.
        try returnHome(app)
        #endif
    }

    @MainActor func testD06PhysicalApprovedCurrentKeeperOriginalCheckReadOnly() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires the explicitly authorized physical device.")
        #else
        continueAfterFailure = false
        let sourceID = try approvedSourceID()
        guard Bundle(for: Self.self).object(forInfoDictionaryKey: "StillmintApprovedExistingVideoSourceIsCurrentKeeper") as? Bool == true else {
            throw XCTSkip("Owner must freshly verify current keeper, receipt binding, empty decisions, and zero keeper overrides before authorizing this method.")
        }
        let app = try openApprovedVideo(sourceID)
        let allowance = app.staticTexts["compression.remainingAllowance"]
        let allowanceBefore = allowance.exists ? allowance.label : nil
        let review = app.buttons.matching(identifier: "compression.reviewOriginal").firstMatch
        guard reveal(review, app), review.isEnabled else {
            notRun("existing verified receipt review entry is unavailable; no new save attempted")
            try returnHome(app); return
        }
        capture(app, "D06 approved current keeper before original check")
        review.tap()
        let message = app.staticTexts["compression.originalCleanupMessage"]
        guard message.waitForExistence(timeout: 45) else {
            capture(app, "D06 original check did not produce expected read-only feedback")
            throw ProbeFailure.unexpectedPage
        }
        XCTAssertTrue(message.label.contains("这条原视频目前被设为保留，不会加入待删除。") || message.label.contains("This original video is currently kept and will not be added to pending deletion."))
        capture(app, "D06 original kept feedback")
        let group = app.buttons["compression.originalCleanupGroup"]
        guard reveal(group, app), group.isEnabled else { throw ProbeFailure.unavailableControl }
        group.tap(); try requireTitle(app, ["查看相似视频组", "View similar videos"])
        XCTAssertTrue(app.staticTexts["compression.originalGroupReadOnly"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts.matching(labels(["当前保留项", "Current keeper"])).firstMatch.exists)
        XCTAssertFalse(app.buttons["summary.deleteConfirm"].exists)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ OR identifier BEGINSWITH %@", "review.select.", "review.chooseKeeper.")).firstMatch.exists)
        capture(app, "D06 current keeper read-only similar group top")
        for _ in 0..<3 { app.swipeUp() }
        capture(app, "D06 current keeper read-only similar group bottom")
        XCTAssertFalse(app.buttons["summary.deleteConfirm"].exists)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ OR identifier BEGINSWITH %@", "review.select.", "review.chooseKeeper.")).firstMatch.exists)
        try back(app, ["查看相似视频组", "View similar videos"], ["压缩视频", "Compress video"])
        if let allowanceBefore { XCTAssertEqual(allowance.label, allowanceBefore) }
        try returnHome(app)
        #endif
    }

    private func approvedSourceID() throws -> String {
        guard let value = Bundle(for: Self.self).object(forInfoDictionaryKey: "StillmintApprovedExistingVideoSourceID") as? String,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.count <= 256, value.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw XCTSkip("A private owner-approved existing source ID is required in the test bundle Info.plist.")
        }
        return value
    }
    @MainActor private func openApprovedVideo(_ sourceID: String) throws -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "com.upupdays.stillmint")
        app.activate()
        guard app.wait(for: .runningForeground, timeout: 15) else { throw ProbeFailure.unexpectedPage }
        let home = app.tabBars.buttons.matching(labels(["整理", "Organize"])).firstMatch
        guard home.waitForExistence(timeout: 8), home.isHittable else { throw ProbeFailure.unavailableControl }
        home.tap(); try requireTitle(app, ["整理", "Organize"])
        let catalog = app.buttons["storageMap.compression"]
        guard reveal(catalog, app), catalog.isEnabled else { throw ProbeFailure.unavailableControl }
        catalog.tap(); try requireTitle(app, ["视频压缩", "Video compression"])
        let source = app.buttons["videos.open." + sourceID]
        guard reveal(source, app), source.isEnabled else {
            capture(app, "D11D06 approved existing source row unavailable")
            throw ProbeFailure.unavailableControl
        }
        source.tap(); try requireTitle(app, ["压缩视频", "Compress video"])
        return app
    }
    @MainActor private func returnHome(_ app: XCUIApplication) throws {
        try back(app, ["压缩视频", "Compress video"], ["视频压缩", "Video compression"])
        try back(app, ["视频压缩", "Video compression"], ["整理", "Organize"])
        capture(app, "D11D06 Organize restored")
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
    @MainActor private func reveal(_ element: XCUIElement, _ app: XCUIApplication) -> Bool {
        for attempt in 0..<10 {
            let bar = app.navigationBars.firstMatch
            let tabs = app.tabBars.firstMatch
            if element.exists && element.isHittable && element.frame.minY >= bar.frame.maxY + 4 && element.frame.maxY <= tabs.frame.minY - 8 { return true }
            if attempt < 3 { app.swipeDown() } else { app.swipeUp() }
        }
        return false
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let image = XCTAttachment(screenshot: app.screenshot()); image.name = name + " private screenshot"; image.lifetime = .keepAlways; add(image)
        let tree = XCTAttachment(string: app.debugDescription); tree.name = name + " private accessibility tree"; tree.lifetime = .keepAlways; add(tree)
    }
    private func notRun(_ reason: String) { print("NOT_RUN physical read-only video: " + reason) }
    private enum ProbeFailure: Error { case unexpectedPage, unavailableControl }
}
