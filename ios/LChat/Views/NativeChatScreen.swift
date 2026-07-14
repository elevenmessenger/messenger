import LChatCore
import SwiftUI
import AVKit
import PhotosUI
import UniformTypeIdentifiers

// The iOS native feed (docs/native-chat.md, iOS adoption): the same shared
// pieces the Mac takeover renders — ChatFeedModel (parked via
// NativeFeedModelCache), MessageBubble and friends — in a phone-shaped
// container. The default surface for plain chats (ThreadDestination); app
// threads keep ChatView's webview feed.
//
// Phone-appropriate divergences from the Mac container: actions ride the
// long-press context menu MessageBubble already provides on iOS (no hover, no
// NSMenu); photos open a full-screen viewer; encrypted videos play in a
// full-screen native player (VideoViewer — an AVPlayerViewController; the
// macOS crash was in the Mac overlay, and SwiftUI's VideoPlayer couldn't do
// the layered dismiss); attachments come from PhotosPicker + the document
// picker. Not yet
// here: Show Times, file-chip export, scroll-back wave.
struct NativeChatScreen: View {
    let instance: SavedInstance
    let thread: ChatThread
    // Deliberately NOT @ObservedObject: the hitch log showed every ThreadStore
    // publish (mark-reads, refreshes, any bot activity) re-rendering the whole
    // feed — 34-88ms stalls mid-scroll. This screen only needs point-in-time
    // reads (roster for the typeahead, thread state for the ⋮ menu) and calls
    // methods; the feed itself renders from its own ChatFeedModel.
    let store: ThreadStore
    @ObservedObject private var model: ChatFeedModel

    init(instance: SavedInstance, thread: ChatThread, store: ThreadStore) {
        self.instance = instance
        self.thread = thread
        self.store = store
        self.model = NativeFeedModelCache.shared.model(for: instance, thread: thread,
                                                       myUserId: store.myUserId)
        // Opened from a notification tap: capture the read watermark NOW —
        // init runs before ThreadDestination's markRead bumps it — so the
        // settle pass can land the FIRST UNREAD at the top of the view
        // instead of pinning the bottom.
        if PushManager.forceScrollThreadID == thread.id {
            PushManager.forceScrollThreadID = nil
            let seen = ReadState.lastSeen(instance: instance.id, thread: thread.id)
            if seen > 0 { _unreadCutoff = State(initialValue: seen) }
        }
        // Reopen on the view this group was last showing (chat or a shared app).
        _groupAppID = State(initialValue: GroupAppMemory.selection[thread.id])
    }

    // The pre-tap last-seen time; non-nil = this open should anchor unreads.
    @State private var unreadCutoff: Int64?

    // The jumped-to message does the little wave (the Mac feed's Minion) —
    // danceTick retriggers it even for the same target.
    @State private var danceID: Int64?
    @State private var danceTick = 0
    // A search hit's "open the chat ON this message" request, set by the
    // chat list before pushing this screen.
    static var pendingJump: (thread: String, message: Int64)?
    // Shared files (share-sheet handoff) to stage into this chat's composer.
    static var pendingShare: (thread: String, files: [URL])?

    @State private var draft = ""
    @State private var caret = 0
    @State private var composerFocused = false // ComposerField's own focus binding (UIKit-backed)
    @State private var nativeTypeahead: (token: ComposerToken, items: [TypeaheadItem])?
    // A default command's push-back line, generation-tokened so a re-shown
    // identical prompt is never wiped by an earlier showing's clear timer;
    // dcRouting keeps one async routing in flight (no double-sent reminders).
    @State private var routeNotice: String?
    @State private var routeNoticeGen = 0
    @State private var dcRouting = false
    @State private var replyTo: ReplyRef?
    @State private var editingID: Int64?
    // The open reply-thread view's root id (nil = closed) and the header
    // stand-in while that root isn't loaded — frozen at open, like the web's
    // threadFallback (chat.js openThread's ref argument).
    @State private var threadRootID: Int64?
    @State private var threadFallback: ReplyRef?
    @State private var pickerItem: PhotosPickerItem?
    @State private var showFilePicker = false
    @State private var staged: [StagedUpload] = []
    @State private var sendQueued = false
    @State private var viewerImage: IdentifiedImage?
    @State private var playingVideo: PlayingVideo?
    // A downloaded file staged on disk for Quick Look, plus the temp directory
    // to burn once the preview closes (decrypted plaintext never lingers).
    @State private var filePreview: FilePreviewItem?
    @State private var previewCleanupDir: URL?

    struct FilePreviewItem: Identifiable {
        let id = UUID()
        let url: URL
    }

    struct StagedUpload: Identifiable {
        let id = UUID()
        let name: String
        var preview: UIImage? // image picks/pastes show a real thumbnail
        var progress = 0.0
        var attachment: Attachment?
    }

    struct IdentifiedImage: Identifiable {
        let id: String
        let image: PlatformImage
        let sourceFrame: CGRect // the bubble thumbnail's window frame — where the zoom starts
    }

    struct PlayingVideo: Identifiable {
        let id: String
        let player: AVPlayer
        let loader: MemoryVideoAsset
        let sourceFrame: CGRect // the video card's window frame — where the zoom starts
    }

    // Belt-and-braces: any thread with 3+ members shows sender names,
    // whatever kind it reports.
    private var isGroup: Bool { thread.kind == "group" || thread.members.count > 2 }
    private var hasBot: Bool {
        let members = Set(thread.members)
        return store.roster.contains { members.contains($0.user_id) && $0.isAgent }
    }

    // The app-thread's default command (To-do: plain text adds a to-do) — the
    // web's defaultCommandFor, so both composers route identically. Nil for a
    // normal chat, an app with no default, or once a bot member is present.
    private var defaultCommand: AppDefaultCommand.Spec? {
        AppDefaultCommand.spec(appID: thread.appId, hasBot: hasBot)
    }

    // "2 members, 1 bot, 2 AI agents · 1 online" — the web group header's
    // subtitle; the online count is people only (bots' always-on sockets would
    // pin every room at its bot count).
    private var memberStats: String? {
        guard isGroup else { return nil }
        var bots = 0, agents = 0
        for id in thread.members {
            guard let e = store.roster.first(where: { $0.user_id == id }), e.isAgent else { continue }
            if e.isAI { agents += 1 } else { bots += 1 }
        }
        let label = memberCountLabel(people: thread.members.count - bots - agents, bots: bots, agents: agents)
        let online = store.onlinePeopleCount(of: thread)
        return online > 0 ? label + " · \(online) online" : label
    }

