import XCTest

/// Individually approved UI round trips. No Photos confirmation, keeper change,
/// rule change, transaction, raw-store rollback, or generic recovery action.
final class StillmintDeviceReversibleReviewTests: XCTestCase {
    @MainActor func testD13PhysicalActualComparePageReadOnly() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires the explicitly authorized physical device.")
        #else
        try approval("StillmintApprovedCompareReadOnly")
        let (app, category) = try photoGroup()
        defer { capture(app, "D13 compare final state") }
        let pendingBefore = try XCTUnwrap(count(app))
        let compare = app.buttons.matching(labels(["比较照片", "Compare photos"]))
        guard compare.count == 1 else { throw XCTSkip("No unique source-defined photo comparison entry in this group.") }
        try tap(compare.firstMatch, app)
        try title(app, ["比较", "Compare"])
        XCTAssertTrue(app.staticTexts.matching(labels(["照片 A", "Photo A"])).firstMatch.exists)
        XCTAssertTrue(app.staticTexts.matching(labels(["照片 B", "Photo B"])).firstMatch.exists)
        capture(app, "D13 actual Compare page top")
        for _ in 0..<2 { app.swipeUp() }
        capture(app, "D13 actual Compare page bottom")
        // Never tap Prefer as keeper, Keep, Skip, or deletion controls.
        try back(app, ["比较", "Compare"], ["检查候选内容", "Review candidates"])
        XCTAssertEqual(count(app), pendingBefore)
        try returnHome(app, category)
        #endif
    }

    @MainActor func testD14D15PhysicalOneCandidateSummaryThenWithdrawSelection() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires the explicitly authorized physical device.")
        #else
        try approval("StillmintApprovedSingleSummaryRoundTrip")
        let (app, category) = try photoGroup()
        defer { capture(app, "D14D15 summary round-trip final state") }
        guard count(app) == 0 else { throw ProbeFailure.unsafeState }
        let candidate = try candidate(app, excluded: [])
        capture(app, "D14 exact nonkeeper candidate before selection")
        privateIdentity(candidate, name: "D14 private chosen candidate")
        try tap(app.buttons["review.select." + candidate], app)
        try waitCount(app, expected: 1)
        XCTAssertTrue(app.descendants(matching: .any)["review.pending." + candidate].firstMatch.exists)
        capture(app, "D14 one pending candidate")
        try tap(app.buttons["review.reviewSelection"], app)
        try title(app, ["检查所选项目", "Review Selection"])
        XCTAssertTrue(app.staticTexts["summary.title"].exists)
        XCTAssertEqual(firstNumber(app.staticTexts["summary.estimatedSize"].label), 1)
        XCTAssertTrue(["包括所有分类中标记的待删项目。", "All pending choices across categories."].contains(app.staticTexts["summary.scope"].label))
        capture(app, "D15 app-only single-item summary; Photos confirmation never requested")
        // summary.deleteConfirm is deliberately never queried as an action.
        try tap(app.buttons["summary.changeSelection"], app)
        try title(app, ["检查候选内容", "Review candidates"])
        guard count(app) == 1, app.descendants(matching: .any)["review.pending." + candidate].firstMatch.exists else { throw ProbeFailure.unsafeState }
        try tap(app.buttons["review.select." + candidate], app)
        try waitCount(app, expected: 0)
        XCTAssertFalse(app.descendants(matching: .any)["review.pending." + candidate].firstMatch.exists)
        capture(app, "D14D15 exact selection withdrawn to zero")
        try returnHome(app, category)
        #endif
    }

    @MainActor func testD16PhysicalProtectOnlyNewCandidateThenRemoveOnlyThatProtection() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires the explicitly authorized physical device.")
        #else
        try approval("StillmintApprovedProtectionRoundTrip")
        guard let baselineArray = Bundle(for: Self.self).object(forInfoDictionaryKey: "StillmintApprovedOriginalProtectedAssetIDs") as? [String], baselineArray.count == 2,
              Set(baselineArray).count == 2, baselineArray.allSatisfy({ !$0.isEmpty && $0.count <= 256 && $0.rangeOfCharacter(from: .controlCharacters) == nil }) else {
            throw XCTSkip("Owner must privately bind the exact two existing protected identities.")
        }
        let baseline = Set(baselineArray)
        let app = try home()
        defer { capture(app, "D16 protection round-trip final state; no blind compensation") }
        try tab(app, ["设置", "Settings"])
        try title(app, ["设置", "Settings"])
        guard protectionInventory(app) == baseline else { throw ProbeFailure.unsafeState }
        try tab(app, ["整理", "Organize"])
        let category = try openPhotoGroup(app)
        guard count(app) == 0 else { throw ProbeFailure.unsafeState }
        let chosen = try candidate(app, excluded: baseline)
        guard !baseline.contains(chosen) else { throw ProbeFailure.unsafeState }
        privateIdentity(chosen, name: "D16 private newly protected candidate")
        capture(app, "D16 candidate before adding exactly one new protection")
        try tap(app.buttons["review.skipProtect." + chosen], app)
        capture(app, "D16 source protection safety update")
        try acknowledgeExactProtectionNotice(app)
        try tab(app, ["设置", "Settings"])
        try title(app, ["设置", "Settings"])
        guard protectionInventory(app) == baseline.union([chosen]) else { throw ProbeFailure.unsafeState }
        capture(app, "D16 original two plus only the newly protected item")
        // Only this test's own newly added identity is eligible for removal.
        guard !baseline.contains(chosen) else { throw ProbeFailure.unsafeState }
        try tap(app.buttons["settings.removeProtection." + chosen], app)
        try acknowledgeExactProtectionNotice(app)
        guard protectionInventory(app) == baseline else { throw ProbeFailure.unsafeState }
        capture(app, "D16 original protection set restored exactly")
        try tab(app, ["整理", "Organize"])
        try title(app, ["检查候选内容", "Review candidates"])
        try waitCount(app, expected: 0)
        try returnHome(app, category)
        #endif
    }

    @MainActor private func approval(_ key: String) throws {
        continueAfterFailure = false
        let bundle = Bundle(for: Self.self)
        guard bundle.object(forInfoDictionaryKey: key) as? Bool == true,
              (bundle.object(forInfoDictionaryKey: "StillmintApprovedFreshAllWorkspaceChoicesZero") as? Bool == true || key == "StillmintApprovedCompareReadOnly" && bundle.object(forInfoDictionaryKey: "StillmintApprovedExistingWorkspaceChoicesPreserved") as? Bool == true) else {
            throw XCTSkip("Owner must freshly verify zero pending/keeper overrides and explicitly approve this individual round trip.")
        }
    }
    @MainActor private func home() throws -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "com.upupdays.stillmint"); app.activate()
        guard app.wait(for: .runningForeground, timeout: 15) else { throw ProbeFailure.unexpectedPage }
        capture(app, "Stage6 entry state before exact lifecycle notice")
        try acknowledgeExactProtectionNotice(app)
        try tab(app, ["整理", "Organize"]); try title(app, ["整理", "Organize"]); return app
    }
    @MainActor private func photoGroup() throws -> (XCUIApplication, [String]) {
        let app = try home(); return (app, try openPhotoGroup(app))
    }
    @MainActor private func openPhotoGroup(_ app: XCUIApplication) throws -> [String] {
        try tap(app.buttons["storageMap.photos"], app)
        try title(app, ["整理照片", "Organize photos"])
        let resume = app.buttons["catalog.resumeReview"]
        if resume.exists {
            // The common fresh gate is semantic pending-zero/keeper stability;
            // existing normal undecided entries are not discarded or reset.
            try tap(resume, app)
            try acknowledgeExactProtectionNotice(app)
            let restoredTitles = ["相似照片", "Similar photos", "完全重复的照片", "Exact duplicate photos", "截屏", "Screenshots", "完全重复的视频", "Exact duplicate videos", "相似视频", "Similar videos", "录屏", "Screen recordings", "大视频", "Large videos", "建议从这里开始", "Recommended first batch"]
            let restored = app.navigationBars.matching(NSPredicate(format: "identifier IN %@", restoredTitles)).firstMatch
            guard restored.waitForExistence(timeout: 10), count(app) == (Bundle(for: Self.self).object(forInfoDictionaryKey: "StillmintApprovedExistingPendingCount") as? Int ?? 0) else {
                capture(app, "Stage6 approved resume unexpected page or pending count")
                throw ProbeFailure.unsafeState
            }
            capture(app, "Stage6 existing workspace resumed without reset")
            try back(app, [restored.identifier], ["整理照片", "Organize photos"])
            guard !app.buttons["catalog.resumeReview"].exists else { throw ProbeFailure.unexpectedPage }
        }
        let groupID = try privateSelector("StillmintApprovedReviewPhotoGroupID")
        let category = try privateSelector("StillmintApprovedReviewPhotoCategory")
        let names: [String]
        switch category {
        case "Similar photos": names = ["相似照片", "Similar photos"]
        case "Exact duplicates": names = ["完全重复的照片", "Exact duplicate photos"]
        default: throw XCTSkip("Only a privately approved actual photo-group category is allowed.")
        }
        try tap(app.buttons["storageMap.category." + category], app)
        try title(app, names)
        let list = app.buttons["review.layout.list"]
        if list.exists { try tap(list, app) }
        let group = app.buttons["review.group." + groupID]
        guard reveal(group, app), group.isEnabled else { throw XCTSkip("The exact approved existing photo group is unavailable; no different group was chosen.") }
        group.tap(); try title(app, ["检查候选内容", "Review candidates"])
        let retained = app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH %@", "review.retained."))
        guard retained.count == 1 else {
            capture(app, "Stage6 retained keeper text is not unique")
            throw XCTSkip("A unique actual retained keeper text is required before choosing a different candidate.")
        }
        return names
    }
    private func privateSelector(_ key: String) throws -> String {
        guard let value = Bundle(for: Self.self).object(forInfoDictionaryKey: key) as? String,
              !value.isEmpty, value.count <= 512, value.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw XCTSkip("The exact existing private group/category/nonkeeper selector must be owner-approved in test-bundle Info.")
        }
        return value
    }
    @MainActor private func candidate(_ app: XCUIApplication, excluded: Set<String>) throws -> String {
        guard count(app) == 0 else { throw ProbeFailure.unsafeState }
        let id = try privateSelector("StillmintApprovedExistingNonkeeperCandidateID")
        let retained = app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH %@", "review.retained."))
        guard retained.count == 1 else {
            capture(app, "Stage6 candidate keeper text is not unique")
            throw ProbeFailure.unsafeState
        }
        let keeperID = String(retained.firstMatch.identifier.dropFirst("review.retained.".count))
        guard id != keeperID, !excluded.contains(id), !app.descendants(matching: .any)["review.pending." + id].firstMatch.exists else { throw ProbeFailure.unsafeState }
        let button = app.buttons["review.select." + id]
        guard reveal(button, app), button.isEnabled else { throw XCTSkip("The exact approved nonkeeper candidate is unavailable or protected. No alternative candidate was chosen.") }
        return id
    }
    @MainActor private func protectionInventory(_ app: XCUIApplication) -> Set<String> {
        var result = Set<String>()
        // Settings has no refresh action. Inventory only source-defined remove
        // controls while scrolling; this helper never taps any of them.
        for _ in 0..<5 { app.swipeDown() }
        for page in 0..<7 {
            for button in app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "settings.removeProtection.")).allElementsBoundByIndex {
                result.insert(String(button.identifier.dropFirst("settings.removeProtection.".count)))
            }
            if page < 6 { app.swipeUp() }
        }
        return result
    }
    @MainActor private func acknowledgeExactProtectionNotice(_ app: XCUIApplication) throws {
        let alert = app.alerts.matching(labels(["检查内容已更新", "Review updated"])).firstMatch
        guard alert.exists else { return }
        let text = alert.staticTexts.matching(labels(["保护状态已改变。请重新检查，先前的删除选择未被保留。", "Protection changed. Start a fresh review; no deletion choices were carried over.", "图库已改变，保存的检查已更新，仅保留仍可用的项目。", "Your photo library changed. The saved review was updated to include only items that are still available."])).firstMatch
        guard text.exists else { throw ProbeFailure.unexpectedPage }
        let ok = alert.buttons.matching(labels(["好", "OK"]))
        guard ok.count == 1, ok.firstMatch.isHittable else { throw ProbeFailure.unavailableControl }
        ok.firstMatch.tap()
    }
    @MainActor private func count(_ app: XCUIApplication) -> Int? {
        let field = app.staticTexts.matching(identifier: "review.selectionCount").firstMatch
        return field.exists ? firstNumber(field.label) : nil
    }
    private func firstNumber(_ text: String) -> Int? { text.components(separatedBy: CharacterSet.decimalDigits.inverted).compactMap(Int.init).first }
    @MainActor private func waitCount(_ app: XCUIApplication, expected: Int) throws {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline { if count(app) == expected { return }; Thread.sleep(forTimeInterval: 0.1) }
        throw ProbeFailure.unsafeState
    }
    @MainActor private func returnHome(_ app: XCUIApplication, _ category: [String]) throws {
        try back(app, ["检查候选内容", "Review candidates"], category)
        try back(app, category, ["整理照片", "Organize photos"])
        try back(app, ["整理照片", "Organize photos"], ["整理", "Organize"])
    }
    @MainActor private func tab(_ app: XCUIApplication, _ names: [String]) throws {
        let button = app.tabBars.buttons.matching(labels(names)).firstMatch
        guard button.exists && button.isHittable else { throw ProbeFailure.unavailableControl }; button.tap()
    }
    private func labels(_ values: [String]) -> NSPredicate { NSCompoundPredicate(orPredicateWithSubpredicates: values.map { NSPredicate(format: "label == %@", $0) }) }
    @MainActor private func title(_ app: XCUIApplication, _ names: [String]) throws {
        guard app.navigationBars.matching(NSPredicate(format: "identifier IN %@", names)).firstMatch.waitForExistence(timeout: 8) else { throw ProbeFailure.unexpectedPage }
    }
    @MainActor private func back(_ app: XCUIApplication, _ current: [String], _ parent: [String]) throws {
        try title(app, current)
        let button = app.navigationBars.matching(NSPredicate(format: "identifier IN %@", current)).firstMatch.buttons.matching(labels(parent + ["返回", "Back"])).firstMatch
        guard button.exists && button.isHittable else { throw ProbeFailure.unavailableControl }; button.tap(); try title(app, parent)
    }
    @MainActor private func reveal(_ element: XCUIElement, _ app: XCUIApplication) -> Bool {
        for attempt in 0..<16 {
            let top = app.navigationBars.firstMatch.frame.maxY + 8
            let selection = app.staticTexts.matching(identifier: "review.selectionCount").firstMatch
            let isFooter = element.exists && element.identifier == "review.reviewSelection"
            let bottom = selection.exists && !isFooter ? selection.frame.minY - 12 : app.tabBars.firstMatch.frame.minY - 8
            if element.exists {
                if element.isHittable && element.frame.minY >= top && element.frame.maxY <= bottom { return true }
                if element.frame.minY < top { app.swipeDown() }
                else if element.frame.maxY > bottom { app.swipeUp() }
                else { return false }
            } else if attempt < 8 { app.swipeDown() } else { app.swipeUp() }
        }
        return false
    }
    @MainActor private func tap(_ element: XCUIElement, _ app: XCUIApplication) throws { guard reveal(element, app), element.isEnabled else { throw ProbeFailure.unavailableControl }; element.tap() }
    @MainActor private func privateIdentity(_ value: String, name: String) {
        let item = XCTAttachment(string: "Chosen existing candidate local identifier (private): " + value); item.name = name; item.lifetime = .keepAlways; add(item)
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name + " private screenshot"; shot.lifetime = .keepAlways; add(shot)
        let tree = XCTAttachment(string: app.debugDescription); tree.name = name + " private AX"; tree.lifetime = .keepAlways; add(tree)
    }
    private enum ProbeFailure: Error { case unsafeState, unexpectedPage, unavailableControl }
}
