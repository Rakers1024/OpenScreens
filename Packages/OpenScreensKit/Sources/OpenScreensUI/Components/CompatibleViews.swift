import SwiftUI
#if os(macOS)
import AppKit
#endif

extension View {
    @ViewBuilder
    func onValueChange<Value: Equatable>(
        of value: Value, initial: Bool = false, _ action: @escaping (Value, Value) -> Void
    ) -> some View {
        if #available(macOS 14, iOS 17, *) {
            onChange(of: value, initial: initial, action)
        } else {
            modifier(LegacyValueChange(value: value, initial: initial, action: action))
        }
    }

    func onValueChange<Value: Equatable>(
        of value: Value, _ action: @escaping () -> Void
    ) -> some View {
        onValueChange(of: value) { _, _ in action() }
    }
}

private struct LegacyValueChange<Value: Equatable>: ViewModifier {
    let value: Value
    let initial: Bool
    let action: (Value, Value) -> Void
    @State private var previous: Value?

    func body(content: Content) -> some View {
        content
            .onAppear {
                previous = value
                if initial { action(value, value) }
            }
            .onChange(of: value) { newValue in
                let oldValue = previous ?? value
                previous = newValue
                action(oldValue, newValue)
            }
    }
}

struct EmptyContent<Title: View, Description: View, Actions: View>: View {
    private let title: Title
    private let detail: Description
    private let actions: Actions

    init(
        @ViewBuilder label: () -> Title,
        @ViewBuilder description: () -> Description,
        @ViewBuilder actions: () -> Actions
    ) {
        title = label()
        detail = description()
        self.actions = actions()
    }

    @ViewBuilder var body: some View {
        if #available(macOS 14, iOS 17, *) {
            ContentUnavailableView { title } description: { detail } actions: { actions }
        } else {
            VStack(spacing: 12) {
                title.font(.title2.weight(.semibold))
                detail.foregroundStyle(.secondary)
                actions
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        }
    }
}

extension EmptyContent where Actions == EmptyView {
    init(@ViewBuilder label: () -> Title, @ViewBuilder description: () -> Description) {
        self.init(label: label, description: description, actions: { EmptyView() })
    }
}

extension EmptyContent where Title == Label<Text, Image>, Description == Text, Actions == EmptyView {
    init(_ title: LocalizedStringKey, systemImage: String, description: Text) {
        self.init { Label(title, systemImage: systemImage) } description: { description }
    }

    static func search(text: String) -> Self {
        Self("No Results", systemImage: "magnifyingglass", description: Text("No results for “\(text)”"))
    }
}

extension EmptyContent where Description == EmptyView, Actions == EmptyView {
    init(@ViewBuilder label: () -> Title) {
        self.init(label: label, description: { EmptyView() }, actions: { EmptyView() })
    }
}

extension Animation {
    static func compatibleSmooth(duration: Double) -> Animation {
        if #available(macOS 14, iOS 17, *) { return .smooth(duration: duration) }
        return .easeInOut(duration: duration)
    }

    static func compatibleSnappy(duration: Double = 0.28) -> Animation {
        if #available(macOS 14, iOS 17, *) { return .snappy(duration: duration) }
        return .easeOut(duration: duration)
    }
}

// Model ownership lives in the app. This wrapper projects writable properties
// of an existing model into SwiftUI bindings on every deployment target.
@propertyWrapper
struct CompatibleBindable<Model: AnyObject> {
    var wrappedValue: Model

    var projectedValue: Projection { Projection(model: wrappedValue) }

    @dynamicMemberLookup
    struct Projection {
        let model: Model

        subscript<Value>(dynamicMember path: ReferenceWritableKeyPath<Model, Value>) -> Binding<Value> {
            // Register the property when this binding is created on macOS 13.
            _ = model[keyPath: path]
            return Binding(get: { model[keyPath: path] }, set: { model[keyPath: path] = $0 })
        }
    }
}

#if os(macOS)
@MainActor
public func activateOpenScreens() {
    if #available(macOS 14, *) {
        NSApp.activate()
    } else {
        NSApp.activate(ignoringOtherApps: true)
    }
}
#endif
