import SwiftUI

// The workspace switcher: every saved instance, plus a button to add another.
// Selecting one opens its thread list (the content column).
struct InstanceSidebar: View {
    @EnvironmentObject var app: AppState
    @Binding var selectedID: String?
    @State private var showAdd = false

    var body: some View {
        List(selection: $selectedID) {
            ForEach(app.instances) { inst in
                row(inst).tag(inst.id)
            }
            .onDelete { offsets in offsets.map { app.instances[$0] }.forEach(app.remove) }
        }
        .navigationTitle("Workspaces")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showAdd = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel("Add workspace")
            }
        }
        .overlay { if app.instances.isEmpty { empty } }
        .sheet(isPresented: $showAdd) {
            AddInstanceView(onAdded: { selectedID = $0.id }) // open the new workspace
        }
    }

    private func row(_ inst: SavedInstance) -> some View {
        HStack(spacing: 12) {
            Avatar(name: inst.displayName, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(inst.displayName).font(.headline).lineLimit(1)
                Text("as \(inst.screenName)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }

    private var empty: some View {
        VStack(spacing: 14) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 44)).foregroundStyle(.secondary)
            Text("No workspaces yet").font(.headline)
            Text("Add one with an invite link you were sent.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button { showAdd = true } label: { Text("Add workspace").frame(maxWidth: 220) }
                .buttonStyle(.borderedProminent).controlSize(.large)
        }
        .padding()
    }
}
