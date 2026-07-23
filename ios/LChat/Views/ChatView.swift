import LChatCore
import SwiftUI
import WebKit
import PhotosUI
import UniformTypeIdentifiers
import UIKit

// One thread's feed. Hybrid: the message *feed* is the web client (chat.js) running
// in a WKWebView in embed mode — so rendering, reactions, edits, replies, typing and
// attachments ship for free — while the native shell provides the title and composer.
//
// E2E is preserved and tightened: native unwraps this thread's AES key (Keychain
// private key, never leaves the device) and seeds ONLY that key into the page via
// window.__lchatEmbed. chat.js does all message crypto with it. The webview never
// sees the user private key or any other thread's key, so a single thread's page
// can't reach another thread's content.
//
// The native composer forwards typed text to chat.js's window.lchatNative.sendText;
// the + button stages a photo via window.lchatNative.stageAttachment. Both run the
// one crypto/upload path (the web layer).
struct ChatView: View {
    // Owned by FeedWebCache alongside the thread's webview, so both survive
    // leaving the chat and re-opening attaches the same live page.
    @ObservedObject private var bridge: WebBridge
    // The sidebar store, so the header menu can pin/close this chat and read the
    // live pinned state (it changes as the menu toggles it).
    @ObservedObject private var store: ThreadStore
    @Environment(\.dismiss) private var dismiss

    @State private var text = ""
    @State private var caret = 0 // UTF-16, kept in sync by ComposerField
    @State private var composerFocused = false
    @State private var showPhotos = false
    @State private var pickerItem: PhotosPickerItem?
    @State private var attachError: String?
    @State private var fullFrame: CGRect = .zero // the full-bleed webview, global coords
    @State private var safeFrame: CGRect = .zero // the safe region between the bars
    @State private var avatarPop = false // header avatar springs to full size once the pane lands
    // The DM partner's profile card (rename them for yourself there — #577).
    @State private var profileUid: ProfileTarget?
    struct ProfileTarget: Identifiable { let id: String }
    // The native typeahead (token under the caret + ranked candidates) —
    // computed locally, no webview round-trip.
    @State private var composerController = ComposerFieldController()
    @AppStorage("formatAsYouType") private var formatAsYouType = true
    @State private var nativeTypeahead: (token: ComposerToken, items: [TypeaheadItem])?
    @Environment(\.scenePhase) private var scenePhase

    // Which view a companion app-thread shows: the Chat conversation or the
    // app's Interface, toggled from the header button. Remembered per thread
    // for the session in AppViewMemory (shared with the webview boot seed)
    // because a parked page keeps ITS state across reopens and a fresh page
    // boots from the seed — the button and the page must always agree, and
    // onAppear re-asserts to be sure.
    @State private var appView: String

    let instance: SavedInstance
    let thread: ChatThread
    var myUserId: String = ""
    let instanceKeyB64: String?

    @MainActor
    init(instance: SavedInstance, thread: ChatThread, store: ThreadStore,
         myUserId: String = "", instanceKeyB64: String?) {
        self.instance = instance
        self.thread = thread
        self.store = store
        self.myUserId = myUserId
        self.instanceKeyB64 = instanceKeyB64
        // First open honours the app's own declaration (the registry's
        // presentation — the web's appDefaultView): a TAKEOVER app (Admin) is
        // its interface, so seeding view:"chat" showed an empty chat instead
        // of the app; a companion opens per its defaultView (iOS has no
        // split, so "split" reads as chat-first). The member's own last
        // choice, when they've made one, still wins.
        let initial: String
        switch AppRegistry.shared(origin: instance.origin).presentation(thread.appId ?? "") {
        case .takeover:
            initial = "interface"
        case .companion(let defaultView, let chatOnly, _):
            initial = (defaultView == "interface" && !chatOnly) ? "interface" : "chat"
        default:
            initial = "chat"
        }
        bridge = FeedWebCache.shared.bridge(for: instance, thread: thread,
                                            myUserId: myUserId, instanceKeyB64: instanceKeyB64,
                                            defaultView: initial)
        _appView = State(initialValue: AppViewMemory.views[thread.id] ?? initial)
    }

    private var isMac: Bool { ProcessInfo.processInfo.isMacCatalystApp }

    // Companion app-threads (a Chat view AND an Interface view — To-do,
    // Reminders) get the header toggle; takeover apps are their interface
    // already, chat-only companions have no Interface to toggle to, and
    // plain chats have nothing to toggle. The registry's presentation
    // (appWantsChatView + chatOnly, pre-answered) is the fact.
    private var isCompanionApp: Bool {
        guard thread.isApp,
              case .companion(_, let chatOnly, _) =
                store.registry.presentation(thread.appId ?? "") else { return false }
        return !chatOnly
    }

    private func setAppView(_ view: String) {
        appView = view
        AppViewMemory.views[thread.id] = view
        bridge.setAppView(view)
    }

