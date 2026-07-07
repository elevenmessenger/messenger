import Foundation

// 🤖 Shared list/format helpers that need Foundation only.

/// A compact "last activity" label for the thread list — mirrors relTime in
/// web/static/chat.js. (Moved from the iOS ThreadRow; the Mac list uses it too.)
public func relTime(_ sec: Int64) -> String {
    guard sec > 0 else { return "" }
    let d = Date(timeIntervalSince1970: TimeInterval(sec))
    let cal = Calendar.current
    if cal.isDateInToday(d) {
        return d.formatted(date: .omitted, time: .shortened)
    }
    if cal.isDateInYesterday(d) { return "Yesterday" }
    if let days = cal.dateComponents([.day], from: d, to: Date()).day, days < 7 {
        return d.formatted(.dateTime.weekday(.abbreviated))
    }
    return d.formatted(.dateTime.day().month(.twoDigits))
}
/// ui.js memberCountLabel: the group-header subtitle, split by helper kind —
/// "2 members, 1 bot, 2 AI agents". Zero categories drop out; "0 members"
/// shows only when a group has no helpers at all.
public func memberCountLabel(people: Int, bots: Int, agents: Int) -> String {
    var parts: [String] = []
    if people > 0 || (bots == 0 && agents == 0) {
        parts.append("\(people) member\(people == 1 ? "" : "s")")
    }
    if bots > 0 { parts.append("\(bots) bot\(bots == 1 ? "" : "s")") }
    if agents > 0 { parts.append("\(agents) AI agent\(agents == 1 ? "" : "s")") }
    return parts.joined(separator: ", ")
}
