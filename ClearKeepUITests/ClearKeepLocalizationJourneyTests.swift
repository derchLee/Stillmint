import XCTest

/// Process-language acceptance tests. DEBUG fixtures replace Photos/I/O, never StoreKit purchase.
@MainActor final class ClearKeepLocalizationJourneyTests: XCTestCase {
    private var app: XCUIApplication!
    private var usesInlineSelection = false
    override func setUp() { super.setUp(); continueAfterFailure = false }
    override func tearDown() {
        if let app {
            let image = XCTAttachment(screenshot: app.screenshot())
            image.name = name
            image.lifetime = .keepAlways
            add(image)
            app.terminate()
        }
        super.tearDown()
    }

    func testOriginalCleanupKeptSourceEnglishIsResponsiveAndReadOnly() { originalCleanupKeptSource(language: "en", locale: "en_US", expected: "currently kept") }
    func testOriginalCleanupKeptSourceChineseIsResponsiveAndReadOnly() { originalCleanupKeptSource(language: "zh-Hans", locale: "zh_CN", expected: "目前被设为保留") }
    private func originalCleanupKeptSource(language: String, locale: String, expected: String) {
        app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(" + language + ")", "-AppleLocale", locale, "--clearkeep-e2e",
                               "--e2e-session-id", "original-review-" + language, "--e2e-reset", "--e2e-compress-9", "--e2e-original-cleanup-kept-source", "--e2e-export-fail"]
        app.launch()
        tap(app.buttons["storageMap.compression"])
        tap(app.buttons["videos.open.video"])
        tap(app.buttons["compression.reviewOriginal"])
        let message = app.staticTexts["compression.originalCleanupMessage"]
        XCTAssertTrue(message.waitForExistence(timeout: 8))
        XCTAssertTrue(message.label.contains(expected), message.label)
        XCTAssertTrue(message.isHittable)
        XCTAssertEqual(app.staticTexts["compression.originalCleanupCounters"].label, "Pending: 0 · Delete calls: 0")
        let allowance = app.staticTexts["compression.remainingAllowance"].label
        XCTAssertTrue(app.buttons["compression.originalCleanupGroup"].isHittable, "Read-only comparison must be visible after feedback appears")
        capture("Original cleanup keeper feedback " + language)
        tap(app.buttons["compression.originalCleanupGroup"])
        XCTAssertTrue(app.staticTexts["compression.originalGroupReadOnly"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["compression.originalCleanupCounters"].label, "Pending: 0 · Delete calls: 0")
        XCTAssertFalse(app.buttons["summary.deleteConfirm"].exists)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Prefer")).firstMatch.exists)
        capture("Read-only original video group " + language)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.staticTexts["compression.originalCleanupMessage"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["compression.remainingAllowance"].label, allowance)
        XCTAssertEqual(app.staticTexts["compression.originalCleanupCounters"].label, "Pending: 0 · Delete calls: 0")
        tap(app.buttons["compression.save"], search: .towardTop)
        let saveFailure = app.descendants(matching: .any)["compression.message"].firstMatch
        XCTAssertTrue(saveFailure.waitForExistence(timeout: 8), "A new full-save error must remain visible after original-check feedback")
        XCTAssertFalse(saveFailure.label.contains(expected))
        XCTAssertEqual(app.staticTexts["compression.remainingAllowance"].label, allowance)
        XCTAssertEqual(app.staticTexts["compression.originalCleanupCounters"].label, "Pending: 0 · Delete calls: 0")
    }

