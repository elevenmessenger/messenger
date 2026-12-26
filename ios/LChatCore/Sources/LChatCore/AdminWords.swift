import Foundation

// 🤖 The words of Admin's first page and People, the native twin of the web's
// web/static/adminwords.js and admintopics.js. Paul approved them; a change
// goes back through copy review and into BOTH: test/adminwords-native.test.mjs
// fails on any text here that the web doesn't have.
public enum AdminWords {
    // BEGIN ADMIN_WORDS
    static let title = "Admin"
    /// In Admin's chat, which is only updates.
    public static let settings = "Settings"
    static let needs = "Needs you"
    static let clear = "Nothing’s waiting for you."
    static let search = "Search people"
    static let noMatch = "No one here has that name."
    static let waiting = "Invited, not here yet"
    static let load = "This page couldn’t be loaded. Check your connection and try again."
    static let gone = "You’re not an admin of this space any more."
    static let tryAgain = "Try again"

    static let you = "You"
    static let someone = "Someone"
    static let pending = "Pending invite"
    static let former = "a former member"
    static let formerMember = "A former member"
    static let message = "Message"
    static let resend = "Resend link"

    static let make = "Make an admin"
    static let makeSub = "They could change everything here, and remove people."
    static let undo = "Remove as an admin"
    static let stop = "Stop being an admin"
    static let remove = "Remove from the space"
    static let removeSub = "They can come back with a new invite."
    static let ban = "Remove and ban"
    static let banSub = "The key they use now won’t work on any invite."
    static let cancel = "Cancel this invite"
    static let keep = "Keep it"

    static let last = "A space needs at least one admin. Make someone else an admin first."
    static let notJoinedYet = "They can be made an admin once they’ve joined."
    static let failed = "That couldn’t be changed. Try again."
    static let removeFailed = "They couldn’t be removed. Try again."
    static let banFailed = "They couldn’t be banned. Try again."
    static let cancelFailed = "The invite couldn’t be cancelled. Try again."

    static func made(_ who: String) -> String { "\(who) is an admin now." }
    static func undone(_ who: String) -> String { "\(who) isn’t an admin any more." }

    static func reports(_ n: Int) -> String { n == 1 ? "1 report" : "\(n.formatted()) reports" }
    static func asking(_ n: Int) -> String { n == 1 ? "1 person asking to join" : "\(n.formatted()) people asking to join" }
    static func namedIn(_ n: Int) -> String { "Named in " + reports(n) }

    /// Who the open reports name, the latest first. An id and a name for each
    /// report, so two people with one name still count as two.
    static func about(_ people: [(id: String, name: String)]) -> String {
        var seen = Set<String>()
        let names = people.filter { seen.insert($0.id).inserted }.map(\.name)
        guard let first = names.first else { return "" }
        return names.count < 3 ? "About " + list(names) : "About \(first) and \((names.count - 1).formatted()) others"
    }

    /// "Ben", "Ben and Chidi", "Ben, Chidi and Dara": format.js nameList.
    static func list(_ names: [String]) -> String {
        guard names.count > 1, let last = names.last else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + last
    }

