import Combine
import Foundation
import SwiftUI

// 🤖 The native host for Eleven's onboarding conversations (setup, welcome):
// binds FlowEngine to the real thread — folds the persisted transcript
// (`<app>.say` / `<app>.step` events plus the member's own chat messages,
// wire-identical to the web's, so a conversation started on one surface
// resumes on the other), runs the flow with native verbs (plain admin POSTs;
// the passkey ceremony is skipped by env.native), and persists each line as
// it's said. Everything sent is encrypted under the thread key first.
@MainActor
public final class ElevenConversationModel: ObservableObject {
    public struct Row: Identifiable {
        public let id = UUID()
        /// A stable message-shaped identity + timestamp so the transcript can
        /// render through the canonical MessageBubble.
        public var seq: Int64 = 0
        public var at: Int64 = 0
        public var kind: Kind
        public var chips: [FlowChip]?
        public enum Kind {
            case eleven(String)      // Eleven's bubble
            case action(String)      // a ✓ step line ("noted: you're Paul")
            case mine(String)        // the member's own message/answer
        }
    }

    private var nextSeq: Int64 = 0
    private func append(_ kind: Row.Kind, chips: [FlowChip]? = nil) {
        nextSeq += 1
        rows.append(Row(seq: nextSeq, at: Int64(Date().timeIntervalSince1970), kind: kind, chips: chips))
    }

    @Published public private(set) var rows: [Row] = []
    @Published public private(set) var typing = false
    @Published public var composerHint: String?
    /// The composer's inset field label ("Your name:") — rides say extras like
    /// the hint and follows the same reset rules.
    @Published public var composerLabel: String?
    @Published public private(set) var ready = false

    public let instance: SavedInstance
    public let thread: ChatThread
    let appId: String
    let sayType: String
    let stepType: String
    private let api: LChatAPI?
    private let key: GroupKey?
    private var socket: ChatSocket?
    private var engine: FlowEngine?
    private var env = FlowEnv()
    private var said: [String: Bool] = [:]
    private var steps: [String: (done: Bool, value: String)] = [:]
    private var foldedIds = Set<Int64>()
    private var answerHandler: ((FlowAnswer) -> Void)?
    /// Native navigation for the finish chips ("Say hi to {inviter}").
    public var openThread: ((String) -> Void)?
    /// The finish chip's Admin hop: open (creating if needed) the Admin app
    /// thread — the host owns thread creation and navigation.
    public var openAdmin: (() -> Void)?
    /// 🤖 Setup's "Invite people" chip: the host presents its invite sheet.
    public var openInvite: (() -> Void)?
    /// The welcome finish's "Browse open groups" chip — the host presents the
    /// Discover surface (the twin of the web's showDiscover).
    public var openDiscover: (() -> Void)?
    /// The "Fill in a form instead" chip — the host presents the quick-form
    /// sheet (ElevenQuickFormView), which submits back through applyQuickForm.
    public var openQuickForm: (() -> Void)?
    /// The key/access step's "Sign in" chip: the host opens the app's own
    /// Eleven sign-in (Mac: Settings; iOS: the doors sheet). Its presence is
    /// what makes bridge.canEnrol true — a host that can't offer a sign-in
    /// leaves it nil and the flows record the honest "this device holds the
    /// key" instead of pitching something that goes nowhere.
    public var signInToEleven: (() -> Void)?
    /// The closing plans beat's "See the paid plans" chip: the host opens the
    /// URL in the SYSTEM browser (iOS UIApplication.open, Mac NSWorkspace) —
    /// the plans page is home's, outside the app, and that's where choosing
    /// a plan happens (an accepted App Store trade, Paul 2026-10-03).
    public var openExternalURL: ((URL) -> Void)?
    /// 🤖 The welcome's phrase nudge "Make a phrase" chip: the host presents
    /// the make-a-phrase sheet in place (PhraseMakeSheet) and reports back
    /// through phraseSheetFinished — the beat's settle carries on from there.
    public var makePhrase: (() -> Void)?
    /// Set once the host's sheet saved a phrase (the beat's bridge.hasPhrase).
    private(set) var phraseSaved = false

    /// The host's report from the make-a-phrase sheet.
    public func phraseSheetFinished(saved: Bool) {
        if saved { phraseSaved = true }
    }

