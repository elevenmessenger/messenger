import LChatCore
import SwiftUI
import AppKit
import WebKit
import UserNotifications
import Sparkle
import os
import Combine

// Verification tap for the native-identity store (log stream --predicate
// 'subsystem == "com.elevenmessenger.mac"'). Names, never keys.
extension Logger {
    static let identity = Logger(subsystem: "com.elevenmessenger.mac", category: "identity")
}

enum MacAppearance: String, CaseIterable {
    case system, light, dark

    var title: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var appKitAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

// A genuinely native macOS app — NOT Mac Catalyst. The window, sidebar, toolbar
// and menu bar are real AppKit-backed SwiftUI, so scrolling, the title bar and the
// menu bar feel like a Mac app instead of an iPad app in a window.
//
// Fully native: the feed, composer and crypto all run in Swift (LChatCore).
// The only WKWebViews left are SCOPED — mini-app panels (AppThreadWebView) and
// nothing else; the full-frame web fallback (and its paste-a-link join) is
// gone. Entry is by signing in with Eleven; identities ride the vault.
@main
struct LChatMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var app = MacAppState()
    // Observed here only so the View-menu items' enabled state tracks the pref.
    @AppStorage(ChatTextSize.key) private var chatTextSize = ChatTextSize.defaultSize

    init() {
        // Match the web feed's text rendering: style.css sets
        // -webkit-font-smoothing: antialiased, which turns OFF macOS's
        // stroke-dilating font smoothing — AppKit leaves it on, so the same
        // SF glyphs render visibly heavier in native text than in the
        // webview. This is the app-wide equivalent of that CSS.
        UserDefaults.standard.set(0, forKey: "AppleFontSmoothing")
        // Sockets heartbeat "active" while the app is frontmost (presence +
        // push suppression) — wired per platform because LChatCore can't see AppKit.
        ChatSocket.appIsActive = { NSApp.isActive }
#if DEBUG
        // Unread flips land in the Debug Events windows beside the frames
        // that did (or didn't) cause them (ThreadDebug.swift).
        ThreadEventLog.installStoreTaps()
#endif
    }

    private var commandApp: MacAppState { SpaceWindows.shared.activeState ?? app }

