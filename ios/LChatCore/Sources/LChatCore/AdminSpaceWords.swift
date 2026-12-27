import Foundation

// 🤖 The words on Admin's Name and photo and Server pages, and what decides
// between them: the native twin of the web's web/static/adminspacewords.js (and
// adminprofilepage.js, and adminserverpage.js). Paul approved them on 25 December
// 2026, or they were in Eleven already. A change goes back through copy review
// and into BOTH: test/adminwords-native.test.mjs fails on any text the web hasn't.
enum AdminSpaceWords {
    // BEGIN ADMIN_WORDS
    static let name = "Name"
    static let description = "Description"
    static let descriptionHint = "What is this space? Members and the people they invite can read this."
    static let email = "Email"
    static let contact = "Who to contact"
    static let contactFoot = "Shown to members, and to people you invite."
    static let upload = "Upload photo"
    static let change = "Change photo"
    static let removePhoto = "Remove photo"
    static let photoSaved = "Photo saved."
    static let photoRemoved = "Photo removed."
    static let photoStays = "Couldn't remove the photo."
    static let describe = "Describe it"
    static let describeBox = "What’s in the photo?"
    static let save = "Save"
    static let cancel = "Cancel"
    static let saved = "Saved."
    static let invalid = "That couldn’t be saved. A name can be up to 60 characters long, and the email address has to be a real one."

    static let see = "See the invitation"
    static let seeSub = "What people see when you invite them."
    static func invited(_ space: String) -> String { "You're invited to \(space.isEmpty ? "your space" : space)" }
    static let chat = "Private, end-to-end encrypted chat."

    static let privacy = "Privacy"
    static let seal = "Seal the space's name and photo"
    static let sealFoot = "When it’s on, only people with an invite link or already in the space can read the name, photo and description. Messages are always locked, either way."
    static let sealHosted = "While it’s off, the name can also be seen by the Eleven team."
    static let sealed = "Sealed. Invite links you make from now on will open it."
    static let unsealed = "Not sealed any more. If you had a photo, add it again."

    static let updates = "Updates"
    static let hosted = "Updates are installed for you."
    static let auto = "Install updates automatically"
    static let download = "Download new versions automatically"
    static let major = "Big version changes"
    static let majorYes = "Install them too"
    static let majorNo = "Wait for me"
    static let version = "Version"
    static let newVersion = "New version"
    static let status = "Status"
    static let upToDate = "Up to date"
    static func held(_ version: String) -> String { "Version \(version) is ready, and is waiting for you." }
    static func pinned(_ version: String) -> String { "This space is being kept on version \(version), so updates aren’t installed." }
    static let resume = "Start updates again"

    static let wrong = "When something’s wrong"
    static let test = "Send test notification"
    static let testSub = "Goes to everyone who has notifications on."
    static let testFailed = "Couldn't send test"
    static func tested(_ n: Int) -> String {
        let devices = n == 1 ? "1 device" : "\(n.formatted()) devices"
        return "Sent to \(devices)."
    }

    static let fix = "Names and photos won’t open"
    static let fixIntro = "Names and photos are locked with a key that members pass to each other. If everyone who had it has gone, people who join can’t read them."
    static let fixLost = "Profile photos, “about me” notes, apps and bots members made, and apps added for everyone will be lost for good. Names will come back as people open Eleven. Messages aren’t touched."
    static let fixGroups = "Open groups will become invite-only. You can open them again afterwards."
    static let fixGo = "Start with a new key…"
    static let fixAsk = AdminWords.Question(title: "Start with a new key? What’s listed above can’t be brought back.", yes: "Start with a new key", destructive: true)
    static let fixDone = "Done. A new key will be made the next time someone opens this space."
    // END ADMIN_WORDS

    // WAITING FOR COPY REVIEW (review 9). It moves up into the others once the
    // web has it too (#1909).
    static let fixMade = "Done. A new key has been made, and names will come back as people open Eleven."

    /// What the server would say about it. While the space is sealed the server
    /// can't read any of this, so it's asked here too.
    static func valid(name: String? = nil, contact: String? = nil, email: String? = nil) -> Bool {
        func tooLong(_ words: String) -> Bool { words.unicodeScalars.count > 60 } // as the server counts
        if let name, name.isEmpty || tooLong(name) { return false }
        if let contact, tooLong(contact) { return false }
        guard let email, !email.isEmpty else { return true }
        return email.utf16.count <= 120 && email.range(of: #"^[^\s@]+@[^\s@]+\.[^\s@]+$"#, options: .regularExpression) != nil
    }

    /// "2.0.0" is said "2.0". A build with no number has only its id.
    static func spoken(_ semver: String?, _ id: String) -> String {
        guard let semver, !semver.isEmpty else { return id }
        return semver.hasSuffix(".0") ? String(semver.dropLast(2)) : semver
    }
    /// The big version a space is on now, for keeping it there.
    static func majorOf(_ semver: String?) -> String {
        guard let parts = semver?.split(separator: ".", omittingEmptySubsequences: false), parts.count > 1,
              !parts[0].isEmpty, parts[0].allSatisfy({ $0.isASCII && $0.isNumber }) else { return "" }
        return String(parts[0])
    }
    /// What the release feed has that this space doesn't, once it has been read.
    static func newer(_ u: AdminSpace.Update) -> String {
        guard (u.checked_at ?? 0) > 0, let next = u.available_version, !next.isEmpty, next != u.build else { return "" }
        return spoken(u.available_semver, next)
    }
}