    func testChineseStageBRefusalsExplainReasonAndKeepAllowance() {
        let scenarios = [
            ("--e2e-already-efficient", "在支持的画质范围内"),
            ("--e2e-quality-failed", "副本未通过画质检查"),
            ("--e2e-quality-unverified", "无法验证画质或帧时间信息"),
            ("--e2e-export-timed-out", "长时间无进展或超过时限")
        ]
        for (index, scenario) in scenarios.enumerated() {
            app = XCUIApplication()
            app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "--clearkeep-e2e",
                                   "--e2e-session-id", "stage-b-refusal-zh-" + String(index), "--e2e-reset", "--e2e-compress-9", scenario.0]
            app.launch()
            tap(app.buttons["storageMap.compression"])
            tap(app.buttons["videos.open.video"])
            tap(app.buttons["compression.save"])
            let message = app.descendants(matching: .any)["compression.message"].firstMatch
            XCTAssertTrue(message.waitForExistence(timeout: 8), scenario.0)
            XCTAssertTrue(message.label.contains(scenario.1), message.label)
            XCTAssertTrue(message.label.contains("未保存副本，也未扣除免费压缩次数"), message.label)
            for _ in 0..<8 { if message.isHittable { break }; app.swipeUp() }
            XCTAssertTrue(message.isHittable, "拒绝原因必须可见")
            XCTAssertTrue(app.staticTexts["剩余 1 次免费成功压缩"].exists)
            XCTAssertFalse(app.staticTexts["已保存并核验 · 两份都保留"].exists)
            capture("Stage B " + scenario.0 + " Chinese")
            if index + 1 < scenarios.count { app.terminate() }
        }
    }

    func testChineseStageBSourceProfilesAndHDRScopeAreExplicit() {
        app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "--clearkeep-e2e",
                               "--e2e-session-id", "stage-b-profiles-zh", "--e2e-reset", "--e2e-compress-9"]
        app.launch()
        tap(app.buttons["storageMap.compression"])
        tap(app.buttons["videos.open.video"])
        let policy = app.staticTexts["compression.profilePolicy"]
        XCTAssertTrue(policy.waitForExistence(timeout: 5))
        XCTAssertTrue(policy.label.contains("尺寸和帧率"), policy.label)
        XCTAssertTrue(policy.label.contains("因视频而异"), policy.label)
        let hdr = app.staticTexts["compression.hdrScope"]
        XCTAssertTrue(hdr.exists)
        XCTAssertTrue(hdr.label.contains("10 位 HLG/PQ 基础 HDR"), hdr.label)
        XCTAssertTrue(hdr.label.contains("不保证"), hdr.label)
        XCTAssertTrue(hdr.label.contains("动态元数据"), hdr.label)
        capture("Stage B Chinese source profiles and HDR scope")
        tap(app.buttons["压缩画质"])
        let detail = app.staticTexts["compression.profileDetail"]
        XCTAssertTrue(detail.waitForExistence(timeout: 5))
        XCTAssertTrue(detail.label.contains("保持原尺寸和帧率"), detail.label)
        XCTAssertTrue(detail.label.contains("均衡压缩"), detail.label)
        let scope = app.staticTexts["compression.qualityScope"]
        XCTAssertTrue(scope.exists)
        XCTAssertTrue(scope.label.contains("抽样时刻"), scope.label)
        XCTAssertTrue(scope.label.contains("无法保证"), scope.label)
        XCTAssertFalse(app.staticTexts["最高 720p"].exists)
        XCTAssertFalse(app.staticTexts["最高 1080p"].exists)
    }

    func testChineseStageAMinimumSavingsRefusalShowsMeasuredSizesWithoutUsingAllowance() {
        app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "--clearkeep-e2e",
                               "--e2e-session-id", "stage-a-savings-zh", "--e2e-reset", "--e2e-compress-9", "--e2e-insufficient-savings"]
        app.launch()
        tap(app.buttons["storageMap.compression"])
        tap(app.buttons["videos.open.video"])
        let minimum = app.staticTexts["compression.minimumSavings"]
        XCTAssertTrue(minimum.waitForExistence(timeout: 5))
        XCTAssertTrue(minimum.label.contains("1,000,000 字节"), minimum.label)
        XCTAssertTrue(minimum.label.contains("小视频"), minimum.label)
        tap(app.buttons["compression.save"])
        let sizes = app.staticTexts["compression.failedSizes"]
        XCTAssertTrue(sizes.waitForExistence(timeout: 8))
        XCTAssertTrue(sizes.label.contains("原视频"), sizes.label)
        XCTAssertTrue(sizes.label.contains("30,000,000"), sizes.label)
        XCTAssertTrue(sizes.label.contains("29,970,000"), sizes.label)
        XCTAssertTrue(sizes.label.contains("0.10%"), sizes.label)
        XCTAssertFalse(app.staticTexts["Saved and verified · Keep both"].exists)
    }

    func testChineseStageALegacyDeepNeedsReviewDoesNotStartAutomatically() {
        app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "--clearkeep-e2e",
                               "--e2e-session-id", "stage-a-legacy-deep-zh", "--e2e-reset", "--e2e-deep-legacy-completed"]
        app.launch()
        tap(app.buttons["storageMap.deepScan"])
        let reason = app.staticTexts["deepScan.reviewReason"]
        XCTAssertTrue(reason.waitForExistence(timeout: 5))
        XCTAssertTrue(reason.label.contains("算法版本或检查覆盖范围"), reason.label)
        XCTAssertTrue(app.buttons["deepScan.start"].exists)
        XCTAssertFalse(app.buttons["deepScan.pause"].exists)
    }

    func testChineseDeepComparisonPendingDoesNotPretendToBeCompleted() {
        app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "--clearkeep-e2e",
                               "--e2e-session-id", "media-deep-comparison-zh", "--e2e-reset", "--e2e-deep-scan", "--e2e-deep-comparison"]
        app.launch()
        tap(app.buttons["storageMap.deepScan"])
        XCTAssertTrue(app.staticTexts["deepScan.scope"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["deepScan.scope"].label.contains("跨拍摄时间"))
        XCTAssertEqual(app.staticTexts["deepScan.screenshots"].label, "截图会在单独分类中整理。")
        tap(app.buttons["deepScan.start"])
        XCTAssertTrue(app.descendants(matching: .any)["deepScan.comparing"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["deepScan.pause"].exists)
        XCTAssertFalse(app.buttons["deepScan.start"].exists)
        tap(app.buttons["deepScan.pause"])
        XCTAssertTrue(app.buttons["deepScan.resume"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["deepScan.status"].label, "已暂停，可继续。")
        XCTAssertFalse(app.staticTexts["超出技术限制"].exists)
        capture("Plain Chinese paused scan")
        tap(app.buttons["deepScan.cancel"])
    }

    func testChineseRescanAndCompletedDeepScanRemainExplicit() {
        app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "--clearkeep-e2e",
                               "--e2e-session-id", "rescan-chinese", "--e2e-reset", "--e2e-deep-completed", "--e2e-scan-new-item"]
        app.launch()
        let rescan = app.buttons["storageMap.rescan"]
        XCTAssertTrue(rescan.waitForExistence(timeout: 8))
        XCTAssertEqual(rescan.label, "重新扫描")
        XCTAssertTrue(rescan.isHittable)
        XCTAssertTrue(app.staticTexts["storageMap.lastChecked"].label.hasPrefix("最近检查："))
        tap(rescan)
        tap(app.buttons["storageMap.deepScan"])
        let restart = app.buttons["deepScan.start"]
        XCTAssertTrue(restart.waitForExistence(timeout: 5))
        XCTAssertEqual(restart.label, "重新深度扫描")
        XCTAssertFalse(app.buttons["deepScan.pause"].exists)
        tap(restart)
        XCTAssertTrue(app.buttons["deepScan.pause"].waitForExistence(timeout: 5))
        tap(app.buttons["deepScan.pause"])
        tap(app.buttons["deepScan.cancel"])
    }

    func testChineseCandidateCountsReturnAndUnifiedOrSingleConfirmationKeepDraft() {
        app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "--clearkeep-e2e",
                               "--e2e-session-id", "candidate-workspace-zh", "--e2e-reset", "--e2e-candidate-workspace"]
        app.launch()
        tap(app.buttons["storageMap.photos"])
        tap(app.buttons["storageMap.category.Similar photos"])
        let card = app.buttons["review.group.qa-candidate-group"]
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        XCTAssertTrue(card.label.contains("4 项候选"), card.label)
        XCTAssertTrue(card.label.contains("0 项待删除"), card.label)
        tap(card)
        tap(app.buttons["review.select.candidate-b"])
        tap(app.buttons["review.select.candidate-c"])
        tap(app.buttons["review.keep.candidate-d"])
        XCTAssertTrue(app.staticTexts["review.selectionCount"].label.hasPrefix("已选 2 项"))
        tap(app.navigationBars.buttons.element(boundBy: 0), surface: .chrome)
        XCTAssertTrue(card.label.contains("2 项待删除"), card.label)
        tap(app.navigationBars.buttons.element(boundBy: 0), surface: .chrome)
        tap(app.buttons["storageMap.category.Screenshots"])
        tap(app.buttons["review.select.screen"])
        XCTAssertTrue(app.staticTexts["review.selectionCount"].label.hasPrefix("已选 3 项"))
        let unifiedConfirmation = app.buttons["review.reviewSelection"]
        XCTAssertTrue(unifiedConfirmation.waitForExistence(timeout: 5))
        let confirmationFrame = unifiedConfirmation.frame
        XCTAssertGreaterThanOrEqual(confirmationFrame.height, 44)
        XCTAssertGreaterThanOrEqual(confirmationFrame.width, 44)
        XCTAssertGreaterThanOrEqual(confirmationFrame.minX, app.frame.minX)
        XCTAssertLessThanOrEqual(confirmationFrame.maxX, app.frame.maxX)
        XCTAssertGreaterThanOrEqual(confirmationFrame.minY, app.navigationBars.firstMatch.frame.maxY)
        XCTAssertLessThanOrEqual(confirmationFrame.maxY, app.tabBars.firstMatch.frame.minY)
        tap(unifiedConfirmation, surface: .chrome)
        XCTAssertTrue(app.staticTexts["summary.estimatedSize"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["summary.estimatedSize"].label.hasPrefix("你选择了 3 项"))
        XCTAssertEqual(app.staticTexts["summary.scope"].label, "包括所有分类中标记的待删项目。")
        XCTAssertEqual(app.buttons["summary.deleteConfirm"].label, "删除 3 项")
        XCTAssertEqual(app.staticTexts["candidate.deleteCalls"].label, "Delete calls: 0")
        tap(app.buttons["summary.changeSelection"])
        tap(app.navigationBars.buttons.element(boundBy: 0), surface: .chrome)
        tap(app.buttons["storageMap.category.Similar photos"])
        tap(card)
        tap(app.buttons["review.preview.candidate-b"])
        tap(app.buttons["preview.deleteSingle"])
        XCTAssertTrue(app.staticTexts["summary.estimatedSize"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["summary.estimatedSize"].label.hasPrefix("你选择了 1 项"))
        XCTAssertEqual(app.staticTexts["summary.scope"].label, "仅删除此项，其他待删选择保留。")
        XCTAssertEqual(app.buttons["summary.deleteConfirm"].label, "删除 1 项")
        XCTAssertEqual(app.staticTexts["candidate.deleteCalls"].label, "Delete calls: 0")
        tap(app.buttons["summary.changeSelection"])
        tap(app.navigationBars.buttons.element(boundBy: 0), surface: .chrome)
        XCTAssertTrue(app.staticTexts["review.selectionCount"].label.hasPrefix("已选 3 项"))
        XCTAssertFalse(app.staticTexts["Cleanup complete"].exists)
    }

    private struct Expected {
        let language: String
        let region: String
        let settings: String
        let summary: String
        let restore: String
        let estimateStem: String
    }

    private enum Surface { case body, chrome }
    private enum SearchDirection { case towardTop, towardBottom }

    private func tap(_ element: XCUIElement, surface: Surface = .body, search: SearchDirection = .towardBottom,
                     file: StaticString = #filePath, line: UInt = #line) {
        _ = element.waitForExistence(timeout: 3)
        if surface == .body {
            for _ in 0..<12 {
                if element.exists && element.isHittable && contentActionIsFullyVisible(element) { break }
                scrollVisibleContent(toward: element, search: search, file: file, line: line)
            }
        }
        XCTAssertTrue(element.exists, "Localized action must exist after bounded scrolling", file: file, line: line)
        XCTAssertTrue(element.isHittable, "Localized action must remain reachable", file: file, line: line)
        XCTAssertTrue(element.isEnabled, "Action must be enabled before its single native tap", file: file, line: line)
        if surface == .body {
            XCTAssertTrue(contentActionIsFullyVisible(element), "Content action must be fully inside its visible viewport", file: file, line: line)
            print("L10N_BODY_READY id=\(element.identifier) target=\(element.frame) visible=\(visibleBodyContent())")
        }
        if element.identifier.hasPrefix("review.select.") {
            print("L10N_SELECT_READY target=\(element.frame) visible=\(visibleBodyContent()) enabled=\(element.isEnabled) label=\(element.label)")
            let hierarchy = XCTAttachment(string: element.debugDescription + "\n" + app.debugDescription)
            hierarchy.name = "Select fully visible before native tap"
            hierarchy.lifetime = .keepAlways
            add(hierarchy)
            capture("Select fully visible before native tap")
        }
        element.tap()
    }

    private func returnToOrganizeHome() {
        for _ in 0..<5 {
            if app.buttons["storageMap.photos"].exists { return }
            let back = app.navigationBars.buttons.element(boundBy: 0)
            if back.exists { tap(back, surface: .chrome) }
            else { tap(app.tabBars.buttons.element(boundBy: 0), surface: .chrome) }
        }
        XCTAssertTrue(app.buttons["storageMap.photos"].exists, "Localized Organize home must remain reachable")
    }
    private func openScreenshots() {
        if !app.buttons["storageMap.category.Screenshots"].exists {
            returnToOrganizeHome()
            tap(app.buttons["storageMap.photos"])
        }
        tap(app.buttons["storageMap.category.Screenshots"])
    }

    private func smoke(_ expected: Expected, accessibleDark: Bool = false) {
        usesInlineSelection = accessibleDark
        app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(\(expected.language))", "-AppleLocale", expected.region,
                               "--clearkeep-e2e", "--e2e-session-id", "l10n-\(expected.language)",
                               "--e2e-reset", "--e2e-delete-99", "--e2e-delete-cancel"]
        if accessibleDark { app.launchArguments += ["--e2e-accessibility-dark", "--e2e-welcome", "--e2e-compress-10"] }
        app.launch()
        if accessibleDark {
            let mode = app.staticTexts["e2e.layoutMode"]
            XCTAssertTrue(mode.waitForExistence(timeout: 8))
            XCTAssertTrue(mode.label.contains("width=375"), mode.label)
            XCTAssertTrue(mode.label.contains("accessibility5"), mode.label)
            XCTAssertTrue(mode.label.contains("dark"), mode.label)
            capture("\(expected.language)-375-AX5-dark-Welcome-top")
            tapToReveal(app.buttons["onboarding.continue"])
            capture("\(expected.language)-375-AX5-dark-Welcome")
            tap(app.buttons["onboarding.continue"])
            XCTAssertTrue(app.buttons["storageMap.compression"].waitForExistence(timeout: 8))
            XCTAssertFalse(app.buttons["permission.chooseAccess"].exists)
            XCTAssertFalse(app.buttons["scan.start"].exists)
        }
        openScreenshots()
        if expected.language == "fr" {
            let zero = app.staticTexts["review.selectionCount"]
            XCTAssertTrue(zero.waitForExistence(timeout: 5))
            XCTAssertTrue(zero.label.hasPrefix("0 sélectionné · estimation"), zero.label)
        }
        tap(app.buttons["review.select.screen"])
        let count = app.staticTexts["review.selectionCount"]
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        let expectedPrefix = ["en": "1 selected · estimated", "zh-Hans": "已选 1 项 · 估算",
                              "ja": "1件選択 · 推定", "ko": "1개 선택 · 예상",
                              "es": "1 seleccionado · estimado", "de": "1 ausgewählt · geschätzt",
                              "fr": "1 sélectionné · estimation"][expected.language]!
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label BEGINSWITH %@", expectedPrefix), object: count)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed, count.label)
        XCTAssertTrue(count.label.hasPrefix(expectedPrefix), count.label)
        XCTAssertTrue(count.label.contains("1"), count.label)
        XCTAssertTrue(count.label.localizedCaseInsensitiveContains(expected.estimateStem), count.label)
        XCTAssertFalse(count.label.contains("%#@"))
        XCTAssertFalse(count.label.contains("%lld"))

        // The AX fixture verifies its actual accessibility5 mode above. Its
        // selection action now scrolls with the body rather than fixed chrome.
        tap(app.buttons["review.reviewSelection"], surface: usesInlineSelection ? .body : .chrome)
        XCTAssertTrue(app.staticTexts[expected.summary].waitForExistence(timeout: 5))
        let summary = app.staticTexts["summary.estimatedSize"]
        XCTAssertTrue(summary.label.contains("1"), summary.label)
        XCTAssertTrue(summary.label.localizedCaseInsensitiveContains(expected.estimateStem), summary.label)
        let confirm = app.buttons["summary.deleteConfirm"]
        XCTAssertTrue(confirm.exists)
        XCTAssertTrue(confirm.label.contains("1"), confirm.label)
        XCTAssertFalse(confirm.label.contains("%"))
        if accessibleDark {
            capture("\(expected.language)-375-AX5-dark-Summary-top")
            tapToReveal(confirm)
            XCTAssertTrue(confirm.isHittable)
            capture("\(expected.language)-375-AX5-dark-Summary")
        }
        // Cancel by returning before any platform deletion; choices remain intact.
        tap(app.navigationBars.buttons.element(boundBy: 0), surface: .chrome)
        XCTAssertTrue(app.staticTexts["review.selectionCount"].label.contains("1"))
        if accessibleDark {
            tap(app.navigationBars.buttons.element(boundBy: 0), surface: .chrome)
            returnToOrganizeHome()
            tap(app.buttons["storageMap.compression"], search: .towardTop)
            tap(app.buttons["videos.open.video"])
            tap(app.buttons["compression.save"])
            let restore = app.buttons["purchase.restorePurchases"]
            tapToReveal(restore)
            XCTAssertEqual(restore.label, expected.restore)
            XCTAssertTrue(restore.isHittable)
            capture("\(expected.language)-375-AX5-dark-Lifetime")
            tap(app.buttons["purchase.close"], surface: .chrome)
        }
        tap(app.tabBars.buttons[expected.settings], surface: .chrome)
        let restore = app.buttons["settings.restorePurchases"]
        tapToReveal(restore)
        XCTAssertEqual(restore.label, expected.restore)
        XCTAssertTrue(restore.isHittable)
        // Do not tap Restore or purchase: this suite does not claim real IAP acceptance.
    }

    private func capture(_ label: String) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = label
        image.lifetime = .keepAlways
        add(image)
    }

    private func tapToReveal(_ element: XCUIElement) {
        _ = element.waitForExistence(timeout: 3)
        for _ in 0..<12 {
            if element.exists && element.isHittable && contentActionIsFullyVisible(element) { break }
            scrollVisibleContent(toward: element, search: .towardBottom)
        }
        XCTAssertTrue(element.exists, "Localized action must exist after bounded scrolling")
        XCTAssertTrue(element.isHittable, "Localized action must remain reachable")
        XCTAssertTrue(contentActionIsFullyVisible(element))
    }

    private func contentActionIsFullyVisible(_ element: XCUIElement) -> Bool {
        let visible = visibleBodyContent()
        let target = element.frame
        print("L10N_BODY_POSITION id=\(element.identifier) target=\(target) visible=\(visible)")
        return target.minY >= visible.minY && target.maxY <= visible.maxY &&
            target.minX >= visible.minX && target.maxX <= visible.maxX
    }

    private func activeScrollContainer() -> XCUIElement? {
        let scroll = app.scrollViews.firstMatch
        if scroll.exists { return scroll }
        let list = app.collectionViews.firstMatch
        if list.exists { return list }
        let table = app.tables.firstMatch
        return table.exists ? table : nil
    }

    private func visibleBodyContent() -> CGRect {
        let bounds = (activeScrollContainer()?.frame ?? app.frame).intersection(app.frame)
        let nav = app.navigationBars.firstMatch
        let top = max(bounds.minY, nav.exists ? nav.frame.maxY : bounds.minY) + 8
        let tabs = app.tabBars.firstMatch
        let tray = app.staticTexts["review.selectionCount"]
        let trayTop = !usesInlineSelection && tray.exists && tray.frame.intersects(app.frame) ? tray.frame.minY : bounds.maxY
        let bottom = min(bounds.maxY, trayTop, tabs.exists ? tabs.frame.minY : bounds.maxY) - 8
        return CGRect(x: bounds.minX, y: top, width: bounds.width, height: bottom - top)
    }

    private func scrollVisibleContent(toward target: XCUIElement, search: SearchDirection,
                                      file: StaticString = #filePath, line: UInt = #line) {
        guard activeScrollContainer() != nil else {
            XCTFail("Offscreen body action requires a real scroll container", file: file, line: line); return
        }
        let visible = visibleBodyContent()
        print("L10N_VISIBLE_SCROLL visible=\(visible)")
        XCTAssertGreaterThanOrEqual(visible.height, 44, "The fixed tray leaves no usable scrolling area", file: file, line: line)
        XCTAssertGreaterThanOrEqual(visible.width, 44, file: file, line: line)
        guard visible.height >= 44, visible.width >= 44 else { return }
        let delta: CGFloat
        if target.exists, !target.frame.isEmpty {
            delta = target.frame.midY - visible.midY
        } else { delta = search == .towardTop ? -visible.height / 2 : visible.height / 2 }
        let distance = min(visible.height / 2, max(12, abs(delta)))
        let movingUp = delta >= 0
        let startY = movingUp ? visible.minY + visible.height * 0.8 : visible.minY + visible.height * 0.2
        let endY = movingUp ? startY - distance : startY + distance
        print("L10N_SCROLL_DIRECTION target=\(target.exists ? String(describing: target.frame) : "not materialized") delta=\(delta) distance=\(distance)")
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let start = origin.withOffset(CGVector(dx: visible.midX - app.frame.minX,
                                               dy: startY - app.frame.minY))
        let end = origin.withOffset(CGVector(dx: visible.midX - app.frame.minX,
                                             dy: endY - app.frame.minY))
        // Only scroll within the observed visible content; never coordinate-tap a hidden action.
        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
    }

    func testEnglishProcessLanguageReviewSummaryAndSafeBack() {
        smoke(.init(language: "en", region: "en_US", settings: "Settings",
                    summary: "Review before deleting", restore: "Restore Purchases", estimateStem: "estimated"))
    }
    func testSimplifiedChineseProcessLanguageReviewSummaryAndSafeBack() {
        smoke(.init(language: "zh-Hans", region: "zh_CN", settings: "设置",
                    summary: "删除前请检查", restore: "恢复购买", estimateStem: "估算"))
    }
    func testChineseMultipleSelectionSummaryAndCancelPreserveChoicesAndLastFreeDeletion() {
        usesInlineSelection = false
        app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                               "--clearkeep-e2e", "--e2e-session-id", "summary-multiple-zh-regression",
                               "--e2e-reset", "--e2e-delete-99", "--e2e-delete-cancel"]
        app.launch()
        openScreenshots()
        tap(app.buttons["review.select.screen"])
        tap(app.buttons["review.select.screen-2"])
        let count = app.staticTexts["review.selectionCount"]
        let two = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label BEGINSWITH %@", "已选 2 项 · 估算"), object: count)
        XCTAssertEqual(XCTWaiter.wait(for: [two], timeout: 5), .completed, count.label)
        tap(app.buttons["review.reviewSelection"], surface: .chrome)
        XCTAssertTrue(app.staticTexts["删除前请检查"].waitForExistence(timeout: 5))
        let summary = app.staticTexts["summary.estimatedSize"]
        XCTAssertTrue(summary.label.hasPrefix("你选择了 2 项，估算 "), summary.label)
        XCTAssertTrue(summary.label.hasSuffix("。不会更改其他内容。"), summary.label)
        XCTAssertFalse(summary.label.contains("%"), summary.label)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "最近删除")).firstMatch.exists)
        XCTAssertFalse(app.buttons["summary.deleteConfirm"].exists, "At99 the whole two-item batch must remain gated")
        tap(app.navigationBars.buttons.element(boundBy: 0), surface: .chrome)
        XCTAssertTrue(count.label.hasPrefix("已选 2 项 · 估算"), count.label)
        tap(app.buttons["review.select.screen-2"])
        tap(app.buttons["review.reviewSelection"], surface: .chrome)
        XCTAssertTrue(app.buttons["summary.deleteConfirm"].waitForExistence(timeout: 5), "Canceling summary must not consume the last free deletion")
        XCTAssertEqual(app.buttons["summary.deleteConfirm"].label, "删除 1 项")
        tap(app.navigationBars.buttons.element(boundBy: 0), surface: .chrome)
        XCTAssertTrue(count.label.hasPrefix("已选 1 项 · 估算"), count.label)
    }
    func testJapaneseProcessLanguageReviewSummaryAndSafeBack() {
        smoke(.init(language: "ja", region: "ja_JP", settings: "設定",
                    summary: "削除前に確認", restore: "購入を復元", estimateStem: "推定"))
    }
    func testSpanishProcessLanguageReviewSummaryAndSafeBack() {
        smoke(.init(language: "es", region: "es_ES", settings: "Ajustes",
                    summary: "Revísalo antes de eliminar", restore: "Restaurar compras", estimateStem: "estimad"))
    }
    func testGermanProcessLanguageAccessibilityDarkReviewSummaryAndSafeBack() {
        smoke(.init(language: "de", region: "de_DE", settings: "Einstellungen",
                    summary: "Vor dem Löschen prüfen", restore: "Käufe wiederherstellen", estimateStem: "geschätzt"),
              accessibleDark: true)
    }
    func testFrenchProcessLanguageAccessibilityDarkReviewSummaryAndSafeBack() {
        // A French app with US formatting region must still use French native plural rules.
        smoke(.init(language: "fr", region: "en_US", settings: "Réglages",
                    summary: "Vérifiez avant de supprimer", restore: "Restaurer les achats", estimateStem: "estim"),
              accessibleDark: true)
    }
    func testKoreanProcessLanguageReviewSummaryAndSafeBack() {
        smoke(.init(language: "ko", region: "ko_KR", settings: "설정",
                    summary: "삭제 전에 확인하세요", restore: "구입 복원", estimateStem: "예상"))
    }
}