    // The DM partner's live status — read from the store (kept current by
    // presence frames), falling back to the snapshot this screen was built with.
    private var dmPresence: String? {
        store.threads.first { $0.id == thread.id }?.presence ?? thread.presence
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("nativeTheme") private var themeName = "classic"
    // Dynamic Type: read at the system body size (17 at the default setting —
    // also the web's touch size), so Settings → Text Size scales the feed.
    @ScaledMetric(relativeTo: .body) private var chatFontSize: CGFloat = 17
    @State private var avatarPop = false
    // The DM partner's profile card (rename them for yourself there — #577).
    @State private var headerProfile: HeaderProfileTarget?
    struct HeaderProfileTarget: Identifiable { let id: String }
    // A message's Report action (#578): the reported sender + the message as
    // evidence, feeding the shared ReportSheet.
    @State private var reportTarget: ReportTarget?
    struct ReportTarget: Identifiable {
        let uid: String
        let evidence: ReportEvidence
        var id: Int64 { evidence.sid }
    }
    // Whether the bottom sentinel is on screen — gates the scroll pins.
    @State private var bottomVisible = false
    // The composer inset's measured height — its growth re-pins the feed (see
    // the onChange in `feed`): the inset resolves a frame or two AFTER the
    // opening pin, which left the newest message hiding under the composer.
    @State private var composerHeight: CGFloat = 0

    @State private var showMembers = false
    @State private var showRename = false
    @State private var showGroupApps = false
    // End conversation (#578): the destructive confirm, and the closed
    // banner's in-flight / refusal state (inline copy, never an alert).
    @State private var showEndConfirm = false
    @State private var reopenBusy = false
    @State private var reopenNote: String?

    // The group's chosen view for this session: nil = the conversation, an app
    // id = that shared app's interface (GroupAppMemory keeps it across pushes,
    // like the web's groupAppView).
    @State private var groupAppID: String?

    // The apps this group has added (the model's groupapps fold, already
    // catalog-filtered). Empty for anything that isn't a group.
    private var groupApps: [GroupApps.Item] { model.groupApps }

    // The selection, validated against the live fold — an app someone removed
    // while we were looking at it falls back to the conversation.
    private var activeGroupAppID: String? {
        guard let id = groupAppID, groupApps.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    // The header menu's view picker ("" = chat) — writes through to the
    // session memory so reopening the chat restores the same view.
    private var groupViewSelection: Binding<String> {
        Binding(
            get: { activeGroupAppID ?? "" },
            set: { picked in
                groupAppID = picked.isEmpty ? nil : picked
                GroupAppMemory.selection[thread.id] = picked.isEmpty ? nil : picked
            })
    }

    private var isPinned: Bool {
        store.threads.first { $0.id == thread.id }?.pinned ?? thread.pinned
    }
    private var isUnread: Bool {
        store.threads.first { $0.id == thread.id }?.unread ?? false
    }
    private var isMuted: Bool {
        store.threads.first { $0.id == thread.id }?.isMuted ?? thread.isMuted
    }

    // The DM partner's uid — the header opens their profile card (rename them
    // for yourself there, #577), like tapping the web header title.
    private var dmPartner: String? {
        guard thread.kind == "dm" else { return nil }
        return thread.members.first { $0 != store.myUserId }
    }

    // The Messages-style header ChatView established: big avatar level with the
    // bar buttons, the name in a glass pill tucked under it.
    private var chatHeader: some View {
        VStack(spacing: -5) {
            // Presence on mobile is the avatar ring, not a status line: online
            // wears a green halo; away/offline/unknown look like any other
            // header. (Web + Mac keep the dot+word line — they have the room.)
            // zIndex(1) keeps the ring above the glass capsule below.
            // Decorative here — the title/pill below carries the name to
            // VoiceOver, so the avatar needn't be its own element.
            Avatar(name: thread.title, size: 54, source: thread.avatar,
                   onlineRing: thread.kind == "dm" && dmPresence == "online")
                .scaleEffect(avatarPop ? 1 : 0.7)
                .zIndex(1)
                .accessibilityHidden(true)
            // In a group the pill is a fast path to the members list — the
            // counts *read* as tappable, so make them so (View Members also
            // stays in the ⋯ menu as the labelled/fallback path). The pill is
            // already ~44pt tall, so no hit-area hacks, and it becomes its own
            // actionable a11y element instead of a flattened, action-less one.
            // (Groups own their tap here; the DM whole-header tap below never
            // fires for them, since memberStats and dmPartner are exclusive.)
            if memberStats != nil {
                Button { showMembers = true } label: { headerPill }
                    .buttonStyle(.plain)
                    .accessibilityElement()
                    .accessibilityLabel(headerAccessibilityLabel)
                    .accessibilityHint("View members")
                    .accessibilityAddTraits(.isButton)
            } else {
                headerPill
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 6)
        .offset(y: -52) // rise level with the back button / ⋯ menu
        // DMs: the whole header taps through to the partner's profile (#577).
        // Groups handle their own tap on the pill above, so keep them separate
        // a11y elements (.contain) rather than flattening the pill button away.
        .accessibilityElement(children: dmPartner != nil ? .combine : .contain)
        .contentShape(Rectangle())
        .onTapGesture { if let uid = dmPartner { headerProfile = HeaderProfileTarget(id: uid) } }
        .accessibilityAddTraits(dmPartner != nil ? .isButton : [])
        .accessibilityHint(dmPartner != nil ? "Shows their profile" : "")
    }

    // The name + optional member-stats capsule; extracted so the group case can
    // wrap it in a Button without duplicating the layout.
    private var headerPill: some View {
        VStack(spacing: 0) {
            Text(thread.title)
                .font(.headline)
                .lineLimit(1)
                .foregroundStyle(.primary)
            if let stats = memberStats {
                Text(stats)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .floatingGlass(in: Capsule())
    }

    // "Standup, 5 members, 2 agents, 3 online" — the pill's counts spoken
    // cleanly (" · " reads awkwardly); the "View members" action rides the hint.
    private var headerAccessibilityLabel: String {
        guard let stats = memberStats else { return thread.title }
        return thread.title + ", " + stats.replacingOccurrences(of: " · ", with: ", ")
    }

    // A group's shared-app surface: schema-described apps (To-do, Reminders)
    // render the shared instance NATIVE, folded from the group's log; the
    // rest keep the webview embed.
    @ViewBuilder private func groupAppSurface(_ appID: String) -> some View {
        if AppSchemaRegistry.hasSchema(for: appID), !thread.threadKeyB64.isEmpty,
           let schemaStore = SchemaAppStoreCache.shared.store(
               for: instance, thread: thread, myUserId: store.myUserId, appId: appID) {
            SchemaAppView(store: schemaStore)
                .id(thread.id + "|" + thread.threadKeyB64 + "|" + appID + "|schema")
        } else {
            GroupAppPane(instance: instance, thread: thread, myUserId: store.myUserId,
                         instanceKeyB64: store.instanceKey(), app: appID)
        }
    }

    var body: some View {
        Group {
            // A picked shared app takes the feed's place (iOS has no split —
            // like the web on a narrow layout); Chat brings the feed back.
            if let appID = activeGroupAppID {
                groupAppSurface(appID)
            } else {
                feed
            }
        }
            // The thread view lifts over the FEED only (the web's
            // .chatapp-feedwrap overlay) — applied before the safe-area
            // insets, so the header pill stays above it and the real composer
            // below stays live, staged to the thread's root.
            .overlay {
                if let rootID = threadRootID {
                    threadOverlay(rootID)
                        .transition(.opacity.combined(with: .offset(y: 12)))
                }
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    chatHeader
                    // A DM partner renamed themself past my name for them
                    // (#577): the keep/adopt choice, inline under the header.
                    RenameBanner(store: store, thread: thread)
                }
            }
            .sheet(item: $headerProfile) { target in
                MemberProfileSheet(store: store, uid: target.id) { e in
                    Avatar(name: store.displayName(for: e), size: 72,
                           source: store.avatarSource(for: e))
                }
                .presentationDetents([.medium])
            }
            // Report a message to the admins (#578) — the shared sheet, with
            // the message as evidence and this thread's client-side name.
            .sheet(item: $reportTarget) { target in
                ReportSheet(store: store, uid: target.uid, threadID: thread.id,
                            threadName: thread.title, evidence: target.evidence)
                    .presentationDetents([.medium, .large])
            }
            .safeAreaInset(edge: .bottom) {
                // An app surface owns the whole pane, inputs included — the
                // chat composer steps aside (ChatView's interface-view rule).
                if activeGroupAppID == nil {
                    // An ended DM (#578): the server refuses new messages, so
                    // the composer gives way to the closed banner — the one
                    // honest action left is Reopen.
                    if model.dmClosed {
                        dmClosedBanner
                    } else {
                        composerCluster
                            .background(GeometryReader { g in
                                // Measured for the feed's inset-growth re-pin —
                                // a background probe, so it never shapes layout.
                                Color.clear
                                    .onAppear { composerHeight = g.size.height }
                                    .onChange(of: g.size.height) { _, h in composerHeight = h }
                            })
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        // The view picker — the same header toggle app chats
                        // have (ChatView's App view/Chat view), grown to list
                        // every app this group has added.
                        if !groupApps.isEmpty {
                            Picker("View", selection: groupViewSelection) {
                                Label("Chat", systemImage: "bubble.left").tag("")
                                ForEach(groupApps) { app in
                                    // Every row a Label with an SF-symbol
                                    // icon: iOS menus align Labels on one
                                    // grid but silently DROP non-image icons
                                    // (the emoji glyphs never rendered).
                                    Label(GroupApps.title(app.id),
                                          systemImage: GroupApps.symbol(app.id))
                                        .tag(app.id)
                                }
                            }
                            .pickerStyle(.inline)
                        }
                        // Group management (Mac parity: View Members / Rename).
                        if isGroup {
                            Button {
                                showMembers = true
                            } label: {
                                Label("View Members", systemImage: "person.2")
                            }
                            Button {
                                showRename = true
                            } label: {
                                Label("Rename Group", systemImage: "pencil")
                            }
                            Button {
                                showGroupApps = true
                            } label: {
                                Label("Manage Apps", systemImage: "square.grid.2x2")
                            }
                        }
                        Button {
                            store.setPinned(thread, !isPinned)
                        } label: {
                            Label(isPinned ? "Unpin chat" : "Pin chat",
                                  systemImage: isPinned ? "pin.slash" : "pin")
                        }
                        Button {
                            store.setMuted(thread, !isMuted)
                        } label: {
                            Label(isMuted ? "Unmute chat" : "Mute chat",
                                  systemImage: isMuted ? "bell" : "bell.slash")
                        }
                        Button {
                            isUnread ? store.markRead(thread) : store.markUnread(thread)
                        } label: {
                            Label(isUnread ? "Mark as Read" : "Mark as Unread",
                                  systemImage: isUnread ? "envelope.open" : "envelope.badge")
                        }
                        Button(role: .destructive) {
                            store.setHidden(thread, true)
                            dismiss()
                        } label: {
                            Label("Close chat", systemImage: "xmark.circle")
                        }
                        // End conversation (#578): DM-only, stronger than Close
                        // chat — mutual and server-enforced, hence the confirm.
                        // Once ended, the banner's Reopen is the way back.
                        if thread.kind == "dm", !model.dmClosed {
                            Button(role: .destructive) {
                                showEndConfirm = true
                            } label: {
                                Label("End conversation", systemImage: "nosign")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Chat options")
                }
            }
            .confirmationDialog("End this conversation?",
                                isPresented: $showEndConfirm, titleVisibility: .visible) {
                Button("End conversation", role: .destructive) {
                    Task {
                        // Optimistic in the store; a refused POST reverts and
                        // we simply stay in the chat, unchanged.
                        if await store.endConversation(thread) { dismiss() }
                    }
                }
            } message: {
                Text("It closes for both of you, and no new messages can be sent unless someone reopens it.")
            }
            .sheet(isPresented: $showMembers) { MembersSheet(store: store, thread: thread) }
            .sheet(isPresented: $showRename) { RenameGroupSheet(store: store, thread: thread) }
            .sheet(isPresented: $showGroupApps) { GroupAppsSheet(model: model) }
            .onAppear {
                model.start()
                LastOpenedChat.note(origin: instance.origin, thread: thread.id,
                                    title: thread.title)
                // Share-sheet handoff: stage each shared file as an upload
                // (encrypt + upload run exactly like a picked photo), then
                // burn the inbox copies. The reads run detached — a shared
                // video is whole-file IO, and this fires during the chat-open
                // layout crunch.
                if let share = Self.pendingShare, share.thread == thread.id {
                    Self.pendingShare = nil
                    Task {
                        for url in share.files {
                            guard let data = await Task.detached(operation: {
                                try? Data(contentsOf: url)
                            }).value else { continue }
                            let ext = url.pathExtension.lowercased()
                            if ["mp4", "mov", "m4v"].contains(ext) {
                                stageVideoData(data, name: url.lastPathComponent)
                            } else {
                                stageImageData(data, name: url.lastPathComponent)
                            }
                        }
                        ShareInbox.clear(share.files)
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.45)) { avatarPop = true }
                }
            }
            .fullScreenCover(item: $viewerImage) { item in
                ImageViewer(image: item.image, sourceFrame: item.sourceFrame) {
                    coverWithoutSlide { viewerImage = nil }
                }
                .presentationBackground(.clear)
            }
            .fullScreenCover(item: $playingVideo) { item in
                VideoViewer(player: item.player, sourceFrame: item.sourceFrame) {
                    coverWithoutSlide { playingVideo = nil }
                }
                .presentationBackground(.clear)
            }
            // Tapping a file chip previews it in Quick Look (with the system
            // share button) once its bytes are decrypted to a temp file.
            .sheet(item: $filePreview, onDismiss: cleanupPreview) { item in
                QuickLookPreview(url: item.url) { filePreview = nil }
                    .ignoresSafeArea()
            }
            // /themes opens the per-server settings, where the theme picker lives.
            .sheet(isPresented: $showThemeSettings) {
                ServerSettingsSheet(store: store)
            }
            // /integrity read-out (tamper evidence). A private, in-place answer,
            // like the web command's notice.
            .alert("Integrity check", isPresented: .init(
                get: { integrityReport != nil }, set: { if !$0 { integrityReport = nil } })
            ) {
                Button("OK", role: .cancel) { integrityReport = nil }
            } message: {
                Text(integrityReport ?? "")
            }
    }

    // The viewers own their whole choreography — the photo zooms out of (and
    // back into) its bubble, the video flies off in its swipe direction — so
    // the cover must both APPEAR and VANISH without its default slide, or the
    // system transition visibly fights the viewer's own animation.
    private func coverWithoutSlide(_ change: @escaping () -> Void) {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t, change)
    }

    // The feed hands the lightbox its downsampled thumbnail so the zoom opens
    // instantly; the full-fidelity decode (off-main, cached under its own size
    // class) swaps in underneath once it lands — unless the viewer has already
    // moved on to another photo or closed.
    private func upgradeViewerImage(_ att: Attachment) {
        guard let source = model.blobSource(att) else { return }
        Task {
            guard let full = await BlobImageLoader.shared.image(source),
                  let current = viewerImage, current.id == att.id else { return }
            viewerImage = IdentifiedImage(id: att.id, image: full,
                                          sourceFrame: current.sourceFrame)
        }
    }

    // ---- feed --------------------------------------------------------------

    // Once the feed has landed, arriving messages spring up from beneath the
    // composer; gated so opening a chat never animates the whole history in.
    @State private var landed = false
    // The feed stays invisible until the pin sequence has run.
    @State private var settled = false
    // True while the OPENING bottom pin is in flight (never for the jump /
    // unread-cutoff opens). The sentinel's onAppear uses it to tell "the
    // opening pin needs me" from an ordinary later scroll to the bottom.
    @State private var pinningToBottom = false

    private func settle(_ proxy: ScrollViewProxy) {
        guard !model.messages.isEmpty else {
            settled = true // empty chat — nothing to pin
            return
        }
        // A search hit lands ON its message: page history until the target is
        // loaded, then jump-and-wave (overrides the bottom pin for this open).
        if let j = Self.pendingJump, j.thread == thread.id {
            Self.pendingJump = nil
            settled = true
            Task {
                // Bounded: a hit deeper than ~8 pages stays un-jumped rather
                // than risking a watchdog-length layout storm.
                var tries = 0
                while !model.messages.contains(where: { $0.id == j.message }),
                      !model.exhausted, tries < 8 {
                    tries += 1
                    await model.loadOlder()
                    try? await Task.sleep(nanoseconds: 550_000_000)
                }
                guard model.messages.contains(where: { $0.id == j.message }) else { return }
                try? await Task.sleep(nanoseconds: 150_000_000)
                jumpAndWave(j.message, proxy: proxy)
            }
            return
        }
        // Notification-tap open with unreads: land the first unread at the
        // TOP (just under the title pill) so reading continues from where it
        // left off — Messages-style — instead of jumping past everything.
        if let cutoff = unreadCutoff {
            unreadCutoff = nil
            if let target = model.messages.first(where: { $0.at > cutoff && !$0.mine }) {
                proxy.scrollTo(target.id, anchor: .top)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    proxy.scrollTo(target.id, anchor: .top)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { settled = true }
                return
            }
        }
        // The immediate jump runs against ESTIMATED row heights — the
        // LazyVStack hasn't materialised anything yet, and attachment-heavy
        // threads (320pt image rows vs ~40pt text rows) estimate so far off
        // that the computed offset can strand the viewport BEYOND the real
        // content: a blank feed with nothing on screen to re-anchor it. So the
        // pin isn't a timed beat, it's a phase that ends when the bottom
        // sentinel GENUINELY materialises (its onAppear re-pins against real
        // layout and reveals — see the sentinel below). Everything here is
        // pre-reveal, where a scrollTo stalls nobody; the settled feed still
        // gets no redundant pins.
        pinningToBottom = true
        proxy.scrollTo(Self.bottomSentinel, anchor: .bottom)
        // One correction after first layout, for when the jump landed in
        // empty space and the sentinel never appeared to finish the pin. The
        // pin is deliberately NOT skipped on bottomVisible: the flag can be
        // stale-true from the transient estimated pass (the sentinel flashed
        // through the viewport, then the reflow stranded it with no layout
        // pass left to deliver onDisappear) — trust the pin, not the flag.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            guard !settled else { return }
            proxy.scrollTo(Self.bottomSentinel, anchor: .bottom)
            if bottomVisible { finishBottomPin() }
        }
        // Bounded fallback: the reveal must never deadlock. If the sentinel
        // still hasn't reported in, pin once more and show the feed anyway.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard !settled else { return }
            if !bottomVisible {
                proxy.scrollTo(Self.bottomSentinel, anchor: .bottom)
            }
            finishBottomPin()
        }
    }

    private func finishBottomPin() {
        pinningToBottom = false
        settled = true
    }

    private var feed: some View {
        GeometryReader { geo in
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    // Iterate the published array directly: the old
                    // Array(enumerated()) copied every heavy Message struct on
                    // EVERY body evaluation (each publish, each keystroke) just
                    // to know a row's position — with lazy rows, a per-row
                    // binary search only runs for what's actually on screen.
                    ForEach(model.messages) { m in
                        let i = messageIndex(of: m.id) ?? 0
                        row(m, previous: i > 0 ? model.messages[i - 1] : nil, proxy: proxy)
                            .id(m.id)
                            // Removal is a plain fade, NOT a scale-implosion:
                            // the LazyVStack destroys off-screen rows during
                            // animated layout passes (cancelling a reply shrinks
                            // the composer inset), and a scale removal imploded
                            // the WHOLE feed to nothing until you left + returned.
                            .transition(.asymmetric(
                                insertion: .move(edge: .bottom).combined(with: .opacity),
                                removal: .opacity))
                            .onAppear {
                                // `settled` gate: the opening pin-jump
                                // transiently materialises top rows, and each
                                // spurious page prepend churned layout so hard
                                // scrolling felt dead for seconds after open.
                                guard settled, i < 8, model.ready, !model.exhausted else { return }
                                Task { await model.loadOlder() }
                            }
                    }
                    // The web's typing bubble: bouncing dots in the feed,
                    // them-side (the composer-cluster text line clipped the
                    // bubble beneath it).
                    if !model.typing.isEmpty {
                        HStack(spacing: 0) {
                            TypingBubble(theme: .named(themeName),
                                         label: isGroup ? typingSummary(model.typing) : nil)
                                // The bubble sizes itself as one MESSAGE line —
                                // without the feed's size it fell back to the
                                // default and outgrew small text settings.
                                .environment(\.chatFontSize, chatFontSize)
                            Spacer(minLength: 40)
                        }
                        .padding(EdgeInsets(top: 8, leading: 12, bottom: 2, trailing: 12))
                        .transition(.opacity)
                    }
                    // Fixed-height pin target: scrollTo(lastRow) computes
                    // against the row's ESTIMATED height while unmaterialised,
                    // landing a tall final message one message short. Its
                    // on-screen-ness gates the pins below: proxy.scrollTo is a
                    // ~100ms layout stall, and while the sentinel is visible
                    // the bottom anchor keeps growth pinned for free.
                    Color.clear.frame(height: 1).id(Self.bottomSentinel)
                        .onAppear {
                            bottomVisible = true
                            // The opening pin computed its offset from
                            // ESTIMATED row heights; the sentinel materialising
                            // means layout is now real — one unanimated re-pin
                            // (deferred out of this layout pass) lands the
                            // bottom exactly, and the feed reveals actually
                            // pinned. Later visits to the bottom skip this:
                            // pinningToBottom is only up during the open.
                            if pinningToBottom {
                                DispatchQueue.main.async {
                                    guard pinningToBottom else { return }
                                    proxy.scrollTo(Self.bottomSentinel, anchor: .bottom)
                                    finishBottomPin()
                                }
                            }
                        }
                        .onDisappear { bottomVisible = false }
                }
                .padding(.vertical, 6)
                // Short chats read from the TOP: without this the bottom
                // anchor bottom-aligns content shorter than the viewport.
                .frame(minHeight: geo.size.height, alignment: .top)
                // Keyed on the LAST id: new arrivals animate, history prepends
                // (which change the first id, not the last) don't.
                .animation(landed ? .spring(response: 0.42, dampingFraction: 0.8) : nil,
                           value: model.messages.last?.id)
                // Inside the content, so the probe's superview chain passes
                // through the real UIScrollView.
                .background(ScrollViewIntrospect { scroll in
                    scroll.keyboardDismissMode = .interactive
                })
            }
            // Anchor to the bottom BEFORE first layout — a prewarmed model
            // arrives with its messages already folded, and a scrollTo in
            // onAppear races layout and loses (the land-at-top bug). The
            // anchor also keeps the newest message pinned as content grows.
            .defaultScrollAnchor(.bottom)
            // Force-scroll only for your OWN send — for everyone else's
            // messages defaultScrollAnchor(.bottom) already keeps the feed
            // pinned when you're at the bottom and leaves you alone when
            // you're reading history.
            .onChange(of: model.messages.last?.id) { _, id in
                // Pin for your own send — and for ANY arrival while the
                // keyboard is up: composing means you're at the conversation's
                // tail, and the bottom anchor doesn't hold through keyboard
                // insets, so replies were landing hidden behind the keyboard.
                // Your OWN send always pins — the reply banner collapsing at
                // send shifts the inset under the anchor, which left the new
                // message hiding behind the composer. Arrivals while composing
                // keep the cheap skip-when-flush gate.
                let mine = model.messages.last?.mine == true
                if id != nil, mine || (composerFocused && !bottomVisible) {
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo(Self.bottomSentinel, anchor: .bottom)
                    }
                }
                // The open, foregrounded chat is being read — arrivals here
                // must not accrue an unread badge.
                if scenePhase == .active,
                   let t = store.threads.first(where: { $0.id == thread.id }), t.unread {
                    store.markRead(t)
                }
            }
            // Staggered re-pins: rows materialise with their real (often
            // taller) heights after the first jump, which can leave the feed
            // a message short of the bottom.
            .onChange(of: model.ready) { _, ready in
                if ready { settle(proxy) }
            }
            // The typing bubble appearing while you compose should be seen —
            // same keyboard-inset blind spot as arrivals.
            .onChange(of: model.typing.isEmpty) { _, empty in
                // Same gate: at the bottom the typing bubble slides in under
                // the anchor with no pin — the pin here was the "little pause
                // when 'is typing' appears".
                if !empty, composerFocused, !bottomVisible {
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo(Self.bottomSentinel, anchor: .bottom)
                    }
                }
            }
            // The keyboard rising should lift the feed with it — the last
            // message lands above the composer, not behind the keyboard.
            // (The ignoresSafeArea(.keyboard)+contentMargins experiment is
            // deliberately reverted: it coincided with a bubble-rendering
            // report — keep the boring known-good behaviour.)
            .onReceive(NotificationCenter.default.publisher(
                for: UIResponder.keyboardWillShowNotification)) { _ in
                proxy.scrollTo(Self.bottomSentinel, anchor: .bottom)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo(Self.bottomSentinel, anchor: .bottom)
                    }
                }
            }
            // The composer inset resolves its height a frame or two AFTER the
            // opening pin (GrowingTextView's intrinsic size + the glass), and
            // defaultScrollAnchor(.bottom) does NOT hold through bottom-inset
            // growth — so chats opened with the last message under the
            // composer. Mirror the keyboard handler: growth re-pins, but only
            // before the reveal or while the reader is at the bottom — never
            // yanking someone who has scrolled up into history.
            .onChange(of: composerHeight) { old, new in
                guard new > old, model.ready else { return }
                if !settled {
                    proxy.scrollTo(Self.bottomSentinel, anchor: .bottom)
                } else if bottomVisible {
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo(Self.bottomSentinel, anchor: .bottom)
                    }
                }
            }
            .onAppear {
                // A parked model is ready immediately — onChange(ready) never
                // fires on a revisit, so settle from here too.
                if model.ready { settle(proxy) }
                // Arm the arrival animation only after the opening render has
                // settled (parked models are ready immediately).
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { landed = true }
            }
            // Foregrounding with this chat on screen: merge whatever the NSE
            // filed while we were suspended straight from disk — the pushed
            // message shows before the socket reconnects and re-pulls.
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                Task { await model.catchUpFromStore() }
            }
            // The feed reveals only once history has folded AND the pins have
            // run — the reader finds the chat already at the bottom, never
            // watching it snap there. Cold loads show the loader meanwhile.
            .opacity(model.ready && settled ? 1 : 0)
            .overlay {
                if !model.ready {
                    ProgressView()
                }
            }
            .animation(.easeOut(duration: 0.12), value: model.ready && settled)
        }
        }
    }

    // A row's position in the feed — binary search, safe because every fold
    // path in ChatFeedModel sorts by id before publishing.
    private func messageIndex(of id: Int64) -> Int? {
        let list = model.messages
        var lo = 0, hi = list.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if list[mid].id == id { return mid }
            if list[mid].id < id { lo = mid + 1 } else { hi = mid - 1 }
        }
        return nil
    }

    @ViewBuilder
    private func row(_ m: ChatFeedModel.Message, previous: ChatFeedModel.Message?,
                     proxy: ScrollViewProxy) -> some View {
        let sep = timeSeparator(at: m.at, previous: previous?.at)
        let startsRun = sep != nil || !ChatFeedModel.sameSender(previous, m)
        VStack(spacing: 0) {
            if let sep {
                separator(sep, at: m.at)
            }
            if m.action {
                Text(m.text)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 3)
                    .padding(.horizontal, 14)
            } else if model.foldsAsMuted(m) {
                // A muted member's message (#578): the quiet stub, revealed
                // per-message for the session. Always a "them" row.
                HStack(spacing: 0) {
                    MutedMessageStub { model.revealMuted(m.id) }
                    Spacer(minLength: 40)
                }
                .padding(EdgeInsets(top: startsRun ? 10 : 3, leading: 12,
                                    bottom: 3, trailing: 12))
            } else {
                HStack(spacing: 0) {
                    if m.mine { Spacer(minLength: 40) }
                    MessageBubble(message: m, showSender: isGroup && startsRun,
                                  senderName: model.senderName(m),
                                  theme: .named(themeName),
                                  onJump: { target in jumpAndWave(target, proxy: proxy) },
                                  onOpenThread: { root in openThread(root) },
                                  blobSource: { model.blobSource($0) },
                                  onImageTap: { att, image, frame in
                                      coverWithoutSlide {
                                          viewerImage = IdentifiedImage(
                                              id: att.id, image: image, sourceFrame: frame)
                                      }
                                      upgradeViewerImage(att)
                                  },
                                  onFileTap: { openFile($0) },
                                  onVideoTap: { att, frame in playVideo(att, from: frame) },
                                  downloading: blobDownload,
                                  actions: messageActions(m),
                                  unfurl: { url in
                                      let card = await model.unfurl(url)
                                      // The link card loads AFTER the send pin ran
                                      // and grows the bubble below the viewport —
                                      // if this is the last row and the reader is
                                      // at the bottom, re-pin so the link they
                                      // just posted stays visible.
                                      if card != nil, m.id == model.messages.last?.id, bottomVisible {
                                          DispatchQueue.main.async {
                                              withAnimation(.easeOut(duration: 0.15)) {
                                                  proxy.scrollTo(Self.bottomSentinel, anchor: .bottom)
                                              }
                                          }
                                      }
                                      return card
                                  })
                        .environment(\.chatFontSize, chatFontSize)
                    if !m.mine { Spacer(minLength: 40) }
                }
                // Web-parity breathing room: a touch more air between bubbles,
                // more still at run starts.
                .padding(EdgeInsets(top: startsRun ? 10 : 3, leading: 12,
                                    bottom: 3, trailing: 12))
                // Swipe-right quick-reply: the bubble follows the finger, a
                // reply arrow fades in behind it, and a past-threshold release
                // starts the reply (the web's touch gesture). Mine-side
                // bubbles also shift left with the times peek.
                .offset(x: (replyDrag[m.id] ?? 0) - (m.mine ? timesReveal : 0))
                .overlay(alignment: .leading) {
                    let drag = replyDrag[m.id] ?? 0
                    if drag > 0 {
                        // REVEALED by the swipe: the arrow rides in from
                        // behind the bubble's edge, tracking the finger —
                        // not parked at the margin waiting.
                        Image(systemName: "arrowshape.turn.up.left.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(drag >= 40 ? AnyShapeStyle(.tint)
                                                        : AnyShapeStyle(.tertiary))
                            .opacity(Double(min(1, drag / 44)))
                            .scaleEffect(drag >= 40 ? 1 : 0.7 + 0.3 * min(1, drag / 40))
                            .offset(x: drag - 40)
                            .allowsHitTesting(false)
                    }
                }
                // The times peek (Messages): dragging left slides a time in at
                // the trailing edge — landing INSIDE the viewport with a
                // margin — springing back on release. Built only while a drag
                // is revealing it: chatTime's ICU formatting for every row on
                // every body eval is pure waste the other 99% of the time.
                .overlay(alignment: .trailing) {
                    if timesReveal > 0 {
                        Text(chatTime(m.at))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .padding(.trailing, 10)
                            .offset(x: max(0, Self.timesGutter - timesReveal))
                            .opacity(timesReveal / Self.timesGutter)
                            .allowsHitTesting(false)
                            // Removal rides the release spring, so letting go
                            // still slides the times away instead of blinking.
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                .simultaneousGesture(rowSwipe(m))
                .clipped()
                // The jump wave, applied AFTER .clipped() so the wag never
                // beheads at the row edge (shared keyframes: JumpWave in core).
                .jumpWave(on: m.id == danceID, tick: danceTick)
            }
        }
    }

    // ---- reply-thread view (chat.js openThread/closeThread/stageThreadReply) --

    // The lifted thread panel over the dimmed feed. Rows reuse the exact
    // MessageBubble wiring the feed uses, so reactions, attachments and the
    // long-press menu keep working inside the view; reply actions in here
    // resolve to the thread's ROOT via the same startReply path.
    private func threadOverlay(_ rootID: Int64) -> some View {
        ReplyThreadView(model: model, rootID: rootID, fallback: threadFallback,
                        theme: .named(themeName), isGroup: isGroup,
                        swipeDownCloses: true,
                        onClose: closeThread,
                        onRootPaged: {
                            // The root just paged in — refresh the banner to its
                            // live snapshot, unless an edit borrowed the composer.
                            if editingID == nil, replyTo?.id == rootID { stageThreadReply() }
                        },
                        row: { m, showSender in threadBubble(m, showSender: showSender) })
    }

    @ViewBuilder
    private func threadBubble(_ m: ChatFeedModel.Message, showSender: Bool) -> some View {
        // The muted fold holds inside the thread view too (#578).
        if model.foldsAsMuted(m) {
            MutedMessageStub { model.revealMuted(m.id) }
        } else {
            threadMessageBubble(m, showSender: showSender)
        }
    }

    private func threadMessageBubble(_ m: ChatFeedModel.Message, showSender: Bool) -> some View {
        MessageBubble(message: m, showSender: showSender,
                      senderName: model.senderName(m),
                      theme: .named(themeName),
                      blobSource: { model.blobSource($0) },
                      onImageTap: { att, image, frame in
                          coverWithoutSlide {
                              viewerImage = IdentifiedImage(
                                  id: att.id, image: image, sourceFrame: frame)
                          }
                          upgradeViewerImage(att)
                      },
                      onFileTap: { openFile($0) },
                      onVideoTap: { att, frame in playVideo(att, from: frame) },
                      downloading: blobDownload,
                      actions: messageActions(m),
                      unfurl: { await model.unfurl($0) })
            .environment(\.chatFontSize, chatFontSize)
    }

    // One catalog for the feed and the thread view — reply/edit/delete/copy/
    // react, plus Mute/Unmute-sender (#578) on others' uid-carrying messages
    // (uid-less legacy messages have nothing to key a mute on).
    private func messageActions(_ m: ChatFeedModel.Message) -> MessageActions {
        var actions = MessageActions(
            canEdit: model.canEdit(m),
            onReply: { startReply(m) },
            onEdit: { startEdit(m) },
            onDelete: { model.deleteMessage(m.id) },
            onCopy: { UIPasteboard.general.string = m.text },
            onReact: { model.toggleReaction(m.id, emoji: $0) })
        if !m.mine, let uid = m.raw.uid, !uid.isEmpty {
            let muted = model.mutedPeople.contains(uid)
            actions.senderMuted = muted
            actions.senderLabel = model.senderName(m)
            actions.onMutePerson = {
                Task { await store.setPersonMuted(uid: uid, muted: !muted) }
            }
            // Report to the space's admins (#578) — same gate as the mute.
            actions.onReport = {
                reportTarget = ReportTarget(uid: uid, evidence: ReportEvidence(message: m))
            }
        }
        return actions
    }

    private func openThread(_ rootID: Int64) {
        guard rootID > 0, threadRootID != rootID else { return }
        // Freeze the header stand-in NOW (web threadFallback) — the deepest
        // quoted snapshot in loaded state, in case the root never pages in.
        threadFallback = model.threadReplyRef(root: rootID)
        withAnimation(.easeOut(duration: 0.18)) { threadRootID = rootID }
        stageThreadReply()
    }

    // Stage the composer's reply on the thread's root — the view's composer
    // contract ("Replying to <root author>"). A reply displaces an in-flight
    // edit, but the keyboard is deliberately NOT popped: it would cover the
    // thread the reader just opened (the web skips focus on touch too).
    private func stageThreadReply() {
        guard let rootID = threadRootID else { return }
        editingID = nil
        replyTo = model.threadReplyRef(root: rootID)
    }

    private func closeThread() {
        guard let rootID = threadRootID else { return }
        withAnimation(.easeOut(duration: 0.15)) { threadRootID = nil }
        threadFallback = nil
        // Leaving the thread drops its staged reply — never an unrelated one
        // staged since (an edit clears replyTo itself, so that survives).
        if replyTo?.id == rootID { replyTo = nil }
    }

    // Scroll to a message and wave it — quote-taps and search hits share this.
    private func jumpAndWave(_ id: Int64, proxy: ScrollViewProxy) {
        // Animated only for NEAR jumps: animating across hundreds of lazily
        // estimated rows is a main-thread layout storm (the post-search
        // watchdog kill); far targets snap instantly, then wave.
        let distance = model.messages.count
            - (model.messages.firstIndex { $0.id == id } ?? model.messages.count)
        if distance <= 60 {
            withAnimation { proxy.scrollTo(id, anchor: .center) }
        } else {
            proxy.scrollTo(id, anchor: .center)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            danceID = id
            danceTick += 1
        }
    }

    // One horizontal drag, two meanings: rightward on a bubble = quick-reply
    // (with a haptic at the threshold), leftward = peek the times. Vertical
    // drags stay the scroll's.
    @State private var timesReveal: CGFloat = 0
    @State private var replyDrag: [Int64: CGFloat] = [:]
    @State private var replyArmed = false
    static let timesGutter: CGFloat = 64
    static let bottomSentinel = "bottom-sentinel"

    private func rowSwipe(_ m: ChatFeedModel.Message) -> some Gesture {
        // A higher engage distance + stronger horizontal dominance: the swipe
        // must never contend with vertical scrolling (it read as scroll jank,
        // worst with the keyboard up).
        DragGesture(minimumDistance: 18)
            .onChanged { v in
                guard abs(v.translation.width) > abs(v.translation.height) * 1.6 else { return }
                if v.translation.width > 0 {
                    let drag = min(72, v.translation.width * 0.6)
                    replyDrag[m.id] = drag
                    if drag >= 40, !replyArmed {
                        replyArmed = true
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    }
                } else {
                    timesReveal = min(Self.timesGutter, -v.translation.width)
                }
            }
            .onEnded { _ in
                if (replyDrag[m.id] ?? 0) >= 40 { startReply(m) }
                replyArmed = false
                withAnimation(.spring(response: 0.35, dampingFraction: 0.72)) {
                    replyDrag[m.id] = 0
                    timesReveal = 0
                }
            }
    }

    private func separator(_ sep: TimeSeparator, at seconds: Int64) -> some View {
        Group {
            if sep == .dated {
                Text(chatDayLabel(seconds)).bold() + Text(" \(chatTime(seconds))")
            } else {
                Text(chatTime(seconds))
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        // More air above a separator than below — it belongs to the messages
        // that follow it, not the ones before.
        .padding(.top, 18)
        .padding(.bottom, 8)
    }

    // The attachment currently downloading + its 0…1 progress — drives the
    // video card's radial ring and the file chip's, same as the Mac. Shared
    // across both: a given attachment is either a video or a file, never both.
    @State private var blobDownload: (id: String, progress: Double)?

    private func playVideo(_ att: Attachment, from frame: CGRect) {
        guard blobDownload == nil else { return }
        blobDownload = (att.id, 0)
        Task {
            let data = await model.blobData(att) { p in blobDownload = (att.id, p) }
            blobDownload = nil
            guard let data else { return }
            let loader = MemoryVideoAsset(data: data, mimeType: att.type)
            let player = AVPlayer(playerItem: AVPlayerItem(asset: loader.makeAsset()))
            // The frame is the card's at TAP time — good enough even though the
            // download ran in between (the feed can't scroll under the cover).
            coverWithoutSlide {
                playingVideo = PlayingVideo(id: att.id, player: player, loader: loader,
                                            sourceFrame: frame)
            }
            player.play()
        }
    }

    // A file chip tap: fetch + decrypt the blob (the chip grows a progress ring
    // meanwhile), stage it to a temp file, and open Quick Look — whose share
    // button gives Save to Files / AirDrop / open-in. Writing plaintext to a
    // temp dir is fine here: it's the member's deliberate act (like the web's
    // file-chip download), and the dir is burned when the preview closes.
    private func openFile(_ att: Attachment) {
        guard blobDownload == nil else { return }
        blobDownload = (att.id, 0)
        // The web's 150ms grace: a fetch that finishes instantly never flashes
        // a ring — only one that outlives the grace grows it.
        let started = Date()
        Task {
            let data = await model.blobData(att) { p in
                if Date().timeIntervalSince(started) > 0.15 { blobDownload = (att.id, p) }
            }
            blobDownload = nil
            guard let data,
                  let dest = stagePreviewFile(
                    data, name: AttachmentDownload.safeFilename(name: att.name, mime: att.type))
            else {
                setRouteNotice("Couldn’t open that file.")
                return
            }
            filePreview = FilePreviewItem(url: dest)
        }
    }

    // Write decrypted bytes into a fresh temp subdirectory so the file keeps its
    // real name (Quick Look titles + previews by filename). Returns the file URL
    // and records the directory for cleanup.
    private func stagePreviewFile(_ data: Data, name: String) -> URL? {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("preview-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent(name)
            try data.write(to: dest, options: .atomic)
            previewCleanupDir = dir
            return dest
        } catch {
            return nil
        }
    }

    private func cleanupPreview() {
        guard let dir = previewCleanupDir else { return }
        try? FileManager.default.removeItem(at: dir)
        previewCleanupDir = nil
    }

    // ---- composer ------------------------------------------------------------

    // The ended-DM banner that takes the composer's place (#578): inline in
    // the composer's layout slot — never floating over the feed. A refused
    // reopen swaps the line for its reason (their DM door / a blip), the
    // web's dm-closed-bar behaviour.
    private var dmClosedBanner: some View {
        HStack(spacing: 12) {
            Text(reopenNote ?? "This conversation is closed.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Reopen") {
                reopenNote = nil
                reopenBusy = true
                Task {
                    switch await store.reopenDM(thread.id) {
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

    private var composerCluster: some View {
        VStack(spacing: 6) {
            if let ta = nativeTypeahead {
                typeaheadStrip(ta.items)
            }
            // A default command pushing back ("when should I remind you?") —
            // inline above the composer, occupying layout, never floating.
            if let routeNotice {
                Text(routeNotice)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
            }
            if let replyTo {
                banner("Replying to \(replyTo.name ?? "")", detail: replyTo.snippet) {
                    // While the thread view is open its staged reply IS the
                    // view's composer state — cancelling it means leaving the
                    // thread (web parity), not stranding an open thread whose
                    // sends would land outside it.
                    if threadRootID != nil { closeThread() } else { self.replyTo = nil }
                }
            }
            if editingID != nil {
                banner("Editing message", detail: nil) { cancelEdit() }
            }
            if !staged.isEmpty {
                stagedChips
            }
            composerRow
        }
        .padding(.top, 4)
    }

    // ChatView's proven floating-glass composer, verbatim: the field self-sizes
    // (GrowingTextView), and it shares one glass capsule with the send button.
    private var composerRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            // A default-command thread is text-only — with no one to read a
            // file, an attachment is a dead end, so the affordance goes (the
            // web composer hides its attach button the same way).
            if defaultCommand == nil {
                Menu {
                    Button { showPhotoPicker = true } label: {
                        Label("Photo or Video", systemImage: "photo")
                    }
                    Button { showFilePicker = true } label: {
                        Label("File", systemImage: "doc")
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 18, weight: .medium))
                        .frame(width: 36, height: 36)
                        .floatingGlass(in: Circle())
                }
                .buttonStyle(.plain)
            }

            HStack(alignment: .bottom, spacing: 6) {
                // sendOnReturn: false — touch Enter newlines, the send button
                // sends (the shouldSend rule).
                ComposerField(text: $draft, focused: $composerFocused, caret: $caret,
                              placeholder: defaultCommand?.placeholder ?? "Message",
                              sendOnReturn: false, onSend: sendDraft,
                              onPasteImage: { if defaultCommand == nil { stageImageData($0) } },
                              onEditLast: {
                                  if let last = model.messages.last(where: { $0.mine && !$0.action }) {
                                      startEdit(last)
                                  }
                              })
                    .padding(.leading, 14)
                    .padding(.vertical, 8)
                    .onChange(of: draft) { _, _ in
                        refreshTypeahead()
                        model.typingBeat(active: !draft.isEmpty && editingID == nil)
                    }
                    .onChange(of: caret) { _, _ in refreshTypeahead() }

                Button(action: sendDraft) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(canSend ? Color.accentColor : Color(.tertiaryLabel))
                        // 44pt target — a near-miss must send, not close the keyboard.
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
        .photosPicker(isPresented: $showPhotoPicker, selection: $pickerItem, matching: .any(of: [.images, .videos]))
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            pickerItem = nil
            stagePickerItem(item)
        }
        .fileImporter(isPresented: $showFilePicker, allowedContentTypes: [.item]) { result in
            if case .success(let url) = result { stageFile(url) }
        }
        // Drop-to-attach (iPad split view, iPhone app-to-app drags): images,
        // movies and files stage exactly like the pickers' choices. The system
        // drag badge is the whole affordance — no overlay (matching the Mac).
        .onDrop(of: defaultCommand == nil ? [.image, .movie, .fileURL] : [],
                isTargeted: nil) { providers in
            stageDroppedProviders(providers)
            return true
        }
    }

    // One provider pipeline for drops: prefer a real file (name + full
    // quality), else raw image/movie data with the provider's suggested name.
    private func stageDroppedProviders(_ providers: [NSItemProvider]) {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    if let url { DispatchQueue.main.async { stageFile(url) } }
                }
                continue
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.movie.identifier) { data, _ in
                    guard let data else { return }
                    let name = provider.suggestedName ?? "video"
                    DispatchQueue.main.async { stageVideoData(data, name: name) }
                }
                continue
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    guard let data else { return }
                    let name = provider.suggestedName ?? "photo.jpg"
                    DispatchQueue.main.async { stageImageData(data, name: name) }
                }
            }
        }
    }

    @State private var showPhotoPicker = false

    private var canSend: Bool {
        let hasText = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let uploading = staged.contains { $0.attachment == nil }
        return !uploading && (hasText || staged.contains { $0.attachment != nil })
    }

    // Show (or clear, with nil) the default-command push-back. Every showing
    // bumps the generation, so an in-flight clear timer from an EARLIER
    // showing — even of the identical string — can never wipe this one early.
    private func setRouteNotice(_ text: String?) {
        routeNoticeGen += 1
        routeNotice = text
        guard text != nil else { return }
        let gen = routeNoticeGen
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            if routeNoticeGen == gen { routeNotice = nil }
        }
    }

    private func sendDraft() {
        if let id = editingID {
            if model.edit(id, text: draft) { cancelEdit() }
            return
        }
        guard canSend else { return }
        // Slash commands (bare text only): /me broadcasts an action line,
        // /theme applies a theme locally, /themes opens Settings; anything
        // else falls through to a normal send so a bot answers it.
        if staged.isEmpty, replyTo == nil, draft.first == "/" {
            switch SlashCommand.parse(draft, meName: model.myScreenName) {
            case .me(let line):
                if model.sendAction(line) { draft = "" }
                return
            case .setTheme(let id):
                themeName = id
                draft = ""
                return
            case .openThemes:
                draft = ""
                showThemeSettings = true
                return
            case .integrity:
                draft = ""
                integrityReport = (model.integrity?.reportLines()).map { $0.joined(separator: "\n") }
                    ?? "Integrity monitoring isn't active for this space."
                return
            case .help, .sendAsMessage:
                break
            }
        }
        // Default-command thread (To-do, Reminders): plain text — or one of the
        // app's own verbs — becomes the app event instead of a chat message
        // nobody reads; a bare verb is consumed, never posted. Async because
        // Reminders schedules server-side first; the sync routing() pre-check
        // decides whether the draft is ours at all (passthrough → normal send).
        // The routing contract is shared with the Mac via routeDefaultCommand.
        if staged.isEmpty, replyTo == nil, let dc = defaultCommand,
           AppDefaultCommand.routing(draft, spec: dc) != .passthrough {
            // One routing in flight at a time: the draft deliberately stays
            // visible during the schedule round-trip, so a second Enter must
            // not double-create the reminder.
            guard !dcRouting else { return }
            dcRouting = true
            let text = draft
            Task { @MainActor in
                defer { dcRouting = false }
                switch await model.routeDefaultCommand(text, spec: dc) {
                case .sent:
                    // Clear only what we sent — typing during the schedule
                    // round-trip must never be wiped by a stale completion.
                    if draft == text { draft = "" }
                    setRouteNotice(nil) // a success retires any stale push-back
                case .rejected(let prompt):
                    // The draft stays put to fix; this line is the instruction.
                    setRouteNotice(prompt)
                case .kept, .notHandled:
                    break // draft stays put (down socket)
                }
            }
            return
        }
        if model.send(draft, attachments: staged.compactMap(\.attachment), replyTo: replyTo) {
            draft = ""
            staged = []
            // Sending from an open thread view keeps it open and re-stages the
            // reply to its root — the new reply folds in live and the next
            // send continues the same thread, like iMessage (web parity).
            if threadRootID != nil { stageThreadReply() } else { replyTo = nil }
        }
    }

    @State private var showThemeSettings = false
    @State private var integrityReport: String?   // /integrity read-out (tamper evidence)

    private func startReply(_ m: ChatFeedModel.Message) {
        editingID = nil
        // Replying to a reply continues its thread: target the TOP message.
        replyTo = model.replyTarget(for: m)
        composerFocused = true
    }

    private func startEdit(_ m: ChatFeedModel.Message) {
        replyTo = nil
        editingID = m.id
        draft = m.raw.text ?? m.text
        composerFocused = true
    }

    private func cancelEdit() {
        editingID = nil
        draft = ""
        // An edit inside an open thread view borrowed the composer (startEdit
        // clears replyTo); hand it back so the next send still continues the
        // thread (web cancelEdit).
        if threadRootID != nil { stageThreadReply() }
    }

    private func banner(_ title: String, detail: String?, onCancel: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12, weight: .semibold))
                if let detail, !detail.isEmpty {
                    Text(detail).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            // A full 44pt target — the bare ~20pt glyph needed several tries.
            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.tertiary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 12)
        .padding(.trailing, 2)
        .padding(.vertical, 2)
        .floatingGlass(in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 10)
    }

    // ---- typeahead (same native brain as ChatView / the Mac) ---------------

    private func refreshTypeahead() {
        let utf16 = min(max(caret, 0), draft.utf16.count)
        let idx = String.Index(utf16Offset: utf16, in: draft)
        let charCaret = draft.distance(from: draft.startIndex, to: idx)
        guard let token = composerToken(draft, caret: charCaret) else {
            nativeTypeahead = nil
            return
        }
        // App-local verbs (/add in To-do) lead the strip, bot or no bot —
        // the web's commandCatalog(threadId).
        let items = typeaheadItems(token, roster: store.roster,
                                   myUserId: store.myUserId, hasBot: hasBot,
                                   appCommands: AppDefaultCommand.localCommands(appID: thread.appId),
                                   displayNames: store.displayLabelMap())
        nativeTypeahead = items.isEmpty ? nil : (token, items)
    }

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

    private func pick(_ item: TypeaheadItem) {
        guard let ta = nativeTypeahead else { return }
        let chars = Array(draft)
        let utf16 = min(max(caret, 0), draft.utf16.count)
        let charCaret = draft.distance(from: draft.startIndex,
                                       to: String.Index(utf16Offset: utf16, in: draft))
        let start = max(0, min(ta.token.start, chars.count))
        let end = max(start, min(charCaret, chars.count))
        let head = String(chars[0..<start]) + item.insert
        draft = head + String(chars[end...])
        caret = head.utf16.count
        nativeTypeahead = nil
        composerFocused = true
    }

    // ---- uploads -------------------------------------------------------------

    // Staged pictures read as a real preview — a thumbnail tray, WhatsApp/
    // Signal proportions. No filename on an image (a synthetic "pasted.jpg"
    // is pure noise); non-image files keep the compact name chip, because
    // there the filename IS the content.
    private var stagedChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .bottom, spacing: 8) {
                ForEach(staged) { s in
                    if let preview = s.preview {
                        stagedThumb(s, preview: preview)
                    } else {
                        stagedFileChip(s)
                    }
                }
            }
            .padding(.horizontal, 14)
        }
    }

    private func stagedThumb(_ s: StagedUpload, preview: UIImage) -> some View {
        // Fixed height, width follows the image's aspect (clamped so a
        // panorama can't swallow the tray and a tall shot stays readable).
        let h: CGFloat = 96
        let aspect = preview.size.height > 0 ? preview.size.width / preview.size.height : 1
        let w = min(max(h * aspect, 64), 160)
        return Image(uiImage: preview)
            .resizable().scaledToFill()
            .frame(width: w, height: h)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .opacity(s.attachment == nil ? 0.55 : 1)
            .overlay(alignment: .bottom) {
                if s.attachment == nil {
                    ProgressView(value: s.progress)
                        .tint(.white)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 8)
                }
            }
            .overlay(alignment: .topTrailing) {
                // Dark scrim keeps the ✕ legible over any photo, either theme.
                Button {
                    staged.removeAll { $0.id == s.id }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(.black.opacity(0.55)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .padding(5)
                .accessibilityLabel("Remove attachment")
            }
    }

    private func stagedFileChip(_ s: StagedUpload) -> some View {
        HStack(spacing: 5) {
            if s.attachment == nil {
                ProgressView(value: s.progress).frame(width: 40)
            } else {
                Text(fileIcon(s.name)).font(.system(size: 13))
            }
            Text(s.name).font(.system(size: 12)).lineLimit(1)
            Button {
                staged.removeAll { $0.id == s.id }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
            }
            .accessibilityLabel("Remove attachment")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(.primary.opacity(0.06)))
    }

    private func stagePickerItem(_ item: PhotosPickerItem) {
        let isVideo = item.supportedContentTypes.contains { $0.conforms(to: .movie) }
        let name = isVideo ? "video.mp4" : "photo.jpg"
        let entry = StagedUpload(name: name)
        staged.append(entry)
        let onProgress: @MainActor (Double) -> Void = { p in
            if let i = staged.firstIndex(where: { $0.id == entry.id }) { staged[i].progress = p }
        }
        Task {
            guard let data = try? await item.loadTransferable(type: Data.self) else {
                staged.removeAll { $0.id == entry.id }
                return
            }
            // The composer-chip preview downscale is a full decode — detached,
            // like the upload-side processImage in ChatFeedModel.
            if !isVideo,
               let thumb = await Task.detached(operation: { processImage(data, maxDim: 288) }).value,
               let i = staged.firstIndex(where: { $0.id == entry.id }) {
                staged[i].preview = UIImage(data: thumb.bytes)
            }
            let att = isVideo
                ? await model.uploadVideo(data, name: name, mimeType: "video/mp4", onProgress: onProgress)
                : await model.uploadImage(data, name: name, onProgress: onProgress)
            if let att, let i = staged.firstIndex(where: { $0.id == entry.id }) {
                staged[i].attachment = att
            } else {
                staged.removeAll { $0.id == entry.id }
            }
        }
    }

    // Stage raw image bytes (paste / share-sheet handoff) as an upload.
    private func stageImageData(_ data: Data, name: String = "pasted.jpg") {
        let entry = StagedUpload(name: name)
        staged.append(entry)
        let onProgress: @MainActor (Double) -> Void = { p in
            if let i = staged.firstIndex(where: { $0.id == entry.id }) { staged[i].progress = p }
        }
        Task {
            // The chip shows name-only for a beat while the preview downscale
            // (a full decode of the pasted image) runs detached.
            if let thumb = await Task.detached(operation: { processImage(data, maxDim: 288) }).value,
               let i = staged.firstIndex(where: { $0.id == entry.id }) {
                staged[i].preview = UIImage(data: thumb.bytes)
            }
            let att = await model.uploadImage(data, name: name, onProgress: onProgress)
            if let att, let i = staged.firstIndex(where: { $0.id == entry.id }) {
                staged[i].attachment = att
            } else {
                staged.removeAll { $0.id == entry.id }
            }
        }
    }

    private func stageVideoData(_ data: Data, name: String) {
        let entry = StagedUpload(name: name)
        staged.append(entry)
        let onProgress: @MainActor (Double) -> Void = { p in
            if let i = staged.firstIndex(where: { $0.id == entry.id }) { staged[i].progress = p }
        }
        Task {
            let att = await model.uploadVideo(data, name: name, mimeType: "video/mp4",
                                              onProgress: onProgress)
            if let att, let i = staged.firstIndex(where: { $0.id == entry.id }) {
                staged[i].attachment = att
            } else {
                staged.removeAll { $0.id == entry.id }
            }
        }
    }

    private func stageFile(_ url: URL) {
        let name = url.lastPathComponent
        let entry = StagedUpload(name: name)
        staged.append(entry)
        let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
        let onProgress: @MainActor (Double) -> Void = { p in
            if let i = staged.firstIndex(where: { $0.id == entry.id }) { staged[i].progress = p }
        }
        Task {
            // Whole-file read detached — a picked file can be tens of MB, and
            // the security scope only needs to bracket the read itself.
            let data = await Task.detached { () -> Data? in
                guard url.startAccessingSecurityScopedResource() else { return nil }
                defer { url.stopAccessingSecurityScopedResource() }
                return try? Data(contentsOf: url)
            }.value
            guard let data else {
                staged.removeAll { $0.id == entry.id }
                return
            }
            let att = await model.uploadFile(data, name: name, mimeType: type, onProgress: onProgress)
            if let att, let i = staged.firstIndex(where: { $0.id == entry.id }) {
                staged[i].attachment = att
            } else {
                staged.removeAll { $0.id == entry.id }
            }
        }
    }
}