    /// 🤖 A phrase was saved on some other screen, such as "Make sure you can
    /// always get back in", which can open over this chat. If Eleven has
    /// already asked for one, that's the answer; if not, it never asks.
    private var phraseHeard: AnyCancellable?
    private func hearPhraseMade() {
        phraseSaved = true
        Self.phraseMade(asked: said["q-phrase-intro"] == true, env: env)
    }
    static func phraseMade(asked: Bool, env: FlowEnv) {
        if asked { env.vars["phraseOpened"] = .bool(true) } else { env.flags["phraseNudge"] = .bool(false) }
    }

    /// 🤖 "Not now" quiets the nudge for 30 days on this device (decision 5).
    nonisolated static let phraseNudgeSnoozeKey = "phrase_nudge_until"
    nonisolated static let phraseNudgeSnooze: TimeInterval = 30 * 24 * 60 * 60

    /// Due when this device opens the vault and 🤖 nothing but device keys does,
    /// home lists no phrase, and it isn't snoozed — the web's onlyDevicesUnlock,
    /// read natively (the app holds the account's vault; the space never does).
    nonisolated static func phraseNudgeDue(_ ways: HomeSync.UnlockWays, now: Date = Date(),
                               defaults: UserDefaults = .standard) -> Bool {
        if defaults.double(forKey: phraseNudgeSnoozeKey) > now.timeIntervalSince1970 { return false }
        return ways.saved && !ways.hasPhrase && !ways.beyondDevices && ways.rows.contains { $0.current }
    }
    /// Home's plans page for this space, settled before the setup flow runs
    /// (nil = no plans beat: paid / demo / self-hosted, or no home origin).
    var plansURL: URL?
    /// The plans beat's words, fetched once per model (re-entries reuse it).
    private var planBeat: (offered: Bool, words: PlanBook.Beat)?

    /// The welcome flow's name step just published a label — the host must
    /// also persist the name into the saved instance (outgoing payloads stamp
    /// SavedInstance.screenName; without this a flow rename fixes the roster
    /// but new messages keep carrying the old — or empty — name snapshot).
    public var onNameSet: ((String) -> Void)?

