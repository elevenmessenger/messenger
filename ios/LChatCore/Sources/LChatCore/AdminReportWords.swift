import Foundation

// 🤖 The words on Admin's Reports pages, the native twin of the web's
// web/static/adminreportwords.js (and a few from adminreportspage.js). Paul
// approved them on 25 December 2026. A change goes back through copy review and
// into BOTH: test/adminwords-native.test.mjs fails on any text the web hasn't.
enum AdminReportWords {
    // BEGIN ADMIN_WORDS
    static let intro = "A report is one side of the story. You see only what was sent with it."
    static func openTab(_ n: Int) -> String { n == 0 ? "Open" : "Open, \(n.formatted())" }
    static let closed = "Closed"
    static let none = "No open reports. Quiet is good."
    static let noneClosed = "No closed reports yet."
    static let locked = "You can’t read this one. It was locked for the people who were admins when it was sent."
    static let doing = "What to do"
    static let close = "Close, nothing needed"
    static let failed = "That couldn’t be done. Try again."
    static let log = "What admins have done"
    static let logNone = "Nothing yet. What admins do about people and links will be listed here."
    static let older = "Show older"
    static let warning = "Someone reported how you’ve behaved here. Please keep this space welcoming. If it carries on, you may be removed."
    static let warnSend = "Send the warning"
    static let level = "Remove an access level…"
    static let levelWhich = "Access level to remove"
    static let invitedBy = "Invited by"

    static func said(_ who: String) -> String { "What \(within(who)) said" }
    static func messages(_ n: Int) -> String { n == 1 ? "The message" : "The messages" }
    static func often(_ who: String, _ n: Int) -> String { "\(who) has sent \(AdminWords.reports(n))" }
    static func warn(_ who: String) -> String { "Send \(who) a warning…" }
    static func warningTo(_ who: String) -> String { "Warning to \(who)" }
    static func fromGroup(_ group: String) -> String { "Remove from \(group)" }
    static func fromLevel(_ who: String) -> String { "Remove level from \(who)" }
    static func askGroup(_ who: String, _ group: String) -> AdminWords.Question {
        AdminWords.Question(title: "Remove \(who) from \(group)?", yes: fromGroup(group), destructive: true)
    }

    // Who, when it isn't the first word.
    private static func within(_ who: String) -> String { who == AdminWords.formerMember ? AdminWords.former : who }

    // The reasons someone picks from when they send a report (moderation.js). No
    // reason when it can't be read.
    private static let reasons = ["spam": "spam", "harassment": "harassment", "other": "something else"]
    static func title(_ who: String, _ category: String?) -> String {
        guard let why = category.flatMap({ reasons[$0] }) else { return who }
        return "\(who): \(why)"
    }

    /// "today", "yesterday", "Tuesday", then the date, with the year only when
    /// it isn't this one (adminwords.js dayOf).
    static func day(_ ts: Int64, now: Date = .now, calendar: Calendar = .current) -> String {
        let n = AdminWords.daysAgo(ts, now: now, calendar: calendar), then = Date(timeIntervalSince1970: TimeInterval(ts))
        if n < 2 { return n == 0 ? "today" : "yesterday" }
        return n < 7 ? then.formatted(.dateTime.weekday(.wide)) : date(ts, now: now, calendar: calendar)
    }
    static func date(_ ts: Int64, now: Date = .now, calendar: Calendar = .current) -> String {
        let then = Date(timeIntervalSince1970: TimeInterval(ts))
        let year = calendar.component(.year, from: then) != calendar.component(.year, from: now)
        return then.formatted(year ? .dateTime.day().month(.wide).year() : .dateTime.day().month(.wide))
    }

    /// "Today, 14:10".
    static func time(_ ts: Int64, now: Date = .now, calendar: Calendar = .current) -> String {
        let then = Date(timeIntervalSince1970: TimeInterval(ts)), day = day(ts, now: now, calendar: calendar)
        return day.prefix(1).uppercased() + day.dropFirst() + ", " + then.formatted(date: .omitted, time: .shortened)
    }
    static func from(_ who: String, group: String, _ ts: Int64, now: Date = .now) -> String {
        "From \(within(who))" + (group.isEmpty ? "" : ", in \(group)") + ". " + time(ts, now: now)
    }

    // What was done about it, by the names the server has for each.
    private static let outcomes = [
        "dismissed": "Nothing was needed.",
        "warned": "A warning was sent.",
        "removed_thread": "They were removed from the chat.",
        "demoted": "An access level was removed.",
        "removed_space": "They were removed from the space.",
        "banned": "They were banned.",
    ]
    static func closedLine(by who: String, _ action: String) -> String {
        "Closed by \(who)." + (outcomes[action].map { " " + $0 } ?? "")
    }
    static let anAdmin = "an admin"

    // What an admin did, in the list of everything admins have done.
    // __S__ is who they did it to.
    private static let deeds = [
        "member.removed": "removed __S__ from the space",
        "member.warned": "warned __S__",
        "thread.removed": "removed __S__ from a group",
        "level.removed": "removed an access level from __S__",
        "report.resolved": "closed a report",
        "member.banned": "banned __S__",
        "invites.paused": "paused member invites",
        "invites.resumed": "resumed member invites",
        "joinlink.created": "created a join link",
        "joinlink.paused": "paused a join link",
        "joinlink.resumed": "resumed a join link",
        "joinlink.revoked": "deleted a join link",
        "joinlink.rotated": "gave a join link a new address",
        "joinlink.approval.auto": "set a join link to let anyone in",
        "joinlink.approval.manual": "set a join link so an admin lets each person in",
        "join.approved": "let __S__ in from a join link",
        "join.declined": "declined a request to join",
        "join.auto": "came in from a join link", // no admin did it, so it's said of who came in
        "admin.added": "made __S__ an admin",
        "admin.removed": "removed __S__ as an admin",
    ]
    static let console = "Admin console"
    static let formerAdmin = "A former admin"
    static let aMember = "a member"
    static let someMember = "A member"
    static func deed(_ e: AdminDeed, by who: String, to whom: String) -> String {
        let myself = e.action == "admin.removed" && e.actor_id == e.subject_id
        let did = (myself ? "stopped being an admin" : deeds[e.action] ?? e.action)
            .replacingOccurrences(of: "__S__", with: whom.isEmpty ? aMember : whom)
        let outcome = e.action == "report.resolved" ? outcomes[e.detail ?? ""] : nil
        return "\(who) \(did)" + (outcome.map { ". " + $0 } ?? "")
    }
    // END ADMIN_WORDS
}
