import Foundation

// 🤖 Unlock from another device — the native flow's pure parts:
// the two state machines (twins of newDeviceStep / approverStep in
// home/web/static/approvals.js, ported test for test in
// ApprovalStateMachineTests), the relay's HTTP calls (home/approvals.go),
// and the copy rules. The crypto is HomeApproval (vector-pinned); the
// observable drivers + views are HomeApprovalModels / HomeApprovalViews.
//
// Why both people-taps matter (the doc's threat analysis, in one line each):
// the approver's Approve guards the DEK going OUT to a key the person can't
// see; the new device's "They match" guards it against adopting a DEK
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
        case confirmed   // the person tapped "They match"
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

// 🤖 The wording follows the signed-off flow 7 mockup (2026-12-07): the new
// device "unlocks" (with a passkey, from another device, with a phrase), and
// the device that already opens the spaces "allows" it, on a screen of its
// own. Same words on web home (homedevices.js).
public enum HomeApprovalCopy {
    /// The device a request names, as a short noun phrase. The app names
    /// itself "Eleven on iPhone" (HomeDeviceKey.label), so a request from
    /// another app reads "this iPhone"; a browser keeps its own name, "Safari
    /// on Mac", exactly as the web says it.
    public static func deviceName(label: String, demonstrative: String = "this") -> String {
        let app = HomeDeviceKey.label(deviceNoun: "")
        if label.hasPrefix(app), label.count > app.count {
            return "\(demonstrative) \(label.dropFirst(app.count))"
        }
        return label.isEmpty ? "\(demonstrative) device" : label
    }

    /// The approver's question: "Let this iPhone open your spaces?"
    public static func approvePrompt(label: String) -> String {
        "Let \(deviceName(label: label)) open your spaces?"
    }

    /// The line over the code: "The iPhone should show", "The Mac should
    /// show" (for "Safari on Mac"): the screen the person looks across at.
    public static func codeCaption(label: String) -> String {
        let app = HomeDeviceKey.label(deviceNoun: "")
        let noun: Substring
        if label.hasPrefix(app), label.count > app.count {
            noun = label.dropFirst(app.count)
        } else if let r = label.range(of: " on ", options: .backwards), r.upperBound < label.endIndex {
            noun = label[r.upperBound...]
        } else {
            return "The other device should show"
        }
        return "The \(noun) should show"
    }

    /// "Code 1 2 3 4 5 6" for VoiceOver; "123 456" for the eye.
    public static func spoken(_ code: String) -> String {
        "Code " + code.map(String.init).joined(separator: " ")
    }

    // The new device ------------------------------------------------------------

    public static let startButton = "Unlock from another device"
    public static let askAgain = "Ask again"
    public static let codesMatch = "They match"
    public static let codesDontMatch = "They don't match"
    public static let otherWays = "Other ways to unlock"

    /// Where to go and approve it. 🤖 It names the page, because only the app
    /// or home's list of spaces ever sees a request; a space's own chat page
    /// in a browser never does. A phone points at the Mac and the reverse.
    static func whereToApprove(deviceNoun: String, home: String) -> String {
        let others = deviceNoun == "Mac" ? "iPhone or iPad" : "Mac or iPad"
        return "Open the Eleven app on your \(others), or go to \(home) in a browser that already opens your spaces."
    }

    /// The new device's heading per phase ("" = none).
    public static func requesterTitle(_ s: NewDeviceApproval) -> String {
        switch s.phase {
        case .waiting: return "Open Eleven on your other device"
        case .comparing: return s.confirmed ? "Now tap Allow on your other device" : "Same code on both?"
        case .claiming: return "Unlocking your spaces…"
        default: return ""
        }
    }

    /// The line under it, per phase ("" = none). `stopped`: the person said
    /// the codes didn't match.
    public static func requesterLine(_ s: NewDeviceApproval, busy: Bool, deviceNoun: String,
                                     stopped: Bool = false,
                                     home: String = HomeBase.rpID) -> String {
        switch s.phase {
        case .idle: return ""
        case .cancelled: return stopped ? "Stopped. Nothing was shared." : ""
        case .waiting:
            return whereToApprove(deviceNoun: deviceNoun, home: home)
                + " Keep your list of spaces on screen there, not a chat, and it'll ask about this \(deviceNoun)."
        case .comparing:
            return s.confirmed ? "" : "Your other device is showing a code too. Check they match."
        case .claiming: return ""
        case .done: return "Unlocked. This \(deviceNoun) can open your spaces now."
        case .declined: return "Your other device said no. You can ask again."
        case .expired: return "That request ran out. Open your list of spaces on your other device, then ask again."
        case .failed:
            return busy ? "Too many tries just now. Wait a minute, then ask again."
                        : "Something went wrong. You can ask again."
        }
    }

    // The approving device --------------------------------------------------------