    public init?(instance: SavedInstance, thread: ChatThread, myUserId: String) {
        guard let appId = thread.appId, appId == "setup" || appId == "welcome",
              !thread.threadKeyB64.isEmpty else { return nil }
        self.instance = instance
        self.thread = thread
        self.appId = appId
        self.sayType = appId + ".say"
        self.stepType = appId + ".step"
        self.api = instance.baseURL.map { LChatAPI(baseURL: $0, token: instance.deviceToken) }
        self.key = try? GroupKey(base64url: thread.threadKeyB64)
        self.myUserId = myUserId
        phraseHeard = NotificationCenter.default.publisher(for: HomeSync.phraseMade).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.hearPhraseMade() }
        }
    }

    let myUserId: String

    public func start(roster: [RosterEntry], threads: [ChatThread]) {
        guard engine == nil else { return }
        Task { await load(roster: roster, threads: threads) }
    }

    public func stop() {
        socket?.stop()
        socket = nil
    }

    // MARK: history fold + engine start

    private func load(roster: [RosterEntry], threads: [ChatThread]) async {
        guard let api, let key else { return }
        // Kept for engine re-entries (the quick form's fast-fill restarts the
        // run the way a fresh open would — see restartFlow).
        envRoster = roster
        envThreads = threads
        let messages = await api.messages(thread: thread.id, after: 0)
        for m in messages { fold(id: m.id, blob: m.blob, key: key) }
        startSocket()
        ready = true
        await startEngine()
    }

    private func startEngine() async {
        guard let api, let flow = AppFlows.flow(appId) else { return }
        let env = FlowEnv()
        env.flags["native"] = .bool(true)
        // 🤖 #1376 / review P0-10: the device's screenName for this space is
        // copied from another space at join (the add-from-link sheets carry
        // the name you already go by). It is a SUGGESTION, not an answer:
        // treating it as answered (bridge.myName) made a second-space join
        // skip the greeting and the name step ("Welcome back — let's pick up
        // where we left off") and never publish a label, so everyone saw
        // "Someone". The welcome's answered-name is the label PUBLISHED here;
        // the carried name becomes the one-tap "I'm Sam" chip.
        let mine = envRoster.first(where: { $0.user_id == myUserId })
        publishedName = (mine?.label_blob?.isEmpty == false) ? (mine?.label ?? "") : ""
        let carried = instance.screenName.trimmingCharacters(in: .whitespacesAndNewlines)
        env.flags["suggested"] = .string(appId == "welcome" && publishedName.isEmpty ? carried : "")
        // 🤖 An admin can type someone's name into their invite, so having a
        // name here doesn't mean they've been before. Until Eleven has said
        // something in this chat, it's a first visit: greet them as one.
        env.flags["namedAtJoin"] = .bool(appId == "welcome"
            && (WelcomeLanding.namedAtJoin(instance) || (said.isEmpty && steps.isEmpty)))
        // The roster carries no role natively — the greeting falls back to
        // "run by one of its members" (setup's creator IS the admin anyway).
        env.flags["adminName"] = .string("")
        // The inviter: the other member of the joiner's first person-DM.
        var inviter = ""
        var pendingThreadId: String?
        if let dm = envThreads.first(where: { $0.kind == "dm" && $0.appId == nil }) {
            if let other = dm.members.first(where: { $0 != myUserId }),
               let entry = envRoster.first(where: { $0.user_id == other }) {
                inviter = entry.label
                pendingThreadId = dm.id
                inviterThread = dm
            }
        }
        env.flags["inviterName"] = .string(inviter)
        env.flags["hasPendingThread"] = .bool(pendingThreadId != nil)
        // Open groups (welcome only): existence, never names — a locked
        // level's name stays sealed by design. Joined rows don't count:
        // default-join groups already sit in the sidebar.
        if appId == "welcome" {
            let open = await api.openThreads()
            env.flags["openGroups"] = .bool(open.contains { row in
                !(row.joined ?? false) && ((row.open_tier ?? "").isEmpty || (row.eligible ?? false))
            })
        }
        let name = await api.groupName()
        env.space = ["name": .string(name), "nameSet": .bool(!name.isEmpty)]
        env.live["bridge.myName"] = { [weak self, instance] in
            guard let self, self.appId == "welcome" else { return .string(instance.screenName) }
            return .string(self.publishedName)
        }
        env.live["bridge.enrolled"] = { .bool(false) }
        env.live["bridge.fromHome"] = { .bool(false) }
        // Is this device actually signed in to Eleven? Read LIVE, per lookup:
        // claiming a space pushes it (key and all) into the account's vault
        // via HomeSync.pushSoon, which returns SILENTLY when there's no
        // session — so a signed-out device used to be told its key was "saved
        // with your Eleven account" when nothing had been pushed anywhere.
        // The flows branch on this now; both halves are honest.
        // 🤖 …and "signed in" here means the space can actually be saved: a
        // session that holds the account's key. A locked session (signed in
        // with Apple/email on a device that hasn't been approved yet) can't
        // push this space anywhere, so the flows must not tell the member
        // their access is secured (review P0-9).
        env.live["bridge.homeSignedIn"] = { .bool(HomeSessionStore.load()?.dek != nil) }
        // Can this host actually offer a sign-in? It can when it wired
        // signInToEleven — read live, because the shell assigns the callback
        // after the model is built, and a chip that goes nowhere is worse
        // than an honest line about where the key lives.
        env.live["bridge.canEnrol"] = { [weak self] in .bool(self?.signInToEleven != nil) }
        env.live["accessBackedUp"] = { .bool(HomeSessionStore.load() != nil) }
        // Eleven's closing plans beat (setup only): a FREE cloud space hears
        // the free tier said plainly and the paid plans talked through from
        // the live price book — the web's apps/setup.js fetchPlanBook twin.
        // Settled before the engine starts so every getter stays synchronous.
        // 🤖 The welcome's trailing phrase nudge (welcome.flow.js
        // phrase-nudge): settled before the engine starts so the getter stays
        // synchronous; a host with no sheet wired never offers it.
        if appId == "welcome" {
            var due = false
            if makePhrase != nil, HomeSessionStore.load()?.dek != nil,
               let ways = try? await HomeSync.unlockWays() {
                due = Self.phraseNudgeDue(ways)
            }
            env.flags["phraseNudge"] = .bool(due && !phraseSaved)
            env.live["bridge.hasPhrase"] = { [weak self] in .bool(self?.phraseSaved ?? false) }
        }
        if appId == "setup" {
            let beat = await loadPlanBeat(api: api)
            env.live["bridge.plansOffered"] = { .bool(beat.offered) }
            env.live["bridge.planPrices"] = { .bool(!beat.words.list.isEmpty) }
            env.live["bridge.planList"] = { .string(beat.words.list) }
            env.live["bridge.freeStorage"] = { .string(beat.words.freeStorage) }
        }
        let hop = pendingThreadId
        pendingHop = hop
        self.env = env
        let engine = FlowEngine(flow: flow, env: env, io: self)
        self.engine = engine
        engine.start()
    }

    private var pendingHop: String?

    /// Only a free cloud space hears the plans: the instance's own plan flag
    /// ("free") plus a home origin to point at. The book is best-effort — no
    /// book, and the beat keeps only its free-tier line.
    private func loadPlanBeat(api: LChatAPI) async -> (offered: Bool, words: PlanBook.Beat) {
        if let planBeat { return planBeat }
        let ctx = await api.planContext()
        var beat: (offered: Bool, words: PlanBook.Beat) = (false, PlanBook.Beat(list: "", freeStorage: ""))
        if ctx.entitlement == "free", let home = ctx.home {
            beat.offered = true
            beat.words = PlanBook.beat(await HomeClient(base: home).pricebook(), locale: .current)
            plansURL = PlanBook.plansPageURL(home: home, host: Self.hostOf(instance.baseURL))
        }
        planBeat = beat
        return beat
    }

    /// host[:port] — the web's location.host: the space the plans page opens for.
    static func hostOf(_ url: URL?) -> String {
        guard let url, let host = url.host else { return "" }
        if let port = url.port { return "\(host):\(port)" }
        return host
    }

    private var envRoster: [RosterEntry] = []
    /// The name this member has PUBLISHED in this space (their encrypted
    /// roster label), or "" — see startEngine's note on #1376.
    private var publishedName = ""
    /// The invite's DM (welcome only): where "Tom joined" goes.
    private var inviterThread: ChatThread?
    private var envThreads: [ChatThread] = []

    // Folds dedupe on CONVERSATION state (said keys, recorded steps, pending
    // own sends), not just message ids — our own optimistic rows race the
    // socket echo of the same event, and the REST response's id can lose that
    // race (the live-duplicates bug).
    // Internal rather than private so the parity tests can post a foreign
    // step the way the socket does.
    func fold(id: Int64, blob: String, key: GroupKey) {
        guard !foldedIds.contains(id), let data = try? key.decryptData(blob: blob),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        foldedIds.insert(id)
        let type = obj["type"] as? String
        if type == sayType {
            let k = obj["key"] as? String ?? (obj["text"] as? String ?? "")
            if said[k] == true { return } // already shown (our own echo)
            said[k] = true
            if let text = obj["text"] as? String, !text.isEmpty {
                append(.eleven(text))
            }
        } else if type == stepType {
            guard let step = obj["step"] as? String else { return }
            if steps[step]?.done == true { return } // already shown (our own echo)
            steps[step] = (true, obj["value"] as? String ?? "")
            if let label = obj["label"] as? String, !label.isEmpty {
                append(.action(label))
            }
            // Past that guard the step is FOREIGN — another device answering
            // this same conversation. If our engine is parked on a question,
            // the armed waiter belongs to a question that has now been
            // answered, so the next thing the member types would be filed as
            // its answer. Drop the run and re-derive from folded state, which
            // lands parked on the first genuinely-unanswered step. The web's
            // twin is apps/welcome.js's `folded` hook (#1521); history folds
            // before startEngine, so nothing is armed during the initial load.
            if answerHandler != nil { restartFlow() }
        } else if type == nil || type == "chat" {
            guard let text = obj["text"] as? String, !text.isEmpty else { return }
            if let i = pendingMine.firstIndex(of: text) {
                pendingMine.remove(at: i) // our own send's echo
                return
            }
            append(.mine(text))
        }
    }

    // Texts we've optimistically shown, awaiting their echo.
    private var pendingMine: [String] = []

    private func startSocket() {
        guard let base = instance.baseURL else { return }
        let socket = ChatSocket(baseURL: base, token: instance.deviceToken)
        socket?.onFrame = { [weak self] frame in
            guard let self, frame.thread_id == self.thread.id, frame.type == "msg",
                  frame.ephemeral != true, let id = frame.id, let blob = frame.blob,
                  let key = self.key else { return }
            self.fold(id: id, blob: blob, key: key)
        }
        socket?.start()
        self.socket = socket
    }

    // MARK: composer

    /// The member typed into the conversation: persist it as a normal chat
    /// message (the web transcript shows the real answers) and hand it to the
    /// flow's waiter if one is armed.
    ///
    /// Returns false when the write never landed, and then nothing advances:
    /// the optimistic row is rolled back and the waiter stays armed. A flow
    /// that walked on past an unpersisted answer would ask the same question
    /// again on the next launch — the answer lived only in memory, and a fresh
    /// run folds the thread history, which never heard about it. That is the
    /// "it started the conversation over" report (#1520). Web has held this
    /// line since its composer was written ("never silently drop what was
    /// typed", apps/chat.js); native used to discard the result.
    @discardableResult
    public func send(_ text: String) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        append(.mine(trimmed))
        let seq = nextSeq // remove by identity: a socket fold can land mid-await
        pendingMine.append(trimmed)
        guard await postEvent(["text": trimmed]) else {
            rows.removeAll { $0.seq == seq }
            if let i = pendingMine.lastIndex(of: trimmed) { pendingMine.remove(at: i) }
            return false
        }
        if let handler = answerHandler {
            answerHandler = nil
            composerHint = nil
            composerLabel = nil
            handler(FlowAnswer(text: trimmed))
        }
        return true
    }

    /// Test seam: the model's one write path. Tests drive conversation state
    /// with no server, and what matters most here is the FAILED write — that
    /// nothing advances on it — so both answers have to be expressible.
    var postEventForTests: (([String: Any]) async -> Bool)?

    // Stamp the transport fields and POST the encrypted payload as a message
    // (the same wire the web's emit rides; REST so a pre-socket line lands).
    @discardableResult
    private func postEvent(_ fields: [String: Any]) async -> Bool {
        if let postEventForTests { return await postEventForTests(fields) }
        guard let key, let base = instance.baseURL else { return false }
        var obj = fields
        obj["name"] = instance.screenName
        obj["ts"] = Int64(Date().timeIntervalSince1970 * 1000)
        if !myUserId.isEmpty { obj["uid"] = myUserId }
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let blob = try? key.encryptData(data) else { return false }
        var comps = URLComponents(url: base.appending(path: "api/messages"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "token", value: instance.deviceToken)]
        guard let url = comps.url,
              let body = try? JSONSerialization.data(withJSONObject: ["thread_id": thread.id, "blob": blob]) else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        guard let (respData, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return false }
        // Mark the echo folded so the socket doesn't duplicate the row.
        struct Resp: Decodable { let id: Int64? }
        if let r = try? JSONDecoder().decode(Resp.self, from: respData), let id = r.id {
            foldedIds.insert(id)
        }
        return true
    }

    // MARK: the quick form ("Fill in a form instead")

    /// Which quick form the sheet draws ("setup" | "welcome") + its prefills.
    public var quickFormIsSetup: Bool { appId == "setup" }
    /// The current space name, only when it was explicitly set (the flow's
    /// "Keep" affordance becomes a prefill).
    public var quickFormSpaceName: String {
        (env.space["nameSet"]?.truthy == true) ? (env.space["name"]?.stringValue ?? "") : ""
    }

    /// Fast-fill: run the SAME verbs and emit the SAME step records the
    /// conversational path would (labels verbatim from the flow documents),
    /// then re-enter the flow so it resumes over the recorded steps — no taps
    /// needed. Native flows skip the access/keys sign-in and the photo step,
    /// so no records are needed for those here. Returns a user-facing error
    /// message (the sheet stays open), or nil on success.
    public func applyQuickForm(_ v: QuickFormValues) async -> String? {
        // The typed answer's clean-before-cap rule (flow.js / FlowEngine twin).
        let name = String(cleanNameAnswer(v.name).prefix(32))
        guard !name.isEmpty else { return "Add your name to continue." }
        _ = await verb("setMyName", args: [.string(name)])
        await recordIfNew(step: "name", label: "noted: you're \(name)", value: name)
        if appId == "setup" {
            let space = v.spaceName.trimmingCharacters(in: .whitespacesAndNewlines)
            let r = await verb("setGroupName", args: [.string(space)])
            if FlowEngine.resultKey(r) == "invalid" {
                return "That space name didn't stick — it needs to be 1–60 characters."
            }
            if FlowEngine.resultKey(r) != "ok" {
                return "Something went wrong saving the space name — try again in a moment."
            }
            await recordIfNew(step: "group", label: "named this space “\(space)”", value: space)
            let email = v.email.trimmingCharacters(in: .whitespacesAndNewlines)
            if email.isEmpty {
                await recordIfNew(step: "email", label: "skipped the contact email", value: "skipped")
            } else {
                if FlowEngine.resultKey(await verb("setContactEmail", args: [.string(email)])) != "ok" {
                    return "That doesn't look like an email address — fix it, or leave it empty."
                }
                await recordIfNew(step: "email", label: "noted a contact email", value: email)
            }
            _ = await verb("setUserInvites", args: [.bool(v.membersInvite)])
            await recordIfNew(step: "invites",
                              label: v.membersInvite ? "decided members can invite people"
                                                     : "decided only the admin invites people",
                              value: v.membersInvite ? "members" : "admin only")
            // The extras trio mirrors the conversation's two paths: everything
            // on is the one-tap record (defaults are already on server-side),
            // anything off walks the granular records, writing each gate.
            if v.ai && v.bots && v.apps {
                await recordIfNew(step: "extras", label: "kept all the extras on", value: "all-on")
            } else {
                for (key, on, noun) in [("ai", v.ai, "AI"), ("bots", v.bots, "bots"), ("apps", v.apps, "apps")] {
                    _ = await verb("setFeature", args: [.string(key), .bool(on)])
                    await recordIfNew(step: "extras-\(key)",
                                      label: on ? "enabled \(noun)" : "switched \(noun) off",
                                      value: on ? "on" : "off")
                }
            }
        }
        restartFlow()
        return nil
    }

    // The flow never re-records a done step (recordIfNew discipline) — a form
    // submitted after some conversational answers mustn't duplicate their
    // action lines; its verbs still ran, so the changed values apply.
    private func recordIfNew(step: String, label: String, value: String) async {
        if done(step) { return }
        await record(step: step, label: label, value: value)
    }

    /// A clean re-entry: the live engine is parked mid-step (its armed ask and
    /// settle belong to the step the form just answered), so rather than poke
    /// its internals, drop it and start a fresh run — the exact path a fresh
    /// open takes. The new run folds the fast-filled records (the model's
    /// `steps`/`said` maps carry them) and walks the remaining steps to the
    /// finish on its own — the "advance without user taps".
    private func restartFlow() {
        cancelAnswer()
        engine = nil
        Task { @MainActor in await startEngine() }
    }
}

