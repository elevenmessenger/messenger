import CryptoKit
import Foundation

// 🤖 The decrypted backup's contents + the read/modify/write cycle against the
// home server. The blob JSON matches the web's exactly:
//   { v:1, servers: [ { url, name, icon?, order?, credentials:{token,userPub,userPriv,name} } ] }
// `order` is the one addition (ascending; absent = fall back to array order) so
// the server list's ORDER syncs between devices, not just its membership.
// Writes are last-writer-wins per url with optimistic-concurrency retry.
public struct HomeVault {
    public struct Server: Codable, Equatable {
        public var url: String
        public var name: String?
        public var icon: String?
        public var order: Double?
        public var credentials: Credentials

        public struct Credentials: Codable, Equatable {
            public var token: String
            public var userPub: String
            public var userPriv: String
            public var name: String?
        }
    }

    public struct Contents: Codable {
        public var v: Int
        public var servers: [Server]
    }

    /// Servers in display order (explicit `order` first, then array order).
    public static func ordered(_ contents: Contents) -> [Server] {
        contents.servers.enumerated()
            .sorted { a, b in
                (a.element.order ?? Double(a.offset)) < (b.element.order ?? Double(b.offset))
            }
            .map(\.element)
    }

    // ---- open a fetched blob with a PRF output ------------------------------

    /// Decrypt a fetched envelope: find our credential's wrapped DEK, unwrap it
    /// with the PRF-derived KEK, open the blob. Returns nil if this passkey
    /// isn't one of the backup's keys.
    public static func open(_ bytes: Data, credentialID: String, prf: Data)
        throws -> (contents: Contents, dek: SymmetricKey)? {
        let (keys, _) = try HomeCrypto.unpack(bytes)
        guard let wrapped = keys[credentialID] else { return nil }
        let kek = HomeCrypto.kekFromPRF(prf)
        let dek = try HomeCrypto.unwrapDEK(wrapped, kek: kek)
        let (objJSON, _) = try HomeCrypto.openBlob(bytes, dek: dek)
        let contents = try JSONDecoder().decode(Contents.self, from: objJSON)
        return (contents, dek)
    }

    // ---- write back, preserving every other passkey's wrapped DEK -----------

    /// Re-seal `contents` under the same DEK, keeping the existing wrapped-key
    /// header so other enrolled passkeys still open the blob.
    public static func seal(_ contents: Contents, existingEnvelope: Data, dek: SymmetricKey)
        throws -> Data {
        let (keys, _) = try HomeCrypto.unpack(existingEnvelope)
        let objJSON = try JSONEncoder().encode(contents)
        return try HomeCrypto.sealBlob(objJSON: objJSON, dek: dek, keys: keys)
    }

    /// Upsert a server by url (last-writer-wins), preserving its position or
    /// appending at the end.
    public static func upsert(_ contents: inout Contents, _ server: Server) {
        if let i = contents.servers.firstIndex(where: { $0.url == server.url }) {
            var merged = server
            merged.order = merged.order ?? contents.servers[i].order
            contents.servers[i] = merged
        } else {
            contents.servers.append(server)
        }
    }

    /// Apply a new display order (by url) — stamps each server's `order` field.
    public static func reorder(_ contents: inout Contents, urlsInOrder: [String]) {
        for (i, url) in urlsInOrder.enumerated() {
            if let j = contents.servers.firstIndex(where: { $0.url == url }) {
                contents.servers[j].order = Double(i)
            }
        }
    }
}
