// Checkpoint.swift — native tamper-evidence: verify the instance's signed
// checkpoint chain and gossip verified heads between members inside E2EE
// traffic (docs/tamper-evidence.md, #573 slices 1+2). The Swift twin of
// web/static/integrity.js — the pure verification core is nonisolated static
// so it can be unit-tested with `swift test` and pinned to the SAME wire
// vectors the Go and web sides pin (CheckpointTests + internal/messenger/checkpoint_test.go +
// integrity.test.mjs must agree, or the platforms disagree about what a valid
// chain is).
//
// Ed25519 signature verification uses CryptoKit's Curve25519.Signing, over the
// base64 payload STRING bytes exactly as the web does (verify-first, decode
// after). The chain of hashes is what holds history together; the signature is
// attribution. A verification failure must always END as a recorded alert,
// never a thrown error — a monitor that dies quietly on one garbled row is an
// alarm-suppression vector.

import Foundation
import CryptoKit

// MARK: - Wire types (match /api/checkpoints and internal/messenger/checkpoint.go)

/// One checkpoint row as served by GET /api/checkpoints.
public struct CheckpointRow: Codable, Sendable, Equatable {
    public let id: Int64
    public let seq_from: Int64
    public let seq_to: Int64
    public let root: String
    public let chain: String
    public let ts: Int64
    public let signed: String   // JSON: {payload: base64(JSON CkptPayload), sig: base64}
}

public struct CheckpointsResponse: Codable, Sendable {
    public let checkpoints: [CheckpointRow]?
    public let public_key: String?
}

/// The signed wrapper inside `CheckpointRow.signed` (internal/release shape).
private struct SignedWrapper: Codable { let payload: String; let sig: String }

/// The decoded payload the signature covers.
private struct CkptPayload: Codable {
    let seq_from: Int64
    let seq_to: Int64
    let root: String
    let prev_chain: String
    let chain: String
    let ts: Int64
    let pub: String   // base64 ed25519 public key that signed this checkpoint
}

/// A member's gossiped head: `[seqTo, chain]`, encoded as a heterogeneous JSON
/// array to match the web's `_ckpt` exactly. Rides inside the encrypted message
/// payload so the server can neither read nor selectively strip it.
public struct CkptGossip: Codable, Sendable, Equatable {
    public let seqTo: Int64
    public let chain: String
    public init(seqTo: Int64, chain: String) { self.seqTo = seqTo; self.chain = chain }
    public init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        seqTo = try c.decode(Int64.self)
        chain = try c.decode(String.self)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(seqTo)
        try c.encode(chain)
    }
}

/// The verified head of the chain this device has confirmed.
public struct CkptHead: Codable, Sendable, Equatable {
    public var id: Int64
    public var seqTo: Int64
    public var chain: String
    public var pub: String
    public var gossip: CkptGossip { CkptGossip(seqTo: seqTo, chain: chain) }
}

/// An integrity alert. `kind` strings match the web exactly.
public struct CkptAlert: Codable, Sendable, Equatable {
    public var kind: String
    public var seqTo: Int64?
    public var id: Int64?
    public var at: Int64
    /// Investigable but not fatal (a key change) — the walk continues past it.
    public var keep: Bool?
    var key: String { "\(kind):\(seqTo.map(String.init) ?? id.map(String.init) ?? "")" }
}

/// The result of verifying one served page of checkpoints.
public struct CkptPageResult: Sendable {
    public var head: CkptHead?
    public var hist: [CkptGossip]      // verified (seqTo, chain) boundary pairs
    public var roots: [String]         // verified checkpoint roots (inclusion-proof trust)
    public var alerts: [CkptAlert]
    public var fatal: Bool             // a non-`keep` alert stopped the walk
}

/// One journal event proven to be in a committed checkpoint's Merkle tree
/// (docs/tamper-evidence.md client sampling). The wire shape from
/// GET /api/checkpoint-proof (internal/messenger/checkpoint.go inclusionProof). The client
/// recomputes the leaf from the row fields, walks the audit path, and checks
/// the root against a checkpoint it already trusts via the signed chain.
public struct InclusionProof: Codable, Sendable {
    public let seq: Int64
    public let ts: Int64
    public let kind: String
    public let msg_id: Int64
    public let thread_id: String
    public let blob_hash: String
    public let checkpoint_id: Int64
    public let root: String
    public let leaf_index: Int
    public let tree_size: Int
    public let audit_path: [String]   // hex sibling hashes, bottom-up
}

public struct CheckpointProofResponse: Codable, Sendable {
    public let proofs: [InclusionProof]?
    public let committed_to: Int64?
}

// MARK: - Pure verification core (nonisolated, vector-pinned)