/// What the quick-form sheet collects. Native flows skip the access/keys
/// sign-in and the photo step, so: welcome = name only; setup adds the space
/// name, contact email, invites, and the extras trio.
public struct QuickFormValues: Sendable {
    public var name = ""
    public var spaceName = ""
    public var email = ""
    public var membersInvite = true
    public var ai = true
    public var bots = true
    public var apps = true
    public init() {}
}

// MARK: - the flow io

extension ElevenConversationModel: FlowIO {
    public func say(_ text: String, chips: [FlowChip]?, extra: FlowSayExtra) async {
        let sayKey = extra.key ?? text
        // The typing beat: on, held a readable moment scaled to length, off
        // once the bubble is in the transcript (eleven.js's pacing, simplified).
        let alreadySaid = !extra.local && said[sayKey] == true
        if !text.isEmpty && !alreadySaid {
            typing = true
            let ms = min(2000.0, 500.0 + Double(text.count) * 4)
            try? await Task.sleep(nanoseconds: UInt64(ms * 1_000_000))
            typing = false
        }
        if !text.isEmpty {
            if extra.local {
                append(.eleven(text), chips: chips)
            } else if !alreadySaid {
                said[sayKey] = true
                append(.eleven(text), chips: chips)
                await postEvent(["type": sayType, "key": sayKey, "text": text])
            } else if let chips {
                // Re-run over a said line: attach the chips to a fresh row's
                // stead — the last transcript row carries them.
                attachChips(chips)
            }
        } else if let chips {
            attachChips(chips)
        }
        // Each fresh persisted line RESETS the hint unless it carries its own —
        // a question's placeholder ("Type a contact email") must not outlive
        // the step that asked it. Local lines (resume greetings) leave it be.
        if extra.hint != nil || extra.attachHint != nil {
            composerHint = extra.hint ?? extra.attachHint
        } else if !extra.local {
            composerHint = nil
        }
        // The inset field label follows the same lifecycle as the hint.
        if extra.label != nil {
            composerLabel = extra.label
        } else if !extra.local {
            composerLabel = nil
        }
    }

