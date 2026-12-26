import Foundation

// 🤖 The words on Admin's Invites and links pages, the native twin of the web's
// web/static/adminlinkwords.js (and adminlinkspage.js, and knock.js). Paul
// approved them on 25 December 2026, or they were in Eleven already. A change
// goes back through copy review and into BOTH: test/adminwords-native.test.mjs
// fails on any text the web hasn't.
enum AdminLinkWords {
    // BEGIN ADMIN_WORDS
    static let asking = "Asking to join"
    static let noOne = "No one’s waiting."
    static let locked = "You can’t read their name or note. They were locked for the people who were admins at the time."
    static let letIn = "Let them in"
    static let decline = "Decline"
    static func letIn(_ who: String) -> String { "Let \(who) in" }
    static func decline(_ who: String) -> String { "Decline \(who)" }
    static let approveFailed = "Couldn't approve. Try again."
    static let declineFailed = "Couldn't decline. Try again."

    static let links = "Join links"
    static let linksFoot = "One link for everyone, for a newsletter or a poster."
    static let new = "New join link…"
    static let members = "Members can invite people"
    static let membersOn = "Members can now invite people."
    static let membersOff = "Only admins can invite now."
    static let admin = "Invite an admin…"
    static let adminSub = "Whoever uses the link can change everything here."

    static let copy = "Copy link"
    static let copied = "Link copied."
    static let share = "Share…"
    static let who = "Who gets in"
    static let askFirst = "You let each person in"
    static let anyone = "Anyone with the link"
    static let many = "How many people"
    static let stops = "Stops working"
    static let lately = "Joined lately"
    static let pause = "Pause this link"
    static let resume = "Turn this link back on"
    static let address = "Give it a new address"
    static let addressSub = "The old one stops working."
    static let addressFailed = "Couldn't replace it. Try again."
    static let delete = "Delete this link"
    static let deleteFailed = "Couldn't delete it. Try again."
    static func askAddress(_ label: String) -> AdminWords.Question {
        AdminWords.Question(title: "Replace the “\(label)” link with a new address?", body: addressSub, yes: address)
    }
    static func askDelete(_ label: String) -> AdminWords.Question {
        AdminWords.Question(title: "Delete the “\(label)” link?", body: "It stops working at once.", yes: delete, destructive: true)
    }

    // Why "Anyone with the link" can't be chosen: under it on a new link, and
    // under the choice on a link's own page, where it isn't beside its name.
    static let noBotNew = "Needs Eleven in this space, to hand new people the key when no admin is around. Turn Eleven on in Apps and bots."
    static let noBot = "“Anyone with the link” needs Eleven in this space, to hand new people the key when no admin is around. Turn Eleven on in Apps and bots."

    static let newTitle = "New join link"
    static let name = "Name for the new link"
    static let nameHint = "Where you'll share it, e.g. Newsletter"
    static let needName = "Give the link a name first."
    static let askFirstSub = "They send their name and a note, and wait for an admin."
    static let anyoneSub = "They're in straight away. You'll see each person who joins."
    static let create = "Create link"
    static let createFailed = "Couldn't create the link. Try again."

    /// Why a link isn't letting anyone in, or nothing.
    static func state(_ l: AdminJoinLink, now: Date = .now) -> String {
        if l.paused { return "Paused" }
        if l.expires_at > 0, now.timeIntervalSince1970 >= TimeInterval(l.expires_at) { return "Expired" }
        return l.max_joins > 0 && l.joins >= l.max_joins ? "Full" : ""
    }
    static func joins(_ l: AdminJoinLink) -> String {
        if l.max_joins > 0 { return "\(l.joins.formatted()) of \(l.max_joins.formatted()) \(l.max_joins == 1 ? "join" : "joins") used" }
        return l.joins == 0 ? "No one has joined yet" : "\(l.joins.formatted()) \(l.joins == 1 ? "join" : "joins")"
    }
    static func line(_ l: AdminJoinLink) -> String { "\(l.isOpen ? anyone : askFirst). \(joins(l))" }
    static func about(_ l: AdminJoinLink, now: Date = .now) -> String {
        [state(l, now: now), joins(l)].filter { !$0.isEmpty }.joined(separator: ". ")
    }

    static func asked(_ q: AdminAsk, now: Date = .now, calendar: Calendar = .current) -> String {
        (q.via.isEmpty ? "Via a join link" : AdminWords.link(q.via)) + ", " + AdminReportWords.day(q.createdAt, now: now, calendar: calendar)
    }
    /// "Invited by Ben, today", for somebody who has just come in.
    static func joined(_ p: AdminPerson, now: Date = .now, calendar: Calendar = .current) -> String {
        let how = AdminWords.cameBy(p), when = AdminReportWords.day(p.joinedAt, now: now, calendar: calendar)
        return how.isEmpty ? when.prefix(1).uppercased() + when.dropFirst() : "\(how), \(when)"
    }

    // What the two lists on a link's page offer. What the link has now is always
    // one of them, whatever it was made with.
    static func upTo(_ n: Int) -> String { n == 0 ? "No limit" : "Up to \(n.formatted())" }
    static func manyChoices(_ now: Int = 0) -> [Int] { choices([10, 50, 100], now) }
    static func until(_ ts: Int, today: Date = .now, calendar: Calendar = .current) -> String {
        ts == 0 ? "Never" : AdminReportWords.date(Int64(ts), now: today, calendar: calendar)
    }
    /// A link stops at the end of the day it says, by this admin's clock.
    static func stopsChoices(_ now: Int = 0, today: Date = .now, calendar: Calendar = .current) -> [Int] {
        choices([1, 7, 30].compactMap { calendar.date(byAdding: .day, value: $0 + 1, to: calendar.startOfDay(for: today)) }
            .map { Int($0.timeIntervalSince1970) - 1 }, now)
    }
    private static func choices(_ some: [Int], _ now: Int) -> [Int] { Set(some + [now]).subtracting([0]).sorted() + [0] }

    /// What an "anyone with the link" link means here, in the space's own groups.
    static func open(_ groups: [String]) -> String {
        let names = groups.map { $0.hasPrefix("#") ? $0 : "#" + $0 }
        return found + " " + (names.isEmpty ? "They won't be in any group until someone adds them."
            : "They'll be able to read \(AdminWords.list(names)), including what was said before they arrived.")
            + " You can remove anyone, and pause or delete the link at any time."
    }
    private static let found = "Anyone who finds this link can join."
    static func askOpen(_ groups: [String]) -> AdminWords.Question {
        AdminWords.Question(title: found, body: String(open(groups).dropFirst(found.count + 1)), yes: "Let anyone in")
    }
    static func seatsLeft(_ paid: Int) -> String {
        "Your plan has \(paid.formatted()) paid \(paid == 1 ? "seat" : "seats"). Past that, this link asks an admin instead."
    }
    static func seatsFull(_ paid: Int) -> String {
        "All \(paid.formatted()) paid \(paid == 1 ? "seat is" : "seats are") taken. People using an \"anyone with the link\" link now wait here for you to let them in."
    }
    // END ADMIN_WORDS
}
