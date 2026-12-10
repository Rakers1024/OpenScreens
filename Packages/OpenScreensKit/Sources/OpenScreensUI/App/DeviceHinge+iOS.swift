#if os(iOS)
import Perception
import SwiftUI
import UIKit

/// Whether this device has a hinge that says how it is held: a folding
/// phone, on a system that reports its hinge.
///
/// A hinge reports as soon as something listens for it. An iPad and a phone
/// that does not fold never report one, and neither does a folding phone on
/// a system before iOS 27.1, so what is only for a folding phone stays out
/// of their way.
@MainActor
@Perceptible
final class DeviceHinge {
    static let shared = DeviceHinge()

    /// Whether a hinge has reported, which only one that exists does.
    private(set) var isReported = false

    private init() {}

    fileprivate func reported() {
        if !isReported {
            isReported = true
        }
    }
}

/// Listens for the device's hinge, for ``DeviceHinge``, from wherever it is
/// placed in a window.
struct DeviceHingeListener: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) {
            view.addInteraction(UIHingeInteraction { _, update in
                if update.hinge != nil {
                    DeviceHinge.shared.reported()
                }
            })
        }
        #endif
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}
}
#endif