    private func attachChips(_ chips: [FlowChip]) {
        if var last = rows.last {
            last.chips = chips
            rows[rows.count - 1] = last
        }
    }

    public func ask(_ handler: @escaping (FlowAnswer) -> Void) {
        answerHandler = handler
    }

    public func cancelAnswer() {
        answerHandler = nil
        composerHint = nil
        composerLabel = nil
    }

    /// FlowIO's step write. The protocol returns nothing on purpose — its web
    /// twin (flow.js's `io.record`) ignores the result too, and the engine
    /// contract is one of the things the platforms must not drift on. Callers
    /// that need to know whether it landed use persistStep.
    public func record(step: String, label: String, value: String) async {
        await persistStep(step: step, label: label, value: value)
    }

    /// Ledger our own record BEFORE the write — the socket echo of this very
    /// event must read as ours, not as a foreign answer (which re-derives the
    /// run; see fold). On a failed write we put the step back exactly as it
    /// was: an in-memory step that never reached the thread log makes THIS run
    /// believe the question is answered while the NEXT run — which folds only
    /// what persisted — asks it again (#1520).
    @discardableResult
    func persistStep(step: String, label: String, value: String) async -> Bool {
        let previous = steps[step]
        steps[step] = (true, value)
        var seq: Int64?
        if !label.isEmpty {
            append(.action(label))
            seq = nextSeq
        }
        guard await postEvent(["type": stepType, "step": step, "label": label, "value": value]) else {
            steps[step] = previous
            if let seq { rows.removeAll { $0.seq == seq } }
            return false
        }
        return true
    }