    // Live pinned state: the store row changes as the menu toggles it, so read from
    // there (falling back to the value captured when this view was built).
    private var isPinned: Bool {
        store.threads.first { $0.id == thread.id }?.pinned ?? thread.pinned
    }

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || bridge.attachmentStaged
    }

    // The Messages-style header: a big avatar sitting level with the bar buttons,
    // the name in a Liquid-glass pill tucked just under it (the avatar overlaps the
    // pill's top edge slightly). The offset lifts the whole stack up into the (now
    // transparent) bar so the avatar's top lines up with the back button / ⋯. The
    // pill's material + explicit colour keep the name legible over any message.
    // The DM partner's uid — the header opens their profile card (rename them
    // for yourself there, #577), like tapping the web header title.
    private var dmPartner: String? {
        guard thread.kind == "dm" else { return nil }
        return thread.members.first { $0 != store.myUserId }
    }

    private var chatHeader: some View {
        VStack(spacing: -5) {
            Avatar(name: thread.title, size: 54, source: thread.avatar)
                .scaleEffect(avatarPop ? 1 : 0.7)
                .zIndex(1) // sit on top where it overlaps the pill
            Text(thread.title)
                .font(.headline)
                .lineLimit(1)
                .foregroundStyle(.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .floatingGlass(in: Capsule())
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 6)
        .offset(y: -52) // rise up level with the top of the back button / ⋯ menu
        .accessibilityElement(children: .combine)
        .contentShape(Rectangle())
        .onTapGesture { if let uid = dmPartner { profileUid = ProfileTarget(id: uid) } }
        .accessibilityAddTraits(dmPartner != nil ? .isButton : [])
        .accessibilityHint(dmPartner != nil ? "Shows their profile" : "")
    }

    var body: some View {
        ZStack {
            if instance.baseURL != nil {
                // Full-bleed: the feed scrolls under the (glass) nav bar and the
                // floating composer. The page gets the real insets as CSS vars via
                // the geometry probe below, so messages clear the bars + keyboard.
                ChatFeedWebView(instance: instance, thread: thread, myUserId: myUserId,
                                instanceKeyB64: instanceKeyB64)
                    .ignoresSafeArea()
                    // The webview is the full-bleed reference surface: its own
                    // global frame is what the insets are measured against (never
                    // UIScreen.main, which disagrees under Display Zoom).
                    .overlay {
                        GeometryReader { geo in
                            Color.clear.onChange(of: geo.frame(in: .global), initial: true) { _, f in
                                fullFrame = f
                                pushInsets()
                            }
                        }
                        // Children of a full-bleed view are STILL safe-area
                        // constrained — without this the "full" frame equals the
                        // safe frame and every inset computes to zero.
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                    }
                // The probe spans the safe region (between the glass bars, above the
                // keyboard); the bars' heights are the gaps between its frame and
                // the webview's. A full-bleed GeometryReader can't self-report this —
                // once it ignores the safe area, it reports zero insets.
                GeometryReader { geo in
                    let frame = geo.frame(in: .global)
                    Color.clear
                        .onChange(of: frame, initial: true) { _, f in
                            safeFrame = f
                            pushInsets()
                        }
                }
                .allowsHitTesting(false)
                // A booting page is a blank pane — veil it until it has
                // painted ({ready:true} from shell.js, or the nav fallback).
                if !bridge.pageReady {
                    WebLoadingVeil()
                        .ignoresSafeArea()
                        .transition(.opacity)
                }
            } else {
                ContentUnavailableView("Can't open this chat", systemImage: "exclamationmark.triangle",
                                       description: Text("This chat's address is invalid."))
            }
        }
        .animation(.easeOut(duration: 0.25), value: bridge.pageReady)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // In the Interface view the app surface owns the whole pane —
            // including its own inputs (To-do's add row, Reminders' form) —
            // so the native chat composer steps out of the way.
            if instance.baseURL != nil, appView == "chat" { composer }
        }
        .background(EdgeOnlyBackGesture())
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        // Transparent nav bar so the big avatar can rise up LEVEL with the back
        // button and ⋯ menu (iMessage-style) and float over the feed. The bar itself
        // stays — keeping the system back button, its edge-swipe (EdgeOnlyBackGesture)
        // and the ⋯ menu — only its background is hidden.
        .toolbarBackground(.hidden, for: .navigationBar)
        // The header is CONTENT (a top safe-area inset), not a nav-bar title view, so
        // it slides cleanly with the pane — no clipping against the bar on push OR
        // pop, and no title-colour flash. Its own offset lifts it into the bar; the
        // feed's top inset (pushInsets) still grows to clear its laid-out height.
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                if !isMac { chatHeader }
                // A DM partner renamed themself past my name for them (#577):
                // the keep/adopt choice, inline under the header.
                RenameBanner(store: store, thread: thread)
            }
        }
        .sheet(item: $profileUid) { target in
            MemberProfileSheet(store: store, uid: target.id) { e in
                Avatar(name: store.displayName(for: e), size: 72,
                       source: store.avatarSource(for: e))
            }
            .presentationDetents([.medium])
        }
        .toolbar {
            // Top-right overflow: the companion-app view switch (named for
            // where it TAKES you — "App view" from chat, "Chat view" from the
            // app), then pin/unpin and close (both per-user, server-synced).
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    if isCompanionApp {
                        Button {
                            setAppView(appView == "chat" ? "interface" : "chat")
                        } label: {
                            Label(appView == "chat" ? "App view" : "Chat view",
                                  systemImage: appView == "chat" ? "square.grid.2x2" : "bubble.left")
                        }
                    }
                    Button {
                        store.setPinned(thread, !isPinned)
                    } label: {
                        Label(isPinned ? "Unpin chat" : "Pin chat",
                              systemImage: isPinned ? "pin.slash" : "pin")
                    }
                    Button(role: .destructive) {
                        store.setHidden(thread, true)
                        dismiss()
                    } label: {
                        Label("Close chat", systemImage: "xmark.circle")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Chat options")
            }
        }
        .onAppear {
            bridge.didAttach(force: consumeNotificationScroll()) // a cached feed may need re-pinning to its newest message
            // Re-assert the remembered view on the (possibly parked) page so
            // the toggle button and the webview can never disagree.
            if isCompanionApp { bridge.setAppView(appView) }
            if isMac { composerFocused = true }
            // A little finesse once the pane has landed: the avatar springs up past
            // full size and settles back — a low damping fraction gives the overshoot.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.45)) { avatarPop = true }
            }
        }
        // A notification tap can foreground the app with this chat already on top —
        // no onAppear fires, but the feed was parked all the same and sits shy of
        // the newest message until it's re-pinned. Whichever of these two fires
        // first consumes the force-scroll marker (a notification tap wants the
        // newest message even if the feed had been scrolled up into history).
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                bridge.didAttach(force: consumeNotificationScroll())
                // Also the moment this chat's banners become read: notifications
                // delivered while the phone was locked (willPresent never ran)
                // are on-screen now, so sweep them from Notification Center.
                PushManager.clearDelivered(thread: thread.id)
            }
        }
        .alert("Couldn’t attach that",
               isPresented: Binding(get: { attachError != nil }, set: { if !$0 { attachError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(attachError ?? "")
        }
        .onChange(of: bridge.lastError) { _, msg in
            if let msg { attachError = msg; bridge.lastError = nil }
        }
    }

    private func pushInsets() {
        guard fullFrame != .zero, safeFrame != .zero else { return }
        bridge.setInsets(top: max(0, safeFrame.minY - fullFrame.minY),
                         bottom: max(0, fullFrame.maxY - safeFrame.maxY))
    }

    // True (once) if this chat was opened by a notification tap — the feed should
    // then jump to the newest message, overriding a parked "scrolled up" position.
    private func consumeNotificationScroll() -> Bool {
        guard PushManager.forceScrollThreadID == thread.id else { return false }
        PushManager.forceScrollThreadID = nil
        return true
    }

    // Toggling a picker's isPresented binding directly inside a Menu action races with
    // the menu's own dismissal (the picker can fail to appear on Mac Catalyst). Defer
    // the toggle until after the menu has gone.
    private func presentAfterMenu(_ action: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: action)
    }

    // MARK: Composer (native input, web send)

    // Floats over the feed (installed via safeAreaInset): a glass plus-button and
    // input capsule on iOS 26, thin material before that — no opaque bar, the
    // messages show through underneath (the Signal/Messages look). A staged
    // reply (swipe-right in the feed) shows as a glass banner above the row.
    private var composer: some View {
        VStack(spacing: 8) {
            if bridge.editing != nil {
                editBanner()
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let replying = bridge.replying {
                replyBanner(replying)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let ta = nativeTypeahead {
                typeaheadStrip(ta.items)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            composerRow
        }
        .animation(.easeOut(duration: 0.18), value: bridge.replying)
        .animation(.easeOut(duration: 0.18), value: bridge.editing)
        .animation(.easeOut(duration: 0.12), value: nativeTypeahead?.items)
        // The cluster's blank padding consumes taps: a near-miss focuses the
        // input rather than falling through to the feed and closing the keyboard.
        .contentShape(Rectangle())
        .onTapGesture { composerFocused = true }
        .onChange(of: bridge.replying) { _, r in
            if r != nil { composerFocused = true } // mirror the web: replying focuses the input
        }
        // Edit mode is driven by the web layer (message menu → Edit). Prefill the
        // native composer with the original text so it's visible + editable; clear
        // it when edit ends (sent or cancelled, both arrive as editing == nil).
        .onChange(of: bridge.editing) { _, e in
            if let e {
                text = e.text
                composerFocused = true
            } else {
                text = ""
            }
        }
        .onChange(of: text) { _, _ in
            refreshTypeahead()
            bridge.noteTyping(hasText: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .onChange(of: caret) { _, _ in refreshTypeahead() }
    }

    // Token detection + ranking run natively (ComposerTypeahead — the same
    // format.js mirror the Mac uses), caret-aware: the field reports UTF-16,
    // the tokenizer speaks Characters, so convert at the boundary.
    private func refreshTypeahead() {
        let utf16 = min(max(caret, 0), text.utf16.count)
        let idx = String.Index(utf16Offset: utf16, in: text)
        let charCaret = text.distance(from: text.startIndex, to: idx)
        guard let token = composerToken(text, caret: charCaret) else {
            nativeTypeahead = nil
            return
        }
        let members = Set(thread.members)
        let hasBot = store.roster.contains { members.contains($0.user_id) && $0.isAgent }
        // App-local verbs (/add in To-do) lead the strip, bot or no bot — the
        // web's commandCatalog(threadId). The webview runs whatever's picked.
        let items = typeaheadItems(token, roster: store.roster,
                                   myUserId: store.myUserId, hasBot: hasBot,
                                   appCommands: AppDefaultCommand.localCommands(appID: thread.appId),
                                   displayNames: store.displayLabelMap())
        nativeTypeahead = items.isEmpty ? nil : (token, items)
    }

    // Horizontal strip of candidates, floating like the rest of the composer
    // cluster. Tap to splice the pick into the field.
    private func typeaheadStrip(_ items: [TypeaheadItem]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(items) { item in
                    Button { pick(item) } label: {
                        Text(chipLabel(item))
                            .font(.subheadline)
                            .lineLimit(1)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .floatingGlass(in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
        }
    }

    private func chipLabel(_ item: TypeaheadItem) -> String {
        switch item {
        case .command(let name, _): return name
        case .emoji(let glyph, let code): return "\(glyph) :\(code):"
        // The chip shows the name I use for them (#577); the pick still
        // inserts the published @name (item.insert).
        case .mention(_, _, let display): return "@" + display
        }
    }

    // Replace the token (trigger + typed query) with the pick — in Character
    // space, since the native token's offsets are Characters; the caret then
    // moves to the end of the insert (back in the field's UTF-16 terms).
    private func pick(_ item: TypeaheadItem) {
        guard let ta = nativeTypeahead else { return }
        // Through the controller: a binding rewrite would clobber styled runs
        // and park the caret at the end.
        let chars = Array(text)
        let utf16 = min(max(caret, 0), text.utf16.count)
        let charCaret = text.distance(from: text.startIndex,
                                      to: String.Index(utf16Offset: utf16, in: text))
        let start = max(0, min(ta.token.start, chars.count))
        let end = max(start, min(charCaret, chars.count))
        let head = String(chars[0..<start])
        let span = String(chars[start..<end])
        composerController.insert(item.insert, replacingUTF16: NSRange(
            location: (head as NSString).length, length: (span as NSString).length))
        nativeTypeahead = nil
        composerFocused = true
    }

    // Mirrors replyBanner: a glass "Editing message" strip above the composer while
    // an edit is in flight. The ✕ drops edit mode on both sides (bridge.cancelEdit).
    private func editBanner() -> some View {
        HStack(spacing: 10) {
            Image(systemName: "pencil")
                .font(.footnote)
                .foregroundStyle(Color.accentColor)
            Text("Editing message")
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
            Spacer(minLength: 0)
            Button { bridge.cancelEdit() } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Color(.tertiaryLabel))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel edit")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .floatingGlass(in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 10)
        .padding(.top, 8)
    }

    private func replyBanner(_ replying: WebBridge.Replying) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "arrowshape.turn.up.left.fill")
                .font(.footnote)
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 1) {
                Text("Replying to \(replying.name)")
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                if !replying.snippet.isEmpty {
                    Text(replying.snippet)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            Button { bridge.cancelReply() } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Color(.tertiaryLabel))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel reply")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .floatingGlass(in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 10)
        .padding(.top, 8)
    }

    // The thread's default command (To-do: plain text adds a to-do). The web
    // pipeline inside the webview does the actual routing (sendText → the
    // composer submit path) — this only shapes the NATIVE chrome around it:
    // the placeholder advertises the routing and the attach button goes
    // (text-only surface), mirroring NativeChatScreen and the Mac.
    private var defaultCommand: AppDefaultCommand.Spec? {
        let members = Set(thread.members)
        let hasBot = store.roster.contains { members.contains($0.user_id) && $0.isAgent }
        return AppDefaultCommand.spec(appID: thread.appId, hasBot: hasBot)
    }

    private var composerRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if defaultCommand == nil {
                Menu {
                    Button { presentAfterMenu { showPhotos = true } } label: { Label("Photo Library", systemImage: "photo") }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 18, weight: .medium))
                        .frame(width: 36, height: 36)
                        .floatingGlass(in: Circle())
                }
                .buttonStyle(.plain)
            }

            HStack(alignment: .bottom, spacing: 6) {
                ComposerField(
                    text: $text,
                    focused: $composerFocused,
                    caret: $caret,
                    placeholder: defaultCommand?.placeholder ?? "Message",
                    sendOnReturn: isMac,
                    formatAsYouType: formatAsYouType,
                    controller: composerController,
                    onSend: { if canSend { send() } }
                )
                .padding(.leading, 14)
                .padding(.vertical, 8)

                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(canSend ? Color.accentColor : Color(.tertiaryLabel))
                        // 44pt minimum target — the visible icon is 28pt, but a
                        // near-miss to its right must still send, not fall through
                        // to the feed (which dismisses the keyboard).
                        .frame(width: 44, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .accessibilityLabel("Send")
            }
            .floatingGlass(in: RoundedRectangle(cornerRadius: 22))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .photosPicker(isPresented: $showPhotos, selection: $pickerItem, matching: .images)
        .onChange(of: pickerItem) { _, item in stagePhoto(item) }
    }

    // MARK: Actions

    private func send() {
        // The wire carries serialized markdown (== the display text for
        // unstyled drafts); the bridge stays one plain string either way.
        // Opted out of format-as-you-type: typed markers escape, so they
        // render as literal characters — only the WYSIWYG formats.
        let wire = composerController.serializedMarkdown(escapeLiterals: !formatAsYouType)
        bridge.sendText(wire.isEmpty ? text : wire) { sent in
            // Only clear on success: if the socket wasn't ready, keep the text so
            // nothing is lost and the user can retry.
            if sent { text = "" }
            composerFocused = true
        }
    }

    private func stagePhoto(_ item: PhotosPickerItem?) {
        guard let item else { return }
        Task {
            pickerItem = nil
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else {
                    attachError = "Couldn’t read that photo."
                    return
                }
                bridge.stageAttachment(data, name: "image.jpg", type: "image/jpeg")
            } catch {
                attachError = "Couldn’t read that photo: \(error.localizedDescription)"
            }
        }
    }
}

// Holds a reference to the live WKWebView so the native composer can drive the web
// client's send() path, and receives staged-attachment state + errors back.
final class WebBridge: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    weak var webView: WKWebView?
    // The instance origin, for the app-catalogue pull (set by FeedWebCache
    // when it builds the entry) — a ready page reports the space's live app
    // set into AppRegistry.
    var origin: String?

    // True once the page has real content to show. The page posts {ready:true}
    // after its first render (shell.js bootEmbed) — that's the honest "painted"
    // moment; didFinish is only a fallback (it fires when the HTML lands, well
    // before the app has drawn, and never fires again on a parked page). Hosts
    // overlay a loading veil until this flips so a booting page never shows as
    // a blank pane.
    @Published var pageReady = false

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        pageReady = false
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        pageReady = true // show whatever the page has — a veil that never lifts is worse
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        pageReady = true
    }

    // The native shell's floating bars + keyboard, as CSS pixel insets. The page
    // pads the feed with these (--native-top/bottom-inset in style.css) so
    // messages scroll under the glass but rest clear of it. Kept and re-applied
    // on every page load (the vars live on <html>, which navigation resets).
    private var topInset: CGFloat = 0
    private var bottomInset: CGFloat = 0

    private var settle: DispatchWorkItem?

    func setInsets(top: CGFloat, bottom: CGFloat) {
        guard top != topInset || bottom != bottomInset else { return }
        // Re-pin the feed to the bottom only when the reserved space GROWS (keyboard
        // rise, composer growth) — then scrollTop must chase the now-taller content.
        // When it SHRINKS (the keyboard dismissing, esp. an interactive drag firing
        // per-frame inset changes) the browser already clamps scrollTop to the new
        // bottom on its own; re-pinning every frame instead races that shrink and
        // makes the feed flash up and down. So: grow → repin, shrink → let it be.
        let grew = bottom > bottomInset || top > topInset
        topInset = top
        bottomInset = bottom
        applyInsets(repin: grew)
        // The keyboard animates ~0.25s of per-frame inset changes; run one more
        // apply (always re-pinning) after it settles so a lost race mid-animation
        // can't strand the feed a few px shy of the bottom.
        settle?.cancel()
        let task = DispatchWorkItem { [weak self] in self?.applyInsets(repin: true) }
        settle = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: task)
    }

    private func applyInsets(repin: Bool = true) {
        // Keep the feed pinned to the bottom through padding changes (keyboard
        // rise, composer growth). Judge "was at bottom" BEFORE the padding
        // mutates — measured after, the gap equals the padding just added and
        // the check always fails, stranding the newest message under the bars.
        // `repin` is false while the reserved space is shrinking (a dismiss): the
        // browser clamps scrollTop for us, so a manual snap only causes jitter.
        let js = """
        (function(){
          // The live chat.js feed is .chatapp-feed (id-less); the original #feed
          // still sits empty in the skeleton, so target the live one first.
          var f = document.querySelector('.chatapp-feed') || document.getElementById('feed');
          var atBottom = f && (f.scrollHeight - f.scrollTop - f.clientHeight < 200);
          var r = document.documentElement.style;
          r.setProperty('--native-top-inset','\(Int(topInset))px');
          r.setProperty('--native-bottom-inset','\(Int(bottomInset))px');
          if (\(repin ? "true" : "false") && atBottom) requestAnimationFrame(function(){ f.scrollTop = f.scrollHeight; });
        })()
        """
        webView?.evaluateJavaScript(js)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        applyInsets()
        applyKeyboardDismiss()
        // Fallback for a page that never posts {ready:true} (an older server's
        // shell.js): give its boot a beat to paint, then lift the veil anyway.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.pageReady = true
        }
    }

    // MARK: Interactive keyboard dismissal
    //
    // With the keyboard up, dragging the feed down until the finger meets the
    // keyboard should carry it away with the drag, not leave it stranded open.
    // That's UIScrollView's `.interactive` mode — but the feed scrolls inside a
    // nested overflow scroll view WebKit builds for the scrolling feed (the page
    // body is pinned at 100%, so the webview's own scrollView never scrolls). WebKit
    // creates that inner scroller lazily and can rebuild it, so re-apply the mode
    // whenever the page loads, the feed re-attaches, and — the moment that counts —
    // the keyboard is about to show.
    func enableInteractiveKeyboardDismiss() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(applyKeyboardDismiss),
            name: UIResponder.keyboardWillShowNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardWillRise),
            name: UIResponder.keyboardWillShowNotification, object: nil)
    }

    @objc func applyKeyboardDismiss() {
        // Only the on-screen feed owns the visible keyboard; skip parked webviews.
        guard let webView, webView.window != nil else { return }
        setInteractiveDismiss(in: webView.scrollView)
    }

    private func setInteractiveDismiss(in view: UIView) {
        (view as? UIScrollView)?.keyboardDismissMode = .interactive
        for sub in view.subviews { setInteractiveDismiss(in: sub) }
    }

    // On keyboard rise the feed should re-pin to the bottom so the newest message
    // rests above the composer, not behind the keyboard. The per-frame inset re-pin
    // (applyInsets) can't manage this alone: the keyboard grows the reserved space by
    // ~300px in one animation, which outruns the re-pin and trips its "at bottom"
    // check, stranding the feed mid-rise. So: capture whether the feed was at the
    // bottom BEFORE the rise, and once the keyboard + inset animation has settled,
    // snap it to the now-taller bottom. Gated on "was at bottom" so a reader who
    // scrolled up into history isn't yanked down just for tapping the field.
    @objc func keyboardWillRise() {
        guard let webView, webView.window != nil else { return }
        let probe = "(function(){var f=document.querySelector('.chatapp-feed')||document.getElementById('feed');return f?(f.scrollHeight-f.scrollTop-f.clientHeight<120):false;})()"
        webView.evaluateJavaScript(probe) { [weak self] result, _ in
            guard (result as? Bool) == true else { return }
            // After the rise (~0.25s) + the inset settle (0.35s), the padding is fully
            // grown; read the fresh scrollHeight and land on the true bottom.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                self?.webView?.evaluateJavaScript(
                    "(function(){var f=document.querySelector('.chatapp-feed')||document.getElementById('feed');if(f)requestAnimationFrame(function(){f.scrollTop=f.scrollHeight;});})()")
            }
        }
    }

    // Message links and link-preview cards render as target="_blank" anchors
    // (chat.js), which WebKit routes here as a new-window request, not a normal
    // navigation — with no WKUIDelegate the tap fell on the floor and nothing
    // happened. Hand the URL to the system browser instead of ever opening a child
    // webview (which would also blow away the embedded feed). Mirrors the Mac app.
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            UIApplication.shared.open(url)
        }
        return nil
    }

    // Called when this thread's (possibly cached) webview lands on screen. A parked
    // page keeps receiving messages, but with rendering suspended its smooth-scroll
    // pinning can't run — so the saved offset sits shy of the newest message. The
    // page's didAttach owns the re-pin: it re-asserts across a settle window (a
    // one-shot scrollTop write from here got clamped by WebKit's resume-time
    // layout) and knows whether the user had deliberately scrolled up into
    // history (a live gap check here misreads a parked backlog as that).
    //
    // `force` (a notification tap) overrides that "scrolled up" hold: the message
    // you were pinged about is the newest one, so jump to it regardless.
    func didAttach(force: Bool = false) {
        applyKeyboardDismiss() // the inner scroller now exists + is on screen
        webView?.evaluateJavaScript(
            "window.lchatNative && window.lchatNative.didAttach && window.lchatNative.didAttach(\(force))")
    }

    // Switch a companion app-thread's webview between its Chat and Interface
    // views (shell.js setAppThreadView, via the embed bridge) — the native
    // header toggle drives this. `view` is "chat" or "interface" (ours, never
    // user text — safe to interpolate).
    func setAppView(_ view: String) {
        webView?.evaluateJavaScript(
            "window.lchatNative && window.lchatNative.setAppView && window.lchatNative.setAppView('\(view)')")
    }

    // Swap which of a group's added apps the shared pane shows (shell.js
    // setGroupApp) — no reload, the pane re-renders from folded state. `app`
    // is a catalog id (ours, never user text — safe to interpolate). The pane
    // must NEVER sit on the chat view: against a server whose shell.js
    // predates setGroupApp/embed.app, fall back to setAppView("interface")
    // (the old bridge routes a group with apps to its app pane). The page's
    // bridge installs a beat after didFinish, so retry until a call lands.
    func setGroupApp(_ app: String, attempt: Int = 0) {
        let js = """
        (function(){ var n = window.lchatNative;
          if (!n) return false;
          if (n.setGroupApp) { n.setGroupApp('\(app)'); return true; }
          if (n.setAppView) { n.setAppView('interface'); return true; }
          return false; })()
        """
        webView?.evaluateJavaScript(js) { [weak self] result, _ in
            guard (result as? Bool) != true, attempt < 12 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self?.setGroupApp(app, attempt: attempt + 1)
            }
        }
    }

    // WKUIDelegate shows nothing for window.confirm()/alert() unless we implement
    // these — chat.js's "Delete this message" confirm (reachable here since embed mode
    // still shares renderApp()/openThread() with the full app) silently no-ops without
    // them. The Mac app had the identical gap; see ChatFeedWebView.swift there.
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        guard let vc = Self.topViewController() else { return false }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        return await withCheckedContinuation { continuation in
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in continuation.resume(returning: false) })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in continuation.resume(returning: true) })
            vc.present(alert, animated: true)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        guard let vc = Self.topViewController() else { return }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in continuation.resume() })
            vc.present(alert, animated: true)
        }
    }

    private static func topViewController() -> UIViewController? {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }),
            let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return nil }
        var top = root
        while let presented = top.presentedViewController { top = presented }
        return top
    }

    // Whether the web composer currently has a photo staged. Drives the native send
    // button so an image-only message can be sent. Kept in sync by the "lchat" handler.
    @Published var attachmentStaged = false

    // A user-facing problem reported by the web layer (upload/stage failure). ChatView
    // surfaces it as an alert, then clears it — so an attachment never just vanishes.
    @Published var lastError: String?

    // The web layer's staged reply (swipe-right / the message menu set it). The
    // native shell shows the banner — the web one is hidden in embed mode.
    struct Replying: Equatable {
        let name: String
        let snippet: String
    }
    @Published var replying: Replying?

    // The native banner's ✕: clear locally right away (no round-trip lag), then
    // tell chat.js to drop its staged reply so the next send doesn't carry it.
    func cancelReply() {
        replying = nil
        webView?.evaluateJavaScript(
            "window.lchatNative && window.lchatNative.cancelReply && window.lchatNative.cancelReply()")
    }

    // The edit the web layer entered (message menu → Edit). In embed mode the web
    // composer + edit banner are hidden, so the native shell prefills its composer
    // with the original text and shows its own "Editing" banner. A native send then
    // hits chat.js's editing path; on success/cancel chat.js posts {editing:null}.
    struct Editing: Equatable { let text: String }
    @Published var editing: Editing?

    // The native edit banner's ✕: clear locally, then tell chat.js to drop edit mode.
    func cancelEdit() {
        editing = nil
        webView?.evaluateJavaScript(
            "window.lchatNative && window.lchatNative.cancelEdit && window.lchatNative.cancelEdit()")
    }

    // Composer typeahead: token detection + ranking are NATIVE now
    // (LChatCore's ComposerTypeahead, the format.js mirror the Mac uses) — the
    // JS bridge round-trip is gone. ChatView computes candidates itself.

    // Mirrors the web composer's per-keystroke typing beat: while there's text we
    // keep this thread's "X is typing…" alive on other members' screens; an emptied
    // field (or a send) stops it immediately. chat.js paces the actual broadcasts.
    func noteTyping(hasText: Bool) {
        webView?.evaluateJavaScript(
            "window.lchatNative && window.lchatNative.typing && window.lchatNative.typing(\(hasText))")
    }

    // Forwards typed text to chat.js's window.lchatNative.sendText. JSON-encoding the
    // string safely escapes quotes/newlines/unicode before it crosses into JS. The
    // completion reports whether the web layer accepted it (socket open, hook present,
    // something to send), so the caller knows whether to clear its field.
    func sendText(_ text: String, completion: @escaping (Bool) -> Void) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let webView,
              let data = try? JSONSerialization.data(withJSONObject: [trimmed]),
              let arg = String(data: data, encoding: .utf8) else { return completion(false) }
        webView.evaluateJavaScript("window.lchatNative ? window.lchatNative.sendText(\(arg)[0]) : false") { result, _ in
            completion((result as? Bool) ?? false)
        }
    }

    // Hands photo bytes to chat.js's window.lchatNative.stageAttachment, which uploads
    // + encrypts + previews it. Fire-and-forget: staging runs async in JS and reports
    // back via the "lchat" handler ({staged:true} on success, {error} on failure).
    func stageAttachment(_ data: Data, name: String, type: String?) {
        guard let webView else {
            lastError = "Internal error: the chat view isn’t ready."
            return
        }
        let payload: [String: Any] = [
            "b64": data.base64EncodedString(),
            "name": name,
            "type": type ?? "application/octet-stream",
        ]
        guard let json = try? JSONSerialization.data(withJSONObject: payload),
              let arg = String(data: json, encoding: .utf8) else {
            lastError = "Couldn’t prepare that attachment."
            return
        }
        let js = "(function(){ if (!window.lchatNative) return 'no-bridge'; window.lchatNative.stageAttachment(\(arg)); return 'ok'; })()"
        webView.evaluateJavaScript(js) { [weak self] result, err in
            if let err = err {
                self?.lastError = "Couldn’t attach that: \(err.localizedDescription)"
            } else if (result as? String) == "no-bridge" {
                self?.lastError = "The chat isn’t ready yet. Try again in a moment."
            }
        }
    }

    // chat.js posts {staged: Bool} whenever a photo is staged or cleared, and
    // {error: String} when an upload/stage fails. Both arrive on the one "lchat" handler.
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "lchat", let body = message.body as? [String: Any] else { return }
        if body["ready"] as? Bool == true {
            pageReady = true
            // A ready page has loaded all three app tiers — pull the live
            // catalogue into the registry (one pull per launch; cheap no-op
            // after). {catalogChanged} below forces a refresh.
            if let web = webView, let origin { AppCatalogPull.pull(from: web, origin: origin) }
        }
        if body["catalogChanged"] != nil, let web = webView, let origin {
            // The space's app set changed (apps_changed): the page re-registered
            // member apps live and told us — re-pull so pickers/routing follow.
            AppCatalogPull.pull(from: web, origin: origin, force: true)
        }
        if let staged = body["staged"] as? Bool { attachmentStaged = staged }
        if let err = body["error"] as? String { lastError = err }
        if body.keys.contains("replying") {
            if let r = body["replying"] as? [String: Any] {
                replying = Replying(name: (r["name"] as? String) ?? "",
                                    snippet: (r["snippet"] as? String) ?? "")
            } else {
                replying = nil // {replying: null} — reply cancelled or sent
            }
        }
        if body.keys.contains("editing") {
            if let e = body["editing"] as? [String: Any] {
                editing = Editing(text: (e["text"] as? String) ?? "")
            } else {
                editing = nil // {editing: null} — edit cancelled or sent
            }
        }
    }
}

