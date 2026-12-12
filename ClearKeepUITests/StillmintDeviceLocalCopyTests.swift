import XCTest

/// Inspect the local copy destination only. Does not save, share, overwrite,
/// choose iCloud, create a ZIP, or modify Photos. Owner reviews the resulting AX.
final class StillmintDeviceLocalCopyTests: XCTestCase {
    @MainActor func testD10InspectApprovedExistingArchiveLocalStillmintFolder() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires the explicitly authorized physical device.")
        #else
        continueAfterFailure = false
        guard let raw = Bundle(for: Self.self).object(forInfoDictionaryKey: "StillmintApprovedArchiveHistoryID") as? String,
              let historyID = UUID(uuidString: raw) else { throw XCTSkip("Owner must privately approve one existing archive history UUID.") }
        let app = XCUIApplication(bundleIdentifier: "com.upupdays.stillmint")
        app.activate()
        guard app.wait(for: .runningForeground, timeout: 15) else { throw ProbeFailure.unexpectedPage }
        defer { capture(app, "D10 local-copy final state") }
        let notice = app.alerts.matching(labels(["检查内容已更新", "Review updated"]))
        if notice.count == 1 {
            let body = notice.firstMatch.staticTexts.matching(labels(["保护状态已改变。请重新检查，先前的删除选择未被保留。", "Protection changed. Start a fresh review; no deletion choices were carried over."]))
            let ok = notice.firstMatch.buttons.matching(labels(["好", "OK"]))
            guard body.count == 1, ok.count == 1, ok.firstMatch.isHittable else { throw ProbeFailure.unexpectedPage }
            capture(app, "D10 exact completed protection round-trip notice before acknowledgement")
            ok.firstMatch.tap()
        }
        let existingArchive = app.navigationBars.matching(NSPredicate(format: "identifier IN %@", ["按日期归档", "Archive by date"]))
        if existingArchive.count == 1 {
            let back = existingArchive.firstMatch.buttons.matching(labels(["整理", "Organize"]))
            guard back.count == 1, back.firstMatch.isHittable else { throw ProbeFailure.unavailableControl }
            back.firstMatch.tap()
        }
        let home = app.tabBars.buttons.matching(labels(["整理", "Organize"])).firstMatch
        guard home.waitForExistence(timeout: 8), home.isHittable else { throw ProbeFailure.unavailableControl }
        home.tap()
        try title(app, ["整理", "Organize"])
        try tap(app.buttons["storageMap.dateArchive"], app)
        try title(app, ["按日期归档", "Archive by date"])
        // Existing history only. Never query, select media, or generate a new ZIP.
        try tap(app.buttons["archive.history." + historyID.uuidString], app)
        try title(app, ["归档已就绪", "Archive ready"])
        let approvedName = app.staticTexts["archive.filename"].label
        guard approvedName.hasSuffix(".zip"), Bundle(for: Self.self).object(forInfoDictionaryKey: "StillmintApprovedLocalCopyRootFilenameAbsent") as? Bool == true else { throw ProbeFailure.unexpectedPage }
        capture(app, "D10 approved existing archive before local-copy inspection")
        try tap(app.buttons["archive.export"], app)
        let bar = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        guard bar.waitForExistence(timeout: 30) else { throw ProbeFailure.unexpectedPage }
        capture(app, "D10 actual system picker before local navigation")
        let local = app.cells.matching(identifier: "DOC.sidebar.item.我的iPhone")
        for step in 0..<2 {
            if local.count == 1 && local.firstMatch.isHittable { break }
            let back = bar.buttons.matching(NSPredicate(format: "identifier == %@ AND (label == %@ OR label == %@)", "BackButton", "iCloud云盘", "浏览"))
            guard back.count == 1, back.firstMatch.isHittable else {
                capture(app, "D10 no uniquely observed next picker back control")
                throw XCTSkip("Stop at the actual picker state; no Save, Cancel, More, or guessed back control.")
            }
            back.firstMatch.tap()
            capture(app, "D10 observed picker back step " + String(step + 1))
        }
        guard local.count == 1, local.firstMatch.isHittable else {
            throw XCTSkip("The actual On My iPhone sidebar cell is not uniquely available after at most two observed back steps.")
        }
        local.firstMatch.tap()
        capture(app, "D10 actual On My iPhone locations")
        let folder = app.cells.containing(.staticText, identifier: "Stillmint")
        if folder.count == 1, folder.firstMatch.isHittable {
            folder.firstMatch.tap()
            capture(app, "D10 actual local Stillmint folder before single Save")
        } else {
            capture(app, "D10 local root; Stillmint folder not uniquely exposed")
            throw ProbeFailure.unexpectedPage
        }
        guard bar.identifier == "FullDocumentManagerViewControllerNavigationBar", bar.staticTexts["Stillmint"].exists else { throw ProbeFailure.unexpectedPage }
        let expectedBase = String(approvedName.dropLast(4))
        let matchingNameFields = app.textFields.allElementsBoundByIndex.filter { field in
            guard let value = field.value as? String else { return false }
            return value == approvedName || value == expectedBase
        }
        guard matchingNameFields.count == 1 else { throw ProbeFailure.unexpectedPage }
        let save = bar.buttons.matching(labels(["保存", "Save"]))
        guard save.count == 1, save.firstMatch.isEnabled, save.firstMatch.isHittable else { throw ProbeFailure.unavailableControl }
        capture(app, "D10 actual local destination and unchanged approved filename")
        save.firstMatch.tap() // Exactly once. Never confirm replacement or another provider.
        let message = app.staticTexts["archive.exportMessage"]
        guard message.waitForExistence(timeout: 20), !bar.exists,
              message.label.contains(approvedName), message.label.hasPrefix("副本已保存") || message.label.hasPrefix("Copy saved:") else { throw ProbeFailure.unexpectedPage }
        capture(app, "D10 local copy success callback; owner must independently verify destination bytes")
        print("D10_LOCAL_COPY_SINGLE_SAVE_CALLBACK_RECEIVED")
        #endif
    }
    @MainActor func testD10SaveObservedLocalStillmintCopyExactlyOnce() throws {
        continueAfterFailure = false
        let bundle = Bundle(for: Self.self)
        guard let expectedName = bundle.object(forInfoDictionaryKey: "StillmintApprovedLocalCopyFilename") as? String,
              expectedName.hasSuffix(".zip"), !expectedName.contains("/"),
              bundle.object(forInfoDictionaryKey: "StillmintApprovedLocalCopyRootFilenameAbsent") as? Bool == true else { throw ProbeFailure.unexpectedPage }
        let app = XCUIApplication(bundleIdentifier: "com.upupdays.stillmint")
        guard app.state == .runningForeground else { throw ProbeFailure.unexpectedPage }
        defer { capture(app, "D10 current observed local save final state") }
        let root = app.otherElements.matching(identifier: "DOC.browsingRoot Source: com.apple.FileProvider.LocalStorage, Title: Stillmint")
        let bar = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        guard root.count == 1, bar.exists, app.alerts.count == 0,
              bar.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@", "BackButton", "我的iPhone")).count == 1,
              app.staticTexts["archive.filename"].label == expectedName else { throw ProbeFailure.unexpectedPage }
        let save = bar.buttons.matching(labels(["保存", "Save"]))
        guard save.count == 1, save.firstMatch.isHittable, save.firstMatch.isEnabled else { throw ProbeFailure.unavailableControl }
        capture(app, "D10 verified LocalStorage Stillmint destination before unique Save")
        save.firstMatch.tap()
        let message = app.staticTexts["archive.exportMessage"]
        guard message.waitForExistence(timeout: 20), !bar.exists,
              message.label.contains(expectedName), message.label.hasPrefix("副本已保存") || message.label.hasPrefix("Copy saved:") else { throw ProbeFailure.unexpectedPage }
        capture(app, "D10 actual local save success callback")
        print("D10_LOCAL_COPY_SAVED_ONCE_CALLBACK")
    }
    private func labels(_ values: [String]) -> NSPredicate { NSCompoundPredicate(orPredicateWithSubpredicates: values.map { NSPredicate(format: "label == %@", $0) }) }
    @MainActor private func title(_ app: XCUIApplication, _ names: [String]) throws {
        guard app.navigationBars.matching(NSPredicate(format: "identifier IN %@", names)).firstMatch.waitForExistence(timeout: 10) else { throw ProbeFailure.unexpectedPage }
    }
    @MainActor private func tap(_ element: XCUIElement, _ app: XCUIApplication) throws {
        for _ in 0..<14 {
            let top = app.navigationBars.firstMatch.frame.maxY + 8
            let tabs = app.tabBars.firstMatch
            let footer = app.staticTexts["archive.footerSelection"]
            let bottom = footer.exists ? footer.frame.minY - 12 : (tabs.exists ? tabs.frame.minY - 8 : app.frame.maxY - 30)
            if element.exists {
                if element.isHittable && element.isEnabled && element.frame.minY >= top && element.frame.maxY <= bottom { element.tap(); return }
                if element.frame.minY < top { app.swipeDown() }
                else if element.frame.maxY > bottom { app.swipeUp() }
                else { throw ProbeFailure.unavailableControl }
            } else { app.swipeUp() }
        }
        throw ProbeFailure.unavailableControl
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name + " private screenshot"; shot.lifetime = .keepAlways; add(shot)
        let tree = XCTAttachment(string: app.debugDescription); tree.name = name + " private AX"; tree.lifetime = .keepAlways; add(tree)
    }
    private enum ProbeFailure: Error { case unexpectedPage, unavailableControl }
}