// The full-screen photo viewer, Messages-style. The tapped photo ZOOMS OUT OF
// ITS BUBBLE to an edge-to-edge fit over a fading black scrim (the cover
// itself presents with no transition — this view is the whole choreography),
// and closing zooms it back into place. While open it's freely manipulable:
// pinch zooms about the fingers and KEEPS its zoom, drag pans while zoomed
// (or pulls to dismiss at 1:1, the photo following the finger), twist rotates
// 1:1 and springs back level, double-tap toggles zoom at the tapped spot.
private struct ImageViewer: View {
    let image: PlatformImage
    let sourceFrame: CGRect // the bubble thumbnail, in window coordinates
    let onClose: () -> Void

    // Drives the scrim and the bubble↔fullscreen geometry (the Mac lightbox's
    // pattern): sprung on in onAppear, off in close() with delayed teardown.
    @State private var shown = false
    @State private var closing = false

    // The gesture pose, applied on top of the fitted geometry.
    @State private var scale: CGFloat = 1
    @State private var pinchBase: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var panBase: CGSize = .zero
    @State private var rotation: Angle = .zero
    @State private var dismissOffset: CGFloat = 0

    private let maxZoom: CGFloat = 5
    private var dismissProgress: CGFloat { min(1, abs(dismissOffset) / 300) }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            GeometryReader { geo in
                stage(in: geo.size)
            }
            // Edge-to-edge: the stage spans the whole screen, so its local
            // coordinates are window coordinates — the space sourceFrame is in.
            .ignoresSafeArea()
            // The close button stays inside the safe area, above the stage.
            if shown, !closing, dismissOffset == 0 {
                Button(action: close) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(.white.opacity(0.8))
                        .padding()
                }
                .accessibilityLabel("Close")
                .transition(.opacity)
            }
        }
        // Sprung from onAppear (not init) so the first frame still renders the
        // photo exactly over its bubble — a seamless start to the zoom.
        .onAppear {
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) { shown = true }
        }
    }

    private func stage(in viewport: CGSize) -> some View {
        let target = fittedRect(in: viewport)
        // A frame that never got captured (shouldn't happen) degrades to a
        // fade-up from center rather than a zoom from nowhere.
        let src = sourceFrame.isEmpty
            ? CGRect(x: viewport.width / 2, y: viewport.height / 2, width: 0, height: 0)
            : sourceFrame
        return ZStack {
            // The backdrop FADES (fully — the chat shows through the clear
            // cover); only the photo itself rides the swipe.
            Color.black
                .opacity(shown ? Double(1 - dismissProgress * 0.9) : 0)
                .onTapGesture(perform: close)
            Image(platform: image)
                .resizable()
                .interpolation(.high)
                .frame(width: shown ? target.width : src.width,
                       height: shown ? target.height : src.height)
                .clipShape(RoundedRectangle(cornerRadius: shown ? 0 : 18, style: .continuous))
                .scaleEffect(scale * (1 - dismissProgress * 0.15))
                .rotationEffect(rotation)
                .position(x: (shown ? target.midX : src.midX) + offset.width,
                          y: (shown ? target.midY : src.midY) + offset.height + dismissOffset)
                .onTapGesture(count: 2) { loc in
                    doubleTap(at: loc, target: target, viewport: viewport)
                }
                .onTapGesture { if scale == 1 { close() } }
                .gesture(drag(target: target, viewport: viewport))
                .simultaneousGesture(pinch(target: target, viewport: viewport))
                .simultaneousGesture(rotate)
        }
    }

    // Aspect-fit to the FULL screen — the photo meets the edges (scaled up if
    // needed, like Messages), letterboxed by the scrim on the other axis.
    private func fittedRect(in viewport: CGSize) -> CGRect {
        let size = image.size
        guard size.width > 0, size.height > 0, viewport.width > 0, viewport.height > 0 else {
            return CGRect(x: viewport.width / 2, y: viewport.height / 2, width: 0, height: 0)
        }
        let s = min(viewport.width / size.width, viewport.height / size.height)
        let w = size.width * s
        let h = size.height * s
        return CGRect(x: (viewport.width - w) / 2, y: (viewport.height - h) / 2,
                      width: w, height: h)
    }

    // Everything springs home together — the pose to identity, the geometry
    // back into the bubble, the scrim out — then the animation-less cover
    // clears once the zoom-back has played.
    private func close() {
        guard !closing else { return }
        closing = true
        withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) {
            shown = false
            scale = 1
            offset = .zero
            rotation = .zero
            dismissOffset = 0
        }
        pinchBase = 1
        panBase = .zero
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32, execute: onClose)
    }

    // Zoom in about the tapped spot; zoom out back to the fit.
    private func doubleTap(at loc: CGPoint, target: CGRect, viewport: CGSize) {
        if scale > 1 {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                scale = 1
                offset = .zero
            }
        } else {
            // q: the tapped point in the photo's own (unscaled, centered)
            // coordinates — hold it in place while the photo grows around it.
            let q = CGPoint(x: (loc.x - target.midX - offset.width) / scale,
                            y: (loc.y - target.midY - offset.height) / scale)
            let zoomed: CGFloat = 2.5
            let held = CGSize(width: offset.width + (scale - zoomed) * q.x,
                              height: offset.height + (scale - zoomed) * q.y)
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                scale = zoomed
                offset = clamped(held, scale: zoomed, fitted: target.size, in: viewport)
            }
        }
        pinchBase = scale
        panBase = offset
    }

    // One drag, two meanings: pan while zoomed in, pull-to-dismiss at 1:1.
    private func drag(target: CGRect, viewport: CGSize) -> some Gesture {
        DragGesture()
            .onChanged { v in
                if scale > 1 {
                    offset = CGSize(width: panBase.width + v.translation.width,
                                    height: panBase.height + v.translation.height)
                } else {
                    dismissOffset = v.translation.height
                }
            }
            .onEnded { v in
                if scale > 1 {
                    // Rubber-band any letterbox dragged into view back out.
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        offset = clamped(offset, scale: scale,
                                         fitted: target.size, in: viewport)
                    }
                    panBase = offset
                } else if abs(dismissOffset) > 120 || abs(v.predictedEndTranslation.height) > 400 {
                    close()
                } else {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        dismissOffset = 0
                    }
                }
            }
    }

    // Messages-style pinch: the photo point under the fingers stays under
    // them, and the zoom KEEPS on release — clamped back into [1, maxZoom]
    // (with rubber give past both ends while the fingers are down).
    private func pinch(target: CGRect, viewport: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged { v in
                let s = softClamped(pinchBase * v.magnification)
                let q = CGPoint(x: (v.startLocation.x - target.midX - panBase.width) / pinchBase,
                                y: (v.startLocation.y - target.midY - panBase.height) / pinchBase)
                scale = s
                offset = CGSize(width: panBase.width + (pinchBase - s) * q.x,
                                height: panBase.height + (pinchBase - s) * q.y)
            }
            .onEnded { _ in
                let settled = min(maxZoom, max(1, scale))
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    scale = settled
                    offset = settled == 1
                        ? .zero
                        : clamped(offset, scale: settled, fitted: target.size, in: viewport)
                }
                pinchBase = settled
                panBase = offset
            }
    }

    // Twist turns the photo 1:1 under the fingers (Messages-style) and springs
    // back level on release — the zoom stays, the tilt never does.
    private var rotate: some Gesture {
        RotateGesture()
            .onChanged { rotation = $0.rotation }
            .onEnded { _ in
                withAnimation(.spring(response: 0.45, dampingFraction: 0.72)) {
                    rotation = .zero
                }
            }
    }

    // Rubber give past the zoom limits: the photo keeps responding at a
    // root-curve fraction of the overshoot, and the release springs it back.
    private func softClamped(_ raw: CGFloat) -> CGFloat {
        if raw > maxZoom { return maxZoom * pow(raw / maxZoom, 0.4) }
        if raw < 1 { return max(0.55, pow(raw, 0.6)) }
        return raw
    }

    // Pan bounds: no dead letterbox on an axis where the zoomed photo exceeds
    // the screen; centered on an axis where it doesn't.
    private func clamped(_ o: CGSize, scale: CGFloat, fitted: CGSize,
                         in viewport: CGSize) -> CGSize {
        let maxX = max(0, (fitted.width * scale - viewport.width) / 2)
        let maxY = max(0, (fitted.height * scale - viewport.height) / 2)
        return CGSize(width: min(maxX, max(-maxX, o.width)),
                      height: min(maxY, max(-maxY, o.height)))
    }
}