// WKWebView host for one thread's feed. The webview itself (and its embed seed —
// see FeedWebCache.bootScript) lives in FeedWebCache: reused across opens, and
// possibly already loaded by a prewarm, which is what makes opening a chat
// instant instead of a page boot behind the loading spinner.
struct ChatFeedWebView: UIViewRepresentable {
    let instance: SavedInstance
    let thread: ChatThread
    let myUserId: String
    let instanceKeyB64: String?

    func makeUIView(context: Context) -> WKWebView {
        FeedWebCache.shared.webView(for: instance, thread: thread, myUserId: myUserId,
                                    instanceKeyB64: instanceKeyB64)
    }

    func updateUIView(_ web: WKWebView, context: Context) {}
}

// Liquid Glass on iOS 26, thin material below — one modifier so every floating
// element falls back the same way.
extension View {
    @ViewBuilder func floatingGlass<S: InsettableShape>(in shape: S) -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            scrollSafeGlass(in: shape)
        }
        #else
        scrollSafeGlass(in: shape)
        #endif
    }

    // For glass that floats OVER SCROLLING CONTENT: the liquid-glass lens
    // refracts and duplicates whatever passes beneath it — over the chat
    // feed that rendered as ghosted, stacked, compressed bubbles sliding
    // under the header (the 2026-07-20 hunt; the /bareedges bisect convicted
    // the glass, not the list). A material blurs its backdrop without
    // lensing, so surfaces on the scroll path use this on every OS.
    func scrollSafeGlass<S: InsettableShape>(in shape: S) -> some View {
        self.background(.ultraThinMaterial, in: shape)
            .overlay(shape.strokeBorder(Color(.separator).opacity(0.4), lineWidth: 0.5))
    }
}
