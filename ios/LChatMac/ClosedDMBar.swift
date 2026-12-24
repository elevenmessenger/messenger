import LChatCore
import SwiftUI

// The ended-DM banner that takes the composer's place (#578): inline in
// the composer's layout slot — never floating over the feed. A refused
// reopen swaps the line for its reason (their DM door / a blip), the
// web's dm-closed-bar behaviour.
struct ClosedDMBar: View {
    let onReopenDM: (() async -> LChatAPI.ReopenDM)?
    @State private var reopenBusy = false
    @State private var reopenNote: String?

    var body: some View {
        HStack(spacing: 10) {
            Text(reopenNote ?? "This conversation is closed.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Reopen") {
                guard let onReopenDM else { return }
                reopenNote = nil
                reopenBusy = true
                Task {
                    switch await onReopenDM() {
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
            .disabled(reopenBusy || onReopenDM == nil)
            .accessibilityHint("Reopens this conversation for both of you")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(FrostedBand())
    }
}