// Full-screen encrypted-video playback — an AVPlayerViewController wrapped so
// its letterbox is TRANSPARENT (PlayerSurface): the backdrop is our own layer,
// so the dismiss swipe translates only the video surface (scaling down as it
// goes) while the black backdrop stays put and fades with the drag — the
// Photos grammar the photo viewer already follows. (SwiftUI's VideoPlayer
// painted its whole full-screen frame opaque black, so the swipe visibly
// dragged the entire lightbox, dim and all.) Bytes still come from memory only.
//
// Like the photo viewer, the surface ZOOMS OUT OF ITS CARD to full-bleed (the
// cover presents with no transition — this view is the whole choreography)
// and zooms back into place on close, tap-X and swipe-down alike.
//
// Rotating the phone rotates the player into landscape fullscreen even though
// the app is portrait-locked (VideoOrientation gates the mask while this view
// is up), and a YouTube-style expand button covers phones whose rotation lock
// blocks auto-rotation (RotationLockSensor infers the lock).
private struct VideoViewer: View {
    let player: AVPlayer
    let sourceFrame: CGRect // the video card, in window coordinates
    let onClose: () -> Void

    // Drives the scrim and the card↔fullscreen geometry, as in ImageViewer:
    // sprung on in onAppear, off in close() with delayed teardown.
    @State private var shown = false
    @State private var closing = false
    @State private var dismissOffset: CGFloat = 0
    // Our overlay buttons shadow the system chrome's visibility: any touch on
    // the player shows them + restarts the hide timer. We can't SEE the real
    // chrome's state (no public API), so we never tap-to-hide — erring visible
    // keeps the fullscreen path reachable at the cost of occasionally outliving
    // the system fade by a moment.
    @State private var controlsVisible = true
    @State private var hideGen = 0
    @StateObject private var lockSensor = RotationLockSensor()

