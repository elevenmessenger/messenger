import Foundation

// 🤖 Landing a member in Eleven's welcome conversation, natively — the native
// arm of the web's maybeStartWelcome. The conversation itself runs natively
// too (FlowEngine + the bundled Flows/welcome.json, hosted by
// ElevenConversationModel — wire-identical to the web's welcome.flow.js, so a
// conversation started on one surface resumes on the other); the shell's job
// here is to OPEN that thread on first entry into a space, and only while the
// conversation is unfinished.
//
// "Unfinished" is read from the conversation's own persisted state: the flow's
// finish step records itself into the encrypted "apps" snapshot, which native
// can decrypt with the thread key it already holds. The server sees ciphertext
// throughout, as ever. Once per (device, instance): a UserDefaults flag stops
// repeat landings — after that the thread is just another row in the list.
@MainActor
public enum WelcomeLanding {
    static func flagKey(_ instance: SavedInstance) -> String { "welcomeLanded-" + instance.id }
    static func pendingKey(_ instance: SavedInstance) -> String { "welcomePending-" + instance.id }

    /// Flag a freshly-claimed join for the welcome landing (SpaceClaim) — the
    /// joiner-side twin of SetupLanding.markPending, and the native form of
    /// join.js's markWelcomePending. A fresh join must land even if an earlier
    /// life of this space (same origin, e.g. left and re-invited) already
    /// landed once on this device, so the once-per-device flag re-arms here.
    /// `namedAtJoin`: the joiner already gave their name on the way in (an
    /// open join link's form), so the welcome skips the name question
    /// without greeting them as a returning member (welcome.json resumedIf;
    /// the web's lchat_welcome_pending `named`).
    public static func markPending(_ instance: SavedInstance, namedAtJoin: Bool = false) {
        UserDefaults.standard.set(true, forKey: pendingKey(instance))
        UserDefaults.standard.removeObject(forKey: flagKey(instance))
        if namedAtJoin {
            UserDefaults.standard.set(true, forKey: namedKey(instance))
        } else {
            UserDefaults.standard.removeObject(forKey: namedKey(instance))
        }
    }

    static func namedKey(_ instance: SavedInstance) -> String { "welcomeNamedAtJoin-" + instance.id }

    /// Whether this device's join already carried the member's name.
    public static func namedAtJoin(_ instance: SavedInstance) -> Bool {
        UserDefaults.standard.bool(forKey: namedKey(instance))
    }

    /// Whether a native claim armed the welcome conversation for this space.
    /// Stays true after landing (reopening the thread mid-conversation resumes
    /// it) and clears for good once the flow's finish marker is seen.
    public static func isPending(_ instance: SavedInstance) -> Bool {
        UserDefaults.standard.bool(forKey: pendingKey(instance))
    }

    /// The welcome thread to auto-open on this device, or nil (none exists,
    /// already landed once, or the conversation is finished). Marks the flag
    /// when it answers, so callers can just open what they're handed.
    public static func threadToLand(instance: SavedInstance, threads: [ChatThread]) async -> ChatThread? {
        guard let thread = welcomeThread(in: threads) else {
            return nil
        }
        let key = flagKey(instance)
        guard !UserDefaults.standard.bool(forKey: key) else { return nil }
        UserDefaults.standard.set(true, forKey: key)
        if await conversationFinished(instance: instance, thread: thread, app: "welcome") {
            UserDefaults.standard.removeObject(forKey: pendingKey(instance)) // done — disarm for good
            return nil
        }
        return thread
    }

    /// The space's welcome app-thread, when it's one we can land in (keyed,
    /// not closed). Pure — the shared first step of every landing decision.
    static func welcomeThread(in threads: [ChatThread]) -> ChatThread? {
        threads.first(where: { $0.appId == "welcome" && !$0.threadKeyB64.isEmpty && !$0.hidden })
    }