    /// The approval screen, per phase ("" = hidden): heading, the line under
    /// it, the caption over the code, the two buttons, and a closing footnote.
    public struct ApproverView: Equatable {
        public let title: String
        public let note: String
        public let caption: String
        public let primary: String
        public let secondary: String
        public let footnote: String

        public init(title: String, note: String = "", caption: String = "", primary: String = "",
                    secondary: String = "", footnote: String = "") {
            self.title = title
            self.note = note
            self.caption = caption
            self.primary = primary
            self.secondary = secondary
            self.footnote = footnote
        }
    }

    static let onlyNow = "Only allow it if you're setting it up right now."

    /// `askedAgain`: the request ran out with its code up, and the same
    /// device (or another) has a newer one waiting.
    public static func approverView(_ s: ApproverApproval, askedAgain: Bool = false) -> ApproverView {
        switch s.phase {
        case .idle, .contributing, .revealing:
            // Opening the screen fetches the code at once (no Review step):
            // the name and code arrive a moment later.
            return ApproverView(title: "A device wants to open your spaces", note: onlyNow, secondary: "Not me")
        case .comparing:
            return ApproverView(title: approvePrompt(label: s.label), note: onlyNow,
                                caption: codeCaption(label: s.label), primary: "Allow", secondary: "Not me")
        case .approving:
            return ApproverView(title: approvePrompt(label: s.label), note: "Allowing…")
        case .done:
            let that = deviceName(label: s.label, demonstrative: "That")
            return ApproverView(title: "Done", note: "\(that) can open your spaces now.", secondary: "Close",
                                footnote: "You can remove it any time in Ways to unlock.")
        case .refused:
            return ApproverView(title: "Don't allow this request",
                                note: "It doesn't match what this device saw, so it may not be from you.",
                                secondary: "Close")
        case .declined:
            return ApproverView(title: "Blocked", note: "Nothing was shared. That device still can't open your spaces.",
                                secondary: "Close",
                                footnote: "If you didn't start this, someone else may be able to sign in as you.")
        case .expired:
            return ApproverView(title: "That request is no longer open.", note: askedAgain ? "The device asked again." : "",
                                primary: askedAgain ? "Show the new code" : "", secondary: "Close")
        case .failed:
            return ApproverView(title: "Something went wrong. Nothing was shared.", secondary: "Close")
        }
    }

    /// Beside the spinner, until the code arrives.
    public static let gettingCode = "Getting the code…"

    /// The Mac window's name: VoiceOver says it and the Window menu lists it.
    public static let windowTitle = "Approve a new device"

    /// What VoiceOver says when the Mac window changes, since the window never
    /// has the keyboard: what is asking, then the code, then how it ended.
    public static func announcement(_ s: ApproverApproval) -> String {
        switch s.phase {
        case .comparing: return spoken(s.code)
        case .approving: return ""
        default:
            let v = approverView(s)
            return s.isActive || s.phase == .idle || v.note.isEmpty ? v.title : v.title + ". " + v.note
        }
    }

    /// The approval screen with nothing to approve (opened from the menu).
    public static let nothingAsking = "Nothing is asking right now"
    public static let nothingAskingNote =
        "On your new device, choose \u{201C}\(startButton)\u{201D} and it'll show up here."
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

    /// The approver's inbox: the newest request still waiting for someone.
    /// 🤖 `after`: only one newer than this, the request already in hand.
    public func pendingApproval(token: String, after id: String? = nil) async -> (id: String, commit: String)? {
        let r = await approval("GET", "", token: token)
        guard r.ok, let list = r.body["approvals"] as? [[String: Any]] else { return nil }
        if let id { return Self.pickNewer(list, than: id) }
        return Self.pickWaiting(list)
    }

    /// 🤖 The waiting request that came after `id`: those home lists ahead of
    /// it. When `id` is gone from the list (replaced or withdrawn), any
    /// waiting one will do. Twin of pickNewer (approvals.js).
    static func pickNewer(_ list: [[String: Any]], than id: String) -> (id: String, commit: String)? {
        pickWaiting(Array(list.prefix { ($0["id"] as? String) != id }))
    }

    /// 🤖 Which request the inbox takes up: the newest still waiting, the one
    /// the person just made. Home lists newest first, and `created` is whole
    /// seconds, so a tie keeps home's order. Twin of pickWaiting (approvals.js).
    static func pickWaiting(_ list: [[String: Any]]) -> (id: String, commit: String)? {
        var best: (id: String, commit: String, created: Int)?
        for x in list where (x["state"] as? String) == "waiting" {
            guard let id = x["id"] as? String, let commit = x["commit"] as? String,
                  !id.isEmpty, !commit.isEmpty else { continue }
            let created = x["created"] as? Int ?? 0
            if let b = best, created <= b.created { continue }
            best = (id, commit, created)
        }
        return best.map { ($0.id, $0.commit) }
    }
}
