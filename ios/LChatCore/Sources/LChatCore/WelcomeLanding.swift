import Foundation

// 🤖 Landing a member in Eleven's welcome conversation, natively — the native
// arm of the web's maybeStartWelcome. The conversation itself is the web's
// client-local flow (welcome.js + flow.js), which the app-thread's embedded
// webview runs; the native shell's only job is to OPEN that thread on first
// entry into a space, and only while the conversation is unfinished.
//
// "Unfinished" is read from the conversation's own persisted state: the flow's
// finish step records itself into the encrypted "apps" snapshot, which native
// can decrypt with the thread key it already holds. The server sees ciphertext
// throughout, as ever. Once per (device, instance): a UserDefaults flag stops
// repeat landings — after that the thread is just another row in the list.
@MainActor
public enum WelcomeLanding {
    static func flagKey(_ instance: SavedInstance) -> String { "welcomeLanded-" + instance.id }

    /// The welcome thread to auto-open on this device, or nil (none exists,
    /// already landed once, or the conversation is finished). Marks the flag
    /// when it answers, so callers can just open what they're handed.
    public static func threadToLand(instance: SavedInstance, threads: [ChatThread]) async -> ChatThread? {
        guard let thread = threads.first(where: { $0.appId == "welcome" && !$0.threadKeyB64.isEmpty && !$0.hidden }) else {
            return nil
        }
        let key = flagKey(instance)
        guard !UserDefaults.standard.bool(forKey: key) else { return nil }
        UserDefaults.standard.set(true, forKey: key)
        return await conversationFinished(instance: instance, thread: thread) ? nil : thread
    }

    // The flow's finish step records { steps: { finish: { done: true } } } into
    // the welcome app's state. No snapshot yet = a fresh conversation → land.
    // (The snapshot can lag the log by a few seconds; worst case is landing in
    // a just-finished conversation once — the embed itself re-checks the full
    // log and never re-arms the flow.)
    static func conversationFinished(instance: SavedInstance, thread: ChatThread) async -> Bool {
        guard let base = instance.baseURL else { return false }
        let api = LChatAPI(baseURL: base, token: instance.deviceToken)
        guard let snap = await api.threadState(thread: thread.id, slot: "apps"), !snap.blob.isEmpty,
              let gk = try? GroupKey(base64url: thread.threadKeyB64),
              let data = try? gk.decryptData(blob: snap.blob),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        let states = json["states"] as? [String: Any]
        let welcome = states?["welcome"] as? [String: Any]
        let steps = welcome?["steps"] as? [String: Any]
        let finish = steps?["finish"] as? [String: Any]
        return finish?["done"] as? Bool ?? false
    }
}
