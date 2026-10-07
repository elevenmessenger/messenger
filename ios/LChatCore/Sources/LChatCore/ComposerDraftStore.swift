import Foundation
import CryptoKit

// 🤖 Each chat's unsent composer draft — the half-typed text (styling
// included) and the attachments already uploaded for it — kept while you
// look at another chat AND across app restarts. Both native chat screens are
// rebuilt per thread (the view's identity is the thread), so the composer's
// own state dies on every switch; this is where it parks instead, and where
// the next mount of the same thread reads it back.
//
// Deliberately NOT tied to NativeFeedModelCache's entries: those are evicted
// LRU after a handful of chats, and a draft must outlive that.
//
// On disk, a draft is SEALED with its thread's key (GroupKey, the message
// format) — the local file never holds the plaintext of something you
// haven't even sent, and a draft for a thread whose key is gone is simply
// unreadable. One small file per space, under Application Support/lchat
// (AppReset's sign-out wipe already removes that directory on both
// platforms). Attachments park as their Attachment metadata: the encrypted
// bytes are already on the server (uploaded at staging, never reaped while
// unsent), so the metadata is all a later send needs.
//
// What parks of the text is its .composerStyle runs — the style truth the
// editors derive fonts from — so bold/italic/code/strike survive the round
// trip, and nothing platform-specific (NSFont/UIFont) is ever stored.
public struct ComposerDraft: Equatable {
    public let rich: NSAttributedString
    public let attachments: [Attachment]
    public var text: String { rich.string }

    public init(rich: NSAttributedString, attachments: [Attachment]) {
        self.rich = rich
        self.attachments = attachments
    }
}

@MainActor
public final class ComposerDraftStore {
    public static let shared = ComposerDraftStore(directory: ComposerDraftStore.defaultDirectory())

    // Decoded drafts, "instanceID|threadID" — the in-session truth.
    private var drafts: [String: ComposerDraft] = [:]
    // Sealed drafts per space (origin → thread id → blob), mirrored to disk.
    // Loaded lazily, the first time a space's draft is asked for or saved.
    private var sealed: [String: [String: String]] = [:]
    // Threads whose draft changed since the last write, with the key to seal
    // under — sealing waits for the debounced write, never a keystroke.
    private var dirty: [String: [String: String]] = [:] // origin → thread id → keyB64
    private var pendingWrites: [String: DispatchWorkItem] = [:]

    private let directory: URL?
    private let io = DispatchQueue(label: "lchat.composer-drafts", qos: .utility)

