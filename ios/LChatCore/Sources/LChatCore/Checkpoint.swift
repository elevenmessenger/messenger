// Checkpoint.swift — native tamper-evidence: verify the instance's signed
// checkpoint chain and gossip verified heads between members inside E2EE
// traffic (docs/tamper-evidence.md, #573 slices 1+2). The Swift twin of
// web/static/integrity.js — the pure verification core is nonisolated static
// so it can be unit-tested with `swift test` and pinned to the SAME wire
// vectors the Go and web sides pin (CheckpointTests + checkpoint_test.go +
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

// MARK: - Wire types (match /api/checkpoints and checkpoint.go)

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

/// The signed wrapper inside `CheckpointRow.signed` (release.go shape).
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
    public var alerts: [CkptAlert]
    public var fatal: Bool             // a non-`keep` alert stopped the walk
}

// MARK: - Pure verification core (nonisolated, vector-pinned)

public enum Checkpoint {
    static let chainDomain = "lchat-ckpt-chain\n"

    /// chainHashHex mirrors checkpoint.go's chainHash and integrity.js's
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
        }
        let fatal = alerts.contains { $0.keep != true }
        return CkptPageResult(head: head, hist: hist, alerts: alerts, fatal: fatal)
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
