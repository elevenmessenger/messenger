import Foundation

// 🤖 Approve from a device you already use — the native flow's pure parts:
// the two state machines (twins of newDeviceStep / approverStep in
// home/web/static/approvals.js, ported test for test in
// ApprovalStateMachineTests), the relay's HTTP calls (home/approvals.go),
// and the copy rules. The crypto is HomeApproval (vector-pinned); the
// observable drivers + views are HomeApprovalModels / HomeApprovalViews.
//
// Why both people-taps matter (the doc's threat analysis, in one line each):
// the approver's Approve guards the DEK going OUT to a key the person can't
// see; the new device's "The codes match" guards it against adopting a DEK
// the relay chose by impersonating an approver. So the new device claims
// only once BOTH its own tap and the approval are in, in either order.

// ---- the new device's state machine ------------------------------------------

/// idle → waiting (request open) → comparing (code on screen) → claiming,
/// only once the person said the codes match AND the approver approved
/// (either order) → done. Terminal: done | declined | expired | cancelled | failed.
public struct NewDeviceApproval: Equatable {
    public enum Phase: String { case idle, waiting, comparing, claiming, done, declined, expired, cancelled, failed }
    public enum Event: Equatable {
        case restart
        case opened(id: String)
        case contributed(pubA: String, nonceA: String, code: String)
        case confirmed   // the person tapped "The codes match"
        case approved    // the relay says the approver approved
        case claimed
        case declined, expired, cancelled, failed
    }

    public var phase: Phase = .idle
    public var id = ""
    public var pubA = ""
    public var nonceA = ""
    public var code = ""
    public var confirmed = false
    public var approved = false

    public init() {}

    public var isLive: Bool { [.waiting, .comparing, .claiming].contains(phase) }
    var isTerminal: Bool { [.done, .declined, .expired, .cancelled, .failed].contains(phase) }

    public func step(_ ev: Event) -> NewDeviceApproval {
        if isTerminal, ev != .restart { return self }
        var s = self
        switch ev {
        case .restart:
            return NewDeviceApproval()
        case .opened(let id):
            guard phase == .idle else { return self }
            s.phase = .waiting
            s.id = id
        case .contributed(let pubA, let nonceA, let code):
            guard phase == .waiting else { return self }
            s.phase = .comparing
            s.pubA = pubA
            s.nonceA = nonceA
            s.code = code
            s.confirmed = false
            s.approved = false
        case .confirmed:
            guard phase == .comparing else { return self }
            s.confirmed = true
            if s.approved { s.phase = .claiming }
        case .approved:
            guard phase == .comparing else { return self }
            s.approved = true
            if s.confirmed { s.phase = .claiming }
        case .claimed:
            guard phase == .claiming else { return self }
            s.phase = .done
        case .declined: s.phase = .declined
        case .expired: s.phase = .expired
        case .cancelled: s.phase = .cancelled
        case .failed: s.phase = .failed
        }
        return s
    }
}

// ---- the approver's state machine --------------------------------------------

/// idle → contributing (the commit is pinned HERE, before our nonce goes
/// out) → revealing (waiting for the new device to open it) → comparing
/// (commit verified, code on screen) → approving → done. A reveal that
/// doesn't match the pinned commit goes to `refused` — never to comparing,
/// so there is never an Approve button for it.
public struct ApproverApproval: Equatable {
    public enum Phase: String { case idle, contributing, revealing, comparing, approving, done, declined, refused, expired, failed }
    public enum Event: Equatable {
        case restart
        case review(id: String, commit: String)
        case contributed
        case revealed(commitOK: Bool, code: String, label: String, pubN: String)
        case approve
        case approved
        case declined, expired, failed
    }

    public var phase: Phase = .idle
    public var id = ""
    public var commit = ""   // pinned at review — the only commitment the reveal is checked against
    public var code = ""
    public var label = ""
    public var pubN = ""

    public init() {}

    var isTerminal: Bool { [.done, .declined, .refused, .expired, .failed].contains(phase) }
    /// Mid-exchange: our keys are live and the relay is being watched.
    public var isActive: Bool { [.contributing, .revealing, .comparing, .approving].contains(phase) }

    public func step(_ ev: Event) -> ApproverApproval {
        // A refused request can still be declined (tell the other side no).
        if isTerminal, ev != .restart, !(phase == .refused && ev == .declined) { return self }
        var s = self
        switch ev {
        case .restart:
            return ApproverApproval()
        case .review(let id, let commit):
            guard phase == .idle else { return self }
            s = ApproverApproval()
            s.phase = .contributing
            s.id = id
            s.commit = commit
        case .contributed:
            guard phase == .contributing else { return self }
            s.phase = .revealing
        case .revealed(let ok, let code, let label, let pubN):
            guard phase == .revealing else { return self }
            if ok {
                s.phase = .comparing
                s.code = code
                s.label = label
                s.pubN = pubN
            } else {
                s.phase = .refused
            }
        case .approve:
            guard phase == .comparing else { return self }
            s.phase = .approving
        case .approved:
            guard phase == .approving else { return self }
            s.phase = .done
        case .declined: s.phase = .declined
        case .expired: s.phase = .expired
        case .failed: s.phase = .failed
        }
        return s
    }
}

// ---- copy rules (pure, tested) ------------------------------------------------

