import XCTest

/// Explicitly selected current-library scan. No reset, cancel, permission/network
/// changes, diagnostic toggles, review decisions, or Photos mutations.
final class StillmintDeviceDeepScanTests: XCTestCase {
    @MainActor func testD18PhysicalCurrentDeepScanObserveResumePauseAndClose() throws {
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
        guard app.navigationBars.matching(NSPredicate(format: "identifier IN %@", ["整理", "Organize"])).firstMatch.waitForExistence(timeout: 8) else { throw ProbeFailure.unexpectedPage }
        let entry = app.buttons["storageMap.deepScan"]
        guard reveal(entry, app), entry.isEnabled else { throw XCTSkip("The current source-defined deep scan entry is unavailable.") }
        entry.tap()
        guard app.buttons["deepScan.close"].waitForExistence(timeout: 10) else { throw ProbeFailure.unexpectedPage }
        capture(app, "D18 current deep scan before action"); observe(app, tick: 0)
        let initial = phase(app)
        switch initial {
        case .running: break // Never restart an already running job.
        case .paused:
            let resume = app.buttons["deepScan.resume"]
            if reveal(resume, app), resume.isEnabled { resume.tap() }
        case .preparing, .needsReview:
            let start = app.buttons["deepScan.start"]
            guard reveal(start, app), start.isEnabled else {
                capture(app, "D18 start unavailable; checkpoint left untouched")
                throw XCTSkip("Cannot safely start the current phase. The sheet remains open to avoid implicit preparation cancellation.")
            }
            start.tap()
        case .pausedForHeat, .completedPlanned, .completedSimilarOnly, .completedNoEligible, .endedWithUnfinished:
            break // Preserve natural heat pause and completed states.
        case .unknown:
            capture(app, "D18 unknown phase; no action")
            throw ProbeFailure.unexpectedPage
        }
        let observationDeadline = Date().addingTimeInterval(60)
        var tick = 0
        while Date() < observationDeadline {
            let current = phase(app)
            if current != .running && current != .preparing { break }
            Thread.sleep(forTimeInterval: min(5, max(0, observationDeadline.timeIntervalSinceNow)))
            tick += 1
            observe(app, tick: tick); capture(app, "D18 observation " + String(tick))
        }
        if phase(app) == .running {
            let pause = app.buttons["deepScan.pause"]
            guard reveal(pause, app), pause.isEnabled else {
                capture(app, "D18 running but safe pause unavailable")
                throw ProbeFailure.unavailableControl
            }
            pause.tap()
            let deadline = Date().addingTimeInterval(5)
            while phase(app) == .running && Date() < deadline { Thread.sleep(forTimeInterval: 0.25) }
            guard phase(app) != .running else { throw ProbeFailure.unexpectedPage }
        }
        observe(app, tick: 13); capture(app, "D18 final actual status and counters")
        guard phase(app) != .unknown && phase(app) != .preparing else {
            throw XCTSkip("Unknown or still-preparing state retained; no close that could clear preparation.")
        }
        let close = app.buttons["deepScan.close"]
        guard close.exists && close.isHittable else { throw ProbeFailure.unavailableControl }
        close.tap()
        XCTAssertTrue(app.navigationBars.matching(NSPredicate(format: "identifier IN %@", ["整理", "Organize"])).firstMatch.waitForExistence(timeout: 8))
        capture(app, "D18 Organize restored with saved scan state")
        #endif
    }
    private enum Phase: String {
        case preparing, running, paused, pausedForHeat, needsReview, completedPlanned, completedSimilarOnly, completedNoEligible, endedWithUnfinished, unknown
    }
    @MainActor private func phase(_ app: XCUIApplication) -> Phase {
        let status = app.staticTexts["deepScan.status"]
        guard status.exists else { return .unknown }
        switch status.label {
        case "已准备好，可以开始", "Ready to start": return .preparing
        case "正在深度扫描", "Deep scan is running": return .running
        case "已暂停，可继续。", "Paused. You can continue.": return .paused
        case "手机较热，已暂停；冷却后可继续。", "Your iPhone is warm. Paused; continue after it cools.": return .pausedForHeat
        case "请确认Stillmint可查看哪些照片，再重新开始。", "Check the photos available to Stillmint, then start again.": return .needsReview
        case "计划内的深度检查已完成。", "Planned deep scan checks are complete.": return .completedPlanned
        case "相似照片检查已完成。", "Similar-photo checks are complete.": return .completedSimilarOnly
        case "没有需要进行的深度检查。", "No eligible deep scan checks were needed.": return .completedNoEligible
        case "检查已结束，部分项目未完成。", "Check ended. Some checks could not finish.": return .endedWithUnfinished
        default: return .unknown
        }
    }
    @MainActor private func observe(_ app: XCUIApplication, tick: Int) {
        let checked = app.staticTexts["deepScan.checked"]
        let checkedValue = checked.exists ? numeric(checked.value as? String ?? checked.label) : nil
        let unreadable = labeledCounter(app, ["暂时无法读取", "Could not read"])
        let unfinished = labeledCounter(app, ["未能完成的检查次数", "Checks that could not finish"])
        // An absent conditional row is not invented as a measured zero.
        print("D18 tick=\(tick) phase=\(phase(app).rawValue) checked=\(checkedValue ?? "not_exposed") unreadable=\(unreadable ?? "not_exposed") unfinished=\(unfinished ?? "not_exposed")")
    }
    @MainActor private func labeledCounter(_ app: XCUIApplication, _ names: [String]) -> String? {
        for name in names {
            let matches = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", name)).allElementsBoundByIndex
            for element in matches where element.label.count < 100 {
                if let value = numeric(element.value as? String ?? element.label) { return value }
            }
        }
        return nil
    }
    private func numeric(_ text: String) -> String? { let digits = text.filter { $0.isNumber }; return digits.isEmpty ? nil : digits }
    private func labels(_ values: [String]) -> NSPredicate { NSCompoundPredicate(orPredicateWithSubpredicates: values.map { NSPredicate(format: "label == %@", $0) }) }
    @MainActor private func reveal(_ element: XCUIElement, _ app: XCUIApplication) -> Bool {
        for attempt in 0..<10 {
            let top = app.navigationBars.firstMatch.frame.maxY + 4
            let bottom = app.tabBars.firstMatch.exists ? app.tabBars.firstMatch.frame.minY - 8 : app.frame.maxY - 30
            if element.exists {
                let frame = element.frame
                if element.isHittable && frame.minY >= top && frame.maxY <= bottom { return true }
                if frame.minY < top { app.swipeDown() }
                else if frame.maxY > bottom { app.swipeUp() }
                else { return false }
            } else if attempt < 6 { app.swipeUp() }
            else { return false }
        }
        return false
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let image = XCTAttachment(screenshot: app.screenshot()); image.name = name + " private screenshot"; image.lifetime = .keepAlways; add(image)
        let tree = XCTAttachment(string: app.debugDescription); tree.name = name + " private accessibility tree"; tree.lifetime = .keepAlways; add(tree)
    }
    private enum ProbeFailure: Error { case unexpectedPage, unavailableControl }
}
