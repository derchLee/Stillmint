import SwiftUI

struct RootView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        #if DEBUG
        if Bundle.main.bundleIdentifier == "com.upupdays.stillmint.deviceqap0" {
            // UIKit navigation chrome must receive a smaller container, not an
            // overlapping SwiftUI safe-area overlay above the outer TabView.
            VStack(spacing: 0) {
                QAContextBanner().fixedSize(horizontal: false, vertical: true)
                content
            }
        } else { content }
        #else
        content
        #endif
    }

    private var content: some View {
        Group {
            if model.finishedOnboarding { MainTabs(model: model) }
            else { WelcomeView(model: model) }
        }
    }
}

/// Exact QA bundle only. This is a label, never a capability or permission grant.
struct QAContextBanner: View {
    var body: some View {
        #if DEBUG
        if Bundle.main.bundleIdentifier == "com.upupdays.stillmint.deviceqap0" {
            VStack(alignment: .leading, spacing: 4) {
                Label(L10n.text("Read-only QA: synthetic media only."), systemImage: "testtube.2").font(.subheadline.bold())
                Text(L10n.text("This test app does not read your personal photo library.")).font(.caption)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                .foregroundStyle(CKColor.ink).background(CKColor.keepSurface)
                .accessibilityElement(children: .combine).accessibilityIdentifier("qa.readOnlyNotice")
        }
        #endif
    }
}

struct AllowanceSummaryView: View {
    @ObservedObject var model: AppModel
    var showsUnlockAction = true
    @State private var showsPurchase = false
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            if model.hasUnlimitedAccess {
                Label(L10n.text("Unlimited access"), systemImage: "checkmark.seal").font(.headline)
                    .accessibilityIdentifier("allowance.unlimited")
            } else {
                Text(L10n.text("Free remaining")).font(.headline)
                balanceRow("Free deletions remaining", count: model.store.remainingFreeDeletionItems, id: "allowance.deletions")
                balanceRow("Free video compressions remaining", count: model.compressionService.remainingFreeExports, id: "allowance.compressions")
                balanceRow("Free ZIP archives remaining", count: model.archiveAllowance.remaining, id: "allowance.archives")
                Text(L10n.text("Lifetime totals. No automatic charges.")).font(.footnote).foregroundStyle(CKColor.secondary)
                if showsUnlockAction, model.store.remainingFreeDeletionItems != nil, model.compressionService.remainingFreeExports != nil {
                    Button(L10n.text("View permanent unlock")) { showsPurchase = true }
                        .frame(minHeight: 44).accessibilityIdentifier("allowance.unlock")
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain).accessibilityIdentifier("allowance.summary")
            .layoutProbe("allowance.summary")
            .onAppear { model.archiveAllowance.refresh() }
            .sheet(isPresented: $showsPurchase) { PurchaseView(store: model.store) }
    }
    @ViewBuilder private func balanceRow(_ label: String, count: Int?, id: String) -> some View {
        if let count {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(L10n.text(label)).foregroundStyle(CKColor.secondary).accessibilityHidden(true)
                Spacer(minLength: 0)
                Text(count.formatted()).monospacedDigit().fontWeight(.semibold)
                    .accessibilityLabel(L10n.text(label)).accessibilityValue(Text(count.formatted())).accessibilityIdentifier(id)
            }.font(.subheadline)
        } else {
            Text(L10n.text("Free allowance could not be verified")).font(.subheadline).foregroundStyle(CKColor.secondary)
                .accessibilityLabel(L10n.text(label)).accessibilityValue(L10n.text("Free allowance could not be verified")).accessibilityIdentifier(id)
        }
    }
}