    var body: some Scene {
        // Keep one automatic root window so URL/reopen events cannot create
        // duplicates. Additional Space windows are opened explicitly from the rail.
        Window("Eleven", id: "main") {
            WindowViewport {
                RootView()
                    .modifier(MacWayInSheet())
                    .environmentObject(app)
                    .environmentObject(appDelegate.gentleReminder)
            }
                .frame(minWidth: 820, minHeight: 560)
                .onAppear {
                    appDelegate.appState = app
                    app.restorePendingInvite()
                }
                .onOpenURL { url in
                    // The browser sign-in handoff (elevenmessenger://
                    // home-session#…): claimed first, always.
                    if MacHomeSignIn.handleCallback(url, into: app) {
                        NSApp.activate(ignoringOtherApps: true)
                        return
                    }
                    // The join page's "Open in the app" (issue #1089's
                    // handoff cousin): elevenmessenger://add?url=<join or
                    // add-device link, fragment riding encoded inside the
                    // query value — the secret never reaches any server>.
                    // Validated here, then PRE-FILLS the Add-from-link sheet
                    // rather than joining — one confirming click, with the
                    // link visible, for any URL that arrived from outside.
                    // (An https invite that reaches here instead of as a
                    // browsing activity takes the same path.)
                    app.receiveOpenedURL(url)
                }
                // 🤖 A tapped https invite on a covered domain (applinks:
                // *.11ch.at etc.; the server's AASA lists this app for
                // /join/*) arrives as a browsing-web user activity, not a
                // URL open — before this, the Mac launched and did nothing.
                // Same gate, same pre-filled sheet, never a silent join.
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    if let url = activity.webpageURL { app.receiveOpenedURL(url) }
                }
        }
        // Hide the title bar so the feed runs to the top; the web header is made
        // draggable via an injected script (see ChatFeedWebView), and the top of the
        // rail drags via the system title-bar region. No title, toolbar, or toggle.
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1160, height: 820)
        .commands {
            CommandGroup(replacing: .newItem) {
                // File → New Space: the goes-to-eleven create flow (the rail's
                // "+"). ⇧⌘N, the new-container idiom. The Sidebar owns the
                // sheet; it opens on the tick.
                Button("New space") { commandApp.requestCreateSpace() }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(commandApp.instances.isEmpty)
            }
            CommandGroup(after: .newItem) {
                // A MENU shortcut, deliberately: a view-level hidden button
                // lost ⌘F whenever a greedy first responder (a mini-app's
                // WKWebView, a text view) swallowed the key equivalent — menu
                // items win the same way ⌘C does.
                Button("Find Chat…") { commandApp.focusSearchTick += 1 }
                    .keyboardShortcut("f", modifiers: .command)
                // ⌘[ / ⌘] step through the chat list (Slack's ⌥↑/↓, in the
                // bracket idiom Paul asked for). Ticks, not toggles — each
                // press must fire even when the direction repeats.
                Button("Previous Chat") { commandApp.cycleChatTick -= 1 }
                    .keyboardShortcut("[", modifiers: .command)
                Button("Next Chat") { commandApp.cycleChatTick += 1 }
                    .keyboardShortcut("]", modifiers: .command)
            }
            // View → Make Text Bigger/Smaller (Messages' menu), stepping the
            // same ladder as the Settings slider and the web's. The menu key
            // equivalent is "+", which strictly means ⌘⇧=; AppDelegate's key
            // monitor also maps the unshifted ⌘= press — what "cmd and plus"
            // physically is on most keyboards — like Messages/Safari accept.
            CommandGroup(before: .toolbar) {
                Button("Make Text Bigger") { ChatTextSize.bump(+1) }
                    .keyboardShortcut("+", modifiers: .command)
                    .disabled(ChatTextSize.snap(chatTextSize) >= ChatTextSize.stops.last!)
                Button("Make Text Smaller") { ChatTextSize.bump(-1) }
                    .keyboardShortcut("-", modifiers: .command)
                    .disabled(ChatTextSize.snap(chatTextSize) <= ChatTextSize.stops.first!)
                Button("Default Text Size") { ChatTextSize.reset() }
                    .keyboardShortcut("0", modifiers: .command)
                Divider()
            }
            // The keyboard's two message verbs (issue #392), the web feed's
            // ⌘R / ⌘T. Menu items for the same reason ⌘F is one: the composer
            // is a real NSTextView and a mini-app pane is a WKWebView, and
            // either would swallow a view-level key equivalent — a menu item
            // wins first, the way ⌘C does.
            CommandMenu("Message") {
                Button("Reply to Latest Message") { commandApp.replyLatestTick += 1 }
                    .keyboardShortcut("r", modifiers: .command)
                // ⌘R's thread-pane twin (thread-pane spec §3.5): opens the
                // latest message's thread in the docked pane instead of
                // staging a reply on the channel bar.
                Button("Reply in Thread to Latest Message") { commandApp.replyInThreadLatestTick += 1 }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                Button("React to Latest Message") { commandApp.reactLatestTick += 1 }
                    .keyboardShortcut("t", modifiers: .command)
            }
            // ⌘1…⌘9 jump straight to a space, like browser/Slack tabs. The
            // menu mirrors the rail: favourites (else the first nine active),
            // the rest under More, and the two ways a space arrives.
            CommandMenu("Spaces") {
                Button("Quick switch…") { commandApp.showPalette = true }
                    .keyboardShortcut("k", modifiers: .command)
                Divider()
                ForEach(Array(commandApp.menuSpaces.enumerated()), id: \.element.id) { index, chat in
                    Button(commandApp.pickerLabel(chat)) { commandApp.selection = chat.id }
                        .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                }
                if !commandApp.menuOverflow.isEmpty {
                    Menu("More") {
                        ForEach(commandApp.menuOverflow) { chat in
                            Button(commandApp.pickerLabel(chat)) { commandApp.selection = chat.id }
                        }
                    }
                }
                Divider()
                Button("Create a space") { commandApp.requestCreateSpace() }
                Button("Add from link…") { commandApp.requestAddFromLink() }
            }
            // Our own About item, so the standard panel can carry the git SHA
            // the build was stamped with (BuildInfo). Same position and title
            // as the one SwiftUI provides — it just opens the panel with
            // options.
            CommandGroup(replacing: .appInfo) {
                Button("About \(BuildInfo.appName)") { BuildInfo.showAboutPanel() }
            }
            // Sits right below "About Eleven" in the app menu.
            CommandGroup(after: .appInfo) {
                CheckForUpdatesView(updater: appDelegate.updaterController.updater)
            }
#if DEBUG
            // Dev builds only.
            CommandMenu("Debug") {
                // The client-wide event log — every WebSocket frame from
                // every mounted space (ThreadDebug.swift). The per-thread
                // view lives in the thread context menu.
                Button("All Received Events") { ThreadDebugWindows.showAll() }
            }
#endif
        }
        Settings {
            TabView {
                MacSettingsView()
                    .tabItem { Label("General", systemImage: "gearshape") }
                UpdatesSettingsView(updater: appDelegate.updaterController.updater)
                    .tabItem { Label("Updates", systemImage: "arrow.down.circle") }
                MacAdvancedSettingsView()
                    .tabItem { Label("Advanced", systemImage: "wrench.and.screwdriver") }
            }
            .environmentObject(app)
            // ONE fixed frame for the whole Settings window, here on the
            // TabView — per-pane frames made the window resize on every tab
            // switch (and shrink-and-stick after visiting the short Updates
            // pane). Panes size to fill; a grouped Form scrolls if it must.
            .frame(width: 600, height: 560)
        }
    }
}

