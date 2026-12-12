import AVKit
import SwiftUI
import UIKit
import XCTest
@testable import ClearKeep

@MainActor final class ReviewLayoutTests: XCTestCase {
    func testMinimalFlowIntentAllowanceAndOriginalRetentionAreVisible() async throws {
        for page in ["review-screenshots", "summary", "compression"] {
            let model = await DebugReviewFixture.preparedModel(page: page)
            let key = page == "summary" ? "summary.allowance" : page == "compression" ? "compression.retained" : "review.intent"
            try await withRefreshHost(DebugLayoutGallery.view(page: page, model: model), size: .accessibility5) { _, capture in
                let frame = try XCTUnwrap(capture.frames[key], "The flow's core safety/payment explanation must be rendered")
                XCTAssertGreaterThan(frame.height, 10)
                XCTAssertGreaterThan(frame.width, 200)
            }
        }
    }
    func testSelectedToSummaryRendersEveryCategoryEmptySingleAndMultipleWithoutDeleting() async throws {
        for category in [MediaCategory.screenshots, .screenRecordings, .largeVideos, .exactDuplicates, .similar] {
            for requestedCount in [0, 1, 2] {
                let model = await DebugReviewFixture.preparedModel(page: "map")
                model.beginReview(category: category)
                let choices = model.items(in: category).filter { model.canMarkForDeletion(identifier: $0.id) }.prefix(requestedCount)
                for item in choices { model.toggle(identifier: item.id) }
                let selectedBefore = model.selectedIdentifiers
                let bytesBefore = model.selectedBytes
                XCTAssertEqual(selectedBefore.count, choices.count, "\(category)/\(requestedCount)")
                XCTAssertEqual(model.deletionPlanIdentifiers, selectedBefore)
                model.path.append(.summary)
                try renderSelectionSummary(model)
                XCTAssertEqual(model.selectedIdentifiers, selectedBefore)
                XCTAssertEqual(model.selectedBytes, bytesBefore)
                XCTAssertEqual(model.deleteOutcome.deleted.count, 0, "Merely entering summary must never delete")
            }
        }
    }

    func testSummaryRendersSafelyAfterLimitedScopeAndSelectedAssetDisappears() async throws {
        let model = await DebugReviewFixture.preparedModel(page: "map")
        let library = try XCTUnwrap(model.photoLibrary as? DebugFixtureLibrary)
        library.access = .limited
        model.refreshPhotoLibrary()
        for _ in 0..<1000 { if !model.isScanning { break }; await Task.yield() }
        model.beginReview(category: .screenshots)
        model.toggle(identifier: "screen")
        model.toggle(identifier: "screen-2")
        XCTAssertEqual(model.selectedIdentifiers.count, 2)
        library.items.removeAll { $0.id == "screen" }
        XCTAssertFalse(model.validateSelection(), "Removed assets must invalidate confirmation instead of assuming they exist")
        XCTAssertTrue(model.libraryChanged)
        XCTAssertEqual(model.selectedIdentifiers, ["screen-2"])
        XCTAssertFalse(model.deletionPlanIdentifiers.contains("screen"))
        model.path.append(.summary)
        try renderSelectionSummary(model)
        XCTAssertTrue(model.libraryChanged)
        XCTAssertEqual(model.deleteOutcome.deleted.count, 0)
    }

