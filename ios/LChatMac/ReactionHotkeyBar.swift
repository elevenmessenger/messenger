import AppKit
import LChatCore
import SwiftUI

// 🤖 The ⌘T reaction bar (issue #392): the six-emoji allowlist floated over a
// message, each glyph captioned with the digit that fires it — the web feed's
// keyboard picker (chat.js openMessagePicker's 1–6 handler), which the Mac
// never had.
//
// Deliberately NOT the right-click NSMenu, even though that menu already
// carries the same Tapback row. NSMenu tracking runs its own event loop and
// never routes through NSApplication.sendEvent, so an NSEvent local monitor —
// the only way to claim bare digits ahead of the composer's text view — is
// simply never called while a menu is up. A view we own can be keyed properly;
// a menu we'd have to fight can't.
//
// Keys, while the bar is up:
//   1…6      toggle that reaction and dismiss (swallowed)
//   Escape   dismiss (swallowed)
//   ⌘/⌃ …    passed straight through, bar stays — so ⌘T re-arms rather than
//            dismissing, and Copy/Quit keep working
//   anything else  dismisses and PASSES THROUGH, so a member who meant to keep
//            typing loses neither the keystroke nor a beat
struct ReactionHotkeyBar: View {
    /// Emoji this member has already put on the message — the bar shows them
    /// pressed-in, and pressing the key again takes the reaction off.
    let existing: Set<String>
    let onPick: (String) -> Void
    let onDismiss: () -> Void

    @State private var monitor: Any?
    // The bar's own window frame, so a click can be told from a click
    // ELSEWHERE without asking SwiftUI — read only at event time, never
    // observed (LiveFrame).
    @State private var barFrame = LiveFrame()
    @State private var hovering: String?

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(ChatFeedModel.allowedReactions.enumerated()), id: \.element) { index, emoji in
                Button { onPick(emoji) } label: {
                    VStack(spacing: 0) {
                        Text(emoji)
                            .font(.system(size: 19))
                        Text(index + 1, format: .number)
                            .font(.system(size: 9, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .frame(width: 34, height: 40)
                    .background {
                        let on = existing.contains(emoji)
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(on ? AnyShapeStyle(Color.accentColor.opacity(0.22))
                                     : AnyShapeStyle(hovering == emoji ? Color.primary.opacity(0.1) : .clear))
                            // Never colour alone: a reaction that's already
                            // yours also carries a ring.
                            .overlay {
                                if on {
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .strokeBorder(Color.accentColor, lineWidth: 1.5)
                                }
                            }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside { hovering = emoji } else if hovering == emoji { hovering = nil }
                }
                .accessibilityLabel(existing.contains(emoji)
                                    ? "Remove \(emoji) reaction, key \(index + 1)"
                                    : "React \(emoji), key \(index + 1)")
            }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 4)
        .background(Capsule().fill(.regularMaterial))
        .overlay(Capsule().strokeBorder(.quaternary, lineWidth: 1))
        .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("React to the latest message")
        .trackingFrame(into: barFrame)
        .onAppear { install() }
        .onDisappear { remove() }
    }

    private func install() {
        remove()
        // The window that was key when the bar appeared: its keys are the only
        // ones that count, so a sheet or a Debug Events window opening over the
        // feed can't have its digits stolen.
        let keyed = NSApp.keyWindow
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown]
        ) { [weak keyed] event in
            guard event.window == nil || event.window === keyed else { return event }
            guard event.type == .keyDown else {
                // A click anywhere ELSE closes the bar (the web's pointerdown
                // teardown). A click ON it must not: this monitor runs ahead of
                // sendEvent, so dismissing here would pull the buttons out from
                // under the very click that meant to press one.
                if !hits(event) { onDismiss() }
                return event
            }
            if !event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
                return event // a real shortcut — not ours to eat, and not a dismissal
            }
            if event.keyCode == 53 { // Escape
                onDismiss()
                return nil
            }
            if let key = event.charactersIgnoringModifiers,
               let index = Int(key), index >= 1, index <= ChatFeedModel.allowedReactions.count {
                onPick(ChatFeedModel.allowedReactions[index - 1])
                return nil
            }
            onDismiss()
            return event
        }
    }

    // Is this click on the bar itself? AppKit window coords are bottom-left and
    // LiveFrame answers in SwiftUI's top-left space, so flip the point first —
    // the same conversion the feed's swipe monitor does.
    private func hits(_ event: NSEvent) -> Bool {
        guard let content = event.window?.contentView else { return false }
        let point = CGPoint(x: event.locationInWindow.x,
                            y: content.bounds.height - event.locationInWindow.y)
        return barFrame.rect.contains(point)
    }

    private func remove() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

extension View {
    /// Hang the ⌘T bar above this message row. An overlay, so the row's own
    /// height never changes as the bar comes and goes — and the rows ABOVE are
    /// drawn earlier than this one, so it overhangs them without a zIndex.
    func reactionHotkeyBar(on shown: Bool, message: ChatFeedModel.Message,
                           leading: CGFloat = 14,
                           onPick: @escaping (String) -> Void,
                           onDismiss: @escaping () -> Void) -> some View {
        overlay(alignment: .topLeading) {
            if shown {
                ReactionHotkeyBar(
                    existing: Set(message.reactions.filter(\.isMine).map(\.emoji)),
                    onPick: onPick, onDismiss: onDismiss)
                    .fixedSize()
                    .padding(.leading, leading)
                    .offset(y: -46)
            }
        }
    }
}