/// Dedicated simulator QA build exercises the real RootView → TabView →
/// NavigationStack composition. All media still comes from the DEBUG fixture.
@MainActor final class StillmintQARootChromeTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() { super.setUp(); continueAfterFailure = false }
    override func tearDown() { app?.terminate(); super.tearDown() }

    private func launchQA(language: String = "en", largeText: Bool = false) throws {
        #if !STILLMINT_QA_ROOT_CHROME
        throw XCTSkip("Requires an explicit isolated QA build with STILLMINT_QA_ROOT_CHROME")
        #else
        app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(\(language))", "-AppleLocale", language == "de" ? "de_DE" : "en_US",
                               "--clearkeep-e2e", "--e2e-session-id", "qa-root-chrome-\(language)", "--e2e-reset"]
        if largeText { app.launchArguments += ["--e2e-accessibility-dark"] }
        app.launch()
        #endif
    }

    private func assertBannerAboveNavigation(_ stage: String, largeText: Bool = false, file: StaticString = #filePath, line: UInt = #line) {
        let banner = app.descendants(matching: .any).matching(identifier: "qa.readOnlyNotice").firstMatch
        let navigation = app.navigationBars.firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 8), "The actual QA notice must be present", file: file, line: line)
        XCTAssertTrue(navigation.waitForExistence(timeout: 8), "The actual native navigation bar must be measured", file: file, line: line)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "QA root chrome — \(stage)"
        screenshot.lifetime = .keepAlways; add(screenshot)
        print("QA_ROOT_CHROME stage=\(stage) banner=\(banner.frame) nativeBar=\(navigation.frame)")
        XCTAssertGreaterThan(banner.frame.height, largeText ? 80 : 32, "Do not hide or compress the safety notice to make the test pass", file: file, line: line)
        XCTAssertGreaterThan(navigation.frame.height, 20, file: file, line: line)
        XCTAssertLessThanOrEqual(banner.frame.maxY, navigation.frame.minY + 0.5, "QA notice must own layout space above UIKit navigation, not overlap its title/back button", file: file, line: line)
        XCTAssertFalse(banner.frame.intersects(navigation.frame), "Banner and native navigation rectangles must be disjoint", file: file, line: line)
        XCTAssertGreaterThanOrEqual(banner.frame.minX, app.frame.minX - 0.5, file: file, line: line)
        XCTAssertLessThanOrEqual(banner.frame.maxX, app.frame.maxX + 0.5, file: file, line: line)
    }

    func testQARootBannerDoesNotOverlapNativeTitleAndCategoryBackRemainsHittable() throws {
        try launchQA()
        assertBannerAboveNavigation("English home")
        let photos = app.buttons["storageMap.photos"]
        XCTAssertTrue(photos.waitForExistence(timeout: 8)); photos.tap()
        assertBannerAboveNavigation("English photo catalog")
        let back = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.exists && back.isHittable, "The real native back button must not be covered by the QA notice")
        back.tap()
        XCTAssertTrue(photos.waitForExistence(timeout: 5), "Back must return to the three-task home")
    }

    func testQARootBannerKeepsLongGermanNoticeReadableAtAccessibilitySizeInDarkMode() throws {
        try launchQA(language: "de", largeText: true)
        let mode = app.staticTexts["e2e.layoutMode"]
        XCTAssertTrue(mode.waitForExistence(timeout: 8))
        XCTAssertTrue(mode.label.contains("accessibility5") && mode.label.contains("dark"), mode.label)
        assertBannerAboveNavigation("German375AX5dark home", largeText: true)
        let banner = app.descendants(matching: .any).matching(identifier: "qa.readOnlyNotice").firstMatch
        XCTAssertTrue(banner.label.contains("künstlich erstellte Medien"), banner.label)
        XCTAssertTrue(banner.label.contains("persönliche Fotomediathek nicht"), "Both safety sentences must remain accessible in full")
        XCTAssertTrue(mode.label.contains("width=375"), "The fixture content width must be measured, not inferred from the simulator model")
        print("QA_ROOT_ACTUAL_VIEWPORT app=\(app.frame) fixture=\(mode.label)")

        let photos = app.buttons["storageMap.photos"]
        var visibleHit = CGRect.zero
        var consecutiveNonAdvancingDrags = 0
        for step in 0..<40 {
            let viewport = try bodyViewport()
            let existsBefore = photos.exists
            let frameBefore = existsBefore ? photos.frame : nil
            let hittableBefore = existsBefore && photos.isHittable
            visibleHit = frameBefore?.intersection(viewport) ?? .zero
            print("QA_ROOT_GERMAN_STEP step=\(step) phase=before exists=\(existsBefore) frame=\(String(describing: frameBefore)) hittable=\(hittableBefore) viewport=\(viewport) visibleHit=\(visibleHit)")
            if hittableBefore && visibleHit.width >= 44 && visibleHit.height >= 44 { break }
            let delta = existsBefore ? photos.frame.midY - viewport.midY : viewport.height / 2
            let distance = min(viewport.height * 0.6, max(12, abs(delta)))
            let direction: CGFloat = delta >= 0 ? 1 : -1
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let start = origin.withOffset(CGVector(dx: viewport.midX - app.frame.minX, dy: viewport.midY + direction * distance / 2 - app.frame.minY))
            let end = origin.withOffset(CGVector(dx: viewport.midX - app.frame.minX, dy: viewport.midY - direction * distance / 2 - app.frame.minY))
            start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
            let existsAfter = photos.exists
            let frameAfter = existsAfter ? photos.frame : nil
            let hittableAfter = existsAfter && photos.isHittable
            let hitAfter = frameAfter?.intersection(viewport) ?? .zero
            let progress = frameBefore.flatMap { before in frameAfter.map { direction * (before.minY - $0.minY) } }
            if let progress {
                consecutiveNonAdvancingDrags = progress > 1 ? 0 : consecutiveNonAdvancingDrags + 1
            } else {
                consecutiveNonAdvancingDrags = 0
            }
            print("QA_ROOT_GERMAN_STEP step=\(step) phase=after exists=\(existsAfter) frame=\(String(describing: frameAfter)) hittable=\(hittableAfter) viewport=\(viewport) visibleHit=\(hitAfter) directionalFrameYProgress=\(String(describing: progress)) consecutiveNonAdvancingDrags=\(consecutiveNonAdvancingDrags)")
            if hittableAfter && hitAfter.width >= 44 && hitAfter.height >= 44 { break }
            if consecutiveNonAdvancingDrags >= 3 {
                XCTFail("German AX5 task did not advance after three consecutive measured native drags")
                return
            }
        }
        let viewport = try bodyViewport()
        XCTAssertTrue(photos.exists && photos.isHittable, "German AX5 photos task must remain actually actionable")
        visibleHit = photos.frame.intersection(viewport)
        XCTAssertGreaterThanOrEqual(visibleHit.width, 44, "The real visible task hit region must be at least 44pt wide")
        XCTAssertGreaterThanOrEqual(visibleHit.height, 44, "The real visible task hit region must be at least 44pt tall")
        print("QA_ROOT_GERMAN_TASK viewport=\(viewport) task=\(photos.frame) visibleHit=\(visibleHit)")
        let taskScreenshot = XCTAttachment(screenshot: app.screenshot())
        taskScreenshot.name = "QA German AX5 dark — actual visible photos task"
        taskScreenshot.lifetime = .keepAlways; add(taskScreenshot)
        photos.tap()
        assertBannerAboveNavigation("German AX5 dark photo catalog", largeText: true)
        let back = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.exists && back.isHittable, "The real German native back action must remain usable")
        back.tap()
        XCTAssertTrue(photos.waitForExistence(timeout: 5), "Actual Back must return to the German task home")
    }

    private func bodyViewport(file: StaticString = #filePath, line: UInt = #line) throws -> CGRect {
        let scroll = app.scrollViews.firstMatch
        XCTAssertTrue(scroll.waitForExistence(timeout: 5), "Usability must be measured in the real body ScrollView", file: file, line: line)
        let navigation = app.navigationBars.firstMatch
        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(navigation.exists && tabs.exists, file: file, line: line)
        let bounds = scroll.frame.intersection(app.frame)
        let top = max(bounds.minY, navigation.frame.maxY)
        let bottom = min(bounds.maxY, tabs.frame.minY)
        let viewport = CGRect(x: bounds.minX, y: top, width: bounds.width, height: max(0, bottom - top))
        print("QA_ROOT_GERMAN_BODY app=\(app.frame) scroll=\(scroll.frame) nav=\(navigation.frame) tabs=\(tabs.frame) viewport=\(viewport)")
        XCTAssertGreaterThanOrEqual(viewport.width, 44, "QA chrome must leave an actual usable body width", file: file, line: line)
        XCTAssertGreaterThanOrEqual(viewport.height, 44, "QA chrome must leave at least one 44pt touch target in the scrollable body", file: file, line: line)
        return viewport
    }
}
