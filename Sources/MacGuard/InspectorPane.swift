import SwiftUI

struct InspectorPane<Content: View>: View {
    let title: String
    @Binding var isPresented: Bool
    let content: () -> Content
    
    var body: some View {
        paneBody
            .animation(.easeInOut(duration: 0.22), value: isPresented)
    }

    @ViewBuilder
    private var paneBody: some View {
        if isPresented {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(title.uppercased())
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.secondary)
                        .kerning(0.5)
                    Spacer()
                    Button {
                        isPresented = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.secondary)
                            .frame(width: 26, height: 26)          // a 10 pt glyph was the whole click target
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)               // Esc closes the pane
                    .help("Close (Esc)")
                    .accessibilityLabel("Close details")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                
                Divider()
                
                ScrollView {
                    content()
                        .padding(16)
                }
            }
            .frame(width: 280)
            .background(.regularMaterial)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(title)
            .overlay(
                Rectangle()
                    .fill(Color.primary.opacity(0.1))
                    .frame(width: 1),
                alignment: .leading
            )
            .transition(.move(edge: .trailing))
        }
    }

    // NOTE: callers flip `isPresented` directly; the animation lives with the state change here so every
    // screen's pane slides in/out (only some callers used to wrap the change in withAnimation).
}

#Preview {
    HStack(spacing: 0) {
        Color.white
        InspectorPane(title: "Process Details", isPresented: .constant(true)) {
            VStack(alignment: .leading, spacing: 12) {
                Label("Path: /bin/ls", systemImage: "folder")
                Label("User: root", systemImage: "person")
                Label("Threads: 4", systemImage: "cpu")
            }
            .font(.system(size: 12))
        }
    }
    .frame(width: 600, height: 400)
}