// Owns notification authorization + delivery. Local notifications only (no APNs /
// no paid account): chat.js posts a decrypted preview via the `lchatNotify` bridge,
// we display it, and a tap jumps to that instance.
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var appState: MacAppState?
    // Gentle update reminders (UpdaterUI): scheduled checks publish into this
    // instead of popping Sparkle's dialog; the rail shows the indicator.
    let gentleReminder: GentleUpdateReminder
    let updaterController: SPUStandardUpdaterController

    override init() {
        let reminder = GentleUpdateReminder()
        gentleReminder = reminder
        updaterController = SPUStandardUpdaterController(
            startingUpdater: true, updaterDelegate: nil, userDriverDelegate: reminder)
        reminder.updater = updaterController.updater
        super.init()
    }

    // 🤖 The AppKit route for a tapped https invite (universal link): SwiftUI's
    // onContinueUserActivity covers the window-scene case; this covers a
    // delivery AppKit hands to the delegate instead (e.g. before the window's
    // hooks exist). Both funnel into receiveOpenedURL, which is idempotent.
    func application(_ application: NSApplication, continue userActivity: NSUserActivity,
                     restorationHandler: @escaping ([NSUserActivityRestoring]) -> Void) -> Bool {
        guard userActivity.activityType == NSUserActivityTypeBrowsingWeb,
              let url = userActivity.webpageURL else { return false }
        return appState?.receiveOpenedURL(url) ?? false
    }

    // Every activation pulls the vault — switching back from the browser or
    // another Mac is exactly when a home-page change is freshest.
    func applicationDidBecomeActive(_ notification: Notification) {
        appState?.pullHome()
        // 🤖 …and makes sure a Mac that looks locked really is (SealedRecheck).
        if let appState, SealedRecheck.shared.isDue { Task { await SealedRecheck.shared.run(into: appState) } }
        // 🤖 …and checks for a device asking to open your spaces (the web's
        // visible-tab poll, in the Mac's terms: while Eleven is active).
        MacApprovals.refresh()
        // 🤖 …and finishes an open-join-link request approved while away (JoinKnock).
        Task { @MainActor [weak self] in
            for inst in await JoinKnock.resumeApproved() { self?.appState?.addInstance(inst) }
        }
    }

    func applicationDidResignActive(_ notification: Notification) {
        MacApprovals.refresh()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        ClickLab.start()
        // Signposts + (consent-gated) perf recording, shared with iOS (Perf.swift).
        Perf.install()
        // The DEK-sync migrate-by-addition moment (#1089, flag-gated): an
        // existing signed-in install adds the synchronizable DEK item on its
        // first unlocked launch — write-gated on the account holding a SiwA
        // anchor; a no-op for everyone else.
        Task { await DEKSync.writeIfEligible() }
        // 🤖 The device-held key's: an unlocked install adds this Mac's own
        // wrap + label to the vault (HomeDeviceSync), so the web lists it
        // under "Your devices" and the account always has a way in. And the
        // approval inbox follows every session change (sign-in, unlock,
        // a fresh vault's first write, sign-out).
        Task { await HomeSync.ensureDeviceWrap() }
        NotificationCenter.default.addObserver(forName: SpaceKeys.tokenRefused, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.appState?.pullHome() } // 🤖 the list may hold a key that works
        }
        NotificationCenter.default.addObserver(forName: HomeSessionStore.didChange, object: nil,
                                               queue: .main) { _ in
            MainActor.assumeIsolated { MacApprovals.refresh() }
        }
        HeldList.watch { [weak self] in _ = self?.appState?.applyVault($0) } // 🤖
        // "cmd and plus": the View menu's ⌘+ equivalent strictly needs the
        // shifted key (⌘⇧=), but people press ⌘= and expect bigger text —
        // Messages and Safari both accept it, so map it here. (⌘− needs no
        // help; "-" is unshifted already.)
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers == "=" else { return event }
            ChatTextSize.bump(+1)
            return nil
        }
        // Delegate only — never ask here. Asking at launch, over an empty
        // window, gets a reflexive "Don't Allow" that's permanent; the ask
        // is the chat list's "Get a heads-up…" offer (NotifyNudge).
        let center = UNUserNotificationCenter.current()
        center.delegate = self
    }

    // Show the banner even when Eleven is frontmost — the web layer already dropped
    // the one chat you're actively reading, so anything that reaches here is wanted.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    // Tapping a notification brings Eleven forward and lands on the message it
    // was about: its space, its chat, and the bubble itself (waved, its thread
    // opened when the reply lives only there). The banner carries all three —
    // notifyIfBackgrounded stamps instance/thread/message into userInfo — so
    // this only has to hand them to the surfaces that own each step.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        // 🤖 "A device wants to open your spaces" (MacApprovals): its own
        // window, with the main one left where it is.
        if info["approval"] != nil {
            DispatchQueue.main.async {
                Task {
                    await MacApprovals.inbox.checkInbox()
                    MacApprovalWindow.shared.open()
                }
            }
            completionHandler()
            return
        }
        let id = info["instance"] as? String
        let thread = info["thread"] as? String
        let message = (info["message"] as? NSNumber)?.int64Value
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            if let id { self.appState?.selection = id }
            guard let thread else { return }
            // Both requests PARK until the surface that owns them can act — the
            // jump until its feed is the one on screen (consumeJump leaves a
            // target that isn't this thread's alone), the chat until its space
            // is active with threads in hand (consumeOpenThread) — so a tap into
            // a space this session never opened lands just as well as one into
            // the chat already in front of you. A turn after the space switch
            // simply lets the common case land on the first pass.
            DispatchQueue.main.async {
                if let message, message > 0 {
                    self.appState?.nativeJump = .init(thread: thread, message: message)
                }
                self.appState?.nativeOpenThread = thread
            }
        }
        completionHandler()
    }
}

