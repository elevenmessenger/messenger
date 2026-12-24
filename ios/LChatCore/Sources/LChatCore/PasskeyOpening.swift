import CryptoKit
import Foundation

// 🤖 What a passkey that just signed someone in does to their saved list. It
// can sign in and still not open it: a passkey added only to sign in has no key
// to the list, and some password managers answer with a different key in each
// app (1Password's Mac app and its browser extension do). Either way they ARE
// signed in, so the apps keep that and show the locked screen, where the other
// ways in are. The web does the same (home/web/static/passkeyentry.js).
public enum PasskeyOpening {
    case opened(HomeVault.Contents, SymmetricKey)
    /// The list has no key for this passkey.
    case noKey
    /// It has one, and it didn't open with what the passkey answered here. It
    /// may still work somewhere else, so it's never treated as gone.
    case wrongKey
}

extension HomeVault {
    /// Open a fetched list with a passkey's answer. Throws only for a list that
    /// can't be read at all, whoever is asking.
    public static func openWithPasskey(_ bytes: Data, credentialID: String, prf: Data) throws -> PasskeyOpening {
        guard let wrapped = try HomeCrypto.unpack(bytes).keys[credentialID] else { return .noKey }
        guard let dek = try? HomeCrypto.unwrapDEK(wrapped, kek: HomeCrypto.kekFromPRF(prf)),
              let body = try? HomeCrypto.openBlob(bytes, dek: dek).obj else { return .wrongKey }
        return .opened(try JSONDecoder().decode(Contents.self, from: body), dek)
    }
}

extension LockedOut {
    /// Whether a passkey that can't open the list still becomes this device's
    /// sign-in: yes when it's signed out, or home has ended the sign-in it has.
    /// Someone already signed in keeps theirs, because the passkey they picked
    /// may belong to another account.
    public static func signsIn(over stored: HomeSession?, expired: Bool) -> Bool {
        guard let stored else { return true }
        return expired && stored.dek == nil
    }

    // Passkeys whose key didn't open the list on this device, until the app is
    // next started: the locked screen stops leading with them. Ids only.
    private nonisolated(unsafe) static var tried: Set<String> = []
    private static let triedLock = NSLock()

    public static func notePasskeyTried(_ credentialID: String) {
        _ = triedLock.withLock { tried.insert(credentialID) }
    }

    #if DEBUG
    /// The app starting again, as far as a test is concerned.
    static func forgetTriedPasskeys() { triedLock.withLock { tried = [] } }
    #endif

    /// One of these keys is a passkey that was tried here and didn't open the list.
    static func passkeyTried(keys: [String: String]?) -> Bool {
        guard let keys else { return false }
        return triedLock.withLock { tried.contains { keys[$0] != nil } }
    }
}