struct WelcomeView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        NavigationStack(path: $model.path) {
            ScrollView { VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 16) {
                    CKIconBadge(symbol: "photo.stack")
                    Text(L10n.text("Organize photos and videos")).font(.title2.bold())
                    Text(L10n.text("Find duplicates and make smaller videos. You choose what to remove."))
                    Text(L10n.text("Your iPhone will ask which photos and videos to share. You can choose just a few."))
                        .font(.subheadline).foregroundStyle(CKColor.secondary)
                }
                if model.access == .denied {
                    Label(L10n.text("Photo access is off."), systemImage: "exclamationmark.triangle")
                }
                Button {
                    if model.access == .denied { model.managePhotoAccess() }
                    else { Task { await model.beginPhotoReview() } }
                } label: {
                    if model.isRequestingPhotoAccess { ProgressView().tint(CKColor.onFocus).accessibilityLabel(L10n.text("Requesting photo access")) }
                    else { Text(model.access == .denied ? L10n.text("Open Settings") : L10n.text("Start organizing")) }
                }.buttonStyle(PrimaryButtonStyle()).disabled(model.isRequestingPhotoAccess).accessibilityIdentifier("onboarding.continue")
                VStack(alignment: .leading, spacing: 10) {
                    Text(L10n.text("Free to start")).font(.headline)
                    Text(L10n.text("Scan and preview for free. Delete 100 items, successfully compress 20 videos and create 5 ZIP archives free, with no size or duration limits."))
                    Text(L10n.text("No subscription or recurring charge.")).foregroundStyle(CKColor.secondary)
                    Text(L10n.text("Allowances are lifetime totals. Supported formats, available storage and protection rules still apply.")).foregroundStyle(CKColor.secondary)
                }.font(.subheadline)
                PrivacyPill()
            }.padding(20) }
            .navigationDestination(for: AppRoute.self) { route in
                switch route { case .permission: PermissionView(model: model); case .scan: ScanView(model: model); default: EmptyView() }
            }
        }.ckScreen()
    }
}

struct PermissionView: View {
    @ObservedObject var model: AppModel
    var body: some View { ScrollView { VStack(alignment: .leading, spacing: 20) {
        Text(L10n.text("Choose what Stillmint can review")).font(.title2.bold())
        Text(L10n.text("Find duplicates and make smaller videos. You choose what to remove."))
        Text(L10n.text("Photo analysis stays on this iPhone. Limited Access works; Full Access lets you review more of your library.")).font(.subheadline).foregroundStyle(CKColor.secondary)
        if model.access == .denied {
            Label(L10n.text("Photo access is off."), systemImage: "exclamationmark.triangle")
            Button(L10n.text("Open Settings")) { model.managePhotoAccess() }.buttonStyle(PrimaryButtonStyle()).accessibilityIdentifier("permission.openSettings")
        } else {
            Button { Task { await model.beginPhotoReview() } } label: {
                if model.isRequestingPhotoAccess { ProgressView().tint(CKColor.onFocus).accessibilityLabel(L10n.text("Requesting photo access")) } else { Text(L10n.text("Choose Photo Access")) }
            }.buttonStyle(PrimaryButtonStyle()).disabled(model.isRequestingPhotoAccess).accessibilityIdentifier("permission.chooseAccess")
        }
        Button(L10n.text("Not Now")) { model.path.removeAll() }.frame(minHeight: 44).accessibilityHint(L10n.text("Returns to the welcome screen without requesting access"))
    }.padding(20) }.ckScreen().navigationTitle(L10n.text("Photo access")).navigationBarTitleDisplayMode(.inline) }
}

struct ScanView: View {
    @ObservedObject var model: AppModel
    var body: some View { ScrollView { VStack(alignment: .leading, spacing: 20) {
        Text(model.scanState == .paused ? L10n.text("Scan paused") : model.scanState == .complete ? L10n.text("Review candidates are ready") : L10n.text("Finding items to organize…")).font(.title2.bold())
        ProgressView(value: Double(model.scanAnalyzed), total: Double(max(model.scanTotal, 1)))
        ScanCoverageDisclosure(model: model, showDetails: false)
        if model.scanState == .failed { Label(L10n.text("The scan stopped. Retry when you’re ready."), systemImage: "exclamationmark.triangle") }
        if model.scanState == .running {
            Button(L10n.text("Pause Scan")) { model.pauseScan() }.buttonStyle(PrimaryButtonStyle())
        } else if model.scanState == .complete {
            Button(L10n.text("Review Results")) { model.path.removeAll(); model.finishedOnboarding = true }.buttonStyle(PrimaryButtonStyle()).accessibilityIdentifier("scan.reviewResults")
        } else {
            Button(model.scanState == .paused ? L10n.text("Resume Scan") : L10n.text("Start On-device Scan")) { model.startScan() }.buttonStyle(PrimaryButtonStyle()).accessibilityIdentifier("scan.start")
        }
        DisclosureGroup(L10n.text("Scan details")) { ScanCoverageDisclosure(model: model) }
    }.padding(20) }.ckScreen().navigationTitle(L10n.text("On-device scan")).navigationBarTitleDisplayMode(.inline) }
}