public enum HomeApprovalCopy {
    /// The approver's question. The app names itself "Eleven on iPhone"
    /// (HomeDeviceKey.label), so a request from another app reads "Approve
    /// this iPhone?"; a browser keeps its own name — "Approve Safari on Mac?",
    /// exactly as the web asks.
    public static func approvePrompt(label: String) -> String {
        let app = HomeDeviceKey.label(deviceNoun: "")
        if label.hasPrefix(app), label.count > app.count {
            return "Approve this \(label.dropFirst(app.count))?"
        }
        return "Approve \(label)?"
    }

    /// "123 456" for the eye; digit by digit for VoiceOver.
    public static func spoken(_ code: String) -> String {
        "Code " + code.map(String.init).joined(separator: " ")
    }

    // The new device ------------------------------------------------------------

    public static let startButton = "Approve from a device you already use"
    public static let askAgain = "Ask again"
    public static let codesMatch = "The codes match"
    public static let checkCode = "Check the code matches on both screens."

    /// The line under the new device's start button, per phase ("" = none).
    public static func requesterLine(_ s: NewDeviceApproval, busy: Bool, deviceNoun: String) -> String {
        switch s.phase {
        case .idle, .cancelled: return ""
        case .waiting:
            return "On a device where your spaces already open, open Eleven — the app or the home page. It will ask to approve this \(deviceNoun)."
        case .comparing:
            return s.confirmed ? "Now approve this \(deviceNoun) on your other device." : checkCode
        case .claiming: return "Opening your spaces…"
        case .done: return "Approved — this \(deviceNoun) can open your spaces now."
        case .declined: return "That wasn’t approved. You can ask again."
        case .expired: return "That request timed out. You can ask again."
        case .failed:
            return busy ? "Too many tries just now — wait a minute, then ask again."
                        : "Something went wrong. You can ask again."
        }
    }

    // The approving device --------------------------------------------------------

    /// The approver card, per phase: title, note, primary, secondary ("" = hidden).
    public struct ApproverView: Equatable {
        public let title: String
        public let note: String
        public let primary: String
        public let secondary: String
    }

    public static func approverView(_ s: ApproverApproval) -> ApproverView {
        let label = s.label.isEmpty ? "the other device" : s.label
        switch s.phase {
        case .idle:
            return ApproverView(title: "A device is asking to open your spaces",
                                note: "Only approve it if you’re signing in there right now.",
                                primary: "Review", secondary: "Not me")
        case .contributing:
            return ApproverView(title: "Getting the code…", note: "", primary: "", secondary: "Cancel")
        case .revealing:
            return ApproverView(title: "Getting the code…",
                                note: "Keep the other device open — its code appears in a moment.",
                                primary: "", secondary: "Cancel")
        case .comparing:
            return ApproverView(title: approvePrompt(label: label), note: checkCode,
                                primary: "Approve", secondary: "Decline")
        case .approving:
            return ApproverView(title: "Approving…", note: "", primary: "", secondary: "")
        case .done:
            return ApproverView(title: "\(label) can open your spaces now.", note: "", primary: "", secondary: "Done")
        case .refused:
            return ApproverView(title: "Don’t approve this request",
                                note: "It doesn’t match what this device saw, so it may not be from you.",
                                primary: "", secondary: "Dismiss")
        case .declined:
            return ApproverView(title: "Not approved.", note: "", primary: "", secondary: "Done")
        case .expired:
            return ApproverView(title: "That request is no longer open.", note: "", primary: "", secondary: "Done")
        case .failed:
            return ApproverView(title: "Something went wrong. Nothing was shared.", note: "", primary: "",
                                secondary: "Done")
        }
    }
}

// ---- the relay (home/approvals.go) ---------------------------------------------

extension HomeClient {
    /// One relay answer: the status (404 = gone or expired, 409 = moved on,
    /// 429 = too many asks) and the JSON body. Transport failures come back
    /// as status 0 so pollers simply try again next tick.
    public struct ApprovalReply {
        public let status: Int
        public let body: [String: Any]
        public var ok: Bool { (200..<300).contains(status) }
        public func string(_ k: String) -> String? { (body[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
    }

    public func approval(_ method: String, _ path: String, token: String,
                         body: [String: String]? = nil) async -> ApprovalReply {
        var req = URLRequest(url: base.appending(path: "/api/approvals" + path))
        req.httpMethod = method
        req.timeoutInterval = 20
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONEncoder().encode(body)
        }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return ApprovalReply(status: 0, body: [:]) }
        // 🤖 The inbox poll is often the first call to hear this device was
        // removed in "Your devices".
        HomeRemoval.heard(resp, token: token)
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return ApprovalReply(status: http.statusCode, body: obj)
    }

    /// The path segment for one request id (relay ids are base64url — encoded
    /// anyway, never trusted as a path).
    static func approvalPath(_ id: String, _ verb: String = "") -> String {
        let safe = id.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? ""
        return "/" + safe + (verb.isEmpty ? "" : "/" + verb)
    }

    /// The approver's inbox: the first request still waiting for someone.
    public func pendingApproval(token: String) async -> (id: String, commit: String)? {
        let r = await approval("GET", "", token: token)
        guard r.ok, let list = r.body["approvals"] as? [[String: Any]] else { return nil }
        for x in list where (x["state"] as? String) == "waiting" {
            if let id = x["id"] as? String, let commit = x["commit"] as? String,
               !id.isEmpty, !commit.isEmpty {
                return (id, commit)
            }
        }
        return nil
    }
}
