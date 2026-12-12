import SwiftUI

@main
struct ClearKeepApp: App {
    @StateObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    init() {
        #if DEBUG
        _model = StateObject(wrappedValue: DebugE2EFixture.makeModelIfRequested() ?? (ProcessInfo.processInfo.arguments.contains("--clearkeep-ui-fixture") ? DebugReviewFixture.makeModel() : AppModel()))
        #else
        _model = StateObject(wrappedValue: AppModel())
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
                .preferredColorScheme(nil)
                #if DEBUG
                .modifier(DebugE2ELayoutModifier())
                #endif
                .task { await model.store.load() }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    if phase == .active {
                        // The isolated DEBUG fixtures have their own explicit lifecycle.
                        if model.photoLibrary is PhotoLibraryService { model.refreshPhotoLibrary() }
                    } else {
                        if model.photoLibrary is PhotoLibraryService { model.suspendPhotoRefresh(inBackground: phase == .background) }
                        model.flushReviewCheckpoint()
                    }
                }
        }
    }
}