// The saved chats (each a separate lchat instance) and which one is selected.
// Mirrors the iOS AppState, trimmed to what the Mac shell needs.
final class MacAppState: ObservableObject {
    var chats: [SavedChat] { get { shared.chats } set { shared.chats = newValue } }
    @Published var showPalette = false
    // Fetched group names (chat id -> name), shared by the rail and the ⌘K palette.
    var names: [String: String] { get { shared.names } set { shared.names = newValue } }
    // Fetched per-instance server photos (chat id -> image). Public branding served
    // in the clear at /api/server-avatar; the rail shows it instead of the initial
    // when set. Only populated for instances whose /api/group reports one.
    var avatars: [String: NSImage] { get { shared.avatars } set { shared.avatars = newValue } }
    // Chat ids, most-recently-selected first — drives the ⌘K palette order. The rail
    // keeps its own manual (drag-reorderable) order in `chats`.
    var recent: [String] { get { shared.recent } set { shared.recent = newValue } }
    // Native identities, keyed by origin ({token, name, keypair}), parked in
    // the Keychain (InstancesStore) — arriving via the vault (sign-in +
    // foreground pulls); everything native reads from here.
    var instances: [SavedInstance] { get { shared.instances } set { shared.instances = newValue } }
    // The photo / video the lightbox is showing (nil = closed). App-level state
    // because the overlay must cover the whole window, not the pane that
    // spawned it.
    // Only the viewer observes presentation changes. Publishing these on the
    // app invalidated every parked chat (and the window scene) when a photo
    // opened or its full-resolution image replaced the thumbnail.
    let lightboxes = LightboxState()
    var lightbox: LightboxItem? {
        get { lightboxes.photo }
        set { lightboxes.photo = newValue }
    }
    var videoLightbox: VideoLightboxItem? {
        get { lightboxes.video }
        set { lightboxes.video = newValue }
    }
    var youtubeLightbox: YouTubeLightboxItem? {
        get { lightboxes.youtube }
        set { lightboxes.youtube = newValue }
    }

    // The ⌘K bridge for the NATIVE surface: the active NativeChatView publishes
    // its thread list here (the webview's lchatPaletteItems equivalent), and
    // the palette requests a thread by writing nativeOpenThread, which the
    // active NativeChatView consumes.
    @Published var nativeChats: [NativePaletteChat] = []
    // Bumped by File ▸ Find Chat (⌘F) — the active surface focuses its search.
    @Published var focusSearchTick = 0
    // ⌘[ / ⌘] chat cycling: the SIGN of each change is the direction (the
    // counter moves ±1), and any change is one step — the active NativeChatView
    // observes it.
    @Published var cycleChatTick = 0
    // Message ▸ Reply to / React to Latest Message (⌘R / ⌘T, issue #392).
    // Ticks like the two above — pressing the same shortcut twice must fire
    // twice — consumed by whichever native feed is on screen.
    @Published var replyLatestTick = 0
    // Message ▸ Reply in Thread to Latest Message (⇧⌘R) — ⌘R's docked-pane
    // twin, the same tick shape.
    @Published var replyInThreadLatestTick = 0
    @Published var reactLatestTick = 0
    // File → New Space (and anything else app-level) asks for the create flow
    // by bumping this; RootView owns the takeover and opens on the tick.
    @Published var createSpaceTick = 0
    // Spaces → Add from link…: RootView owns the paste sheet.
    @Published var addFromLinkTick = 0
    // A join/add-device link handed over by the browser (the join page's
    // "Open in the app" → elevenmessenger://add?url=…). Pre-fills the
    // Add-from-link sheet — the sheet IS the confirming click; a URL arriving
    // from outside the app must never join silently. Consumed on sheet appear.
    @Published var pendingAddLink: String?
    // Context for the sheet when a rung opens it (the locked pane's "Link
    // from Your iPhone…" / "Ask for a New Invite…") — replaces the sheet's
    // generic subtitle for that one presentation. Consumed on sheet appear.
    @Published var addFromLinkHint: String?

