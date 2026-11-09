import LChatCore
import SwiftUI

// 🤖 The Mac's "not saved to your Eleven account yet" line — iOS's spaces-
// home save line, in the Mac idiom. HomeSync used to drop a failed save on
// the floor; now HomeSaveStatus keeps the result, and this line stands
// (inline, taking layout space — never a toast) until a later save lands.
// Shown above the detail pane (where you'll see it) and in Settings beside
// the account rows.
struct MacSaveLine: View {
    @EnvironmentObject var app: MacAppState
    @ObservedObject private var save = HomeSaveStatus.shared
    @Environment(\.openSettings) private var openSettings
    /// Whether the account's saved list is locked on this Mac.
    let sealed: Bool
    /// In Settings the unlock doors are right below — no button to get there.
    var inSettings = false

    private var locked: Bool { save.state == .needsUnlock && sealed }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            // Colour on the icon only; the words stay primary (contrast).
            Label {
                Text(locked ? HomeSaveCopy.needsUnlock : HomeSaveCopy.notSaved)
                    .foregroundStyle(.primary)
            } icon: {
                Image(systemName: locked ? "lock.fill" : "exclamationmark.icloud.fill")
                    .foregroundStyle(locked ? Color.accentColor : .red)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if locked {
                if !inSettings {
                    // The unlock lives in Settings (approve from a device you
                    // already use, or the other ways in).
                    Button(HomeSaveCopy.unlock + "…") {
                        NSApp.activate(ignoringOtherApps: true)
                        openSettings()
                    }
                }
            } else {
                Button(HomeSaveCopy.retry) { app.syncHome() }
                    .accessibilityLabel(HomeSaveCopy.retryLabel)
            }
        }
    }
}
