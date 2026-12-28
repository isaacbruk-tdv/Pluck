import SwiftUI

/// Stand-in for SwiftUI's `@State`, used only by `scripts/build_without_xcode.sh`. From the
/// macOS 27 SDK on, `@State` is a macro whose compiler plugin ships with Xcode and not with the
/// Command Line Tools. This does the same job with plain property wrappers.
@MainActor
@propertyWrapper
struct ViewState<Value>: DynamicProperty {
    @MainActor
    final class Box: ObservableObject {
        @Published var value: Value
        init(_ value: Value) { self.value = value }
    }

    @StateObject private var box: Box

    init(wrappedValue: Value) {
        _box = StateObject(wrappedValue: Box(wrappedValue))
    }

    var wrappedValue: Value {
        get { box.value }
        nonmutating set { box.value = newValue }
    }

    var projectedValue: Binding<Value> { $box.value }
}