    // How long ago goes by the calendar, so late last night is yesterday.
    static func daysAgo(_ ts: Int64, now: Date, calendar: Calendar) -> Int {
        let then = Date(timeIntervalSince1970: TimeInterval(ts))
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: then), to: calendar.startOfDay(for: now)).day ?? 0
        return max(0, days)
    }

    static func invitedAgo(_ ts: Int64, now: Date = .now, calendar: Calendar = .current) -> String {
        let n = daysAgo(ts, now: now, calendar: calendar)
        return n == 0 ? "Invited today" : n == 1 ? "Invited yesterday" : "Invited \(n.formatted()) days ago"
    }

    /// What a person's page says about an invite nobody has used.
    static func waitingLine(_ p: AdminPerson, now: Date = .now, calendar: Calendar = .current) -> String {
        invitedAgo(p.createdAt, now: now, calendar: calendar) + ". Hasn’t joined yet."
            + (p.joinsAsAdmin ? " They’ll be an admin when they join." : "")
    }

    /// How someone got in: the link's own name, or who invited them. Empty when
    /// the space doesn't know.
    static func cameBy(_ p: AdminPerson) -> String {
        if !p.joinedVia.isEmpty { return link(p.joinedVia) }
        return p.invitedByName.isEmpty ? "" : "Invited by " + p.invitedByName
    }

    /// "Newsletter link", unless its name says so already.
    static func link(_ name: String) -> String {
        let lastWord = name.lowercased().split { !$0.isLetter && !$0.isNumber }.last
        return name.lowercased().hasSuffix("link") && lastWord == "link" ? name : name + " link"
    }

    /// What a button on someone's page asks first: the question, what it means,
    /// and the button that does it.
    struct Question: Equatable {
        var title: String
        var body = ""
        var yes: String
        var no = "Cancel"
        var destructive = false

        // An alert has a title and a line under it. A question that's all one
        // piece of text is cut after its question mark, and reads the same.
        private var cut: String.Index? { body.isEmpty ? title.range(of: "? ")?.lowerBound : nil }
        var heading: String { cut.map { String(title[...$0]) } ?? title }
        var detail: String { cut.map { String(title[title.index($0, offsetBy: 2)...]) } ?? body }
    }

    static func askMake(_ who: String) -> Question {
        Question(title: "Make \(who) an admin?", body: "They’ll be able to change everything here, remove people, and read new reports. They won’t be able to read earlier ones.", yes: make)
    }
    static func askUndo(_ who: String) -> Question {
        Question(title: "Remove \(who) as an admin?", body: "They’ll stay in the space, but won’t be able to open Admin or read new reports.", yes: undo)
    }
    static let askStop = Question(title: "Stop being an admin?", body: "You’ll stay in the space. To be an admin again, you’d need another admin to make you one.", yes: stop)
    static func askRemove(_ who: String, pays: Bool = false) -> Question {
        Question(title: "Remove \(who) from this space? Their messages will be deleted too.\(pays ? payments : "") This can’t be undone.", yes: remove, destructive: true)
    }
    static func askBan(_ who: String, pays: Bool = false) -> Question {
        Question(title: "Remove and ban \(who)? Their messages will be deleted too, and the key they use now won’t work on any invite. They could still come back as a new person, if someone invites them.\(pays ? payments : "") This can’t be undone.", yes: ban, destructive: true)
    }
    static let askCancel = Question(title: "Cancel this invite? The link will stop working.", yes: cancel, no: keep, destructive: true)
    // END ADMIN_WORDS

    // Only for somebody who pays: taking them out of the space ends it
    // (internal/messenger/endsubs.go). The web's is in a change of its own.
    static let payments = " Their payments for access levels stop straight away. Nothing is refunded automatically."
}

/// What Admin is made of, in the order it's listed (admintopics.js).
public enum AdminTopic: String, CaseIterable, Hashable, Identifiable {
    case people, invites, reports, profile, apps, levels, server
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .people: "People"
        case .invites: "Invites and links"
        case .reports: "Reports"
        case .profile: "Name and photo"
        case .apps: "Apps and bots"
        case .levels: "Access levels"
        case .server: "Server"
        }
    }

    public var symbol: String {
        switch self {
        case .people: "person.2"
        case .invites: "link"
        case .reports: "flag"
        case .profile: "photo"
        case .apps: "square.grid.2x2"
        case .levels: "star"
        case .server: "server.rack"
        }
    }

    // The mockup's groups: people, then the space, then the server on its own.
    static let groups: [(title: String?, topics: [AdminTopic])] = [
        ("People", [.people, .invites, .reports]), ("This space", [.profile, .apps, .levels]), (nil, [.server]),
    ]
}
