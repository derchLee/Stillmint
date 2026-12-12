import XCTest

@MainActor final class ClearKeepJourneyTests: XCTestCase {
    private var app: XCUIApplication!
    override func setUp() { super.setUp(); continueAfterFailure = false }
    override func tearDown() {
        if let app { let screenshot = XCTAttachment(screenshot: app.screenshot()); screenshot.name = name; screenshot.lifetime = .keepAlways; add(screenshot) }
        app?.terminate(); super.tearDown()
    }
    private func launch(_ scenario: String = "", reset: Bool = true, session: String? = nil) {
        app = XCUIApplication()
        // Keep the original English acceptance suite independent of ambient device language.
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "--clearkeep-e2e", "--e2e-session-id", session ?? String(name.filter { $0.isLetter || $0.isNumber }.suffix(75))]
        if reset { app.launchArguments.append("--e2e-reset") }
        app.launchArguments += scenario.split(separator: " ").map(String.init)
        app.launch()
    }
    private func tap(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        _ = element.waitForExistence(timeout: 3)
        for _ in 0..<20 {
            if element.exists && element.isHittable {
                let belowTray = element.identifier == "review.completeBatch" && element.frame.maxY >= app.staticTexts["review.selectionCount"].frame.minY - 8
                if !belowTray { break }
            }
            app.swipeUp()
        }
        XCTAssertTrue(element.exists, "Missing \(element)", file: file, line: line)
        XCTAssertTrue(element.isHittable, "Not reachable \(element)", file: file, line: line)
        if element.identifier == "review.completeBatch" { XCTAssertLessThan(element.frame.maxY, app.staticTexts["review.selectionCount"].frame.minY - 8, "Complete Batch must be above the fixed tray", file: file, line: line) }
        element.tap()
    }
    private func returnToOrganizeHome() {
        for _ in 0..<5 {
            if app.buttons["storageMap.photos"].exists { return }
            if app.navigationBars.buttons.element(boundBy: 0).exists { back() }
            else { tap(app.tabBars.buttons["Organize"]) }
        }
        XCTAssertTrue(app.buttons["storageMap.photos"].exists, "The Organize home must remain reachable")
    }
    private func review(_ category: String = "Screenshots") {
        let categoryButton = app.buttons["storageMap.category." + category]
        if !categoryButton.exists {
            returnToOrganizeHome()
            let videoCategories = ["Large videos", "Screen recordings", "Exact duplicate videos", "Similar videos"]
            tap(app.buttons[videoCategories.contains(category) ? "storageMap.videos" : "storageMap.photos"])
        }
        tap(categoryButton)
    }
    func testDeepComparisonPendingExplainsBroaderScopeAndRemainsResumable() {
        launch("--e2e-deep-scan --e2e-deep-comparison", session: "media-deep-comparison-en")
        tap(app.buttons["storageMap.deepScan"])
        XCTAssertTrue(app.staticTexts["deepScan.scope"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["deepScan.scope"].label.contains("across capture times"))
        XCTAssertEqual(app.staticTexts["deepScan.screenshots"].label, "Screenshots are organized separately.")
        tap(app.buttons["deepScan.start"])
        XCTAssertTrue(app.descendants(matching: .any)["deepScan.comparing"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["deepScan.pause"].exists)
        XCTAssertFalse(app.buttons["deepScan.start"].exists, "Extracted features cannot be presented as completed comparison")
        tap(app.buttons["deepScan.pause"])
        tap(app.buttons["deepScan.close"])
        tap(app.buttons["storageMap.deepScan"])
        XCTAssertTrue(app.buttons["deepScan.resume"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["deepScan.comparing"].firstMatch.exists)
        tap(app.buttons["deepScan.cancel"])
    }

    func testStageBRefusalsExplainReasonAndKeepAllowance() {
        let scenarios = [
            ("--e2e-already-efficient", "lower bitrate within the supported quality range"),
            ("--e2e-quality-failed", "did not pass the picture-quality check"),
            ("--e2e-quality-unverified", "Picture quality or frame timing could not be verified"),
            ("--e2e-export-timed-out", "made no progress or exceeded its time limit")
        ]
        for (flag, reason) in scenarios {
            launch("--e2e-compress-9 " + flag)
            openVideo()
            tap(app.buttons["compression.save"])
            let message = app.descendants(matching: .any)["compression.message"].firstMatch
            XCTAssertTrue(message.waitForExistence(timeout: 8), flag)
            XCTAssertTrue(message.label.contains(reason), message.label)
            XCTAssertTrue(message.label.contains("No copy was saved and no free compression was used"), message.label)
            for _ in 0..<8 { if message.isHittable { break }; app.swipeUp() }
            XCTAssertTrue(message.isHittable, "The refusal must be reachable", file: #filePath, line: #line)
            XCTAssertTrue(app.staticTexts["1 successful free compression remaining"].exists)
            XCTAssertFalse(app.staticTexts["Saved and verified · Keep both"].exists)
            let image = XCTAttachment(screenshot: app.screenshot()); image.name = "Stage B " + flag; image.lifetime = .keepAlways; add(image)
            if flag != scenarios.last?.0 { app.terminate() }
        }
    }

    func testStageBSourceProfilesAndHDRScopeAreExplicit() {
        launch("--e2e-compress-9")
        openVideo()
        let policy = app.staticTexts["compression.profilePolicy"]
        XCTAssertTrue(policy.waitForExistence(timeout: 5))
        XCTAssertTrue(policy.label.contains("dimensions and frame rate"), policy.label)
        XCTAssertTrue(policy.label.contains("savings vary"), policy.label)
        let hdr = app.staticTexts["compression.hdrScope"]
        XCTAssertTrue(hdr.exists)
        XCTAssertTrue(hdr.label.contains("10-bit HLG/PQ base HDR"), hdr.label)
        XCTAssertTrue(hdr.label.contains("dynamic metadata is not guaranteed"), hdr.label)
        let policyImage = XCTAttachment(screenshot: app.screenshot()); policyImage.name = "Stage B source profiles and HDR scope"; policyImage.lifetime = .keepAlways; add(policyImage)
        tap(app.buttons["Compression quality"])
        let detail = app.staticTexts["compression.profileDetail"]
        XCTAssertTrue(detail.waitForExistence(timeout: 5))
        XCTAssertTrue(detail.label.contains("Source dimensions and frame rate"), detail.label)
        XCTAssertTrue(detail.label.contains("balanced compression"), detail.label)
        let scope = app.staticTexts["compression.qualityScope"]
        XCTAssertTrue(scope.exists)
        XCTAssertTrue(scope.label.contains("sampled moments"), scope.label)
        XCTAssertTrue(scope.label.contains("cannot guarantee identical appearance"), scope.label)
        XCTAssertFalse(app.staticTexts["Up to 720p"].exists)
        XCTAssertFalse(app.staticTexts["Up to 1080p"].exists)
        XCTAssertTrue(app.staticTexts["1 successful free compression remaining"].exists)
    }

    func testStageAMinimumSavingsRefusalExplainsMeasuredSizesAndKeepsAllowance() {
        launch("--e2e-compress-9 --e2e-insufficient-savings")
        openVideo()
        let minimum = app.staticTexts["compression.minimumSavings"]
        XCTAssertTrue(minimum.waitForExistence(timeout: 5))
        XCTAssertTrue(minimum.label.contains("1,000,000 bytes"))
        XCTAssertTrue(minimum.label.contains("Small videos"))
        tap(app.buttons["compression.save"])
        let sizes = app.staticTexts["compression.failedSizes"]
        XCTAssertTrue(sizes.waitForExistence(timeout: 8))
        XCTAssertTrue(sizes.label.contains("30,000,000"), sizes.label)
        XCTAssertTrue(sizes.label.contains("29,970,000"), sizes.label)
        XCTAssertTrue(sizes.label.contains("0.10%"), sizes.label)
        XCTAssertTrue(app.staticTexts["1 successful free compression remaining"].exists)
        XCTAssertFalse(app.staticTexts["Saved and verified · Keep both"].exists)
    }

    func testStageALegacyDeepReviewReasonAndDiagnosticsRemainExplicit() {
        launch("--e2e-deep-legacy-completed")
        tap(app.buttons["storageMap.deepScan"])
        let reason = app.staticTexts["deepScan.reviewReason"]
        XCTAssertTrue(reason.waitForExistence(timeout: 5))
        XCTAssertTrue(reason.label.contains("algorithm or coverage"), reason.label)
        XCTAssertTrue(app.buttons["deepScan.start"].exists)
        XCTAssertFalse(app.buttons["deepScan.pause"].exists)
        tap(app.buttons["Local visual diagnostics"])
        let toggle = app.switches["deepScan.localDiagnostics"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "0")
    }

    func testMinimalHomeExplainsThreeTasksAndShowsBothFreeBalances() {
        launch()
        XCTAssertTrue(app.buttons["storageMap.photos"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["storageMap.videos"].exists)
        XCTAssertTrue(app.buttons["storageMap.compression"].exists)
        XCTAssertFalse(app.buttons["storageMap.category.Screenshots"].exists, "Detailed categories belong after the task choice")
        let freeDeletes = app.staticTexts["allowance.deletions"]
        XCTAssertTrue(freeDeletes.waitForExistence(timeout: 5))
        XCTAssertEqual(freeDeletes.value as? String, "100")
        XCTAssertEqual(app.staticTexts["allowance.compressions"].value as? String, "10")
        let home = XCTAttachment(screenshot: app.screenshot())
        home.name = "Minimal home — three tasks and both balances"
        home.lifetime = .keepAlways; add(home)
        tap(app.buttons["storageMap.photos"])
        XCTAssertTrue(app.buttons["storageMap.category.Screenshots"].waitForExistence(timeout: 5))
    }

    func testMinimalUnknownAllowanceDoesNotPretendZeroOrOfferPurchaseAsRepair() {
        launch("--e2e-quota-unavailable")
        XCTAssertTrue(app.buttons["storageMap.photos"].waitForExistence(timeout: 8))
        let balance = app.staticTexts["allowance.deletions"]
        XCTAssertTrue(balance.waitForExistence(timeout: 5))
        XCTAssertEqual(balance.value as? String, "Free allowance could not be verified")
        XCTAssertFalse(app.buttons["allowance.unlock"].exists)
        tap(app.buttons["storageMap.photos"])
        tap(app.buttons["storageMap.category.Screenshots"])
        tap(app.buttons["review.preview.screen"])
        XCTAssertTrue(app.staticTexts["preview.metadata"].waitForExistence(timeout: 5), "A ledger error must not paywall free preview")
    }

    func testMinimalCatalogResumesSameChoicesAndConfirmsDifferentCategory() {
        launch()
        tap(app.buttons["storageMap.photos"])
        tap(app.buttons["storageMap.category.Screenshots"])
        tap(app.buttons["review.select.screen"])
        count(1)
        back()
        tap(app.buttons["storageMap.category.Screenshots"])
        count(1)
        back()
        tap(app.buttons["storageMap.category.Similar photos"])
        count(1)
        XCTAssertFalse(app.alerts["Change organizing category?"].exists, "Switching categories must preserve the shared pending draft")
        back()
        tap(app.buttons["storageMap.category.Screenshots"])
        count(1)
    }

    func testCandidateDraftReturnsAcrossGroupsAndCategoriesWithExplicitSummaryScopes() {
        launch("--e2e-candidate-workspace", session: "candidate-workspace-en")
        review("Similar photos")
        let card = app.buttons["review.group.qa-candidate-group"]
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        XCTAssertTrue(card.label.contains("4 candidates"), card.label)
        XCTAssertTrue(card.label.contains("0 pending deletion"), card.label)
        tap(card)
        XCTAssertFalse(app.buttons["review.select.candidate-a"].exists, "The keeper is not a deletion candidate")
        tapGroupAction("review.select.candidate-b")
        tapGroupAction("review.select.candidate-c")
        tapGroupAction("review.keep.candidate-d")
        count(2)
        back()
        XCTAssertTrue(card.label.contains("2 pending deletion"), card.label)
        tap(card)
        let selected = revealGroupAction("review.select.candidate-b")
        XCTAssertTrue(selected?.label.hasPrefix("Deselect") == true)
        back(); back()
        review("Screenshots")
        tap(app.buttons["review.select.screen"])
        count(3)
        tap(app.buttons["review.reviewSelection"])
        XCTAssertTrue(app.staticTexts["summary.estimatedSize"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["summary.estimatedSize"].label.hasPrefix("You selected 3 items"))
        XCTAssertEqual(app.staticTexts["summary.scope"].label, "All pending choices across categories.")
        XCTAssertEqual(app.buttons["summary.deleteConfirm"].label, "Delete 3 items")
        XCTAssertEqual(app.staticTexts["candidate.deleteCalls"].label, "Delete calls: 0")
        XCTAssertEqual(app.staticTexts["allowance.deletions"].value as? String, "100")
        tap(app.buttons["summary.changeSelection"])
        count(3)
        back()
        review("Similar photos")
        tap(card)
        tapGroupAction("review.preview.candidate-b")
        tap(app.buttons["preview.deleteSingle"])
        XCTAssertTrue(app.staticTexts["summary.estimatedSize"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["summary.estimatedSize"].label.hasPrefix("You selected 1 item"))
        XCTAssertEqual(app.staticTexts["summary.scope"].label, "Only this item. Other pending choices are kept.")
        XCTAssertEqual(app.buttons["summary.deleteConfirm"].label, "Delete 1 item")
        XCTAssertEqual(app.staticTexts["candidate.deleteCalls"].label, "Delete calls: 0")
        tap(app.tabBars.buttons.element(boundBy: 1))
        tap(app.tabBars.buttons.element(boundBy: 0))
        XCTAssertTrue(app.staticTexts["summary.scope"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["summary.scope"].label, "Only this item. Other pending choices are kept.")
        XCTAssertTrue(app.staticTexts["summary.estimatedSize"].label.hasPrefix("You selected 1 item"), "Returning to a single-item confirmation must not expand it to all pending choices")
        tap(app.buttons["summary.changeSelection"])
        back(); count(3)
        XCTAssertEqual(app.staticTexts["candidate.deleteCalls"].label, "Delete calls: 0")
        XCTAssertFalse(app.staticTexts["Cleanup complete"].exists)
        app.terminate()
        launch("--e2e-candidate-workspace", reset: false, session: "candidate-workspace-en")
        tap(app.buttons["storageMap.photos"])
        XCTAssertTrue(app.buttons["catalog.resumeReview"].waitForExistence(timeout: 5))
        tap(app.buttons["storageMap.category.Screenshots"])
        if app.alerts["Review updated"].waitForExistence(timeout: 2) { tap(app.alerts["Review updated"].buttons["OK"]) }
        XCTAssertTrue(app.buttons["catalog.resumeReview"].exists, "Browsing a different category must not replace a saved draft")
        tap(app.buttons["catalog.resumeReview"])
        count(3)
        XCTAssertEqual(app.staticTexts["candidate.deleteCalls"].label, "Delete calls: 0")
    }

    func testRescanFindsNewItemAndCompletedDeepScanOffersExplicitRestart() {
        launch("--e2e-deep-completed --e2e-scan-new-item", session: "rescan-new-item-completed")
        let rescan = app.buttons["storageMap.rescan"]
        XCTAssertTrue(rescan.waitForExistence(timeout: 8))
        XCTAssertEqual(rescan.label, "Scan again")
        XCTAssertTrue(rescan.isHittable, "Recheck must be visible above the task list")
        XCTAssertTrue(app.staticTexts["storageMap.lastChecked"].exists)
        tap(rescan)
        tap(app.buttons["storageMap.photos"])
        tap(app.buttons["storageMap.category.Screenshots"])
        XCTAssertTrue(app.buttons["review.select.scan-added"].waitForExistence(timeout: 5), "Rescan must publish a newly available item")
        count(0)
        returnToOrganizeHome()
        tap(app.buttons["storageMap.deepScan"])
        let restart = app.buttons["deepScan.start"]
        XCTAssertTrue(restart.waitForExistence(timeout: 5))
        XCTAssertEqual(restart.label, "Run deep scan again")
        XCTAssertFalse(app.buttons["deepScan.pause"].exists, "Reopening completed results must not start work")
        tap(restart)
        XCTAssertTrue(app.buttons["deepScan.pause"].waitForExistence(timeout: 5))
        tap(app.buttons["deepScan.pause"])
        XCTAssertTrue(app.buttons["deepScan.resume"].waitForExistence(timeout: 5))
        tap(app.buttons["deepScan.cancel"])
    }

    func testMinimalDeepScanHasOneExplicitStartAndKeepsPausedStateWhenReopened() {
        launch("--e2e-deep-scan", session: "minimal-deep-one-confirm")
        let entry = app.buttons["storageMap.deepScan"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: entry)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 8), .completed)
        tap(entry)
        XCTAssertTrue(app.buttons["deepScan.start"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["deepScan.prepare"].exists)
        XCTAssertFalse(app.buttons["deepScan.pause"].exists)
        tap(app.buttons["deepScan.start"])
        XCTAssertTrue(app.buttons["deepScan.pause"].waitForExistence(timeout: 8))
        tap(app.buttons["deepScan.pause"])
        tap(app.buttons["deepScan.close"])
        tap(entry)
        XCTAssertTrue(app.buttons["deepScan.resume"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["deepScan.pause"].exists)
        tap(app.buttons["deepScan.cancel"])
    }

    func testMinimalClosingDeepScanExplanationDoesNotStartWork() {
        launch("--e2e-deep-scan", session: "minimal-deep-close-before-start")
        tap(app.buttons["storageMap.deepScan"])
        XCTAssertTrue(app.buttons["deepScan.start"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["deepScan.pause"].exists)
        XCTAssertFalse(app.staticTexts["deepScan.checked"].exists)
        XCTAssertEqual(app.staticTexts["deepScan.status"].label, "Ready to start")
        XCTAssertFalse(app.staticTexts["Outside technical limits"].exists)
        tap(app.buttons["deepScan.close"])
        tap(app.buttons["storageMap.deepScan"])
        XCTAssertTrue(app.buttons["deepScan.start"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["deepScan.resume"].exists)
        XCTAssertFalse(app.buttons["deepScan.pause"].exists)
        XCTAssertFalse(app.staticTexts["deepScan.checked"].exists)
    }
    func testDeepScanControlsAndExplicitResumeAcrossRelaunch() {
        let session = "deep-p0-explicit-lifecycle"
        launch("--e2e-deep-scan", session: session)
        func openDetails() { tap(app.buttons["storageMap.deepScan"]) }
        func expectStatus(_ literal: String, file: StaticString = #filePath, line: UInt = #line) {
            let status = app.staticTexts["deepScan.status"]
            let match = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label == %@", literal), object: status)
            XCTAssertEqual(XCTWaiter.wait(for: [match], timeout: 8), .completed, file: file, line: line)
        }
        func checkCount() {
            let checked = app.staticTexts["deepScan.checked"]
            let match = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label == %@ AND value == %@", "Checked", "2"), object: checked)
            XCTAssertEqual(XCTWaiter.wait(for: [match], timeout: 8), .completed)
        }
        openDetails()
        expectStatus("Ready to start")
        XCTAssertFalse(app.buttons["deepScan.pause"].exists)
        tap(app.buttons["deepScan.start"])
        expectStatus("Deep scan is running")
        checkCount()
        tap(app.buttons["deepScan.pause"])
        expectStatus("Deep scan paused")
        checkCount()
        app.terminate()
        launch("--e2e-deep-scan", reset: false, session: session)
        openDetails()
        expectStatus("Deep scan paused")
        XCTAssertFalse(app.buttons["deepScan.pause"].exists)
        checkCount()
        tap(app.buttons["deepScan.resume"])
        expectStatus("Deep scan is running")
        checkCount()
        tap(app.buttons["deepScan.cancel"])
        XCTAssertTrue(app.buttons["deepScan.start"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["deepScan.resume"].exists)
        app.terminate()
        launch("--e2e-deep-scan", reset: false, session: session)
        openDetails()
        XCTAssertTrue(app.buttons["deepScan.start"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["deepScan.resume"].exists)
        expectStatus("Ready to start")
    }
    private func count(_ value: Int, file: StaticString = #filePath, line: UInt = #line) {
        let element = app.staticTexts["review.selectionCount"]
        XCTAssertTrue(element.waitForExistence(timeout: 8), file: file, line: line)
        XCTAssertTrue(element.label.hasPrefix("\(value) selected"), element.label, file: file, line: line)
    }
    private func back() { tap(app.navigationBars.buttons.element(boundBy: 0)) }
    private func expectLabel(_ element: XCUIElement, _ value: String, file: StaticString = #filePath, line: UInt = #line) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", value), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 8), .completed, element.label, file: file, line: line)
    }
    private func openVideo() { returnToOrganizeHome(); tap(app.buttons["storageMap.compression"]); tap(app.buttons["videos.open.video"]) }

    func testEstimatedSizesAreExplicitInOrdinaryReviewPreviewAndSummary() {
        launch(); review()
        let estimatedTile = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH[c] 'Estimated '")).firstMatch
        XCTAssertTrue(estimatedTile.waitForExistence(timeout: 5), "Ordinary photo tiles must label modeled sizes as estimates")
        tap(app.buttons["review.preview.screen"])
        XCTAssertTrue(app.staticTexts["preview.metadata"].label.localizedCaseInsensitiveContains("estimated"))
        back(); tap(app.buttons["review.select.screen"]); tap(app.buttons["review.reviewSelection"])
        XCTAssertTrue(app.staticTexts["summary.estimatedSize"].label.localizedCaseInsensitiveContains("estimated"))
        back(); back(); review("Large videos")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH[c] 'Estimated '")).firstMatch.exists)
        tap(app.buttons["review.preview.video"])
        XCTAssertTrue(app.staticTexts["preview.metadata"].label.localizedCaseInsensitiveContains("estimated"))
    }

    func testLimitedScopeAndIncompleteContentChecksAreDisclosedOnReviewMap() {
        launch("--e2e-limited")
        let scope = app.staticTexts["scan.scope"]
        XCTAssertTrue(scope.waitForExistence(timeout: 5))
        XCTAssertTrue(scope.label.contains("Limited Photo Access"))
        XCTAssertTrue(scope.label.contains("Other library items are not analyzed"))
        tap(app.buttons["storageMap.scanDetails"])
        XCTAssertTrue(app.staticTexts["scan.metadataCoverage"].label.contains("accessible items"))
        let content = app.staticTexts["scan.contentCoverage"].label
        XCTAssertTrue(content.contains("500"))
        XCTAssertTrue(content.contains("not a complete library analysis"))
    }

    func testWelcomePermissionRequiresExplicitAction() {
        launch("--e2e-welcome")
        XCTAssertTrue(app.staticTexts["Organize photos and videos"].waitForExistence(timeout: 8))
        XCTAssertEqual(app.alerts.count, 0)
        let start = app.buttons["onboarding.continue"]
        XCTAssertEqual(start.label, "Start organizing")
        tap(start)
        XCTAssertTrue(app.buttons["storageMap.compression"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["permission.chooseAccess"].exists, "The primary action must not lead to a redundant permission primer")
        XCTAssertFalse(app.buttons["scan.start"].exists, "Authorization should enter Review without a second manual scan action")
    }
    func testSelectedDeletionCompletesAndActivityPersists() {
        launch(); review(); count(0)
        tap(app.buttons["review.select.screen"]); count(1)
        tap(app.buttons["review.reviewSelection"])
        XCTAssertTrue(app.staticTexts["Review before deleting"].exists)
        back(); count(1); tap(app.buttons["review.reviewSelection"])
        tap(app.buttons["summary.deleteConfirm"])
        XCTAssertTrue(app.staticTexts["Cleanup complete"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '1 deleted · 0 unchanged'")).firstMatch.exists)
        tap(app.buttons["Done"]); tap(app.tabBars.buttons["History"])
        XCTAssertTrue(app.staticTexts["Cleanup · success"].waitForExistence(timeout: 8))
        app.terminate(); launch(reset: false); tap(app.tabBars.buttons["History"])
        XCTAssertTrue(app.staticTexts["Cleanup · success"].waitForExistence(timeout: 8))
    }
    func testCancelledDeletionDoesNotConsumeLastFreeItem() {
        launch("--e2e-delete-99 --e2e-delete-cancel"); review()
        tap(app.buttons["review.select.screen"]); tap(app.buttons["review.reviewSelection"]); tap(app.buttons["summary.deleteConfirm"])
        XCTAssertTrue(app.staticTexts["Deletion canceled"].waitForExistence(timeout: 8))
        app.terminate(); launch("--e2e-delete-cancel", reset: false)
        tap(app.buttons["storageMap.resumeReview"]); count(1)
        tap(app.buttons["review.reviewSelection"])
        XCTAssertTrue(app.buttons["summary.deleteConfirm"].exists)
    }
    func testCompareKeeperNeverAutoSelectsDeletion() {
        launch(); review(); tap(app.buttons["review.select.screen"]); count(1)
        back(); review("Similar photos"); count(1)
        tap(app.buttons["review.group.visual-fixture"])
        tap(app.buttons["Compare photos"])
        tap(app.buttons["Prefer Photo B as keeper without selecting deletion"])
        back(); count(1)
        let former = revealGroupAction("review.select.photo-a")
        XCTAssertTrue(former?.label.hasPrefix("Select") == true, "Changing keeper must not mark the old keeper")
    }

    func testGroupCleanupExactPhotosSelectsOnlyOtherCandidate() throws { try groupCleanup("Exact duplicates", id: "qa-exact-photo", video: false) }
    func testGroupCleanupSimilarPhotosSelectsOnlyOtherCandidate() throws { try groupCleanup("Similar photos", id: "qa-similar-photo", video: false) }
    func testGroupCleanupExactVideosSelectsOnlyOtherCandidate() throws { try groupCleanup("Exact duplicate videos", id: "qa-exact-video", video: true) }
    func testGroupCleanupSimilarVideosSelectsOnlyOtherCandidate() throws { try groupCleanup("Similar videos", id: "qa-similar-video", video: true) }

    func testScreenshotBatchShortcutStopsAtCurrentTwentyAndDoesNotRequestDeletion() throws {
        #if targetEnvironment(simulator)
        launch("--e2e-many"); review(); count(0)
        tap(app.buttons["review.selectEligibleBatch"]); count(20)
        XCTAssertFalse(app.buttons["review.selectEligibleBatch"].isEnabled)
        tap(app.buttons["review.reviewSelection"])
        XCTAssertTrue(app.staticTexts["Review before deleting"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["summary.estimatedSize"].label.hasPrefix("You selected 20 items, estimated"))
        back(); count(20)
        #else
        throw XCTSkip("Batch journey is scoped to simulated synthetic media")
        #endif
    }

    func testExactVideoBatchShortcutMarksOnlyNonKeeperAndSimilarHasNoBatchShortcut() throws {
        #if targetEnvironment(simulator)
        launch("--e2e-groups"); review("Exact duplicate videos"); count(0)
        tap(app.buttons["review.selectExactBatch"]); count(1)
        tap(app.buttons["review.reviewSelection"])
        XCTAssertTrue(app.staticTexts["Review before deleting"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["summary.estimatedSize"].label.hasPrefix("You selected 1 item, estimated"))
        back(); count(1)
        launch("--e2e-groups"); review("Similar videos"); count(0)
        XCTAssertFalse(app.buttons["review.selectExactBatch"].exists)
        XCTAssertFalse(app.buttons["review.selectEligibleBatch"].exists)
        #else
        throw XCTSkip("Batch journey is scoped to simulated synthetic media")
        #endif
    }

    private func groupCleanup(_ category: String, id: String, video: Bool) throws {
        #if targetEnvironment(simulator)
        launch("--e2e-groups"); review(category); count(0)
        tap(app.buttons["review.group.\(id)"])
        XCTAssertFalse(app.buttons["review.reviewSelection"].isEnabled)
        XCTAssertTrue(app.staticTexts["Suggested keeper"].exists)
        if video { tapGroupAction("review.chooseKeeper.\(id)-b") }
        else {
            tap(app.buttons["Compare photos"])
            tap(app.buttons["Prefer Photo B as keeper without selecting deletion"])
            back()
        }
        count(0)
        let preferred = app.staticTexts["Your preferred keeper."]
        for _ in 0..<4 where !preferred.exists { app.swipeDown() }
        XCTAssertTrue(preferred.waitForExistence(timeout: 3))
        tapGroupAction("review.selectOthers.\(id)"); count(1)
        let former = revealGroupAction("review.select.\(id)-a")
        if let former { XCTAssertTrue(former.label.hasPrefix("Deselect"), "Only the former keeper should be selected") }
        let retained = revealGroupAction("review.retained.\(id)-b", towardBottom: false)
        if let retained { XCTAssertTrue(retained.label.contains("Keep"), "The chosen keeper must visibly remain kept") }
        XCTAssertFalse(app.buttons["review.select.\(id)-b"].exists, "The retained keeper must not offer a deletion-selection control")
        count(1)
        tap(app.buttons["review.reviewSelection"])
        XCTAssertTrue(app.staticTexts["Review before deleting"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["summary.estimatedSize"].label.hasPrefix("You selected 1 item, estimated"))
        back(); count(1)
        #else
        throw XCTSkip("Group journeys are scoped to simulated synthetic media")
        #endif
    }
    private func tapGroupAction(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let element = revealGroupAction(identifier, file: file, line: line) else { return }
        XCTAssertTrue(element.isEnabled, file: file, line: line)
        let before = XCTAttachment(screenshot: app.screenshot())
        before.name = "Group action visible before tap: \(identifier)"; before.lifetime = .keepAlways; add(before)
        element.tap()
    }
    private func revealGroupAction(_ identifier: String, towardBottom: Bool = true, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement? {
        print("GROUP_ACTION_VIEWPORT \(identifier)")
        let element = identifier.hasPrefix("review.retained.")
            ? app.descendants(matching: .any).matching(identifier: identifier).matching(NSPredicate(format: "label == %@", "Keep")).firstMatch
            : app.buttons[identifier]
        let tray = app.staticTexts["review.selectionCount"]
        let top = app.navigationBars.firstMatch.frame.maxY
        for _ in 0..<18 {
            var delta: CGFloat = 0
            let bottom = tray.frame.minY - 8
            let visibleHeight = bottom - top
            guard visibleHeight > 120 else { XCTFail("Review viewport too short", file: file, line: line); return nil }
            if element.exists {
                let frame = element.frame
                if element.isHittable && frame.minY >= top && frame.maxY <= bottom {
                    return element
                }
                delta = (top + bottom) / 2 - frame.midY
            } else {
                delta = (towardBottom ? -1 : 1) * visibleHeight / 3
            }
            let maximum = visibleHeight * 0.36
            let offset = min(maximum, max(-maximum, delta))
            let middle = (top + bottom) / 2
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let start = origin.withOffset(CGVector(dx: app.frame.width / 2, dy: middle - offset / 2))
            let end = origin.withOffset(CGVector(dx: app.frame.width / 2, dy: middle + offset / 2))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.15)
        }
        XCTFail("Group action never fully entered review viewport: \(identifier)", file: file, line: line)
        return nil
    }
    func testBatchSizeTwentyFiftyHundredAndCompletion() {
        launch("--e2e-many"); review()
        XCTAssertEqual(app.staticTexts["review.batchProgress"].label, "Batch 1 of 6")
        tap(app.buttons["review.batchSize"]); tap(app.buttons["50"])
        XCTAssertEqual(app.staticTexts["review.batchProgress"].label, "Batch 1 of 3")
        tap(app.buttons["review.batchSize"]); tap(app.buttons["100"])
        XCTAssertEqual(app.staticTexts["review.batchProgress"].label, "Batch 1 of 2")
        tap(app.buttons["review.batchSize"]); tap(app.buttons["20"])
        tap(app.buttons["review.completeBatch"])
        expectLabel(app.staticTexts["review.batchProgress"], "Batch 1 of 5")
        XCTAssertTrue(app.staticTexts["review.batchCounts"].label.hasSuffix("20 completed"))
        count(0)
    }
    func testSkipProtectionSurvivesRelaunchAndCanBeRemoved() {
        launch(); review(); tap(app.buttons["review.skipProtect.screen"])
        tap(app.tabBars.buttons["Settings"])
        XCTAssertTrue(app.buttons["settings.removeProtection.screen"].waitForExistence(timeout: 8))
        app.terminate(); launch(reset: false); tap(app.tabBars.buttons["Settings"])
        tap(app.buttons["settings.removeProtection.screen"])
        XCTAssertFalse(app.buttons["settings.removeProtection.screen"].exists)
        tap(app.tabBars.buttons["Organize"]); review()
        XCTAssertTrue(app.buttons["review.select.screen"].exists)
    }
    func testChangingAlbumRuleClearsPendingDeletionIntent() {
        launch(); review(); tap(app.buttons["review.select.screen"]); count(1)
        tap(app.tabBars.buttons["Settings"]); tap(app.buttons["Albums and recent media"])
        let album = app.switches["Family"]
        XCTAssertTrue(album.waitForExistence(timeout: 8))
        // SwiftUI exposes the entire labelled row as a switch; hit the actual trailing control.
        album.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '1'"), object: album)], timeout: 5), .completed)
        tap(app.tabBars.buttons["Organize"])
        returnToOrganizeHome()
        XCTAssertTrue(app.alerts["Review updated"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.alerts["Review updated"].staticTexts["Protection rules changed. Start a new review to use the updated rules."].exists)
        tap(app.alerts["Review updated"].buttons["OK"])
        review(); count(0)
        XCTAssertFalse(app.buttons["review.select.screen"].exists)
    }
    func testRelaunchRestoresActualFileCheckpointAndSelection() {
        launch(); review(); tap(app.buttons["review.select.screen"]); count(1)
        app.terminate(); launch(reset: false)
        tap(app.buttons["storageMap.resumeReview"]); count(1)
        XCTAssertTrue(app.buttons["review.select.screen"].label.hasPrefix("Deselect"))
        tap(app.buttons["review.reviewSelection"])
        XCTAssertTrue(app.buttons["summary.deleteConfirm"].exists)
    }
    func testHundredthDeletionAllowedThenNextBlockedButPreviewFree() {
        launch("--e2e-delete-99"); review()
        tap(app.buttons["review.select.screen"]); tap(app.buttons["review.reviewSelection"]); tap(app.buttons["summary.deleteConfirm"])
        XCTAssertTrue(app.staticTexts["Cleanup complete"].waitForExistence(timeout: 8))
        tap(app.buttons["Done"]); review()
        tap(app.buttons["review.preview.screen-2"])
        XCTAssertTrue(app.buttons["Select for deletion"].waitForExistence(timeout: 8))
        tap(app.buttons["Select for deletion"]); back(); tap(app.buttons["review.reviewSelection"])
        XCTAssertTrue(app.descendants(matching: .any)["summary.cleanupUnavailable"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Cleanup is unavailable right now. You can still review your items."].exists)
        XCTAssertFalse(app.buttons["summary.deleteConfirm"].exists)
    }
    func testTenthCompressionThenEleventhBlockedAndSampleStillFree() {
        launch("--e2e-compress-9"); openVideo()
        XCTAssertTrue(app.staticTexts["1 successful free compression remaining"].waitForExistence(timeout: 8))
        XCTAssertEqual(app.buttons["compression.preview"].label, "Preview for free")
        tap(app.buttons["compression.preview"])
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Compressed sample'")).firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["1 successful free compression remaining"].exists)
        tap(app.buttons["Compress and save new copy"])
        XCTAssertTrue(app.staticTexts["Saved and verified · Keep both"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["0 successful free compressions remaining"].exists)
        tap(app.buttons["Compress and save new copy"])
        XCTAssertTrue(app.staticTexts.matching(identifier: "Lifetime Unlock").firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["Restore Purchases"].exists)
        tap(app.buttons["Close"])
        XCTAssertEqual(app.buttons["compression.preview"].label, "Preview for free")
        tap(app.buttons["compression.preview"])
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Compressed sample'")).firstMatch.waitForExistence(timeout: 8))
        app.terminate(); launch(reset: false); openVideo()
        XCTAssertTrue(app.staticTexts["0 successful free compressions remaining"].waitForExistence(timeout: 8))
    }
    func testFailedCompressionDoesNotConsumeAllowance() {
        launch("--e2e-compress-9 --e2e-export-fail"); openVideo()
        tap(app.buttons["Compress and save new copy"])
        XCTAssertTrue(app.staticTexts["The video could not be exported. Your original is unchanged."].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["1 successful free compression remaining"].exists)
        app.terminate(); launch(reset: false); openVideo()
        XCTAssertTrue(app.staticTexts["1 successful free compression remaining"].waitForExistence(timeout: 8))
    }

    func testUnverifiedCleanupCanBeRetriedAndClosedWithoutDeletingOrResettingUsage() {
        launch("--e2e-delete-99 --e2e-unverified-cleanup")
        tap(app.tabBars.buttons["Settings"])
        let counters = app.staticTexts["e2e.deletionJournalCounters"]
        expectLabel(counters, "Used items: 99 · Delete calls: 0 · Pending: yes")
        let retry = app.buttons["settings.retryDeletionVerification"]
        let close = app.buttons["settings.closeUnverifiedDeletion"]
        XCTAssertTrue(app.staticTexts["A previous cleanup needs verification. No media will be deleted again. Verification is always free."].exists)
        tap(retry)
        expectLabel(counters, "Used items: 99 · Delete calls: 0 · Pending: yes")
        XCTAssertTrue(close.exists)
        let pendingScreenshot = XCTAttachment(screenshot: app.screenshot())
        pendingScreenshot.name = "Unverified cleanup — reachable retry and close"
        pendingScreenshot.lifetime = .keepAlways; add(pendingScreenshot)
        tap(close)
        if app.alerts["Review updated"].waitForExistence(timeout: 2) {
            XCTAssertTrue(app.alerts["Review updated"].staticTexts["The unverified cleanup was closed. Start a fresh review; no deletion choices were carried over."].exists)
            tap(app.alerts["Review updated"].buttons["OK"])
        }
        expectLabel(counters, "Used items: 99 · Delete calls: 0 · Pending: no")
        XCTAssertFalse(retry.exists)
        XCTAssertFalse(close.exists)
        let closedScreenshot = XCTAttachment(screenshot: app.screenshot())
        closedScreenshot.name = "Unverified cleanup — closed without quota change or deletion"
        closedScreenshot.lifetime = .keepAlways; add(closedScreenshot)
        app.terminate(); launch("--e2e-unverified-cleanup", reset: false)
        tap(app.tabBars.buttons["Settings"])
        expectLabel(app.staticTexts["e2e.deletionJournalCounters"], "Used items: 99 · Delete calls: 0 · Pending: no")
        XCTAssertFalse(app.buttons["settings.closeUnverifiedDeletion"].exists)
        tap(app.tabBars.buttons["History"])
        XCTAssertTrue(app.staticTexts["Cleanup · failed"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["Cleanup · success"].exists)
    }
}

/// Runs only on a simulator explicitly named for the synthetic PhotoKit test.
/// The runner imports the documented fixture pair(s) outside the app; no model
/// doubles, permission grants, delete actions, or internal app dispatches.
@MainActor final class StillmintRealPhotoKitJourneyTests: XCTestCase {
    private let app = XCUIApplication()

    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
        #if targetEnvironment(simulator)
        let name = ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? ""
        try XCTSkipUnless(name.hasPrefix("Stillmint-ReturnScan-E2E-"), "Requires the dedicated simulator containing only imported synthetic media")
        #else
        throw XCTSkip("Real PhotoKit acceptance must not run on a personal device")
        #endif
    }

    private func launchChinese() {
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
    }

    private func returnToHome() {
        for _ in 0..<5 {
            if app.buttons["storageMap.photos"].exists { return }
            let back = app.navigationBars.buttons.element(boundBy: 0)
            if back.exists { tapVisible(back) }
            else { tapVisible(app.tabBars.buttons.element(boundBy: 0)) }
        }
        XCTAssertTrue(app.buttons["storageMap.photos"].exists)
    }

    private func assertLargeVideoCount(_ expected: Int, timeout: TimeInterval = 30, file: StaticString = #filePath, line: UInt = #line) {
        // Stock simulator Photos may contain a bundled short video. The imported
        // 150+ second fixtures alone qualify for this category by their estimate.
        let category = app.buttons["storageMap.category.Large videos"]
        if !category.exists { returnToHome(); tapVisible(app.buttons["storageMap.videos"]) }
        let predicate = NSPredicate(format: "exists == true AND label CONTAINS %@", "\(expected) 项 · 估算")
        let updated = XCTNSPredicateExpectation(predicate: predicate, object: category)
        XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: timeout), .completed, category.label, file: file, line: line)
        XCTAssertFalse(app.buttons["onboarding.continue"].exists, file: file, line: line)
        XCTAssertFalse(app.buttons["permission.chooseAccess"].exists, file: file, line: line)
        XCTAssertFalse(app.buttons["scan.start"].exists, file: file, line: line)
        returnToHome()
    }

    private func metadataCount() throws -> Int {
        let coverage = app.staticTexts["scan.metadataCoverage"]
        if !coverage.exists { tapVisible(app.buttons["storageMap.scanDetails"]) }
        XCTAssertTrue(coverage.waitForExistence(timeout: 15))
        let text = coverage.label
        let values = text.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        XCTAssertEqual(values.count, 2, text)
        XCTAssertEqual(values.first, values.last, "The disclosed metadata scan should be complete: \(text)")
        let attachment = XCTAttachment(string: text)
        attachment.name = "Real PhotoKit current metadata coverage"; attachment.lifetime = .keepAlways; add(attachment)
        return try XCTUnwrap(values.first)
    }

    private func tapVisible(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: 8), file: file, line: line)
        for _ in 0..<6 where !element.isHittable {
            if element.frame.midY < app.frame.midY { app.swipeDown() } else { app.swipeUp() }
        }
        XCTAssertTrue(element.isHittable && element.isEnabled, file: file, line: line)
        element.tap()
    }

    private func attach(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }

    func testFirstExplicitPhotoKitGrantThenRelaunchSkipsOnboardingAndKeepsResults() throws {
        launchChinese()
        let welcome = app.buttons["onboarding.continue"]
        XCTAssertTrue(welcome.waitForExistence(timeout: 10))
        XCTAssertEqual(welcome.label, "开始整理")
        let fullNames = ["Allow Full Access", "Allow Access to All Photos", "允许完全访问", "允许访问所有照片", "完全访问"]
        let full = app.buttons.matching(NSPredicate(format: "label IN %@", fullNames)).firstMatch
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let systemFull = springboard.buttons.matching(NSPredicate(format: "label IN %@", fullNames)).firstMatch
        XCTAssertFalse(full.exists || systemFull.exists, "The initial launch must not trigger a Photos permission prompt")
        attach("real-photos-zh-before-explicit-grant")
        tapVisible(welcome)
        if full.waitForExistence(timeout: 5) { attach("real-photos-zh-system-permission"); full.tap() }
        else {
            XCTAssertTrue(systemFull.waitForExistence(timeout: 5), "Explicit user action must produce the actual OS full-access choice")
            attach("real-photos-zh-system-permission")
            systemFull.tap()
        }
        assertLargeVideoCount(1)
        XCTAssertEqual(app.buttons["storageMap.recommended"].label, "查看建议")
        attach("real-photos-zh-after-explicit-grant")
        let baseline = try metadataCount()
        app.terminate(); launchChinese()
        assertLargeVideoCount(1)
        XCTAssertEqual(try metadataCount(), baseline)
        attach("real-photos-zh-cold-relaunch-retained")
    }

    func testColdImportAutomaticallyAddsMediaAndChineseReviewSelectionOpensSummary() throws {
        launchChinese()
        assertLargeVideoCount(2)
        _ = try metadataCount()
        tapVisible(app.buttons["storageMap.compression"])
        for duration in [150, 160] {
            let item = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "\(duration) 秒 · 估算")).firstMatch
            XCTAssertTrue(item.waitForExistence(timeout: 5), "Both the original and the new synthetic video must still be available")
        }
        tapVisible(app.navigationBars.buttons.element(boundBy: 0))
        let recommended = app.buttons["storageMap.recommended"]
        XCTAssertEqual(recommended.label, "查看建议")
        tapVisible(recommended)
        XCTAssertTrue(app.staticTexts["review.selectionCount"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["review.selectionCount"].label.hasPrefix("已选 0 项"))
        tapVisible(app.navigationBars.buttons.element(boundBy: 0))
        tapVisible(app.buttons["storageMap.videos"])
        tapVisible(app.buttons["storageMap.category.Large videos"])
        let select = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "review.select.")).firstMatch
        tapVisible(select)
        let selection = app.staticTexts["review.selectionCount"]
        XCTAssertTrue(selection.label.hasPrefix("已选 1 项"), selection.label)
        tapVisible(app.buttons["review.reviewSelection"])
        XCTAssertTrue(app.staticTexts["删除前请检查"].waitForExistence(timeout: 8))
        let details = app.staticTexts["summary.estimatedSize"].label
        XCTAssertTrue(details.hasPrefix("你选择了 1 项，估算 "), details)
        XCTAssertTrue(details.hasSuffix("。不会更改其他内容。"), details)
        XCTAssertTrue(app.descendants(matching: .any)["summary.cleanupUnavailable"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["暂时无法清理，你仍可以查看已选项目。"].exists)
        XCTAssertFalse(app.buttons["summary.deleteConfirm"].exists, "Unverified allowance must fail closed without blocking review")
        attach("real-photos-zh-after-import-selection-summary")
        tapVisible(app.navigationBars.buttons.element(boundBy: 0))
        XCTAssertTrue(selection.label.hasPrefix("已选 1 项"), selection.label)
    }

    func testForegroundImportAutomaticallyUpdatesResultsWithoutAnotherLaunch() throws {
        launchChinese()
        assertLargeVideoCount(2)
        let before = try metadataCount()
        XCTContext.runActivity(named: "STILLMINT_REAL_PHOTOS_READY_FOR_WARM_IMPORT") { _ in
            assertLargeVideoCount(3, timeout: 45)
        }
        XCTAssertEqual(try metadataCount(), before + 2, "One imported image and one video must be added without re-launching")
        attach("real-photos-zh-foreground-import")
    }

    func testDeepScanProcessesRealSyntheticPhotoKitMediaAndNeverAutoRunsOnRelaunch() throws {
        let name = ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? ""
        try XCTSkipUnless(name.hasPrefix("Stillmint-ReturnScan-E2E-P0Deep-"), "Requires a fresh P0 simulator loaded with the two Deep Scan fixture pairs")
        app.launch()
        let welcome = app.buttons["onboarding.continue"]
        XCTAssertTrue(welcome.waitForExistence(timeout: 15))
        let fullAccess = ["Allow Full Access", "Allow Access to All Photos", "Full Access", "允许完全访问", "允许访问所有照片", "完全访问"]
        let matcher = NSPredicate(format: "label IN %@", fullAccess)
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons.matching(matcher).firstMatch
        let inline = app.buttons.matching(matcher).firstMatch
        XCTAssertFalse(inline.exists || system.exists)
        tapVisible(welcome)
        if inline.waitForExistence(timeout: 5) { inline.tap() }
        else {
            XCTAssertTrue(system.waitForExistence(timeout: 8), "Only the user action should present the real Photos authorization prompt")
            system.tap()
        }

        let entry = app.buttons["storageMap.deepScan"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: entry)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        tapVisible(entry)
        XCTAssertFalse(app.buttons["deepScan.pause"].exists, "Opening the explanation must not start a content scan")
        XCTAssertFalse(app.staticTexts["deepScan.checked"].exists, "Preparing is not scanning")
        tapVisible(app.buttons["deepScan.start"])

        let status = app.staticTexts["deepScan.status"]
        let finished = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND (label BEGINSWITH %@ OR label BEGINSWITH %@)", "Planned deep scan checks are complete", "Deep scan ended"), object: status)
        XCTAssertEqual(XCTWaiter.wait(for: [finished], timeout: 60), .completed, status.label)
        let checked = app.staticTexts["deepScan.checked"]
        XCTAssertTrue(checked.exists)
        let count = (checked.value as? String ?? checked.label).split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }.first
        XCTAssertGreaterThan(try XCTUnwrap(count), 0, "Native PhotoKit must report successful checks, not only terminal UI state")
        attach("real-photos-p0-deep-checks-complete")

        app.terminate(); app.launch()
        XCTAssertFalse(welcome.exists)
        tapVisible(entry)
        XCTAssertTrue(app.buttons["deepScan.start"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["deepScan.pause"].exists, "A persisted checkpoint must not start work without a new explicit action")
    }
}
