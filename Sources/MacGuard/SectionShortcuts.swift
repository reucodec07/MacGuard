import SwiftUI

/// Wires the View-menu commands into a screen: ⌘F focuses its search field, ⌘R refreshes it.
/// (The notification names existed but nothing posted or observed them, so both shortcuts were dead.)
struct SectionShortcuts: ViewModifier {
    let searchFocus: FocusState<Bool>.Binding
    let onRefresh: () -> Void

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .focusSearchField)) { _ in
                searchFocus.wrappedValue = true
            }
            .onReceive(NotificationCenter.default.publisher(for: .refreshCurrentSection)) { _ in
                onRefresh()
            }
    }
}

extension View {
    func sectionShortcuts(searchFocus: FocusState<Bool>.Binding, refresh: @escaping () -> Void) -> some View {
        modifier(SectionShortcuts(searchFocus: searchFocus, onRefresh: refresh))
    }
}
