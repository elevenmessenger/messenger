import LChatCore
import SwiftUI

// The ended-DM banner that takes the composer's place (#578): inline in
// the composer's layout slot — never floating over the feed. A refused
// reopen swaps the line for its reason (their DM door / a blip), the
// web's dm-closed-bar behaviour. Never an alert.
struct ClosedDMBar: View {
    let reopen: () async -> LChatAPI.ReopenDM
    @State private var reopenBusy = false
    @State private var reopenNote: String?

    var body: some View {
        HStack(spacing: 12) {
            Text(reopenNote ?? "This conversation is closed.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Reopen") {
                reopenNote = nil
                reopenBusy = true
                Task {
                    switch await reopen() {
                    case .ok:
                        break // the flag flips (store + model); the composer returns
                    case .dmsClosed:
                        reopenNote = "They're not accepting direct messages right now."
                    case .failed:
                        reopenNote = "Couldn't reopen — try again."
                    }
                    reopenBusy = false
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(reopenBusy)
            .accessibilityHint("Reopens this conversation for both of you")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }
}
