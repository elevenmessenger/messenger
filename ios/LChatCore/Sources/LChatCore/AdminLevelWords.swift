import Foundation

// 🤖 The words on Admin's Access levels pages, and what decides between them: the
// native twin of the web's web/static/adminlevelwords.js. Approved in
// copy review 9, with the web's (#1887): what's changed there changes here too.
// test/adminwords-native.test.mjs fails on any text the web hasn't, except
// `inBrowser`, which the web has no need of.
enum AdminLevelWords {
    // BEGIN ADMIN_WORDS
    static let intro = "A level is a set of people. Groups can be kept to one level."
    static let new = "New level…"
    static let none = "No levels yet."

    static let newTitle = "New level"
    static let newYes = "Make this level"
    static let name = "Name"
    static let nameHint = "Such as Coaches, Family or Founders."
    static let needName = "Give the level a name first."
    static let newFailed = "The level couldn’t be made. Try again."

    static let members = "Members"
    static let see = "Who can see who’s in it"
    static let seenBy = [(id: "shown", label: "Everyone"), (id: "hidden", label: "Only its members"), (id: "user", label: "Members choose")]
    static let notIn = "To keep a group to this level, you need to be in it yourself."
    static let lost = "This level can’t be used any more, because the last person in it has left. Delete it and make a new one."
    static let delete = "Delete this level"
    static let deleteNo = "A group is still kept to this level. Change the group first."
    static func waiting(_ n: Int) -> String {
        n == 1 ? "1 person is waiting for their key to this level. They’ll get it when someone who has it opens Eleven on the web."
            : "\(n.formatted()) people are waiting for their keys to this level. They’ll get them when someone who has one opens Eleven on the web."
    }
    // What people pay for a level ends when an admin takes them out of it or
    // deletes it (internal/messenger/endsubs.go). Something bought once has
    // nothing to end.
    static func askDelete(_ name: String, paid: Bool) -> AdminWords.Question {
        AdminWords.Question(title: "Delete “\(name)”? The people in it stay in the space." + (paid ? " Any monthly or yearly payments for it stop straight away. Nothing is refunded automatically." : ""), yes: delete, destructive: true)
    }

    static let noKey = "Waiting for their key"
    static let stops = "Any monthly or yearly payment they make for it stops straight away. Nothing is refunded automatically."
    static let takeOut = "Remove from this level"
    /// What to ask first, or nothing when there's nothing to ask. `only`: nobody
    /// else has the key, and a level is never given a second one.
    static func askTakeOut(_ name: String, only: Bool, paid: Bool) -> AdminWords.Question? {
        guard only || paid else { return nil }
        let why = [only ? "Nobody else has the key to it yet, so it could never be used again." : nil,
                   paid ? stops : nil].compactMap { $0 }
        return AdminWords.Question(title: "Remove \(name) from this level?", body: why.joined(separator: " "), yes: takeOut, destructive: true)
    }

    static let price = "Price"
    static let notForSale = "Not for sale"
    static let amount = "Amount"
    static let currency = "Currency"
    static let currencies = [(id: "eur", label: "EUR (€)"), (id: "usd", label: "USD ($)"), (id: "gbp", label: "GBP (£)")]
    static let billed = "Billed"
    static let priceNote = "Anyone paying now keeps the price they started with."
    static let badAmount = "Enter an amount, such as 5 or 7.50."
    static let priceFailed = "The price couldn’t be saved. Try again."
    static let stop = "Stop selling it"
    static let stopSub = "Anyone paying now carries on."
    /// Paying once isn't offered here, but a level may already be sold that way.
    static func billedBy(_ now: String) -> [(id: String, label: String)] {
        [("month", "Monthly"), ("year", "Yearly")] + (now == "once" ? [("once", "Once")] : [])
    }
    static func line(_ l: TierRow, locale: Locale = .current) -> String {
        guard let cents = l.price_cents, cents > 0 else { return notForSale }
        let money = (Decimal(cents) / 100).formatted(.currency(code: (l.currency ?? "").isEmpty ? "EUR" : l.currency!.uppercased())
            .precision(.fractionLength(cents % 100 == 0 ? 0 : 2)).locale(locale))
        return money + (l.interval == "year" ? " a year" : l.interval == "once" ? " once" : " a month")
    }

    static let payments = "Payments"
    static func connected(as id: String) -> String { "Connected\(id.isEmpty ? "" : " as " + id). 5.5% of each payment goes to Eleven." }
    static let cantConnect = "Stripe can’t be connected on this server yet."
    static let help = "Other ways to help"
    static let donations = "Donations"
    static let donationsSub = "One-off payments from members."
    static let contribute = "Contribute"
    static let contributeSub = "Time, skills and resources."
    // END ADMIN_WORDS

    /// Stripe sends people back to the page they set off from, so that has to be
    /// one in a browser. Not on a server where that couldn't work either: `cantConnect`.
    static let inBrowser = "To connect Stripe, open Admin in a browser."

    /// What was typed, or 0. The most is what the server takes.
    static func cents(in typed: String) -> Int {
        guard let m = typed.trimmingCharacters(in: .whitespacesAndNewlines).wholeMatch(of: #/([0-9]{1,6})(?:[.,]([0-9]{1,2}))?/#) else { return 0 }
        let part = String(m.2 ?? ""), n = Int(m.1)! * 100 + (Int(part.padding(toLength: 2, withPad: "0", startingAt: 0)) ?? 0)
        return n <= 100_000_00 ? n : 0
    }
    static func amount(of cents: Int) -> String {
        cents == 0 ? "" : cents % 100 == 0 ? "\(cents / 100)" : "\(cents / 100)." + (cents % 100 < 10 ? "0" : "") + "\(cents % 100)"
    }
}