    private var dismissProgress: CGFloat { min(1, abs(dismissOffset) / 300) }
    private var chromeShown: Bool { controlsVisible && shown && !closing && dismissOffset == 0 }

    var body: some View {
        ZStack {
            GeometryReader { geo in
                stage(in: geo.size)
            }
            // Full-bleed stage; local coordinates == window coordinates, the
            // space sourceFrame is in.
            .ignoresSafeArea()
            // The chrome keeps its own reader INSIDE the safe area.
            GeometryReader { geo in
                chrome(landscape: geo.size.width > geo.size.height)
            }
            .animation(.easeInOut(duration: 0.25), value: chromeShown)
        }
        .onAppear {
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) { shown = true }
            VideoOrientation.setAllowsLandscape(true)
            pokeChrome()
        }
        // Belt-and-braces: close() already re-locks, but a cover torn down any
        // other way must still return the app to portrait-only.
        .onDisappear { VideoOrientation.setAllowsLandscape(false) }
    }

    private func stage(in viewport: CGSize) -> some View {
        let full = CGRect(origin: .zero, size: viewport)
        // A frame that never got captured (shouldn't happen) degrades to a
        // fade-up from center rather than a zoom from nowhere.
        let src = sourceFrame.isEmpty
            ? CGRect(x: viewport.width / 2, y: viewport.height / 2, width: 0, height: 0)
            : sourceFrame
        return ZStack {
            // The backdrop FADES (the chat shows through the clear cover);
            // only the video surface rides the swipe.
            Color.black.opacity(shown ? Double(1 - dismissProgress * 0.9) : 0)
            // Full-bleed once open (the letterbox is transparent and the
            // system chrome insets itself); the zoom interpolates the surface
            // from the card's frame, so the video grows out of its bubble.
            PlayerSurface(player: player, onTouch: pokeChrome)
                .frame(width: shown ? full.width : src.width,
                       height: shown ? full.height : src.height)
                .clipShape(RoundedRectangle(cornerRadius: shown ? 0 : 18, style: .continuous))
                .scaleEffect(1 - dismissProgress * 0.15)
                .position(x: shown ? full.midX : src.midX,
                          y: (shown ? full.midY : src.midY) + dismissOffset)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 25)
                        .onChanged { v in
                            guard abs(v.translation.height) > abs(v.translation.width) * 1.4
                            else { return }
                            dismissOffset = v.translation.height
                        }
                        .onEnded { v in
                            if abs(dismissOffset) > 130 || abs(v.predictedEndTranslation.height) > 450 {
                                close()
                            } else {
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                    dismissOffset = 0
                                }
                            }
                        }
                )
        }
    }

    @ViewBuilder
    private func chrome(landscape: Bool) -> some View {
        Button(action: close) {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 28))
                .foregroundStyle(.white.opacity(0.8))
                .padding()
        }
        .opacity(chromeShown ? 1 : 0)
        .accessibilityLabel("Close")
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        // The YouTube-style fullscreen toggle, tucked bottom-right above
        // the transport bar. Portrait shows expand only while rotation
        // looks blocked (locked or no signal yet — .unknown defaults to
        // showing: a spare button beats no path to fullscreen);
        // landscape always shows collapse, because the lock could have
        // been flipped on mid-video, stranding auto-rotation back.
        if landscape || lockSensor.verdict != .unlocked {
            Button {
                lockSensor.noteManualRotation()
                VideoOrientation.rotate(to: landscape ? .portrait : .landscapeRight)
            } label: {
                Image(systemName: landscape
                    ? "arrow.down.right.and.arrow.up.left"
                    : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(.black.opacity(0.55), in: Circle())
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: .bottomTrailing)
            .padding(.trailing, 16)
            .padding(.bottom, 84) // clear the system transport bar
            .opacity(chromeShown ? 1 : 0)
            .accessibilityLabel(landscape ? "Exit fullscreen" : "Fullscreen")
        }
    }

    // Show the overlay buttons and (while playing) fade them after the same
    // few seconds the system chrome lingers; paused keeps them up, as it does.
    private func pokeChrome() {
        controlsVisible = true
        hideGen += 1
        let gen = hideGen
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            guard gen == hideGen, player.timeControlStatus == .playing else { return }
            controlsVisible = false
        }
    }

    // Everything springs home together — the surface back into its card, the
    // scrim out — then the animation-less cover clears once the zoom-back has
    // played. Sound stops up front: a video still talking through its own
    // exit is wrong (the YouTube lightbox set that rule).
    private func close() {
        guard !closing else { return }
        closing = true
        player.pause()
        // Re-lock portrait BEFORE the cover starts leaving, or the chat behind
        // gets caught (or stuck) sideways.
        VideoOrientation.setAllowsLandscape(false)
        if VideoOrientation.interfaceIsLandscape { VideoOrientation.rotate(to: .portrait) }
        withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) {
            shown = false
            dismissOffset = 0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32, execute: onClose)
    }
}

