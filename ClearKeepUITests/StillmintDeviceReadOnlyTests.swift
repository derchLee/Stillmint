import XCTest

/// Explicitly selected physical-device transport probe. Navigation only.
/// Screenshots and accessibility trees remain private local XCTest attachments.
final class StillmintDeviceReadOnlyTests: XCTestCase {
    @MainActor func testDec05FinalOrdinaryBuildLiveAllowanceReadOnly() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Current physical installation only")
        #else
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.upupdays.stillmint")
        app.activate(); XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        let tabs = app.tabBars.firstMatch
        for (chinese, english) in [("设置", "Settings"), ("整理", "Organize")] {
            try openTab(in: tabs, chinese: chinese, english: english)
            app.swipeUp(); app.swipeUp()
            capture(app, name: "DEC05 ordinary Build15 live quota " + english)
            for (id, expected) in [("allowance.deletions", "94"), ("allowance.compressions", "16"), ("allowance.archives", "4")] {
                let value = app.staticTexts[id]
                XCTAssertTrue(value.exists)
                XCTAssertEqual(value.value as? String, expected)
                print("DEC05_FINAL_LIVE " + english + " " + id + "=" + (value.value as? String ?? "unavailable"))
            }
        }
        // Leave the installed app on Organize; no purchase, deletion, scan or fixture.
        #endif
    }
    @MainActor func testD00D01PhysicalReadOnlyCapacityAndTabs() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("This explicitly selected read-only probe requires a physical device.")
        #else
        continueAfterFailure = false
        let attributes = try FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
        let freeBytes = try XCTUnwrap(attributes[.systemFreeSize] as? NSNumber).int64Value
        let capacityBytes = try XCTUnwrap(attributes[.systemSize] as? NSNumber).int64Value
        XCTAssertGreaterThan(freeBytes, 0)
        XCTAssertGreaterThanOrEqual(capacityBytes, freeBytes)
        print("D00 physical data-volume capacityBytes=\(capacityBytes) freeBytes=\(freeBytes)")

        let app = XCUIApplication(bundleIdentifier: "com.upupdays.stillmint")
        // No launch(), launch arguments, environment overrides, reset, or termination.
        print("D01 appStateBeforeActivate=\(app.state.rawValue)")
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        capture(app, name: "D01 activated current page")
        let tabBar = app.tabBars.firstMatch
        XCTAssertTrue(tabBar.waitForExistence(timeout: 10), "Expected visible tabs; stop safely if another screen prevents navigation.")

        try openTab(in: tabBar, chinese: "记录", english: "History")
        capture(app, name: "D01 History tab")
        try openTab(in: tabBar, chinese: "设置", english: "Settings")
        capture(app, name: "D01 Settings tab")
        try openTab(in: tabBar, chinese: "整理", english: "Organize")
        capture(app, name: "D01 Organize tab restored")
        XCTAssertEqual(app.state, .runningForeground)
        print("D01 three-tab read-only navigation completed; app left active on Organize")
        #endif
    }

    @MainActor private func openTab(in tabBar: XCUIElement, chinese: String, english: String) throws {
        let button = tabBar.buttons.matching(NSPredicate(format: "label == %@ OR label == %@", chinese, english)).firstMatch
        guard button.waitForExistence(timeout: 5), button.isHittable else {
            XCTFail("Expected tab is absent or not hittable: \(english). No fallback coordinates used.")
            throw ReadOnlyProbeFailure.tabUnavailable
        }
        button.tap()
        XCTAssertTrue(button.isSelected, "Requested tab should become selected.")
    }

    @MainActor private func capture(_ app: XCUIApplication, name: String) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name + " private screenshot"; screenshot.lifetime = .keepAlways; add(screenshot)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = name + " private accessibility tree"; tree.lifetime = .keepAlways; add(tree)
    }
    private enum ReadOnlyProbeFailure: Error { case tabUnavailable }
}
