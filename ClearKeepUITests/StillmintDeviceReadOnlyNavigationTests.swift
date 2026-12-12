import XCTest

/// Explicitly selected physical-device pages. No fixture, launch configuration,
/// permissions, scan controls, media writes, review decisions, or transactions.
final class StillmintDeviceReadOnlyNavigationTests: XCTestCase {
    @MainActor func testDec05ExistingPendingSummaryAndDeepCheckpointReadOnly() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Physical read-only current choices")
        #else
        continueAfterFailure = false
        let app = try attach(); try dismissSavedReviewNotice(app)
        try tab(app, chinese: "整理", english: "Organize")
        try requireTitle(app, ["整理", "Organize"])
        try tapKnown(app.buttons["storageMap.photos"], in: app)
        try tapKnown(app.buttons["storageMap.category.Similar photos"], in: app)
        try requireTitle(app, ["相似照片", "Similar photos"])
        let before = app.staticTexts["review.selectionCount"].label
        XCTAssertTrue(before.contains("1"), "The existing user-selected item must remain selected")
        try tapKnown(app.buttons["review.reviewSelection"], in: app)
        try requireTitle(app, ["检查所选项目", "Review Selection"])
        capture(app, "DEC05 existing original pending item App summary no deletion")
        XCTAssertTrue(app.buttons["summary.changeSelection"].exists)
        XCTAssertTrue(app.buttons["summary.deleteConfirm"].exists, "The final deletion action is inspected, never invoked")
        try tapKnown(app.buttons["summary.changeSelection"], in: app)
        try requireTitle(app, ["相似照片", "Similar photos"])
        XCTAssertEqual(app.staticTexts["review.selectionCount"].label, before)
        try back(app, currentTitles: ["相似照片", "Similar photos"], parentTitles: ["整理照片", "Organize photos"])
        try back(app, currentTitles: ["整理照片", "Organize photos"], parentTitles: ["整理", "Organize"])
        try tapKnown(app.buttons["storageMap.deepScan"], in: app)
        XCTAssertTrue(app.buttons["deepScan.close"].waitForExistence(timeout: 8))
        capture(app, "DEC05 current deep scan checkpoint observed without regrouping")
        print("DEC05_DEEP_READ_ONLY status=" + app.staticTexts["deepScan.status"].label)
        // Regrouping may invalidate existing saved decisions. Observe the current
        // completed/paused checkpoint; never restart, resume, or cancel it here.
        app.buttons["deepScan.close"].tap()
        try requireTitle(app, ["整理", "Organize"])
        #endif
    }
    @MainActor func testDec05PhysicalCatalogLayoutsAndExistingDetailsWithoutSelection() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Physical navigation only")
        #else
        continueAfterFailure = false
        let app = try attach()
        try dismissSavedReviewNotice(app)
        try tab(app, chinese: "整理", english: "Organize")
        if app.navigationBars.matching(NSPredicate(format: "identifier IN %@", ["整理照片", "Organize photos"])).firstMatch.exists { try back(app, currentTitles: ["整理照片", "Organize photos"], parentTitles: ["整理", "Organize"]) }
        print("DEC05 actual allowance compression=" + app.staticTexts["allowance.compressions"].label + " archive=" + app.staticTexts["allowance.archives"].label)
        for (entry, scope, titles, category, categoryTitles) in [
            ("storageMap.photos", "photos.catalog", ["整理照片", "Organize photos"], "Similar photos", ["相似照片", "Similar photos"]),
            ("storageMap.videos", "videos.catalog", ["整理视频", "Organize videos"], "Similar videos", ["相似视频", "Similar videos"])
        ] {
            try tapKnown(app.buttons[entry], in: app); try requireTitle(app, titles)
            XCTAssertTrue(app.buttons[scope + ".layout.grid"].isSelected)
            capture(app, "DEC05 default grid " + scope)
            try tapKnown(app.buttons[scope + ".layout.list"], in: app)
            XCTAssertTrue(app.buttons[scope + ".layout.list"].isSelected)
            capture(app, "DEC05 list " + scope)
            let resume = app.buttons["catalog.resumeReview"]
            if resume.exists {
                try tapKnown(resume, in: app)
                try dismissSavedReviewNotice(app)
                let restored = app.navigationBars.firstMatch.identifier
                guard ["相似视频", "Similar videos", "相似照片", "Similar photos", "截屏", "Screenshots", "完全重复的照片", "Exact duplicate photos"].contains(restored) else { throw ProbeFailure.unexpectedPage }
                capture(app, "DEC05 resumed existing workspace without resetting choices")
                try back(app, currentTitles: [restored], parentTitles: titles)
                XCTAssertFalse(app.buttons["catalog.resumeReview"].exists)
            }
            let categoryButton = app.buttons["storageMap.category." + category]
            if categoryButton.isEnabled {
                try tapKnown(categoryButton, in: app); try requireTitle(app, categoryTitles)
                let selection = app.staticTexts["review.selectionCount"].label
                XCTAssertTrue(app.buttons["review.layout.grid"].isSelected)
                capture(app, "DEC05 group grid " + category)
                try tapKnown(app.buttons["review.layout.list"], in: app)
                XCTAssertTrue(app.buttons["review.layout.list"].isSelected)
                XCTAssertEqual(app.staticTexts["review.selectionCount"].label, selection)
                capture(app, "DEC05 group list " + category)
                let group = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "review.group.")).firstMatch
                if group.exists, group.isEnabled {
                    try tapKnown(group, in: app); try requireTitle(app, ["检查候选内容", "Review candidates"])
                    capture(app, "DEC05 detail analysis " + category)
                    try back(app, currentTitles: ["检查候选内容", "Review candidates"], parentTitles: categoryTitles)
                }
                XCTAssertEqual(app.staticTexts["review.selectionCount"].label, selection)
                try back(app, currentTitles: categoryTitles, parentTitles: titles)
                XCTAssertTrue(app.buttons[scope + ".layout.list"].isSelected)
            }
            try back(app, currentTitles: titles, parentTitles: ["整理", "Organize"])
        }
        try tapKnown(app.buttons["storageMap.compression"], in: app)
        XCTAssertTrue(app.buttons["videoCompression.layout.grid"].isSelected)
        capture(app, "DEC05 compression grid")
        try tapKnown(app.buttons["videoCompression.layout.list"], in: app)
        XCTAssertTrue(app.buttons["videoCompression.layout.list"].isSelected)
        capture(app, "DEC05 compression list")
        let video = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "videos.open.")).firstMatch
        if video.exists, video.isEnabled {
            try tapKnown(video, in: app)
            XCTAssertTrue(app.buttons["compression.preview"].waitForExistence(timeout: 8))
            capture(app, "DEC05 compression detail unchanged")
            app.navigationBars.buttons.element(boundBy: 0).tap()
            XCTAssertTrue(app.buttons["videoCompression.layout.list"].isSelected)
        }
        app.navigationBars.buttons.element(boundBy: 0).tap()
        try requireTitle(app, ["整理", "Organize"])
        app.swipeUp(); app.swipeUp()
        capture(app, "DEC05 live home allowance rows fully scrolled")
        for id in ["allowance.deletions", "allowance.compressions", "allowance.archives"] {
            let element = app.staticTexts[id]
            XCTAssertTrue(element.exists)
            print("DEC05_LIVE_ALLOWANCE " + id + " value=" + (element.value as? String ?? "") + " label=" + element.label)
        }
        app.swipeDown(); app.swipeDown()
        #endif
    }
    @MainActor func testD03D04D05D13PhysicalReadOnlyCatalogGroupsAndPreview() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires the explicitly authorized physical device.")
        #else
        continueAfterFailure = false
        let app = try attach()
        try tab(app, chinese: "整理", english: "Organize")
        try requireTitle(app, ["整理", "Organize"])
        let directories: [(String, [String], [(String, [String])])] = [
            ("storageMap.photos", ["整理照片", "Organize photos"], [
                ("Exact duplicates", ["完全重复的照片", "Exact duplicate photos"]),
                ("Similar photos", ["相似照片", "Similar photos"]),
                ("Screenshots", ["截屏", "Screenshots"])
            ]),
            ("storageMap.videos", ["整理视频", "Organize videos"], [
                ("Exact duplicate videos", ["完全重复的视频", "Exact duplicate videos"]),
                ("Similar videos", ["相似视频", "Similar videos"]),
                ("Screen recordings", ["录屏", "Screen recordings"]),
                ("Large videos", ["大视频", "Large videos"])
            ])
        ]
        for (directoryID, directoryTitles, categories) in directories {
            try tapKnown(app.buttons[directoryID], in: app)
            try requireTitle(app, directoryTitles)
            capture(app, "D03D04 category directory " + directoryID)
            // Owner must freshly verify every saved decision and keeper override
            // is empty before selecting this audited method on the physical device.
            // Approved resume normalizes/persists the existing draft, never resets it.
            let resume = app.buttons["catalog.resumeReview"]
            if resume.exists {
                try tapKnown(resume, in: app)
                let resumableTitles = directories.flatMap { $0.2.flatMap { $0.1 } } + ["建议从这里开始", "Recommended first batch"]
                let restored = app.navigationBars.matching(NSPredicate(format: "identifier IN %@", resumableTitles)).firstMatch
                guard restored.waitForExistence(timeout: 10) else {
                    capture(app, "D03 approved empty-draft resume unknown page")
                    throw ProbeFailure.unexpectedPage
                }
                let restoredTitle = restored.identifier
                capture(app, "D03 approved existing empty draft resumed")
                try back(app, currentTitles: [restoredTitle], parentTitles: directoryTitles)
                guard !app.buttons["catalog.resumeReview"].exists else { throw ProbeFailure.unexpectedPage }
            }
            for (category, categoryTitles) in categories {
                let button = app.buttons["storageMap.category." + category]
                guard reveal(button, in: app), button.isEnabled else {
                    notRun("review " + category + ": unavailable, empty, or protection blocked")
                    continue
                }
                let pending = app.staticTexts["catalog.pending." + category].label
                button.tap()
                // Source beginReview can create/activate a local draft and checkpoint.
                // No select/keep/skip/complete/keeper controls are touched.
                try requireTitle(app, categoryTitles)
                capture(app, "D03D04 review " + category)
                let group = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "review.group.")).firstMatch
                if reveal(group, in: app), group.isEnabled {
                    group.tap()
                    try requireTitle(app, ["检查候选内容", "Review candidates"])
                    capture(app, "D13 existing group " + category)
                    try previewIfAvailable(app, parentTitles: ["检查候选内容", "Review candidates"], note: category)
                    try back(app, currentTitles: ["检查候选内容", "Review candidates"], parentTitles: categoryTitles)
                } else {
                    notRun("group " + category + ": no available group")
                    try previewIfAvailable(app, parentTitles: categoryTitles, note: category)
                }
                try back(app, currentTitles: categoryTitles, parentTitles: directoryTitles)
                XCTAssertEqual(app.staticTexts["catalog.pending." + category].label, pending, "Read-only review navigation must preserve pending-deletion counts.")
            }
            try back(app, currentTitles: directoryTitles, parentTitles: ["整理", "Organize"])
        }
        capture(app, "D03D04 Organize restored")
        #endif
    }

    @MainActor func testD16D20D21PhysicalReadOnlyHistoryProtectionAndUnlockSheet() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires the explicitly authorized physical device.")
        #else
        continueAfterFailure = false
        let app = try attach()
        try tab(app, chinese: "记录", english: "History")
        try requireTitle(app, ["操作记录", "Activity"])
        capture(app, "D20 history")
        // Only source-defined operation NavigationLink label prefixes are eligible.
        let operation = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH %@", "压缩 · ", "Compression · ")).firstMatch
        if reveal(operation, in: app), operation.isEnabled {
            operation.tap(); try requireTitle(app, ["操作详情", "Operation details"])
            capture(app, "D20 existing compression operation details")
            XCTAssertFalse(app.staticTexts["activity.recoveryInstructions"].exists)
            XCTAssertFalse(app.staticTexts.matching(labels(["恢复：打开“照片 › 最近删除”，可恢复 Apple 仍保留的项目。", "Recovery: Open Photos › Recently Deleted to recover items Apple still retains."])).firstMatch.exists)
            try back(app, currentTitles: ["操作详情", "Operation details"], parentTitles: ["操作记录", "Activity"])
        } else { notRun("operation detail: no existing eligible activity row") }

        try tab(app, chinese: "设置", english: "Settings")
        try requireTitle(app, ["设置", "Settings"])
        capture(app, "D16D21 settings and current protection")
        let rules = app.buttons.matching(labels(["相册与近期媒体", "Albums and recent media"])).firstMatch
        if reveal(rules, in: app), rules.isEnabled {
            rules.tap(); try requireTitle(app, ["保护规则", "Protection rules"])
            capture(app, "D16 protection rules read only")
            try back(app, currentTitles: ["保护规则", "Protection rules"], parentTitles: ["设置", "Settings"])
        } else { notRun("protection detail: source-defined navigation link unavailable") }

        let unlock = app.buttons["allowance.unlock"]
        if reveal(unlock, in: app), unlock.isEnabled {
            unlock.tap()
            let close = app.buttons["purchase.close"]
            guard close.waitForExistence(timeout: 10), close.isHittable else { throw ProbeFailure.unexpectedPage }
            capture(app, "D21 permanent unlock sheet read only")
            // Close is the sole allowed sheet action. Never buy or restore.
            close.tap(); try requireTitle(app, ["设置", "Settings"])
        } else { notRun("unlock sheet: no available source-defined unlock entry") }
        try tab(app, chinese: "整理", english: "Organize")
        try requireTitle(app, ["整理", "Organize"])
        capture(app, "D16D20D21 Organize restored")
        #endif
    }

    @MainActor private func attach() throws -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "com.upupdays.stillmint")
        app.activate()
        guard app.wait(for: .runningForeground, timeout: 15) else { throw ProbeFailure.unexpectedPage }
        return app
    }
    @MainActor private func dismissSavedReviewNotice(_ app: XCUIApplication) throws {
        let alert = app.alerts.matching(labels(["检查内容已更新", "Review updated"])).firstMatch
        guard alert.exists else { return }
        let body = alert.staticTexts.matching(labels(["开始其他检查前，请先继续已保存的选择。", "Resume your saved choices before starting another review."])).firstMatch
        guard body.exists else { capture(app, "Unexpected review notice; no action taken"); throw ProbeFailure.unexpectedPage }
        let ok = alert.buttons.matching(labels(["好", "OK"]))
        guard ok.count == 1, ok.firstMatch.isHittable else { throw ProbeFailure.unavailableControl }
        ok.firstMatch.tap()
    }
    @MainActor private func tab(_ app: XCUIApplication, chinese: String, english: String) throws {
        let tabBar = app.tabBars.firstMatch
        guard tabBar.waitForExistence(timeout: 10) else { throw ProbeFailure.unexpectedPage }
        let button = tabBar.buttons.matching(labels([chinese, english])).firstMatch
        guard button.exists, button.isHittable else { throw ProbeFailure.unavailableControl }
        button.tap()
        XCTAssertTrue(button.isSelected)
    }
    @MainActor private func previewIfAvailable(_ app: XCUIApplication, parentTitles: [String], note: String) throws {
        let preview = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "review.preview.")).firstMatch
        guard reveal(preview, in: app), preview.isEnabled else { notRun("preview " + note + ": no eligible preview"); return }
        preview.tap(); try requireTitle(app, ["预览", "Preview"])
        XCTAssertTrue(app.staticTexts["preview.metadata"].waitForExistence(timeout: 10))
        capture(app, "D05 read-only media preview " + note)
        // Video preview starts playback in production onAppear; no player controls
        // or deletion/keep actions are tapped. Return pauses the player in source.
        try back(app, currentTitles: ["预览", "Preview"], parentTitles: parentTitles)
    }
    @MainActor private func requireTitle(_ app: XCUIApplication, _ titles: [String]) throws {
        let bar = app.navigationBars.matching(NSPredicate(format: "identifier IN %@", titles)).firstMatch
        guard bar.waitForExistence(timeout: 8) else { throw ProbeFailure.unexpectedPage }
    }
    @MainActor private func back(_ app: XCUIApplication, currentTitles: [String], parentTitles: [String]) throws {
        try requireTitle(app, currentTitles)
        let bar = app.navigationBars.matching(NSPredicate(format: "identifier IN %@", currentTitles)).firstMatch
        let button = bar.buttons.matching(labels(parentTitles + ["返回", "Back"])).firstMatch
        guard button.exists, button.isHittable else { throw ProbeFailure.unavailableControl }
        button.tap(); try requireTitle(app, parentTitles)
    }
    @MainActor private func tapKnown(_ element: XCUIElement, in app: XCUIApplication) throws {
        guard reveal(element, in: app), element.isEnabled else { throw ProbeFailure.unavailableControl }
        element.tap()
    }
    @MainActor private func reveal(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
        if element.exists && element.isHittable { return true }
        for _ in 0..<3 { app.swipeDown(); if element.exists && element.isHittable { return true } }
        for _ in 0..<6 { app.swipeUp(); if element.exists && element.isHittable { return true } }
        return false
    }
    private func labels(_ values: [String]) -> NSPredicate {
        NSCompoundPredicate(orPredicateWithSubpredicates: values.map { NSPredicate(format: "label == %@", $0) })
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let image = XCTAttachment(screenshot: app.screenshot()); image.name = name + " private screenshot"; image.lifetime = .keepAlways; add(image)
        let tree = XCTAttachment(string: app.debugDescription); tree.name = name + " private accessibility tree"; tree.lifetime = .keepAlways; add(tree)
    }
    private func notRun(_ reason: String) { print("NOT_RUN read-only navigation: " + reason) }
    private enum ProbeFailure: Error { case unexpectedPage, unavailableControl }
}
