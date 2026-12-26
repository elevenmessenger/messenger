import Foundation

// 🤖 The words on Admin's Apps and bots pages, and what decides between them: the
// native twin of the web's web/static/adminappswords.js (and adminappspage.js, and
// adminbotspage.js). WAITING FOR COPY REVIEW, with the web's (#1886): what's
// changed there changes here too. test/adminwords-native.test.mjs fails on any
// text the web hasn't.
enum AdminAppWords {
    // BEGIN ADMIN_WORDS
    static let intro = "Turning something off stops new use. Chats that already have it keep working."
    static let everyone = "For everyone"
    static let ai = "AI replies"
    static let aiOff = "Bots will only answer commands."
    static let apps = "Apps"
    static let who = "Who can add apps for everyone"
    static let anyone = "Anyone"
    static let admins = "Only admins"
    static let make = "Members can make"
    static let bots = "Bots"
    static let own = "Their own apps"
    static let setUp = "Set up by admins"
    static let hooks = "Incoming webhooks"

    static let bot = "Bot"
    static let addBot = "Add a bot…"
    static let addTitle = "Add a bot"
    static let addYes = "Add this bot"
    static let addIntro = "A bot added here runs on a computer or server of yours. Once it’s added, you’ll get a link to give it."
    static let noBots = "No bots yet."
    static let botsOff = "To add a bot, turn on Bots in Apps and bots first."
    static let mention = "Answers when it’s mentioned"
    static let byName = "Also answers to its name"
    static let what = "What it does"
    static let whatHint = "In a few words, for members."
    static let how = "How it should behave"
    static let howHint = "Leave this empty for a friendly default."
    static let knows = "What it should always know"
    static let knowsHint = "House rules, or answers to things people often ask."
    static let groups = "In groups"
    static let model = "Model"
    static let listed = "List it in New chat"
    static let listedSub = "So any member can start a chat with it."
    static let needName = "Give the bot a name first."
    static let addFailed = "The bot couldn’t be added. Try again."
    static let link = "This is the link for the computer it runs on. It works once, and won’t be shown again."
    static let newLink = "Make a new link"
    static let newLinkSub = "For the computer it runs on."
    static let removeBot = "Remove this bot"
    static func askRemove(_ name: String) -> AdminWords.Question {
        AdminWords.Question(title: "Remove \(name)? Its messages will be deleted too. This can’t be undone.", yes: removeBot, destructive: true)
    }

    static let installed = "Installed apps"
    static let warning = "An installed app can read everything the person using it can read. Only install one you trust."
    static let noApps = "No apps installed yet."
    static let fromFile = "Install from a file…"
    static let paste = "Paste the code…"
    static let pasteTitle = "Paste the code"
    static let pasteName = "Name"
    static let pasteCode = "Code"
    static let install = "Install"
    static let badName = "App names are lowercase letters, digits, and dashes only."
    static let noCode = "The app source is empty."
    static let unreadable = "Couldn't read that file."
    static let notInstalled = "Couldn't install that app."
    static let notDeleted = "Couldn't delete that app."
    static let source = "View source"
    static let delete = "Delete this app"
    static let onServer = "This one was put in a folder on the server, so it can only be deleted there."
    static func installed(_ name: String) -> String { "Installed \(name). People will have it the next time they open Eleven or reload the page." }
    static func askDelete(_ name: String) -> AdminWords.Question {
        AdminWords.Question(title: "Delete the app “\(name)” for everyone?", yes: delete, destructive: true)
    }

    /// One from the server's own folder has no version.
    static func line(_ a: AdminInstalledApp, now: Date = .now, calendar: Calendar = .current) -> String {
        let version = (a.version ?? 0) > 0 ? "Version \(a.version!.formatted()), " : ""
        return version + "\(formatBytes(a.size ?? 0)), updated \(AdminReportWords.date(a.updated_at ?? 0, now: now, calendar: calendar))"
    }

    /// The models a bot can be given, as aimodels.js lists them: the one it's
    /// set to is always there, so saving never changes it unasked.
    static func models(_ list: AdminModels?, saved: String) -> [(id: String, label: String)] {
        let all = list?.models ?? []
        let usual = all.first { $0.id == list?.default }.map { "Default model (\($0.label ?? ""))" } ?? "Default model"
        var out = [(id: "", label: usual)] + all.map { (id: $0.id, label: ($0.label ?? "").isEmpty ? $0.id : $0.label!) }
        if !saved.isEmpty, !all.contains(where: { $0.id == saved }) {
            let by = (list?.provider ?? "").isEmpty ? "this provider" : list!.provider!
            out.append((saved, "\(saved) (not offered by \(by))"))
        }
        return out
    }
    // END ADMIN_WORDS

    static func name(of bot: AdminPerson) -> String { bot.name.isEmpty ? Self.bot : bot.name }
    /// No more than the server takes. An emoji isn't cut in half.
    static func cut(_ s: String, _ most: Int) -> String {
        var s = s
        while s.utf16.count > most { s.removeLast() }
        return s
    }

    // What an app is called comes from its file, and it's part of an address
    // (customAppName in internal/messenger/customapps.go).
    static func name(from file: String) -> String {
        (file.lowercased().hasSuffix(".js") ? String(file.dropLast(3)) : file).lowercased()
    }
    static func valid(_ name: String) -> Bool { name.range(of: "^[a-z0-9-]+$", options: .regularExpression) != nil && !name.contains("\n") }
}