    public func done(_ step: String) -> Bool { steps[step]?.done ?? false }

    public func delay(ms: Double, _ fn: @escaping () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(ms * 1_000_000))
            fn()
        }
    }

    public func verb(_ name: String, args: [FlowJSON]) async -> FlowJSON {
        if name == "openPlans" {
            // "See the paid plans": home's plans page for this space, in the
            // system browser — no instance API involved. The chip records its
            // step either way.
            if let plansURL { openExternalURL?(plansURL) }
            return .null
        }
        guard let api else { return .bool(false) }
        switch name {
        case "setMyName":
            let raw = args.first?.stringValue ?? ""
            let capped = String(raw.prefix(32))
            guard !capped.isEmpty else { return .bool(false) }
            let arriving = publishedName.isEmpty
            await publishLabel(capped)
            publishedName = capped
            onNameSet?(capped)
            if appId == "welcome", arriving, let dm = inviterThread {
                await announceArrival(in: dm, name: capped)
            }
            return .null
        case "setGroupName":
            let name = (args.first?.stringValue ?? "").trimmingCharacters(in: .whitespaces)
            guard (1...60).contains(name.count) else { return .string("invalid") }
            let ok = await api.setGroupSettings(name: name)
            if ok { env.space["name"] = .string(name); env.space["nameSet"] = .bool(true) }
            return .string(ok ? "ok" : "error")
        case "setContactEmail":
            let email = (args.first?.stringValue ?? "").trimmingCharacters(in: .whitespaces)
            guard email.contains("@"), email.contains(".") else { return .string("invalid") }
            return .string(await api.setGroupSettings(adminEmail: email) ? "ok" : "error")
        case "setUserInvites":
            let on = args.first.map { $0.truthy } ?? true
            _ = await api.setAdminSettings(["user_invites": on])
            return .null
        case "setFeature":
            // The extras steps' gates ("ai" | "bots" | "apps" → ai_enabled etc.).
            // Whitelisted so flow data can't name an arbitrary settings key.
            guard let key = args.first?.stringValue, ["ai", "bots", "apps"].contains(key) else { return .null }
            let enabled = args.count > 1 ? args[1].truthy : true
            _ = await api.setAdminSettings(["\(key)_enabled": enabled])
            return .null
        case "markSetupComplete":
            _ = await api.setAdminSettings(["setup_complete": true])
            return .null
        case "deferBackupReminders":
            return .null // native access is the sign-in; nothing to nag about
        case "openPendingThread":
            if let hop = pendingHop { openThread?(hop) }
            return .null
        case "savePasskey":
            // Same verb name as the web (one vocabulary in the flow data), a
            // different act: no ceremony here — the host opens the app's own
            // Eleven sign-in, and the step's settle picks the session up when
            // it lands.
            signInToEleven?()
            return .null
        case "openAdmin":
            openAdmin?()
            return .null
        case "openInvite":
            openInvite?()
            return .null
        case "openDiscover":
            openDiscover?()
            return .null
        case "openQuickForm":
            openQuickForm?()
            return .null
        case "makePhrase":
            makePhrase?()
            return .null
        case "snoozePhraseNudge":
            UserDefaults.standard.set(Date().timeIntervalSince1970 + Self.phraseNudgeSnooze,
                                      forKey: Self.phraseNudgeSnoozeKey)
            return .null
        default:
            return .null // unknown/web-only verbs are quiet no-ops natively
        }
    }

    // 🤖 "Tom joined" — the web's announceArrival twin. Once per space, the
    // moment a joiner first gives their name, an ordinary encrypted action
    // message lands in the invite's DM, so the inviter hears about it (push
    // included). The server can't write that line: names are E2E.
    private func announceArrival(in dm: ChatThread, name: String) async {
        let marker = "lchat.arrived|" + instance.id + "|" + dm.id
        guard !UserDefaults.standard.bool(forKey: marker), let api,
              let key = try? GroupKey(base64url: dm.threadKeyB64) else { return }
        struct Arrival: Encodable {
            let name: String; let text: String; let ts: Int64; let action: Bool; let uid: String?
        }
        let payload = Arrival(name: name, text: "\(name) joined",
                              ts: Int64(Date().timeIntervalSince1970 * 1000), action: true,
                              uid: myUserId.isEmpty ? nil : myUserId)
        guard let blob = try? key.encryptJSON(payload) else { return }
        if await api.postMessage(thread: dm.id, blob: blob) {
            UserDefaults.standard.set(true, forKey: marker)
        }
    }

    // The member's screen name, encrypted under the instance key (the web's
    // publishMyLabel): the server holds only the blob.
    private func publishLabel(_ name: String) async {
        guard let api else { return }
        // The instance key comes wrapped to us on the roster path; SpaceClaim
        // minted it for creators. Fetch + unwrap via the instance keypair.
        guard let wrapped = await api.instanceKeyWrapped() else {
            // A keyless joiner mid-welcome (#1376): the grant hasn't landed
            // yet. Park the name — ThreadStore's keyless loop is already
            // nudging holders, and the refresh that unwraps the granted key
            // publishes the parked name. onNameSet persisted it locally, so
            // outgoing messages carry it in the meantime.
            PendingLabel.park(name, instanceID: instance.id)
            await api.nudgeInstanceKey()
            return
        }
        guard let raw = try? ECIES.unwrap(wrappedB64: wrapped, privPkcs8B64: instance.userPriv),
              let ik = try? GroupKey(rawKey: raw),
              let blob = try? ik.encryptJSON(name) else { return }
        if await api.postLabel(labelBlob: blob) {
            // A name parked in an earlier keyless moment is superseded.
            PendingLabel.clear(instanceID: instance.id)
        }
    }
}

// MARK: - cache: one live conversation per thread (leaving and returning
// resumes the same run; the flow also resumes from recorded state cold).

@MainActor
public final class ElevenConversationCache {
    public static let shared = ElevenConversationCache()
    private var models: [String: (model: ElevenConversationModel, seedKey: String)] = [:]

    public func model(for instance: SavedInstance, thread: ChatThread,
                      myUserId: String) -> ElevenConversationModel? {
        let key = instance.id + "|" + thread.id
        if let had = models[key] {
            if had.seedKey == instance.seed(for: thread) { return had.model }
            had.model.stop()
        }
        guard let model = ElevenConversationModel(instance: instance, thread: thread,
                                                  myUserId: myUserId) else { return nil }
        models[key] = (model, instance.seed(for: thread))
        return model
    }
}