public enum Checkpoint {
    static let chainDomain = "lchat-ckpt-chain\n"

    /// chainHashHex mirrors internal/messenger/checkpoint.go's chainHash and integrity.js's
    /// chainHashHex — a checkpoint's commitment to its predecessor. `prev` is
    /// "" for the genesis checkpoint. This is wire format: it MUST match the Go
    /// and web sides byte for byte (pinned by CheckpointTests).
    public static func chainHashHex(prev: String, root: String, seqTo: Int64) -> String {
        let s = chainDomain + prev + "\n" + root + "\n" + String(seqTo)
        let digest = SHA256.hash(data: Data(s.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// ed25519Verify checks one signature over the base64 payload STRING bytes,
    /// returning false (never throwing) on any malformed input — a garbled row
    /// is a recorded failure, not a crash.
    public static func ed25519Verify(pubBase64: String, payload: String, sigBase64: String) -> Bool {
        guard let pubData = Data(base64Encoded: pubBase64),
              let sigData = Data(base64Encoded: sigBase64),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: pubData)
        else { return false }
        return key.isValidSignature(sigData, for: Data(payload.utf8))
    }

    /// verifyPage walks one page of served checkpoints, extending `prior` (the
    /// last verified head, or nil on first sync). Each payload names its own
    /// signing key, so a mid-chain key change alerts (investigable) but the
    /// walk continues; broken hashes/links/signatures stop it. A faithful port
    /// of integrity.js verifyCheckpointPage.
    public static func verifyPage(_ rows: [CheckpointRow], prior: CkptHead?, checkSigs: Bool) -> CkptPageResult {
        var alerts: [CkptAlert] = []
        var hist: [CkptGossip] = []
        var roots: [String] = []   // root is chain-hash-bound below, so trusting it is sound
        var head = prior
        var pub = prior?.pub
        let now = Int64(Date().timeIntervalSince1970)

        for cp in rows {
            // Parse: signed wrapper → base64 payload → CkptPayload. Any failure
            // is a "malformed" alert, never a throw.
            guard let signedData = cp.signed.data(using: .utf8),
                  let wrapper = try? JSONDecoder().decode(SignedWrapper.self, from: signedData),
                  let payloadData = Data(base64Encoded: wrapper.payload),
                  let payload = try? JSONDecoder().decode(CkptPayload.self, from: payloadData),
                  !payload.pub.isEmpty
            else {
                alerts.append(CkptAlert(kind: "malformed", seqTo: nil, id: cp.id, at: now))
                break
            }
            if checkSigs && !ed25519Verify(pubBase64: payload.pub, payload: wrapper.payload, sigBase64: wrapper.sig) {
                alerts.append(CkptAlert(kind: "bad-signature", seqTo: nil, id: cp.id, at: now))
                break
            }
            if chainHashHex(prev: payload.prev_chain, root: payload.root, seqTo: payload.seq_to) != payload.chain {
                alerts.append(CkptAlert(kind: "bad-chain-hash", seqTo: nil, id: cp.id, at: now))
                break
            }
            if payload.prev_chain != (head?.chain ?? "") {
                alerts.append(CkptAlert(kind: "broken-link", seqTo: payload.seq_to, id: cp.id, at: now))
                break
            }
            if let h = head, payload.seq_from != h.seqTo + 1 {
                alerts.append(CkptAlert(kind: "gap", seqTo: payload.seq_to, id: cp.id, at: now))
                break
            }
            if cp.seq_to != payload.seq_to || cp.chain != payload.chain {
                alerts.append(CkptAlert(kind: "row-drift", seqTo: nil, id: cp.id, at: now))
                break
            }
            if let p = pub, payload.pub != p {
                // Legitimate-but-investigable (restore from a pre-key backup,
                // deliberate rotation) — alert once, keep verifying.
                alerts.append(CkptAlert(kind: "key-change", seqTo: payload.seq_to, id: cp.id, at: now, keep: true))
            }
            pub = payload.pub
            head = CkptHead(id: cp.id, seqTo: payload.seq_to, chain: payload.chain, pub: payload.pub)
            hist.append(CkptGossip(seqTo: payload.seq_to, chain: payload.chain))
            roots.append(payload.root)
        }
        let fatal = alerts.contains { $0.keep != true }
        return CkptPageResult(head: head, hist: hist, roots: roots, alerts: alerts, fatal: fatal)
    }

    // MARK: - Inclusion proofs (mirror internal/messenger/checkpoint.go / integrity.js)

    static let leafDomain = "lchat-ckpt-leaf\n"
    static let nodeDomain = "lchat-ckpt-node\n"

    private static func hex(_ d: [UInt8]) -> String { d.map { String(format: "%02x", $0) }.joined() }
    private static func fromHex(_ s: String) -> [UInt8]? {
        guard s.count % 2 == 0 else { return nil }
        var out = [UInt8](); out.reserveCapacity(s.count / 2)
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            guard let b = UInt8(s[i..<j], radix: 16) else { return nil }
            out.append(b); i = j
        }
        return out
    }

    /// leafHashHex mirrors journalLeafHash — the domain-separated hash of a
    /// journal row (the tree's leaf). Field order is wire format (internal/messenger/checkpoint.go).
    public static func leafHashHex(seq: Int64, ts: Int64, kind: String, msgID: Int64, blobHash: String, threadID: String) -> String {
        let enc = leafDomain + String(seq) + "\n" + String(ts) + "\n" + kind + "\n"
            + String(msgID) + "\n" + blobHash + "\n" + threadID
        return hex(Array(SHA256.hash(data: Data(enc.utf8))))
    }

    private static func nodeHash(_ l: [UInt8], _ r: [UInt8]) -> [UInt8] {
        var data = Data(nodeDomain.utf8); data.append(contentsOf: l); data.append(contentsOf: r)
        return Array(SHA256.hash(data: data))
    }

    /// rootFromAuditPath recomputes the Merkle root from a leaf (hex), its index
    /// m in a tree of n leaves, and its audit path (hex siblings, bottom-up) —
    /// the exact mirror of internal/messenger/checkpoint.go's rootFromAuditPath. Returns the root
    /// hex, or nil on a malformed proof.
    public static func rootFromAuditPath(leafHex: String, m: Int, n: Int, pathHex: [String]) -> String? {
        guard m >= 0, m < n, let leaf = fromHex(leafHex) else { return nil }
        var path: [[UInt8]] = []
        for h in pathHex { guard let b = fromHex(h) else { return nil }; path.append(b) }
        func recompute(_ leaf: [UInt8], _ m: Int, _ n: Int, _ path: [[UInt8]]) -> [UInt8]? {
            if n == 1 { return path.isEmpty ? leaf : nil }
            if path.isEmpty { return nil }
            var k = 1
            while k * 2 < n { k *= 2 }
            let sibling = path[path.count - 1]
            let rest = Array(path[0..<(path.count - 1)])
            if m < k {
                guard let left = recompute(leaf, m, k, rest) else { return nil }
                return nodeHash(left, sibling)
            }
            guard let right = recompute(leaf, m - k, n - k, rest) else { return nil }
            return nodeHash(sibling, right)
        }
        guard let root = recompute(leaf, m, n, path) else { return nil }
        return hex(root)
    }

    /// verifyInclusion checks one proof: recompute the leaf from its row fields,
    /// walk the audit path, and confirm it reaches the proof's stated root. The
    /// caller separately checks proof.root is a root it TRUSTS (via the signed
    /// chain); this only proves the leaf is in that root's tree. Returns
    /// (ok, recomputed root).
    public static func verifyInclusion(_ p: InclusionProof) -> (ok: Bool, root: String?) {
        let leaf = leafHashHex(seq: p.seq, ts: p.ts, kind: p.kind, msgID: p.msg_id, blobHash: p.blob_hash, threadID: p.thread_id)
        let root = rootFromAuditPath(leafHex: leaf, m: p.leaf_index, n: p.tree_size, pathHex: p.audit_path)
        return (root != nil && root == p.root, root)
    }

    /// blobHashHex commits to a stored ciphertext string the way the server does
    /// (ciphertextHash = sha256 hex of the blob string), so a client sampling a
    /// message can match the journal's blob_hash against what it holds.
    public static func blobHashHex(_ blob: String) -> String {
        hex(Array(SHA256.hash(data: Data(blob.utf8))))
    }

    /// gossipVerdict compares a peer's gossiped head against our verified head +
    /// bounded boundary history. Checkpoint boundaries are global (one
    /// checkpoints table per instance), so a peer boundary inside our verified
    /// window that we don't have at all is a fork. Returns: "match" | "fork" |
    /// "ahead" | "unknown-old" | "no-head". Port of integrity.js gossipVerdict.
    public static func gossipVerdict(head: CkptHead?, hist: [CkptGossip], gossip: CkptGossip) -> String {
        guard let head else { return "no-head" }
        let s = gossip.seqTo
        if s > head.seqTo { return "ahead" }
        if s == head.seqTo { return gossip.chain == head.chain ? "match" : "fork" }
        let floor = hist.first?.seqTo ?? head.seqTo
        if s < floor { return "unknown-old" }
        guard let ours = hist.first(where: { $0.seqTo == s }) else { return "fork" }
        return ours.chain == gossip.chain ? "match" : "fork"
    }
}