struct ScanCoverageDisclosure: View {
    @ObservedObject var model: AppModel
    var showDetails = true
    var body: some View { VStack(alignment: .leading, spacing: 8) {
        Text(scopeMessage).accessibilityIdentifier("scan.scope")
        if !showDetails {
            Text(L10n.text("Content checks are partial.")).accessibilityIdentifier("scan.partialSummary")
        } else if let coverage = model.scanCoverage {
            Text(coverage.metadataSummary).accessibilityIdentifier("scan.metadataCoverage")
            Text(coverage.contentSummary).accessibilityIdentifier("scan.contentCoverage")
        } else {
            Text(L10n.text("Content checks are partial. Exact duplicate checking is limited to up to 500 new metadata-matched photos per scan; results are not a complete library analysis.")).accessibilityIdentifier("scan.contentCoverage")
        }
    }.font(.subheadline).foregroundStyle(CKColor.secondary) }
    private var scopeMessage: String {
        switch model.access {
        case .limited: L10n.text("Limited Photo Access: only photos and videos you allowed are included. Other library items are not analyzed.")
        case .full: L10n.text("These are suggestions from your photo library.")
        case .denied: L10n.text("Photo access is off. Grant access before reviewing current results.")
        case .notDetermined: L10n.text("Photo access has not been granted. Nothing outside your permission will be analyzed.")
        }
    }
}

struct DeepScanSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ScrollView { VStack(alignment: .leading, spacing: 20) {
                QAContextBanner()
                DeepScanPanel(model: model)
            }.padding(20) }.ckScreen().navigationTitle(L10n.text("Deep scan")).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("Close")) { dismiss() }.accessibilityIdentifier("deepScan.close")
                } }
        }.onAppear {
            if model.deepScanProgress == nil {
                model.prepareDeepScan()
            }
        }.onDisappear {
            if model.deepScanProgress?.phase == .preparing { model.cancelDeepScan() }
        }
    }
}