    /// `directory` nil keeps drafts in memory only (tests).
    public init(directory: URL?) {
        self.directory = directory
        // Writes are debounced; never lose the last keystrokes to the app
        // being suspended or quit inside that window. Raw names keep LChatCore
        // free of app-only UIKit/AppKit API (as NativeFeedModelCache does).
        for name in ["UIApplicationDidEnterBackgroundNotification",
                     "UIApplicationWillTerminateNotification",
                     "NSApplicationWillTerminateNotification"] {
            NotificationCenter.default.addObserver(
                forName: Notification.Name(name), object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.flush() }
            }
        }
    }

    nonisolated static func defaultDirectory() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("lchat", isDirectory: true)
            .appendingPathComponent("drafts", isDirectory: true)
    }

    // MARK: - Reading

    /// The parked draft for a thread, or nil when there's nothing to restore
    /// (or it can't be opened with this key).
    public func draft(instance instanceID: String, thread threadID: String,
                      keyB64: String) -> ComposerDraft? {
        let key = instanceID + "|" + threadID
        if let d = drafts[key] { return d }
        guard let blob = sealedDrafts(instanceID)[threadID],
              let gk = try? GroupKey(base64url: keyB64),
              let payload = try? gk.decryptJSON(SealedDraft.self, blob: blob) else { return nil }
        let d = payload.draft
        guard !d.text.isEmpty || !d.attachments.isEmpty else { return nil }
        drafts[key] = d
        return d
    }

    // MARK: - Writing

    /// Park the composer's current contents. `text` is the display string
    /// (the binding); `rich` is the editor's storage, used only when it still
    /// matches `text` — an external set (cleared after a send, say) changes
    /// the binding before the editor catches up, and the binding is the
    /// truth then. Only READY attachments park: one still uploading has no
    /// blob id yet. Nothing at all forgets the thread's draft.
    public func save(text: String, rich: NSAttributedString?, attachments: [Attachment] = [],
                     instance instanceID: String, thread threadID: String, keyB64: String) {
        let key = instanceID + "|" + threadID
        guard !text.isEmpty || !attachments.isEmpty else {
            remove(instance: instanceID, thread: threadID)
            return
        }
        let styled = (rich.map { $0.string == text } ?? false)
            ? Self.styleOnly(rich!) : NSAttributedString(string: text)
        let d = ComposerDraft(rich: styled, attachments: attachments)
        if drafts[key] == d { return }
        drafts[key] = d
        dirty[instanceID, default: [:]][threadID] = keyB64
        scheduleWrite(instanceID)
    }

    public func remove(instance instanceID: String, thread threadID: String) {
        drafts.removeValue(forKey: instanceID + "|" + threadID)
        dirty[instanceID]?.removeValue(forKey: threadID)
        var threads = sealedDrafts(instanceID)
        guard threads.removeValue(forKey: threadID) != nil else { return }
        sealed[instanceID] = threads
        scheduleWrite(instanceID)
    }

    /// A space removed from this device takes every draft in it along.
    public func removeAll(instance instanceID: String) {
        for key in drafts.keys where key.hasPrefix(instanceID + "|") { drafts.removeValue(forKey: key) }
        sealed[instanceID] = [:]
        dirty.removeValue(forKey: instanceID)
        pendingWrites.removeValue(forKey: instanceID)?.cancel()
        guard let url = fileURL(instanceID) else { return }
        io.async { try? FileManager.default.removeItem(at: url) }
    }

    /// Sign-out: forget everything, memory and disk.
    public func wipeAll() {
        drafts.removeAll()
        sealed.removeAll()
        dirty.removeAll()
        for w in pendingWrites.values { w.cancel() }
        pendingWrites.removeAll()
        guard let directory else { return }
        io.async { try? FileManager.default.removeItem(at: directory) }
    }

    /// Write every pending space file now (app backgrounding / quitting).
    public func flush() {
        let ids = Array(pendingWrites.keys)
        for id in ids {
            pendingWrites.removeValue(forKey: id)?.cancel()
            write(id)
        }
        io.sync {} // the writes above land before the app is suspended
    }

    // MARK: - Disk

    private func sealedDrafts(_ instanceID: String) -> [String: String] {
        if let s = sealed[instanceID] { return s }
        var loaded: [String: String] = [:]
        if let url = fileURL(instanceID), let data = try? Data(contentsOf: url),
           let file = try? JSONDecoder().decode(DraftFile.self, from: data) {
            loaded = file.threads
        }
        sealed[instanceID] = loaded
        return loaded
    }

    private func scheduleWrite(_ instanceID: String) {
        guard directory != nil else { return }
        pendingWrites[instanceID]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.pendingWrites.removeValue(forKey: instanceID)
                self?.write(instanceID)
            }
        }
        pendingWrites[instanceID] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func write(_ instanceID: String) {
        guard let directory, let url = fileURL(instanceID) else { return }
        var threads = sealedDrafts(instanceID)
        for (threadID, keyB64) in dirty.removeValue(forKey: instanceID) ?? [:] {
            if let d = drafts[instanceID + "|" + threadID],
               let gk = try? GroupKey(base64url: keyB64),
               let blob = try? gk.encryptJSON(SealedDraft(d)) {
                threads[threadID] = blob
            } else {
                // No usable key: this session keeps it, the disk can't.
                threads.removeValue(forKey: threadID)
            }
        }
        sealed[instanceID] = threads
        let data = threads.isEmpty ? nil : try? JSONEncoder().encode(DraftFile(threads: threads))
        io.async {
            let fm = FileManager.default
            guard let data else {
                try? fm.removeItem(at: url)
                return
            }
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            #if os(iOS)
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try? data.write(to: url, options: .atomic)
            #endif
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var u = url
            try? u.setResourceValues(values)
        }
    }

    // One file per space, named by a hash of its origin (filesystem-safe,
    // and the space's address isn't spelled out in the filename).
    private func fileURL(_ instanceID: String) -> URL? {
        guard let directory else { return nil }
        let digest = SHA256.hash(data: Data(instanceID.utf8))
        let name = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name + ".json")
    }

    // MARK: - Formats

    private struct DraftFile: Codable {
        var v = 1
        var threads: [String: String] // thread id → sealed draft
    }

    // The plaintext inside the seal: styled runs + ready attachments.
    struct SealedDraft: Codable {
        struct Run: Codable {
            var t: String
            var b: Bool?
            var i: Bool?
            var s: Bool?
            var c: Bool?
        }
        var v = 1
        var runs: [Run]
        var atts: [Attachment]
        var ts: Double

        init(_ d: ComposerDraft) {
            var runs: [Run] = []
            let str = d.rich.string as NSString
            d.rich.enumerateAttribute(.composerStyle, in: NSRange(location: 0, length: d.rich.length)) { value, range, _ in
                let style = (value as? ComposerStyleAttr)?.style ?? .plain
                runs.append(Run(t: str.substring(with: range),
                                b: style.bold ? true : nil, i: style.italic ? true : nil,
                                s: style.strike ? true : nil, c: style.code ? true : nil))
            }
            self.runs = runs
            atts = d.attachments
            ts = Date().timeIntervalSince1970 * 1000
        }

        var draft: ComposerDraft {
            let out = NSMutableAttributedString()
            for r in runs {
                let style = InlineStyle(bold: r.b ?? false, italic: r.i ?? false,
                                        strike: r.s ?? false, code: r.c ?? false)
                out.append(NSAttributedString(
                    string: r.t,
                    attributes: style.isPlain ? [:] : [.composerStyle: ComposerStyleAttr(style)]))
            }
            return ComposerDraft(rich: out, attachments: atts)
        }
    }

    // Strip everything but the semantic style runs.
    static func styleOnly(_ a: NSAttributedString) -> NSAttributedString {
        let out = NSMutableAttributedString(string: a.string)
        a.enumerateAttribute(.composerStyle, in: NSRange(location: 0, length: a.length)) { value, range, _ in
            if let value { out.addAttribute(.composerStyle, value: value, range: range) }
        }
        return out
    }
}
