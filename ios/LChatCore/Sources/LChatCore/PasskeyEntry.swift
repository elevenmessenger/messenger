import CryptoKit
import Foundation

// 🤖 Giving a passkey its own key to the saved list: the twin of the web's
// home/web/static/passkeyentry.js. The list's header has one entry for each way
// to open it. A passkey with no entry signs someone in and then leaves them
// locked out. The entry can only be made while the list is open (it wraps the
// list's key), by a passkey that was just used (it is wrapped under a key only
// that passkey can derive).
//
// What this never does:
//   - replace an entry. One this passkey can't open here may still be right in
//     another app: some password managers derive differently in each place.
//   - touch the list itself or anyone else's entry. Only the header is
//     rewritten, and only over the version it was read from.
//   - add an entry for a passkey that is no longer on the account.
//
// The web also does this by itself whenever a passkey is used. The apps don't:
// a password manager's app may derive a different key from its browser
// extension, so an entry made here without being asked for could be one the
// browser can't open, and nothing would ever replace it.
public enum PasskeyEntry {
    public enum Outcome: Equatable {
        case added
        /// The list already has an entry for it, left as it is.
        case there
        /// The passkey isn't on this account.
        case gone
        /// There is no saved list yet.
        case unsaved
        /// This device's key doesn't open the saved list any more.
        case otherKey
        /// Signed out while this ran.
        case left
    }

    enum Failure: Error { case keptChanging }

    /// Throws when home can't be reached, or the list kept changing underneath.
    static func add(credentialID: String, kek: SymmetricKey, session: HomeSession, client: HomeClient = HomeClient(),
                    wanted: () -> Bool = { true }) async throws -> Outcome {
        guard let dek = session.dek else { return .left }
        for _ in 0..<3 {
            guard let fetch = try await client.fetchBlob(token: session.token) else { return .unsaved }
            var keys = try HomeCrypto.unpack(fetch.bytes).keys
            if keys[credentialID] != nil { return .there }
            // Started fresh somewhere else: wrapping the old key would leave an
            // entry that opens nothing, and that nothing here may replace.
            guard (try? HomeCrypto.openBlob(fetch.bytes, dek: dek)) != nil else { return .otherKey }
            guard try await onAccount(credentialID, session, client) else { return .gone }
            keys[credentialID] = try HomeCrypto.wrapDEK(dek, kek: kek)
            let next = try HomeCrypto.rekey(fetch.bytes, keys: keys)
            guard wanted() else { return .left }
            guard try await client.putBlob(token: session.token, bytes: next, ifMatch: fetch.version) != nil else { continue }
            // Taken off the account between the look and the save: that removal
            // found no entry to drop, so drop it here.
            if (try? await onAccount(credentialID, session, client)) == false {
                await remove(credentialID, session, client)
                return .gone
            }
            return .added
        }
        throw Failure.keptChanging
    }

    private static func onAccount(_ id: String, _ session: HomeSession, _ client: HomeClient) async throws -> Bool {
        try await client.anchors(token: session.token).contains { $0.kind == "passkey" && $0.id == id }
    }

    private static func remove(_ id: String, _ session: HomeSession, _ client: HomeClient) async {
        for _ in 0..<3 {
            guard let fetch = try? await client.fetchBlob(token: session.token),
                  var keys = try? HomeCrypto.unpack(fetch.bytes).keys,
                  keys.removeValue(forKey: id) != nil,
                  let next = try? HomeCrypto.rekey(fetch.bytes, keys: keys) else { return }
            if (try? await client.putBlob(token: session.token, bytes: next, ifMatch: fetch.version)) != nil { return }
        }
    }
}

/// The step behind "Fix this" (KeyFixView): use one saved key once, while the
/// spaces are open here, so that it can open them too. The key it derives stays
/// in this object's memory until the save is in, and goes with the sheet.
@MainActor
final class KeyFixModel: ObservableObject {
    enum Step { case use, save, phrase }
    enum Done { case opens, gone }

    /// `save`: the key has done its part, and only the save is left.
    @Published private(set) var step = Step.use
    @Published private(set) var failed = false
    @Published private(set) var busy = false

    private let ask: () async throws -> Data?
    private let add: (SymmetricKey) async throws -> PasskeyEntry.Outcome
    private var kek: SymmetricKey?

    /// `ask` answers nil for a key that can't derive one, and throws
    /// CancellationError when the person put it away.
    init(ask: @escaping () async throws -> Data?, add: @escaping (SymmetricKey) async throws -> PasskeyEntry.Outcome) {
        self.ask = ask
        self.add = add
    }

    /// Returns when the step is over; nil means it's still on screen.
    func go() async -> Done? {
        guard !busy, step != .phrase else { return nil }
        busy = true
        failed = false
        defer { busy = false }
        do {
            if kek == nil {
                guard let prf = try await ask() else {
                    step = .phrase
                    return nil
                }
                kek = HomeCrypto.kekFromPRF(prf)
            }
            guard let kek else { return nil }
            switch try await add(kek) {
            case .added, .there: return .opens
            case .gone, .left: return .gone
            case .unsaved, .otherKey: break
            }
        } catch is CancellationError {
            return nil // nothing went wrong, and the button is still there
        } catch {}
        step = kek == nil ? .use : .save
        failed = true
        return nil
    }
}
