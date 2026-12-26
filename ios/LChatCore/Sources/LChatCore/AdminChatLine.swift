import SwiftUI

/// 🤖 A line in Admin's chat, and the button under the ones about something
/// that's waiting. The web's are apps/admin.js chatMessage; both are held to
/// test/event-vectors/admin.json. Only AppChatProjection makes one: a message
/// that arrives with one of its own loses it (MessagePayload.asSent).
public struct AdminChatLine: Codable, Equatable, Sendable {
    public enum About: String, Codable, Sendable { case note, reports, asking }
    public let about: About
    /// How many are waiting.
    public let n: Int

    init?(_ e: AppChatProjection.AppEvent) {
        switch e.type {
        case "admin.note" where e.text?.isEmpty == false: about = .note
        case "admin.report": about = .reports
        case "admin.ask": about = .asking
        default: return nil
        }
        n = e.n ?? 1
    }

    var words: String? {
        switch about {
        case .note: nil // what it says is the note's own
        case .reports: n > 1 ? "\(n.formatted()) reports are waiting." : "A new report is waiting."
        case .asking: n > 1 ? "\(n.formatted()) people are asking to join." : "Someone is asking to join."
        }
    }

    public var button: String? {
        switch about {
        case .note: nil
        case .reports: n > 1 ? "See the reports" : "See the report"
        case .asking: "See who"
        }
    }

    /// The page of Admin its button opens.
    public var place: AdminPlace? {
        switch about {
        case .note: nil
        case .reports: .topic(.reports)
        case .asking: .asking
        }
    }

    // MARK: pressing it

    private static let scheme = "lchat-admin"

    /// Like MentionLink: an address only between the button and whatever holds
    /// the chat, which knows how to open a page of Admin.
    var url: URL? { place == nil ? nil : URL(string: "\(Self.scheme):\(about.rawValue)") }

    public static func place(from url: URL) -> AdminPlace? {
        guard url.scheme == scheme, let about = About(rawValue: String(url.absoluteString.dropFirst(scheme.count + 1))) else { return nil }
        return AdminChatLine(about).place
    }

    /// For the iPhone's transcript, whose rows are a long way from the screen
    /// that opens pages: Admin's own (AppThreadScreen) is listening.
    @MainActor public static func press(_ url: URL) -> OpenURLAction.Result {
        guard let place = place(from: url) else { return .systemAction }
        NotificationCenter.default.post(name: .lchatAdminLine, object: place)
        return .handled
    }

    private init(_ about: About) { (self.about, n) = (about, 1) }

    // MARK: in the chat

    /// Two of an admin's devices may each have posted the same note: the first
    /// is enough.
    static func once(_ list: [ChatFeedModel.Message]) -> [ChatFeedModel.Message] {
        guard list.contains(where: { $0.raw.adminLine != nil }) else { return list }
        var seen = Set<String>()
        return list.filter { $0.raw.adminLine?.about != .note || seen.insert($0.text).inserted }
    }

    /// These are written by whichever of an admin's devices is open, so there
    /// their own still counts as unread.
    static func isNews(_ type: String?) -> Bool { type == "admin.report" || type == "admin.ask" }
}

extension Notification.Name {
    /// A line's button was pressed in Admin's chat; its object is the AdminPlace.
    public static let lchatAdminLine = Notification.Name("lchatAdminLine")
}

extension MessagePayload {
    /// As somebody sent it: a line in Admin's chat is this app's to make.
    var asSent: MessagePayload {
        var p = self
        p.adminLine = nil
        return p
    }
}

/// The button, under the bubble.
struct AdminLineButton: View {
    let line: AdminChatLine
    let ink: Color
    @Environment(\.openURL) private var openURL
    @Environment(\.chatFontSize) private var fontSize
    #if os(macOS)
    private static let height: CGFloat = 28
    #else
    private static let height: CGFloat = 44
    #endif

    var body: some View {
        if let label = line.button, let url = line.url {
            Button { openURL(url) } label: {
                Text(label)
                    .font(.system(size: max(13, fontSize - 1), weight: .medium))
                    .foregroundStyle(ink)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 5)
                    .background(Capsule(style: .circular).inset(by: 0.5).stroke(ink.opacity(0.5), lineWidth: 1))
                    .frame(minHeight: Self.height)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}

extension MessageActions {
    /// Nobody writes in Admin's chat, so there's nothing to reply with.
    public func offered(on m: ChatFeedModel.Message) -> MessageActions {
        guard m.raw.adminLine != nil else { return self }
        var a = self
        (a.onReply, a.onReplyInThread, a.onConvertToThread) = (nil, nil, nil)
        return a
    }
}

extension ChatThread {
    /// Admin's own chat: only updates, with its pages behind a Settings button.
    public var isAdminChat: Bool { appId == "admin" }
}