struct DeepScanPanel: View {
    @ObservedObject var model: AppModel
    @AppStorage("stillmint.localVisionDiagnosticsEnabled") private var localVisualDiagnostics = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("Check more items available on this iPhone. No iCloud downloads. Keep Stillmint open while it runs."))
            Text(L10n.text("Nothing is selected automatically.")).font(.subheadline).foregroundStyle(CKColor.secondary)
            Text(L10n.text("Deep scan compares photos across capture times. Similar videos must have nearly the same length and framing; clips over 10 minutes, trimmed or cropped clips are outside this check.")).font(.caption).foregroundStyle(CKColor.secondary).accessibilityIdentifier("deepScan.scope")
            Text(L10n.text("Screenshots are organized separately.")).font(.caption).foregroundStyle(CKColor.secondary).accessibilityIdentifier("deepScan.screenshots")
            Text(L10n.text("Quick checks use nearby capture times. Run a deep scan to compare more photos.")).font(.caption).foregroundStyle(CKColor.secondary)
            if let progress = model.deepScanProgress {
                Text(L10n.text(progress.statusKey)).font(.headline).accessibilityIdentifier("deepScan.status")
                if let reason = progress.reviewReason {
                    Text(L10n.text(reason)).font(.subheadline).foregroundStyle(CKColor.secondary).accessibilityIdentifier("deepScan.reviewReason")
                }
                if progress.totalKnown {
                    Text(L10n.text("Check totals may count the same photo or video more than once.")).font(.caption).foregroundStyle(CKColor.secondary)
                    HStack(alignment: .firstTextBaseline) {
                        Text(L10n.text("Checked")).accessibilityHidden(true)
                        Spacer(minLength: 8)
                        Text(progress.checked.formatted()).accessibilityLabel(L10n.text("Checked")).accessibilityValue(Text(progress.checked.formatted())).accessibilityIdentifier("deepScan.checked")
                    }
                    LabeledContent(L10n.text("Pending"), value: progress.pending.formatted())
                    if let pending = progress.comparisonPending, pending > 0 {
                        LabeledContent(L10n.text("Comparing photos and videos"), value: pending.formatted()).accessibilityIdentifier("deepScan.comparing")
                    }
                    if let count = progress.explanation?.unsupportedOriginalPhotos, count > 0 {
                        Text(L10n.format("Photos that cannot be checked for identical original files: %d", count))
                            .accessibilityIdentifier("deepScan.unsupportedOriginalPhotos")
                        Text(L10n.text("We cannot currently confirm whether these photos have identical original files."))
                            .font(.caption).foregroundStyle(CKColor.secondary)
                        Text(L10n.text(progress.phase == .completed && progress.explanation?.similarPhotosComplete == true
                            ? "Similar-photo checks are complete. Your original photos are unchanged."
                            : progress.phase == .completed
                                ? "These photos can still be checked for similar pictures. The check has ended. Your original photos are unchanged."
                                : "These photos can still be checked for similar pictures. Your original photos are unchanged."))
                            .font(.caption).foregroundStyle(CKColor.secondary).accessibilityIdentifier("deepScan.originalPhotoExplanation")
                    }
                    if progress.unreadable > 0 {
                        LabeledContent(L10n.text("Could not read"), value: progress.unreadable.formatted())
                        Text(L10n.text("Could not read these items. Check whether they open in Photos, then try again."))
                            .font(.caption).foregroundStyle(CKColor.secondary).accessibilityIdentifier("deepScan.unreadableExplanation")
                    }
                    if progress.otherUnfinishedChecks > 0 {
                        LabeledContent(L10n.text("Checks that could not finish"), value: progress.otherUnfinishedChecks.formatted())
                        Text(L10n.text(progress.explanation == nil
                            ? "Some checks did not finish. The saved results do not include a reason. You can try again."
                            : "Some photos or videos could not be checked fully. You can try again."))
                            .font(.caption).foregroundStyle(CKColor.secondary).accessibilityIdentifier("deepScan.unfinishedExplanation")
                    }
                }
                switch progress.phase {
                case .preparing:
                    action("Start deep scan", id: "start", model.startDeepScan, primary: true)
                case .running:
                    ProgressView()
                    action("Pause deep scan", id: "pause", model.pauseDeepScan, primary: true)
                    action("Cancel deep scan", id: "cancel", model.cancelDeepScan)
                case .paused:
                    action("Resume deep scan", id: "resume", model.resumeDeepScan, primary: true).disabled(!model.canPrepareDeepScan)
                    action("Cancel deep scan", id: "cancel", model.cancelDeepScan)
                case .needsReview, .completed:
                    startButton
                }
            } else { startButton }
            DisclosureGroup(L10n.text("Local visual diagnostics")) {
                Toggle(L10n.text("Record visual comparison counts on this iPhone"), isOn: $localVisualDiagnostics)
                    .onChange(of: localVisualDiagnostics) { _, enabled in LocalVisionDiagnostics.setEnabled(enabled) }
                    .accessibilityIdentifier("deepScan.localDiagnostics")
                Text(L10n.text("Off by default. Records algorithm versions, candidate and comparison counts, failures and distance ranges in local logs. No photos, locations or full photo identifiers are recorded or uploaded."))
                    .font(.caption).foregroundStyle(CKColor.secondary)
            }
        }.accessibilityElement(children: .contain).accessibilityIdentifier("deepScan.panel")
    }
    private var startButton: some View {
        action(model.deepScanProgress?.phase == .completed || model.deepScanProgress?.phase == .needsReview ? "Run deep scan again" : "Start deep scan", id: "start", {
            model.prepareDeepScan()
            model.startDeepScan()
        }, primary: true).disabled(!model.canPrepareDeepScan)
    }
    private func action(_ key: String, id: String, _ handler: @escaping () -> Void, primary: Bool = false) -> some View {
        Group {
            if primary { Button(L10n.text(key), action: handler).buttonStyle(PrimaryButtonStyle()) }
            else { Button(L10n.text(key), action: handler).frame(minHeight: 44) }
        }.accessibilityIdentifier("deepScan.\(id)")
    }

}

struct MainTabs: View {
    @ObservedObject var model: AppModel
    var body: some View { TabView {
        StorageMapNavigation(model: model).tabItem { Label(L10n.text("Organize"), systemImage: "photo.on.rectangle.angled") }
        ActivityView(model: model).tabItem { Label(L10n.text("History"), systemImage: "clock.arrow.circlepath") }
        SettingsView(model: model).accessibilityIdentifier("tab.settings").tabItem { Label(L10n.text("Settings"), systemImage: "gearshape") }
    }.tint(CKColor.focus) }
}
