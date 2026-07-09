import SwiftUI

// Presence, shared by iOS + Mac. The pure rules mirror web/static/ui.js
// (presenceLabel / onlineFilterKeeps / chatCategory) so a member's status
// MEANS the same everywhere. Presentation splits by platform: web + Mac show
// the dot + word status line (there's room); iOS/mobile shows online as a
// green ring on the DM header avatar and nothing at all for away/offline
// (see ios/LChat/Views/Avatar.swift `onlineRing`).

/// ui.js presenceLabel: "Online" / "Away" / "Offline"; nil when the state is
/// unknown (a keyless invitee, a server without presence yet) — show nothing.
public func presenceText(_ presence: String?) -> String? {
    switch presence {
    case "online": return "Online"
    case "away": return "Away"
    case "offline": return "Offline"
    default: return nil
    }
}

/// Roster facts about one member of a chat (the viewer excluded) — the input
/// to the filter rules below. Built by ThreadStore.memberPresence(of:).
public struct MemberPresence {
    public let agent: Bool
    public let presence: String?
    public init(agent: Bool, presence: String?) {
        self.agent = agent
        self.presence = presence
    }
}

/// ui.js onlineFilterKeeps: whether "Online only" keeps a chat. People decide
/// in any room with people (an always-on bot must not make every mixed room
/// read active, and Away doesn't count — the filter answers "who can I reach
/// right now"); a chat with only bots falls back to the bots' own status,
/// i.e. is the sidecar up. No other members (Notes, apps) → dropped.
public func onlineFilterKeeps(_ others: [MemberPresence]) -> Bool {
    let people = others.filter { !$0.agent }
    if !people.isEmpty { return people.contains { $0.presence == "online" } }
    return others.contains { $0.agent && $0.presence == "online" }
}

/// ui.js chatCategory: which filter-menu checkbox governs a chat — apps
/// (mini-app threads), bots (every other member is an agent), else people
/// (anything with another person in it, plus your own Notes).
public enum ChatFilterCategory {
    case people, bots, apps
}

public func chatCategory(isApp: Bool, others: [MemberPresence]) -> ChatFilterCategory {
    if isApp { return .apps }
    if !others.isEmpty, others.allSatisfy({ $0.agent }) { return .bots }
    return .people
}

/// The inline chip's words for an active funnel filter — the plain-language
/// answer to "why is a chat missing from my list?". Reads like a person would
/// say it ("Online only", "Hiding bots & apps", "Online only · hiding apps"),
/// not a flag dump; nil when nothing is filtering. Shared so the iOS and Mac
/// chips can't drift on copy.
public func chatFilterSummary(onlineOnly: Bool, people: Bool, bots: Bool, apps: Bool) -> String? {
    var hidden: [String] = []
    if !people { hidden.append("people") }
    if !bots { hidden.append("bots") }
    if !apps { hidden.append("apps") }
    // "a, b & c" — the & keeps the last pair conversational at any length.
    let list = hidden.count > 1
        ? hidden.dropLast().joined(separator: ", ") + " & " + hidden[hidden.count - 1]
        : hidden.first
    switch (onlineOnly, list) {
    case (true, nil): return "Online only"
    case (true, let l?): return "Online only · hiding \(l)"
    case (false, let l?): return "Hiding \(l)"
    case (false, nil): return nil
    }
}

/// The status line under a name: a coloured dot + the word, the native mirror
/// of the web's .presence-line (green online / yellow away / red offline).
/// Renders nothing when the state is unknown. Text font/colour follow the
/// caller's modifiers; only the dot's colour is fixed. Web + Mac only —
/// iOS/mobile has no room for it, so there online is a green ring on the DM
/// header avatar and away/offline show nothing.
public struct PresenceStatusLine: View {
    let state: String?

    public init(_ state: String?) {
        self.state = state
    }

    public var body: some View {
        if let label = presenceText(state) {
            HStack(spacing: 5) {
                Circle().fill(dotColor).frame(width: 7, height: 7)
                Text(label)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private var dotColor: Color {
        switch state {
        case "online": Color(red: 0x34 / 255, green: 0xC7 / 255, blue: 0x59 / 255)
        case "away": Color(red: 0xF5 / 255, green: 0xB4 / 255, blue: 0x00 / 255)
        default: Color(red: 0xFF / 255, green: 0x3B / 255, blue: 0x30 / 255)
        }
    }
}