    private func renderSelectionSummary(_ model: AppModel) throws {
        let controller = UIHostingController(rootView: NavigationStack { SummaryView(model: model) })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 844))
        window.rootViewController = controller; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.frame = window.bounds; controller.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: controller.view.bounds).image { _ in
            controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
        }
        XCTAssertGreaterThan(try XCTUnwrap(image.pngData()).count, 1_000, "Real summary hosting must draw, not skip the body")
    }

    func testAccessibilityCompressionEntryHasViewportSizedActionAndSeparateFullWidthExplanation() async throws {
        let model = await DebugReviewFixture.preparedModel(page: "map")
        try await withRefreshHost(StorageMapView(model: model), size: .accessibility5) { _, capture in
            let action = try XCTUnwrap(capture.frames["storageMap.compression.action"])
            let explanation = try XCTUnwrap(capture.frames["storageMap.compression.description"], "Originals/free allowance/preview explanation must remain present, not be deleted to fit")
            XCTAssertGreaterThan(action.width, 300)
            XCTAssertGreaterThanOrEqual(action.height, 44)
            XCTAssertLessThanOrEqual(action.height, 659, "Action must fit the actual AX5 scroll viewport, rather than requiring a weakened visibility assertion")
            XCTAssertGreaterThan(explanation.width, 300, "Long explanation must use the full card width, not the narrow side of an icon")
            XCTAssertGreaterThan(explanation.height, 44)
            XCTAssertGreaterThanOrEqual(explanation.minY, action.maxY - 1)
        }
    }

    func testLayoutProbeCollectionIsOptInAndExplicitHostingStillMeasuresRealFrames() async throws {
        for enabled in [false, true] {
            let capture = FrameCapture()
            let measured = Text("First-party layout diagnostic")
                .frame(width: 120, height: 60).layoutProbe("mode.contract")
                .onPreferenceChange(LayoutFramesKey.self) { frames in Task { @MainActor in capture.frames = frames } }
            let root = enabled ? AnyView(measured.environment(\.layoutProbeCollectionEnabled, true)) : AnyView(measured)
            let controller = UIHostingController(rootView: root)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 844))
            window.rootViewController = controller; window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            controller.view.frame = window.bounds; controller.view.layoutIfNeeded()
            for _ in 0..<10 {
                await Task.yield()
                try await Task.sleep(for: .milliseconds(20))
                if enabled && capture.frames["mode.contract"] != nil { break }
            }
            if enabled {
                let frame = try XCTUnwrap(capture.frames["mode.contract"], "Opt-in must continue measuring, not turn all assertions into empty-set passes")
                XCTAssertEqual(frame.width, 120, accuracy: 0.5)
                XCTAssertEqual(frame.height, 60, accuracy: 0.5)
            } else {
                XCTAssertTrue(capture.frames.isEmpty, "Normal Debug/UI launches must not create geometry diagnostics")
            }
        }
    }

    func testRefreshWideShortHostingRendersFourKeyPagesAndRecordsSystemMotionSetting() async throws {
        // Hosting stress only: the shipped app remains portrait-only.
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("stillmint-ui-wide-short-20261105")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        print("REFRESH_WIDE_SHORT_DIRECTORY \(output.path)")
        print("REFRESH_SYSTEM_REDUCE_MOTION \(UIAccessibility.isReduceMotionEnabled)")
        for page in ["map", "review-screenshots", "summary", "compression"] {
            let model = await DebugReviewFixture.preparedModel(page: page)
            let capture = FrameCapture()
            let content = DebugLayoutGallery.view(page: page, model: model)
                .environment(\.layoutProbeCollectionEnabled, true)
                .preferredColorScheme(.dark)
                .onPreferenceChange(LayoutFramesKey.self) { frames in Task { @MainActor in capture.frames = frames } }
            let controller = UIHostingController(rootView: content)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 844, height: 375))
            window.rootViewController = controller; window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            controller.view.frame = window.bounds; controller.view.layoutIfNeeded()
            for _ in 0..<20 {
                if !capture.frames.isEmpty { break }
                await Task.yield()
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertFalse(capture.frames.isEmpty, "Actual production layout must render: \(page)")
            assertHorizontalFrames(capture.frames, width: 844, context: "wide-short \(page)")
            try snapshot(controller, to: output.appendingPathComponent("\(page)-top.png"))
            if let scroll = findScrollView(controller.view) {
                scroll.setContentOffset(CGPoint(x: 0, y: max(0, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)), animated: false)
                controller.view.layoutIfNeeded()
                await Task.yield()
                try await Task.sleep(for: .milliseconds(40))
                assertHorizontalFrames(capture.frames, width: 844, context: "wide-short bottom \(page)")
                try snapshot(controller, to: output.appendingPathComponent("\(page)-bottom.png"))
            }
        }
    }

    func testEmptyHomeShowsRunningFailedAndPausedScanStatesInsteadOfFalseCompletion() async throws {
        for state in [ScanState.running, .failed, .paused] {
            let library = RefreshScanLibrary(outcome: state)
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("UIRefreshScan-" + UUID().uuidString)
            let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library,
                store: StoreService(ledger: FakeQuotaLedger(), liveEntitlements: false),
                reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore(),
                rulesStore: FileProtectionRulesStore(url: directory.appendingPathComponent("rules.json")),
                activityStore: FileActivityStore(url: directory.appendingPathComponent("activity.json")),
                albumSnapshotProvider: { .init(fullAccess: true) },
                compressionService: VideoCompressionService(operations: FileCompressionOperationStore(directory: directory.appendingPathComponent("compression")), quota: MemoryCompressionQuotaLedger()))
            model.startScan()
            for _ in 0..<30 {
                if library.started && model.scanState == state { break }
                await Task.yield()
            }
            XCTAssertTrue(library.started)
            XCTAssertEqual(model.scanState, state, "Fixture must drive the real model transition")
            try await withRefreshHost(StorageMapView(model: model), size: .large) { _, capture in
                XCTAssertNotNil(capture.frames["storageMap.scanStatus"], "Empty home must visibly explain \(state), not claim the scan completed")
                XCTAssertNotNil(capture.frames["storageMap.rescan"], "Running/failed/paused must retain the corresponding scan action")
                XCTAssertNil(capture.frames["storageMap.empty"], "No-matches empty state is only truthful after completed scanning")
            }
            library.finish()
            await Task.yield()
        }
    }

    func testDashboardShowsRecommendedActionOrResumeButNotBoth() async throws {
        let model = await DebugReviewFixture.preparedModel(page: "map")
        XCTAssertFalse(model.recommendations.isEmpty, "Fixture must exercise an actual recommendation")
        try await withRefreshHost(StorageMapView(model: model), size: .large) { _, capture in
            let action = try XCTUnwrap(capture.frames["storageMap.recommended"])
            XCTAssertGreaterThanOrEqual(action.height, 44)
            XCTAssertNil(capture.frames["storageMap.resumeReview"])
        }
        model.beginReview(category: .screenshots)
        XCTAssertNotNil(model.resumeReviewOffer, "Persisted progress must drive the resume CTA")
        try await withRefreshHost(StorageMapView(model: model), size: .large) { _, capture in
            let action = try XCTUnwrap(capture.frames["storageMap.resumeReview"])
            XCTAssertGreaterThanOrEqual(action.height, 44)
            XCTAssertNil(capture.frames["storageMap.recommended"])
        }
        XCTAssertTrue(model.selectedIdentifiers.isEmpty)
    }

    func testRefreshPrimaryPaletteUsesApprovedOriginalMintInBothAppearances() {
        for (style, expected) in [(UIUserInterfaceStyle.light, [17.0, 102, 77]), (.dark, [125.0, 225, 183])] {
            let color = UIColor(CKColor.focus).resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            XCTAssertTrue(color.getRed(&r, green: &g, blue: &b, alpha: &a))
            for (actual, target) in zip([r, g, b], expected) {
                XCTAssertEqual(Double(actual) * 255, target, accuracy: 0.6, "Approved original mint palette, not the old blue action theme")
            }
        }
    }

    func testMinimalHomeTaskRowsAndChildCategoriesRemainReadableAtBothTextSizes() async throws {
        for size in [DynamicTypeSize.large, .accessibility5] {
            let model = await DebugReviewFixture.preparedModel(page: "map")
            try await withRefreshHost(StorageMapView(model: model), size: size) { _, capture in
                for id in ["storageMap.photos.action", "storageMap.videos.action", "storageMap.compression.action"] {
                    let frame = try XCTUnwrap(capture.frames[id], "All three task entries must be actual native controls")
                    XCTAssertGreaterThan(frame.width, 300)
                    XCTAssertGreaterThanOrEqual(frame.height, 44)
                    XCTAssertGreaterThanOrEqual(frame.minX, -0.5)
                    XCTAssertLessThanOrEqual(frame.maxX, 375.5)
                }
                XCTAssertFalse(capture.frames.keys.contains { $0.hasPrefix("storageMap.category.") }, "Categories must not compete with the three homepage jobs")
            }
            try await withRefreshHost(CategoryCatalogView(model: model, videos: false), size: size) { controller, capture in
                var measured = capture.frames.filter { $0.key.hasPrefix("storageMap.category.") }
                // Grid cards are lazy; at AX5 the introduction can occupy the viewport.
                // Verify all categories by native scrolling rather than requiring offscreen views.
                for _ in 0..<20 where measured.count < 3 {
                    let scroll = try XCTUnwrap(self.findScrollView(controller.view))
                    let maximum = max(0, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                    scroll.setContentOffset(CGPoint(x: 0, y: min(maximum, max(0, scroll.contentOffset.y) + scroll.bounds.height * 0.45)), animated: false)
                    controller.view.layoutIfNeeded()
                    try await Task.sleep(for: .milliseconds(80))
                    measured.merge(capture.frames.filter { $0.key.hasPrefix("storageMap.category.") }, uniquingKeysWith: { _, current in current })
                }
                let frames = measured.values
                XCTAssertEqual(frames.count, 3, "All photo categories must remain reachable in the lazy child catalog")
                for frame in frames {
                    XCTAssertGreaterThan(frame.width, size.isAccessibilitySize ? 300 : 150)
                    XCTAssertGreaterThanOrEqual(frame.height, 44)
                    XCTAssertGreaterThanOrEqual(frame.minX, -0.5)
                    XCTAssertLessThanOrEqual(frame.maxX, 375.5)
                }
            }
            XCTAssertTrue(model.selectedIdentifiers.isEmpty, "Presenting tasks and categories must not preselect media")
        }
    }

    func testRefreshAccessibilityReviewMovesSelectionIntoScrollBodyWithoutPinnedTray() async throws {
        for size in [DynamicTypeSize.large, .accessibility5] {
            let model = await DebugReviewFixture.preparedModel(page: "review-screenshots")
            try await withRefreshHost(ReviewView(model: model, category: .screenshots), size: size) { controller, capture in
                if size.isAccessibilitySize {
                    XCTAssertNil(capture.frames["review.footer"], "AX5 must not reserve a fixed selection tray that consumes the media viewport")
                    let scroll = try XCTUnwrap(self.findScrollView(controller.view))
                    scroll.setContentOffset(CGPoint(x: 0, y: max(0, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)), animated: false)
                    controller.view.layoutIfNeeded()
                    for _ in 0..<15 {
                        // The inline panel already exists below the fold. Await its
                        // post-scroll preference frame, not its initial existence.
                        if let frame = capture.frames["review.selection.inline"], frame.maxY <= 844.5 { break }
                        await Task.yield()
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    let inline = try XCTUnwrap(capture.frames["review.selection.inline"], "AX summary and action must be in the real scroll content, not merely removed")
                    let complete = try XCTUnwrap(capture.frames["review.completeBatch"])
                    XCTAssertGreaterThanOrEqual(inline.minY, complete.maxY - 1)
                    XCTAssertLessThanOrEqual(inline.maxY, 844.5, "Scroll-to-bottom must make the complete action panel reachable")
                    XCTAssertGreaterThan(inline.height, 44)
                } else {
                    XCTAssertNotNil(capture.frames["review.footer"], "Normal text keeps the short safe-area selection tray")
                    XCTAssertNil(capture.frames["review.selection.inline"], "Selection panel must not be duplicated across body and fixed tray")
                }
                XCTAssertTrue(model.selectedIdentifiers.isEmpty)
            }
        }
    }

    private func withRefreshHost<V: View>(_ content: V, size: DynamicTypeSize, check: (UIHostingController<AnyView>, FrameCapture) async throws -> Void) async throws {
        let capture = FrameCapture()
        let root = AnyView(content.environment(\.dynamicTypeSize, size).preferredColorScheme(.dark)
            .environment(\.layoutProbeCollectionEnabled, true)
            .onPreferenceChange(LayoutFramesKey.self) { frames in Task { @MainActor in capture.frames = frames } })
        let controller = UIHostingController(rootView: root)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        // Await a rendered layout, rather than treating compilation as the RED contract.
        for _ in 0..<20 {
            if !capture.frames.isEmpty { break }
            await Task.yield()
            try await Task.sleep(for: .milliseconds(20))
        }
        try await check(controller, capture)
    }

    func testLoadedMediaAndActionsStayInsideReviewViewportAtPhoneWidths() async throws {
        for width in [375.0, 390.0, 440.0] {
            for category in [MediaCategory.screenshots, .largeVideos, .similar] {
                try await verifyReview(width: width, category: category, textSize: .large, colorScheme: .light)
            }
        }
    }

    func testAccessibilityTextAndDarkModeKeepLoadedMediaInsideViewport() async throws {
        for category in [MediaCategory.screenshots, .largeVideos, .similar] {
            try await verifyReview(width: 375, category: category, textSize: .accessibility5, colorScheme: .dark)
        }
    }

    func testPrimaryButtonForegroundMeetsContrastInBothAppearances() {
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            let background = luminance(UIColor(CKColor.focus).resolvedColor(with: traits))
            let foreground = luminance(UIColor(CKColor.onFocus).resolvedColor(with: traits))
            XCTAssertGreaterThanOrEqual((max(background, foreground) + 0.05) / (min(background, foreground) + 0.05), 4.5)
        }
    }

    func testAllProductionPagesRenderAtPhoneWidthsAndAccessibilitySize() async throws {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("clearkeep-layout-matrix-20261018")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        print("LAYOUT_MATRIX_DIRECTORY \(output.path)")
        for (width, size, scheme) in [(375.0, DynamicTypeSize.large, ColorScheme.light), (390.0, .large, .light), (440.0, .large, .light), (375.0, .accessibility5, .dark)] {
            for page in DebugLayoutGallery.pages {
                let model = await DebugReviewFixture.preparedModel(page: page)
                let capture = FrameCapture()
                let content = DebugLayoutGallery.view(page: page, model: model)
                    .environment(\.dynamicTypeSize, size).preferredColorScheme(scheme)
                    .environment(\.layoutProbeCollectionEnabled, true)
                    .onPreferenceChange(LayoutFramesKey.self) { frames in Task { @MainActor in capture.frames = frames } }
                let controller = UIHostingController(rootView: content)
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 844))
                window.rootViewController = controller; window.makeKeyAndVisible()
                defer { window.isHidden = true; window.rootViewController = nil }
                controller.view.frame = window.bounds; controller.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(180))
                controller.view.layoutIfNeeded()
                if page == "preview-video" {
                    // The cold AVAssetWriter fixture + SwiftUI .task may outlive the initial layout.
                    // Await the actual player surface, not a longer unconditional screenshot delay.
                    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                    while capture.frames["preview.player"].map({ $0.width > 0 && $0.height >= 180 }) != true && ContinuousClock.now < deadline {
                        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
                        try await Task.sleep(for: .milliseconds(10))
                    }
                }
                let prefix = "\(Int(width))-\(size == .accessibility5 ? "AX5-dark" : "normal-light")-\(page)"
                try snapshot(controller, to: output.appendingPathComponent(prefix + "-top.png"))
                assertHorizontalFrames(capture.frames, width: width, context: prefix)
                if page == "preview-video" {
                    let player = try XCTUnwrap(capture.frames["preview.player"], "A real playable fixture must create the player surface")
                    XCTAssertGreaterThanOrEqual(player.height, 180)
                }
                if let scroll = findScrollView(controller.view) {
                    let offset = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                    scroll.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
                    controller.view.layoutIfNeeded(); try await Task.sleep(for: .milliseconds(70))
                    try snapshot(controller, to: output.appendingPathComponent(prefix + "-bottom.png"))
                    assertHorizontalFrames(capture.frames, width: width, context: prefix + " bottom")
                    if let complete = capture.frames["review.completeBatch"], let footer = capture.frames["review.footer"] {
                        XCTAssertLessThanOrEqual(complete.maxY, footer.minY + 1, "Complete Batch must remain reachable above the tray: \(prefix)")
                    }
                }
            }
        }
    }

    private func luminance(_ color: UIColor) -> Double {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        func linear(_ value: CGFloat) -> Double { let d = Double(value); return d <= 0.04045 ? d / 12.92 : pow((d + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }
    private func findScrollView(_ view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView { return scroll }
        for child in view.subviews { if let found = findScrollView(child) { return found } }
        return nil
    }
    private func snapshot<V: View>(_ controller: UIHostingController<V>, to url: URL) throws {
        let image = UIGraphicsImageRenderer(bounds: controller.view.bounds).image { _ in controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true) }
        try XCTUnwrap(image.pngData()).write(to: url)
    }
    private func assertHorizontalFrames(_ frames: [String: CGRect], width: Double, context: String) {
        for (id, frame) in frames {
            XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(context) \(id): \(frame)")
            XCTAssertLessThanOrEqual(frame.maxX, width + 0.5, "\(context) \(id): \(frame)")
        }
    }

    private func verifyReview(width: Double, category: MediaCategory, textSize: DynamicTypeSize, colorScheme: ColorScheme) async throws {
        let model = DebugReviewFixture.makeModel()
        for _ in 0..<1000 { if !model.isScanning { break }; await Task.yield() }
        model.beginReview(category: category)
        let capture = FrameCapture()
        let content: AnyView
        if [.exactDuplicates, .similar, .exactDuplicateVideos, .similarVideos].contains(category), let group = model.items(in: category).compactMap(\.duplicateGroup).first {
            content = AnyView(GroupCandidateView(model: model, groupID: group))
        } else { content = AnyView(ReviewView(model: model, category: category)) }
        let root = content
            .environment(\.dynamicTypeSize, textSize).preferredColorScheme(colorScheme)
            .environment(\.layoutProbeCollectionEnabled, true)
            .onPreferenceChange(LayoutFramesKey.self) { frames in Task { @MainActor in capture.frames = frames } }
        let controller = UIHostingController(rootView: root)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        // Large text can put the lazy media grid below the introductory copy.
        // Exercise the real scroll view before requiring actual media geometry;
        // retain the nonempty, square and horizontal-bounds checks below.
        var frames = capture.frames
        for _ in 0..<10 where !frames.keys.contains(where: { $0.hasPrefix("preview.") }) {
            let scroll = try XCTUnwrap(findScrollView(controller.view), "Media must remain reachable through native scrolling")
            let maximum = max(0, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
            scroll.setContentOffset(CGPoint(x: 0, y: min(maximum, max(0, scroll.contentOffset.y) + scroll.bounds.height * 0.45)), animated: false)
            controller.view.layoutIfNeeded()
            await Task.yield()
            try await Task.sleep(for: .milliseconds(80))
            frames.merge(capture.frames, uniquingKeysWith: { _, current in current })
        }
        XCTAssertFalse(frames.isEmpty, "Actual SwiftUI layout must be measured")
        let media = frames.filter { $0.key.hasPrefix("preview.") }
        XCTAssertFalse(media.isEmpty, "Loaded thumbnail frames must exist")
        for (id, frame) in media { XCTAssertEqual(frame.width, frame.height, accuracy: 1, "\(id) must remain square after the image loads") }
        for (id, frame) in frames {
            XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(category) \(width) \(textSize) \(id) starts off-screen: \(frame)")
            XCTAssertLessThanOrEqual(frame.maxX, width + 0.5, "\(category) \(width) \(textSize) \(id) overflows: \(frame)")
        }
    }
}

@MainActor private final class FrameCapture { var frames: [String: CGRect] = [:] }

/// No Photos access or personal media: drives actual AppModel scan transitions.
@MainActor private final class RefreshScanLibrary: PhotoLibraryServing {
    let outcome: ScanState
    var started = false
    var access: LibraryAccess = .full
    let unavailableAssetCount = 0
    private var continuation: CheckedContinuation<Void, Never>?
    init(outcome: ScanState) { self.outcome = outcome }
    func refreshAccess() {}
    func requestAccess() async -> LibraryAccess { access }
    func manageAccess() {}
    func scanIncrementally(progress: @escaping (Int, Int) -> Void) async throws -> [ClearKeep.LibraryItem] {
        started = true
        progress(0, 3)
        if outcome == .failed { throw NSError(domain: "SyntheticScan", code: 1) }
        if outcome == .paused { throw CancellationError() }
        await withCheckedContinuation { continuation = $0 }
        return []
    }
    func finish() { continuation?.resume(); continuation = nil }
    func thumbnail(identifier: String, targetSize: CGSize) async -> UIImage? { nil }
    func image(identifier: String) async -> UIImage? { nil }
    func playerItem(identifier: String) async -> AVPlayerItem? { nil }
    func existingIdentifiers(_ identifiers: Set<String>) -> Set<String> { [] }
    func delete(identifiers: Set<String>) async throws { XCTFail("UI scan test must never delete media") }
}
