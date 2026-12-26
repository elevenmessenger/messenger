import CryptoKit
import Foundation

/// 🤖 A tapped banner to a space's admins: release notes, a report, someone
/// joining, a server update. What the space says about it is in
/// internal/apns/apns.go (Alert); an older space says only that it's one of the
/// four, and its title is all there is to go on.
public struct AdminBanner: Equatable, Sendable {
    public let title: String
    public let kind: String
    /// The first release note it told of; the rest came after it.
    public let note: String
    let mark: String

    public init?(title: String, userInfo: [AnyHashable: Any]) {
        guard userInfo["changelog"] != nil else { return nil }
        self.title = title
        kind = userInfo["kind"] as? String ?? ""
        note = userInfo["note"] as? String ?? ""
        mark = userInfo["space"] as? String ?? ""
    }

    private static let notesTitle = "What's new in "

    /// Release notes are read in Admin's chat. Everything else is dealt with on
    /// its pages.
    public var isNotes: Bool {
        kind.isEmpty ? title.hasPrefix(Self.notesTitle) : kind == "notes"
    }

    /// The page it's about, nil for release notes. An older space doesn't say.
    public var page: AdminPlace? {
        if isNotes { return nil }
        return switch kind {
        case "report": .topic(.reports)
        case "join": .topic(.invites)
        default: .home
        }
    }

    /// The space it came from: the one whose token here has that hash, or else
    /// the only one with the name in the title. Failing both, the space that's
    /// open, as before.
    public func space(in instances: [SavedInstance], open: SavedInstance?) -> SavedInstance? {
        if !mark.isEmpty, let match = instances.first(where: { Self.mark($0.deviceToken) == mark }) { return match }
        let named = instances.filter { !$0.groupName.isEmpty && title == Self.notesTitle + $0.groupName }
        return named.count == 1 ? named[0] : open
    }

    /// internal/apns SpaceMark over internal/tokens Hash.
    static func mark(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

extension ThreadStore {
    /// This space's Admin chat. On a cold start the chats aren't here yet, and
    /// an admin who has never opened Admin doesn't have one until now.
    public func adminThread() async -> ChatThread? {
        await hydrate()
        if let here = threads.first(where: { $0.appId == "admin" }) { return here }
        await refresh()
        if let here = threads.first(where: { $0.appId == "admin" }) { return here }
        guard isAdmin, let id = await openOrCreateAppThread(app: "admin", title: "Admin") else { return nil }
        return threads.first { $0.id == id }
    }
}