// The AVPlayerViewController host. Two jobs SwiftUI's VideoPlayer can't do:
// a CLEAR view background, so the letterbox doesn't paint the whole screen
// black (the opaque full-screen surface is what made the dismiss swipe look
// like it dragged the entire lightbox); and a non-stealing touch recognizer
// that mirrors "the user touched the player" up to SwiftUI, so our overlay
// buttons can fade roughly in step with the system chrome.
private struct PlayerSurface: UIViewControllerRepresentable {
    let player: AVPlayer
    let onTouch: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onTouch: onTouch) }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = player
        vc.showsPlaybackControls = true
        vc.updatesNowPlayingInfoCenter = false
        vc.view.backgroundColor = .clear
        let tap = UITapGestureRecognizer(target: context.coordinator,
                                         action: #selector(Coordinator.tapped))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        vc.view.addGestureRecognizer(tap)
        return vc
    }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        vc.view.backgroundColor = .clear // AVKit relayouts can repaint it black
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let onTouch: () -> Void
        init(onTouch: @escaping () -> Void) { self.onTouch = onTouch }
        @objc func tapped() { onTouch() }
        // Recognise alongside the player's own recognisers — never instead of.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }
    }
}
import SwiftUI
import UIKit

// 🤖 Reaches the UIScrollView underneath a SwiftUI ScrollView to set UIKit-only
// behaviour (keyboardDismissMode = .interactive: the keyboard tracks the finger
// AND the list keeps scrolling — SwiftUI's .scrollDismissesKeyboard(.interactively)
// freezes the scroll while the keyboard moves). The probe sits in the content;
// its superview chain passes through the scroll view.
private struct ScrollViewIntrospect: UIViewRepresentable {
    let configure: (UIScrollView) -> Void

    func makeUIView(context: Context) -> UIView {
        let probe = UIView()
        probe.isUserInteractionEnabled = false
        DispatchQueue.main.async { apply(from: probe) }
        return probe
    }

    func updateUIView(_ probe: UIView, context: Context) {
        DispatchQueue.main.async { apply(from: probe) }
    }

    private func apply(from probe: UIView) {
        // Up first (probe inside the scroll content), then down from the top —
        // covers both content and background placements.
        var view: UIView? = probe.superview
        var top: UIView = probe
        while let v = view {
            if let scroll = v as? UIScrollView {
                configure(scroll)
                return
            }
            top = v
            view = v.superview
        }
        if let scroll = Self.descendantScrollView(of: top) { configure(scroll) }
    }

    private static func descendantScrollView(of view: UIView) -> UIScrollView? {
        for sub in view.subviews {
            if let scroll = sub as? UIScrollView { return scroll }
            if let found = descendantScrollView(of: sub) { return found }
        }
        return nil
    }
}
