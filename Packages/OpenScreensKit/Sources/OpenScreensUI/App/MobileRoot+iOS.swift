#if os(iOS)
import Perception
import OpenScreensCore
import SwiftUI

/// The root of the iPhone and iPad app.
public struct OpenScreensMobileRoot: View {
    @Environment(\.scenePhase) private var scenePhase
    private let model: AppModel

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        LibraryView()
            // Finds out whether this is a phone that folds, before anything
            // that is only for one is shown.
            .background {
                DeviceHingeListener()
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
            .updateNotices()
            .environment(model)
            .appLock()
            .environment(model)
            .onChange(of: scenePhase, initial: true) { _, phase in
                switch phase {
                case .active:
                    model.becomeActive()
                case .background:
                    // Discovery has no business running out of sight, and
                    // the library should be on disk before the app sleeps.
                    model.resignActive()
                default:
                    break
                }
            }
    }
}
#endif