    /// 🤖 After a sign-in restores spaces onto a FRESH device: the one space
    /// whose welcome is still unfinished (a landable welcome thread, finish
    /// marker missing), or nil when none or more than one qualify — with
    /// several half-started welcomes, guessing which one the member means is
    /// worse than the spaces home. A peek: it never writes the landed flag;
    /// entering the space runs threadToLand as usual, which lands (and flags)
    /// it.
    ///
    /// Deliberately NOT gated on the landed flag: a fresh device has none,
    /// except for a space whose pane mounted the moment the restore landed
    /// (the Mac selects the rail's head at once, and its pane lands its own
    /// welcome) — and that space must still COUNT, or a second unfinished
    /// space would look like the only one.
    ///
    /// `threads` loads a space's thread list (the platform owns the stores);
    /// `finished` reads the flow's finish marker — injected so the choice is
    /// testable without a server. Walks in order and stops at the second
    /// candidate, since "exactly one" is already lost by then.
    public static func soleUnfinishedWelcome(
        among instances: [SavedInstance],
        threads: (SavedInstance) async -> [ChatThread],
        finished: ((SavedInstance, ChatThread) async -> Bool)? = nil
    ) async -> SavedInstance? {
        var found: SavedInstance?
        for inst in instances {
            guard let thread = welcomeThread(in: await threads(inst)) else { continue }
            let done: Bool
            if let finished {
                done = await finished(inst, thread)
            } else {
                done = await conversationFinished(instance: inst, thread: thread, app: "welcome")
            }
            if done { continue }
            if found != nil { return nil } // a second one — ambiguous, stay home
            found = inst
        }
        return found
    }

    // The flow's finish step records { steps: { finish: { done: true } } } into
    // the app's state. No snapshot yet = a fresh conversation → land.
    // (The snapshot can lag the log by a few seconds; worst case is landing in
    // a just-finished conversation once — the embed itself re-checks the full
    // log and never re-arms the flow.)
    static func conversationFinished(instance: SavedInstance, thread: ChatThread, app: String) async -> Bool {
        guard let base = instance.baseURL else { return false }
        let api = LChatAPI(baseURL: base, token: instance.deviceToken)
        guard let snap = await api.threadState(thread: thread.id, slot: "apps"), !snap.blob.isEmpty,
              let gk = try? GroupKey(base64url: thread.threadKeyB64),
              let data = try? gk.decryptData(blob: snap.blob),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        let states = json["states"] as? [String: Any]
        let state = states?[app] as? [String: Any]
        let steps = state?["steps"] as? [String: Any]
        let finish = steps?["finish"] as? [String: Any]
        return finish?["done"] as? Bool ?? false
    }
}

// 🤖 Landing a space CREATOR in Eleven's admin setup conversation — the
// creator-side sibling of WelcomeLanding, gated on an explicit pending flag
// the create-space claim sets (never a scan): only a natively-created space
// lands here, so an old admin's long-finished setup thread (from before the
// finish step recorded a marker) is never resurfaced. The same flag arms the
// conversation inside the thread's webview (embed.armSetup — see
// FeedWebCache/AppThreadWebView), and both quietly stand down once the
// flow's recorded finish marker appears.
@MainActor
public enum SetupLanding {
    static func pendingKey(_ instance: SavedInstance) -> String { "setupPending-" + instance.id }
    static func landedKey(_ instance: SavedInstance) -> String { "setupLanded-" + instance.id }

    /// Flag a freshly-claimed space for the setup landing (SpaceCreationFlow).
    public static func markPending(_ instance: SavedInstance) {
        UserDefaults.standard.set(true, forKey: pendingKey(instance))
    }

    /// Whether this space's setup conversation should be armed in the thread's
    /// embedded webview (embed.armSetup). Stays true after landing — reopening
    /// the thread mid-conversation resumes it; the embed no-ops once finished.
    public static func isPending(_ instance: SavedInstance) -> Bool {
        UserDefaults.standard.bool(forKey: pendingKey(instance))
    }

    /// The setup thread to auto-open (once per device+instance), or nil.
    public static func threadToLand(instance: SavedInstance, threads: [ChatThread]) async -> ChatThread? {
        guard isPending(instance),
              let thread = threads.first(where: { $0.appId == "setup" && !$0.threadKeyB64.isEmpty && !$0.hidden }) else {
            return nil
        }
        let key = landedKey(instance)
        guard !UserDefaults.standard.bool(forKey: key) else { return nil }
        UserDefaults.standard.set(true, forKey: key)
        if await WelcomeLanding.conversationFinished(instance: instance, thread: thread, app: "setup") {
            UserDefaults.standard.removeObject(forKey: pendingKey(instance)) // done — disarm for good
            return nil
        }
        return thread
    }
}
