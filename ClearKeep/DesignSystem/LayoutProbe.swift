import SwiftUI

#if DEBUG
struct LayoutFramesKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) { value.merge(nextValue(), uniquingKeysWith: { _, next in next }) }
}

private struct LayoutProbeCollectionEnabledKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var layoutProbeCollectionEnabled: Bool {
        get { self[LayoutProbeCollectionEnabledKey.self] }
        set { self[LayoutProbeCollectionEnabledKey.self] = newValue }
    }
}

private struct LayoutProbeModifier: ViewModifier {
    let identifier: String
    @Environment(\.layoutProbeCollectionEnabled) private var enabled
    @ViewBuilder func body(content: Content) -> some View {
        if enabled {
            content.background(GeometryReader { proxy in
                Color.clear.preference(key: LayoutFramesKey.self, value: [identifier: proxy.frame(in: .global)])
            })
        } else { content }
    }
}
#endif

extension View {
    @ViewBuilder func layoutProbe(_ identifier: String) -> some View {
        #if DEBUG
        modifier(LayoutProbeModifier(identifier: identifier))
        #else
        self
        #endif
    }
}
