import Foundation

// 🤖 What a locked screen shows: one message, one button, one quiet link
// (mockup 11). Everything else lives in the one sheet behind the link
// (LockedOutView). Decided here as a pure function, so the iPhone, the Mac and
// the tests agree; UnlockScreen draws it, and home/web/static/lockedscreen.js
// follows the same rules on the web.
public struct LockedScreen: Equatable {
    /// The one button.
    public enum Main: Equatable { case retry, passkey, device, askAgain, phrase, codesMatch }

    /// The quiet link. It answers the button: when the button needs another
    /// device, it says what to do without one. When the account also has a
    /// phrase it names it, because "Unlock from another device" alone read as
    /// the only way in (David, 2026-12).
    public enum Link: Equatable { case phraseOrOther, otherWays, noDevice, lostPhrase, codesDontMatch }

    public var title = ""
    public var line = ""
    public var code = ""
    public var waiting = false
    public var main: Main?
    public var link: Link?
    /// The heading only says the line again, shorter, so the largest text
    /// sizes drop it.
    public var titleRepeats = false

    /// What the screen knows, all of it read elsewhere.
    public struct Facts {
        public var recheck: SealedRecheck.State = .locked
        public var request = NewDeviceApproval()
        public var busyNote = false   // the relay said "too many requests"
        public var stopped = false    // the person said the codes don't match
        public var hinted = false     // a minute has gone by with no answer
        /// nil until the account's ways in have been read.
        public var look: LockedOut.Look?
        /// The last unlock is opening the list.
        public var opening = false
        /// An unlock that didn't work says why, in place of the usual line.
        public var status: String?
        public var newKeyElsewhere = false
        public var deviceNoun = HomeDeviceKey.deviceNoun
        public init() {}
    }

    public init() {}

    public init(_ f: Facts) {
        if f.request.isLive {
            request(f)
            return
        }
        if f.opening {
            (line, waiting) = (Self.unlockingLine, true)
            return
        }
        switch f.recheck {
        case .unknown, .checking:
            (line, waiting) = (SealedRecheck.checkingLine, true)
            return
        case .failed:
            // Nothing works without a connection, so there's no link: it would
            // only lead somewhere else that can't.
            (line, main) = (SealedRecheck.failedLine, .retry)
            return
        case .locked, .expired:
            break
        }
        guard let look = f.look else {
            (line, waiting) = (SealedRecheck.checkingLine, true)
            return
        }
        // The last try's closing line ("said no", "ran out") and Ask again.
        let last = HomeApprovalCopy.requesterLine(f.request, busy: f.busyNote, deviceNoun: f.deviceNoun,
                                                  stopped: f.stopped)
        if !last.isEmpty {
            (line, main, link) = (last, .askAgain, Self.link(for: .device, look.ways))
            return
        }
        let lead = Self.lead(look.ways, tried: look.tried)
        title = LockoutCopy.t("locked.title")
        titleRepeats = true
        line = f.status ?? Self.why(look.tried)
            ?? LockoutCopy.t(f.newKeyElsewhere ? "fresh.elsewhere" : "locked.line", ["device": f.deviceNoun])
        (main, link) = (lead, Self.link(for: lead, look.ways))
    }

    private mutating func request(_ f: Facts) {
        let s = f.request
        title = HomeApprovalCopy.requesterTitle(s)
        line = HomeApprovalCopy.requesterLine(s, busy: f.busyNote, deviceNoun: f.deviceNoun, stopped: f.stopped)
        waiting = true
        let ways = f.look?.ways ?? LockedOut.Ways()
        switch s.phase {
        case .waiting:
            // One message at a time: after a minute the hint takes its place.
            if f.hinted { line = LockoutCopy.t("out.hint") }
            link = Self.link(for: .device, ways)
        case .comparing where !s.confirmed:
            (code, waiting, main, link) = (s.code, false, .codesMatch, .codesDontMatch)
        case .comparing:
            code = s.code
            link = Self.link(for: .device, ways)
        default: // claiming: a second or two, and nothing to choose
            (title, line) = ("", Self.unlockingLine)
        }
    }

    static let unlockingLine = "Unlocking your spaces…"

    /// The best way in this account has: a saved key (one glance), then
    /// another device, then a phrase. With nothing known, another device: it's
    /// what every account starts with. 🤖 `tried`: a saved key was used here
    /// and couldn't open the list. One whose key doesn't work here isn't led
    /// with again. It stays in the sheet.
    public static func lead(_ ways: LockedOut.Ways, tried: LockedOut.Tried? = nil) -> Main {
        ways.passkey && tried != .wrongKey ? .passkey : (ways.phrase && !ways.device ? .phrase : .device)
    }

    /// Why a saved key used here left them locked out.
    public static func why(_ tried: LockedOut.Tried?) -> String? {
        switch tried {
        case .wrongKey: return LockoutCopy.t("locked.why.wrongKey")
        case .noKey: return LockoutCopy.t("locked.why.noKey")
        case nil: return nil
        }
    }

    static func link(for main: Main, _ ways: LockedOut.Ways) -> Link {
        switch main {
        case .phrase: return ways.passkey ? .otherWays : .lostPhrase
        case .passkey: return .otherWays
        default:
            // A read that didn't answer must never hide a way in.
            if ways == LockedOut.Ways() { return .otherWays }
            return ways.phrase ? .phraseOrOther : (ways.passkey ? .otherWays : .noDevice)
        }
    }

    // ---- words -------------------------------------------------------------------

    public static func words(_ main: Main) -> String {
        switch main {
        case .retry: return SealedRecheck.tryAgain
        case .passkey: return "Unlock with your passkey"
        case .device: return HomeApprovalCopy.startButton
        case .askAgain: return HomeApprovalCopy.askAgain
        case .phrase: return LockoutCopy.t("out.phrase")
        case .codesMatch: return HomeApprovalCopy.codesMatch
        }
    }

    public static func words(_ link: Link) -> String {
        switch link {
        case .phraseOrOther: return LockoutCopy.t("locked.phrase")
        case .otherWays: return HomeApprovalCopy.otherWays
        case .noDevice: return LockoutCopy.t("out.link")
        case .lostPhrase: return LockoutCopy.t("out.lost")
        case .codesDontMatch: return HomeApprovalCopy.codesDontMatch
        }
    }
}

/// The sheet behind the link: what's in it, for this account.
public struct OtherWays: Equatable {
    public var phrase = false
    public var passkey = false
    public var device = false
    public var fresh = false
    /// Said at the top when nothing here opens the spaces ("" = nothing to say).
    public var note = ""

    /// `lead` is the way already on the button, so it isn't listed again.
    public init(_ look: LockedOut.Look, lead: LockedScreen.Main) {
        let w = look.ways, unread = w == LockedOut.Ways()
        phrase = (w.phrase || unread) && lead != .phrase
        passkey = (w.passkey || unread) && lead != .passkey
        device = w.device && lead != .device && lead != .askAgain
        fresh = w.fresh || w.lost
        guard !phrase, !passkey, !device else { return }
        switch lead {
        case .phrase: note = LockoutCopy.t("ways.sub.phrase")
        case .passkey: note = ""
        default: note = LockoutCopy.t("out.sub")
        }
    }

    public var opens: Bool { phrase || passkey || device }
}