    /// An invite that arrived from outside — the custom scheme's add form or
    /// an https universal link — reduced through the shared gate
    /// (pendingInviteLink) and parked to pre-fill the Add-from-link sheet.
    /// Anything else (a permalink, a stray URL) falls through untouched.
    /// Idempotent for the same link, so the SwiftUI activity hook and the
    /// AppKit delegate can both deliver one tap without harm.
    @discardableResult
    func receiveOpenedURL(_ url: URL) -> Bool {
        guard let link = pendingInviteLink(fromOpenedURL: url) else { return false }
        // 🤖 Parked in the Keychain too (PendingInviteStore — this device
        // only, an hour): quitting mid-sign-in no longer loses the invite.
        PendingInviteStore.shared.save(link)
        pendingAddLink = link
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    /// 🤖 A parked invite whose sheet never finished (the app quit, or the
    /// window closed under it): offer it again at launch. One for a space
    /// this Mac already holds comes back too: the sheet adopts it as the
    /// existing you (opens the space, a chat, a co-admin promotion), never
    /// a second membership.
    func restorePendingInvite() {
        guard pendingAddLink == nil, let link = PendingInviteStore.shared.load() else { return }
        pendingAddLink = link
    }

    func requestCreateSpace() { createSpaceTick += 1 }
    func requestAddFromLink(hint: String? = nil) {
        addFromLinkHint = hint
        addFromLinkTick += 1
    }

    // The Spaces menu's rail mirror: favourites when any exist, else the first
    // nine active spaces (⌘1…⌘9 follow this order); the rest fold under More.
    var menuSpaces: [SavedChat] {
        let active = chats.filter { !isArchived($0) }
        let starred = active.filter { isStarred($0) }
        return starred.isEmpty ? Array(active.prefix(9)) : Array(starred.prefix(9))
    }

    var menuOverflow: [SavedChat] {
        let active = chats.filter { !isArchived($0) }
        let shown = Set(menuSpaces.map(\.id))
        return active.filter { !shown.contains($0.id) }
    }
    // A "open this thread AND land on this message" request (search hits):
    // the matching feed consumes it once its history contains the target.
    @Published var nativeJump: NativeJumpTarget?
    struct NativeJumpTarget: Equatable {
        let thread: String
        let message: Int64
    }
    var nativeChatsOwner: String? // instance id, so a deactivating view only clears its own rows
    @Published var nativeOpenThread: String?
    // "Show the Threads list in this chat" — the header kebab's Threads row.
    // The header is painted by NativeChatView and the right-hand dock lives in
    // NativeFeedView, so the request crosses on this channel: the matching feed
    // consumes it and nils it.
    //
    // It carries a TICK, unlike nativeJump, because the header outlives the
    // feed: a group in Interface mode (and every app thread) draws the header
    // over a pane with no NativeFeedView mounted, so a click there strands the
    // request until the feed next appears. Without the tick the second click
    // would write the same chat id, onChange would see no change, and the row
    // would be dead for that chat for the rest of the session.
    @Published var nativeReplyThreadList: NativeThreadListRequest?
    struct NativeThreadListRequest: Equatable {
        let thread: String
        let tick: Int
    }
    private var threadListTick = 0
    func showReplyThreadList(_ thread: String) {
        threadListTick += 1
        nativeReplyThreadList = .init(thread: thread, tick: threadListTick)
    }

    struct NativePaletteChat: Equatable {
        let id: String
        let title: String
        let glyph: String?
        let avatar: AvatarSource? // the chat's real photo, when we hold the key
        var appId: String? = nil // set for app-threads — drives the identity mark
    }

    // Selecting a chat records it as most-recently-accessed (for the palette).
    @Published var selection: SavedChat.ID? {
        didSet {
            guard let s = selection, s != oldValue else { return }
            recent.removeAll { $0 == s }
            recent.insert(s, at: 0)
            MacChatsStore.saveRecent(recent)
        }
    }

    private let shared: SharedSpaceState
    private var sharedChanges: AnyCancellable?
    let windowID = UUID().uuidString
    var feedScrollAnchors: [String: NativeFeedModelCache.FeedScrollAnchor] = [:]
    // 🤖 This window's per-space stores + sockets (MacSpaceLive), outliving
    // the panes RootView mounts and unmounts. Not @Published — see MacSpaceLives.
    let spaceLives = MacSpaceLives()

    func paneKey(_ origin: String) -> String { windowID + ":" + origin }

    init(sharing source: MacAppState? = nil, selection initialSelection: SavedChat.ID? = nil) {
        shared = source?.shared ?? SharedSpaceState()
        // Launch into the space last open on this Mac (recent[0] — selection's
        // didSet keeps it current), falling back to the top of the rail.
        let chatIDs = Set(chats.map(\.id))
        selection = initialSelection ?? recent.first { chatIDs.contains($0) } ?? chats.first?.id
        sharedChanges = shared.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        // didSet doesn't fire during init. Restore before displaying windows.
        applyAppearance()
    }

    // Store (or refresh) the native identity for an origin, extracted from the
    // webview's session. Writes only on change, so the per-page-load extraction
    // doesn't hammer the Keychain; an unchanged identity keeps its resolved
    // myUserId/groupName. Signing out removes it (see remove(_:)).
    func noteIdentity(origin: String, token: String, name: String,
                      userPub: String, userPriv: String) {
        var inst = SavedInstance(origin: origin, deviceToken: token, screenName: name,
                                 userPub: userPub, userPriv: userPriv)
        if let i = instances.firstIndex(where: { $0.origin == origin }) {
            inst.myUserId = instances[i].myUserId
            inst.groupName = instances[i].groupName
            // Every locally-resolved field must survive the refresh — dropping
            // one silently reverts it on each page load (starred was cleared
            // this way, un-starring the space everywhere via the vault sync).
            inst.starred = instances[i].starred
            inst.archived = instances[i].archived
            // Especially addedAt: a page-load extraction is not a deliberate
            // add, so it must not re-arm the entry against a removal tombstone.
            inst.addedAt = instances[i].addedAt
            inst = inst.keepingSeed(from: instances[i]) // the post-quantum seed too
            guard instances[i] != inst else { return }
            instances[i] = inst
        } else {
            // A first extraction IS the join on this Mac — stamp it so the
            // entry beats any older home-page removal tombstone.
            inst.addedAt = Date().timeIntervalSince1970 * 1000
            instances.append(inst)
        }
        InstancesStore.save(instances)
        Logger.identity.info("stored native identity for \(origin, privacy: .public)")
    }

    var selected: SavedChat? { chats.first { $0.id == selection } }

    // 🤖 The space's on-screen name (SpaceNaming): its real name, else
    // "Unnamed space" — never its address (Paul, 2026-11-05). Feeds the rail
    // tooltip, Spaces menu, ⌘K palette, locked pane and window title.
    func serverName(_ chat: SavedChat) -> String {
        let n = realName(chat)
        return n.isEmpty ? SpaceNaming.unnamed : n
    }

    /// The real name, or "" while unknown: the public branding read
    /// (Sidebar.loadNames), else this Mac's native identity's cached name —
    /// which the ThreadStore fills by DECRYPTING a sealed space's branding,
    /// something the public read can never do.
    func realName(_ chat: SavedChat) -> String {
        let host = chat.origin?.host ?? ""
        if let n = names[chat.id] {
            let real = SpaceNaming.name(n, host: host)
            if !real.isEmpty { return real }
        }
        if let origin = chat.origin?.absoluteString,
           let inst = instances.first(where: { $0.origin == origin }) {
            return SpaceNaming.name(inst.groupName, host: host)
        }
        return ""
    }

    /// The space's address, but only when its label collides with another
    /// space's (two "Family"s, several unnamed) — the one place the address
    /// earns screen space: telling twins apart. "" otherwise.
    func twinDetail(_ chat: SavedChat) -> String {
        SpaceNaming.twinDetails(chats.map {
            (id: $0.id, label: serverName($0), host: $0.origin?.host ?? "")
        })[chat.id] ?? ""
    }

    /// One-line label for menus, tooltips, VoiceOver and window titles: the
    /// name, plus the address in parentheses only for a twin.
    func pickerLabel(_ chat: SavedChat) -> String {
        let twin = twinDetail(chat)
        return twin.isEmpty ? serverName(chat) : "\(serverName(chat)) (\(twin))"
    }

    // A stable hue per instance so its icon colour is the same across launches
    // (String.hashValue is randomised per process, so roll a small FNV-ish hash).
    func hue(for id: String) -> Double {
        var h: UInt64 = 5381
        for b in id.utf8 { h = (h &* 33) &+ UInt64(b) }
        return Double(h % 360) / 360.0
    }

    // Icon initials for the rail + palette. Single-word names get one letter; names
    // with two or more words get the first letters of the first two words (Campbell
    // Family → CF). Computed per-instance, independent of the other chats and their
    // order — so reordering the rail never changes an initial. 🤖 An unnamed space
    // gets "" (the icon draws a neutral glyph) — never letters from its address,
    // and never "US" from the "Unnamed space" placeholder.
    func initials() -> [String: String] {
        func words(_ chat: SavedChat) -> [Substring] {
            realName(chat).split { !($0.isLetter || $0.isNumber) }
        }
        func head(_ w: Substring?) -> String? { w?.first.map { String($0).uppercased() } }
        var out: [String: String] = [:]
        for chat in chats {
            let ws = words(chat)
            guard let first = head(ws.first) else { out[chat.id] = ""; continue }
            out[chat.id] = ws.count >= 2 ? first + (head(ws[1]) ?? "") : first
        }
        return out
    }

    // The screen name is entered in the web join flow (and editable later in the
    // profile), so adding a chat only needs its link.
    func add(url: String) {
        let chat = SavedChat(url: url, name: "")
        // De-dupe by token so re-adding an instance just re-selects it.
        if let i = chats.firstIndex(where: { $0.token != nil && $0.token == chat.token }) {
            selection = chats[i].id
        } else if let origin = chat.origin, let i = chats.firstIndex(where: { $0.origin == origin }) {
            // Same server, different link: you're already connected, so open what
            // you have instead of adding a second copy — the webview's keys are
            // per-origin, so a duplicate would just mirror the identical session
            // (and clutter the rail + ⌘K with twins). If the saved entry never got
            // a session (its old invite may be spent), adopt the fresh link so the
            // join can succeed — the webview only replays a join link when the
            // origin holds no session, so a working login is never disturbed.
            if chats[i].session == nil { chats[i].url = url }
            selection = chats[i].id
        } else {
            chats.append(chat)
            selection = chat.id
        }
        MacChatsStore.save(chats)
    }

    func remove(_ chat: SavedChat) {
        chats.removeAll { $0.id == chat.id }
        if selection == chat.id { selection = chats.first?.id }
        MacChatsStore.save(chats)
        // Signing out must not strand the chat's private key in the Keychain.
        if let origin = chat.origin?.absoluteString,
           instances.contains(where: { $0.origin == origin }) {
            instances.removeAll { $0.origin == origin }
            InstancesStore.save(instances)
            SpaceKeys.update { $0.forgetSetAside(at: origin) }
            Task { @MainActor in ComposerDraftStore.shared.removeAll(instance: origin) } // 🤖 its unsent drafts too
            Logger.identity.info("removed native identity for \(origin, privacy: .public)")
            syncHome()
        }
    }

    // ---- home-vault sync ----------------------------------------------------

    /// Instances in RAIL order (`chats` drives the rail; identities without a
    /// rail entry tail in their stored order) — the order the vault should hold.
    func instancesInRailOrder() -> [SavedInstance] {
        var rest = instances
        var out: [SavedInstance] = []
        for chat in chats {
            guard let origin = chat.origin?.absoluteString,
                  let i = rest.firstIndex(where: { $0.origin == origin }) else { continue }
            out.append(rest.remove(at: i))
        }
        return out + rest
    }

    /// Push the rail's order + stars to the home vault. DORMANT until Mac
    /// sign-in ships: the Keychain session is per-app, and the Mac has no
    /// sign-in entry point yet (needs the webcredentials entitlement — a real
    /// provisioning profile + this Mac registered — and the macOS 15 PRF API).
    /// Wired now so starring works locally and syncs the moment sign-in lands;
    /// until then Mac stars live on this device only (iOS-first, deliberately).
    func syncHome() { HomeSync.pushSoon(instances: instancesInRailOrder()) }

    /// The silent vault pull (app activation): stars/archive/order made on the
    /// home page or another device land here without a re-sign-in. applyVault
    /// is the same vault-wins merge sign-in uses.
    func pullHome() {
        // 🤖 A fresh account whose first vault write didn't land (offline at
        // the time): try again now — push writes it only with spaces to save.
        let fresh = HomeSessionStore.load()?.fresh == true
        if fresh { syncHome() }
        Task { @MainActor in
            // 🤖 …and a save that didn't land last time (MacSaveLine's "Not
            // saved to your Eleven account yet") retries on each activation.
            if !fresh, HomeSaveStatus.shared.state == .failed { syncHome() }
            if let contents = await pullList() {
                _ = applyVault(contents)
            }
        }
    }

    /// Apply home-page removals: drop any instance whose vault tombstone is
    /// newer than when this Mac gained it — AND its rail entry, because a
    /// lingering SavedChat would re-extract the webview's identity on next
    /// open (noteIdentity stamps addedAt=now) and resurrect the space. Chats
    /// with no native identity fall to the same rule (no addedAt to defend
    /// them — the account says the space is gone).
    func dropTombstoned(_ removed: [HomeVault.Tombstone]?) {
        guard let removed, !removed.isEmpty else { return }
        var dropped = false
        instances.removeAll { inst in
            let gone = HomeVault.tombstonedAt(removed, url: inst.origin) > (inst.addedAt ?? 0)
            if gone { dropped = true }
            return gone
        }
        chats.removeAll { chat in
            guard let origin = chat.origin?.absoluteString,
                  HomeVault.tombstonedAt(removed, url: origin) > 0,
                  !instances.contains(where: { $0.origin == origin }) else { return false }
            dropped = true
            return true
        }
        guard dropped else { return }
        InstancesStore.save(instances)
        MacChatsStore.save(chats)
        if let sel = selection, !chats.contains(where: { $0.id == sel }) {
            selection = chats.first?.id
        }
    }

    /// Sign-in merge — the vault wins: upsert each vault server's identity +
    /// star, ensure a rail entry (SavedChat) exists, and apply the vault's
    /// order to the rail (Mac-only chats tail). Returns how many servers were
    /// NEW to this Mac. The caller pushes after, so the write-back reflects
    /// the merged state (the iOS data-loss lesson).
    func applyVault(_ list: HomeVault.Contents) -> Int {
        let servers = list.servers, removed = list.removed
        dropTombstoned(removed)
        let keys = SpaceKeys.update { $0.saw(list) }
        var added = 0
        for s in servers {
            guard let creds = s.credentials else { continue }   // bookmark entry
            // Entry + tombstone at once = a stale client re-pushed a removed
            // space; upserting it would re-arm it here (and a fresh addedAt
            // would clear the tombstone on push). Let the vault heal instead.
            guard HomeVault.tombstonedAt(removed, url: s.url) == 0 else { continue }
            var inst = SavedInstance(origin: s.url, deviceToken: creds.token,
                                     screenName: creds.name ?? s.name ?? "",
                                     userPub: creds.userPub, userPriv: creds.userPriv,
                                     groupName: s.name ?? "",
                                     starred: s.isStarred ? true : nil,
                                     archived: s.isArchived ? true : nil, userPqPriv: creds.userPqPriv)
            if let i = instances.firstIndex(where: { $0.origin == s.url }) {
                inst.myUserId = instances[i].myUserId
                inst = keys.land(inst, on: instances[i]) // never drops a key that was never saved
                if inst.groupName.isEmpty { inst.groupName = instances[i].groupName }
                inst.addedAt = instances[i].addedAt
                instances[i] = inst
            } else {
                inst.addedAt = Date().timeIntervalSince1970 * 1000
                instances.append(inst)
            }
            if !chats.contains(where: { $0.origin?.absoluteString == s.url }) {
                chats.append(SavedChat(url: s.url, name: creds.name ?? ""))
                added += 1
            }
        }
        // Vault order drives the rail; Mac-only chats keep their relative order
        // at the end.
        var rest = chats
        var ordered: [SavedChat] = []
        for s in servers {
            if let i = rest.firstIndex(where: { $0.origin?.absoluteString == s.url }) {
                ordered.append(rest.remove(at: i))
            }
        }
        chats = ordered + rest
        InstancesStore.save(instances)
        MacChatsStore.save(chats)
        if selection == nil { selection = chats.first?.id }
        rescueSpaces(from: servers, removed: removed)
        return added
    }

    /// A single natively-created identity (the create-a-space claim): upsert
    /// the SavedInstance, ensure a rail entry, select it, and push the vault —
    /// applyVault's one-server sibling for a space born on this Mac.
    func addInstance(_ inst: SavedInstance) {
        SpaceKeys.update { [had = instances.first { $0.origin == inst.origin }] in $0.joined(inst, over: had) }
        if let i = instances.firstIndex(where: { $0.origin == inst.origin }) {
            instances[i] = inst
        } else {
            instances.append(inst)
        }
        InstancesStore.save(instances)
        if !chats.contains(where: { $0.origin?.absoluteString == inst.origin }) {
            chats.append(SavedChat(url: inst.origin, name: inst.screenName))
            MacChatsStore.save(chats)
        }
        selection = chats.first(where: { $0.origin?.absoluteString == inst.origin })?.id
        syncHome()
    }

    // ---- starring (rail = stars only; the rest fold under "More") ----------

    /// Star state lives on the shared SavedInstance (the same record iOS uses and
    /// the home vault syncs) — a chat is starred iff its native identity is.
    func isStarred(_ chat: SavedChat) -> Bool {
        guard let origin = chat.origin?.absoluteString else { return false }
        return instances.first { $0.origin == origin }?.isStarred ?? false
    }

    /// A chat can be starred once its native identity exists (extracted on first
    /// open). Before that there's nothing durable to pin the flag to.
    func canStar(_ chat: SavedChat) -> Bool {
        guard let origin = chat.origin?.absoluteString else { return false }
        return instances.contains { $0.origin == origin }
    }

    /// Star or unstar a chat: flip the flag on its SavedInstance and reposition
    /// BOTH lists with the vault's toggleStar semantics (star → end of the starred
    /// group, unstar → top of the rest), so the rail, iOS, and home stay in step.
    func toggleStar(_ chat: SavedChat) {
        guard let origin = chat.origin?.absoluteString,
              let i = instances.firstIndex(where: { $0.origin == origin }) else { return }
        var flipped = instances[i]
        flipped.starred = flipped.isStarred ? nil : true
        let starredInst = instances.filter { $0.origin != origin && $0.isStarred }
        let otherInst = instances.filter { $0.origin != origin && !$0.isStarred }
        instances = starredInst + [flipped] + otherInst
        InstancesStore.save(instances)
        // The rail renders from `chats` — mirror the same boundary move there.
        // (isStarred reads the just-updated instances, so partitioning is fresh.)
        if let j = chats.firstIndex(where: { $0.id == chat.id }) {
            let moved = chats.remove(at: j)
            let starredChats = chats.filter { isStarred($0) }
            let otherChats = chats.filter { !isStarred($0) }
            chats = starredChats + [moved] + otherChats
            MacChatsStore.save(chats)
        }
        syncHome()
    }

    /// Archived: hidden from the rail and the overflow list, reachable via the
    /// "…" menu's Archived group. Same identity-flag shape as starring (and
    /// synced to the vault the same way).
    func isArchived(_ chat: SavedChat) -> Bool {
        guard let origin = chat.origin?.absoluteString else { return false }
        return instances.first { $0.origin == origin }?.isArchived ?? false
    }

    /// Archive or unarchive a chat, repositioning BOTH lists with the vault's
    /// setArchived semantics (archive → drop the star, top of the archived
    /// group; unarchive → bottom of the active list — both the active/archived
    /// boundary), so the rail, iOS, and home stay in step.
    func toggleArchive(_ chat: SavedChat) {
        guard let origin = chat.origin?.absoluteString,
              let i = instances.firstIndex(where: { $0.origin == origin }) else { return }
        var flipped = instances[i]
        let on = !flipped.isArchived
        flipped.archived = on ? true : nil
        if on { flipped.starred = nil }   // leaving the rail
        let starredInst = instances.filter { $0.origin != origin && $0.isStarred && !$0.isArchived }
        let otherInst = instances.filter { $0.origin != origin && !$0.isStarred && !$0.isArchived }
        let archivedInst = instances.filter { $0.origin != origin && $0.isArchived }
        instances = starredInst + otherInst + [flipped] + archivedInst
        InstancesStore.save(instances)
        // The rail renders from `chats` — mirror the same boundary move there.
        // (isArchived reads the just-updated instances, so partitioning is fresh.)
        if let j = chats.firstIndex(where: { $0.id == chat.id }) {
            let moved = chats.remove(at: j)
            let activeChats = chats.filter { !isArchived($0) }
            let archivedChats = chats.filter { isArchived($0) }
            chats = activeChats + [moved] + archivedChats
            MacChatsStore.save(chats)
        }
        syncHome()
    }

    // Live-reorder the rail during a drag: pull the dragged chat out and reinsert it
    // at the hovered chat's slot. Call persistChats() when the drop lands.
    func reorder(_ dragging: SavedChat, over target: SavedChat) {
        guard dragging.id != target.id,
              let from = chats.firstIndex(where: { $0.id == dragging.id }),
              let to = chats.firstIndex(where: { $0.id == target.id }) else { return }
        let item = chats.remove(at: from)
        chats.insert(item, at: to)
    }

    func persistChats() {
        MacChatsStore.save(chats)
        syncHome()
    }

    // App-wide preference, independent of the selected space and chat palette.
    @Published var appearance = MacAppearance(rawValue:
        UserDefaults.standard.string(forKey: "nativeAppearance") ?? "system") ?? .system {
        didSet {
            UserDefaults.standard.set(appearance.rawValue, forKey: "nativeAppearance")
            applyAppearance()
        }
    }

    private func applyAppearance() {
        // nil releases the override so System keeps following macOS changes.
        NSApplication.shared.appearance = appearance.appKitAppearance
    }

}

// The Mac scaffold persists its server list to a JSON file in Application Support
// rather than the Keychain. Ad-hoc code signing (no identity on this machine)
// re-signs on every rebuild, which invalidates the Keychain item's ACL and makes
// macOS re-prompt for access on each launch. A file avoids that. Acceptable
// trade-off here: the app is non-sandboxed + ad-hoc, the real session keys already
// live in the webview's own on-disk store, and the saved invite URLs are new-format
// one-time secrets that are spent after joining. A ship build with a real signing
// identity should switch back to the Keychain (ChatsStore).
enum MacChatsStore {
    private static var base: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("lchat", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private static var fileURL: URL { base.appendingPathComponent("servers.json") }
    private static var recentURL: URL { base.appendingPathComponent("recent.json") }

    static func load() -> [SavedChat] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([SavedChat].self, from: data)) ?? []
    }

    static func save(_ chats: [SavedChat]) {
        guard let data = try? JSONEncoder().encode(chats) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    // Recency list for the ⌘K palette (most-recent-first chat ids). Stored beside
    // servers.json — the ids are the same invite URLs already persisted there.
    static func loadRecent() -> [String] {
        guard let data = try? Data(contentsOf: recentURL) else { return [] }
        return (try? JSONDecoder().decode([String].self, from: data)) ?? []
    }

    static func saveRecent(_ ids: [String]) {
        guard let data = try? JSONEncoder().encode(ids) else { return }
        try? data.write(to: recentURL, options: .atomic)
    }
}
