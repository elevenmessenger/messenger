import Foundation

// Attachment display helpers — exact mirrors of the web's (ui.js fileIcon /
// format.js formatBytes / chat.js formatDuration), so a file reads identically
// in both feeds. Keep in lockstep with the JS; these are copy targets, not
// places to improve formatting.

// ui.js FILE_TYPES — the allowed non-image extensions and their emoji.
private let fileIcons: [String: String] = [
    "pdf": "📕",
    "txt": "📄", "md": "📄", "markdown": "📄", "json": "📄",
    "csv": "📊", "xls": "📊", "xlsx": "📊",
    "doc": "📘", "docx": "📘",
    "ppt": "📙", "pptx": "📙",
]

/// A document emoji for an attachment, by extension. 📎 for anything unmapped.
public func fileIcon(_ name: String?) -> String {
    return fileIcons[fileExt(name)] ?? "📎"
}

private func fileExt(_ name: String?) -> String {
    (name ?? "").split(separator: ".").last.map { $0.lowercased() } ?? ""
}

/// ui.js fileAllowed: any file may be attached (2026-07-09 — the extension
/// allowlist bit real files, e.g. extensionless text; the server only stores
/// an encrypted blob, so the gate bought nothing). The icon map above is the
/// only per-type behaviour left. Kept so call sites stay in lockstep with
/// the web's fileAllowed.
public func fileAllowed(_ name: String?) -> Bool {
    true
}

/// "742 B" / "1.4 KB" / "12 MB" — format.js formatBytes.
public func formatBytes(_ n: Int64) -> String {
    guard n >= 0 else { return "" }
    if n < 1024 { return "\(n) B" }
    let units = ["KB", "MB", "GB"]
    var v = Double(n) / 1024
    var i = 0
    while v >= 1024 && i < units.count - 1 {
        v /= 1024
        i += 1
    }
    let s = v < 10 ? String(format: "%.1f", v) : String(Int(v.rounded()))
    return "\(s) \(units[i])"
}

/// format.js replySnippet: the one-line quote of a payload — its text collapsed
/// and clamped, else "📷 Photo" / "📎 name" from its first attachment.
public func replySnippet(_ payload: MessagePayload, max: Int = 140) -> String {
    func clamp(_ s: String) -> String {
        s.count > max ? String(s.prefix(max - 1)).trimmingCharacters(in: .whitespaces) + "…" : s
    }
    let text = (payload.text ?? "")
        .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespaces)
    if !text.isEmpty { return clamp(text) }
    if let a = payload.attachments?.first {
        if a.isImage { return "📷 Photo" }
        return clamp("📎 " + (a.name ?? "Attachment"))
    }
    return ""
}

/// format.js reactionLine: the sidebar line for a reaction event —
/// "James reacted 👍 to “buy milk”". A reaction has no text of its own, so
/// without this the row went blank. `who` is resolved by the caller so it can
/// say "You"; the quoted snippet is the payload's `targetText`, absent on
/// reactions from older clients (then the bare form stands on its own).
public func reactionLine(_ who: String, _ payload: MessagePayload, max: Int = 40) -> String {
    let actor = who.trimmingCharacters(in: .whitespaces).isEmpty ? "Someone" : who
    let emoji = (payload.emoji ?? "").trimmingCharacters(in: .whitespaces)
    // on == false is an un-react. It still speaks: on reload this event is all
    // the list has, so silence here would mean a different row after a refresh.
    let off = payload.on == false
    let head = "\(actor) \(off ? "removed" : "reacted")" + (emoji.isEmpty ? "" : " \(emoji)")
    var quoted = MessagePayload()
    quoted.text = payload.targetText
    let snip = replySnippet(quoted, max: max)
    return snip.isEmpty ? head : "\(head) \(off ? "from" : "to") “\(snip)”"
}

/// format.js convertLine: the chat-list line for a "Convert to thread" event —
/// "James moved 3 replies into a thread". Same reasoning as reactionLine: a
/// conversion is an ordinary encrypted message with no text of its own, so it
/// can be the newest thing in a chat and a row that said nothing would go
/// blank. `who` is resolved by the caller (so it can say "You"); the count
/// pluralises and groups for the locale.
public func convertLine(_ who: String, _ n: Int) -> String {
    let actor = who.trimmingCharacters(in: .whitespaces).isEmpty ? "Someone" : who
    return "\(actor) moved \(n == 1 ? "a reply" : "\(n.formatted(.number)) replies") into a thread"
}

/// format.js typingSummary: who's typing, as a subtle one-liner that never
/// grows unbounded past two names.
public func typingSummary(_ names: [String]) -> String {
    let list = names.filter { !$0.isEmpty }
    if list.isEmpty { return "" }
    if list.count == 1 { return "\(list[0]) is typing…" }
    if list.count == 2 { return "\(list[0]) and \(list[1]) are typing…" }
    return "Several people are typing…"
}

// ---- feed time separators (chat.js viewItems/dayLabel/formatTime) ---------

/// chat.js formatTime: the locale short time ("0:01", "14:32").
public func chatTime(_ seconds: Int64) -> String {
    Date(timeIntervalSince1970: TimeInterval(seconds))
        .formatted(.dateTime.hour(.defaultDigits(amPM: .abbreviated)).minute(.twoDigits))
}

/// chat.js dayLabel: "Today" / "Yesterday" / a weekday (past week) / a date.
public func chatDayLabel(_ seconds: Int64, now: Date = Date()) -> String {
    let date = Date(timeIntervalSince1970: TimeInterval(seconds))
    let cal = Calendar.current
    if cal.isDate(date, inSameDayAs: now) { return "Today" }
    if cal.isDate(date, inSameDayAs: now.addingTimeInterval(-86400)) { return "Yesterday" }
    if now.timeIntervalSince(date) < 7 * 86400 {
        return date.formatted(.dateTime.weekday(.wide))
    }
    let sameYear = cal.component(.year, from: date) == cal.component(.year, from: now)
    return date.formatted(sameYear ? .dateTime.month(.abbreviated).day()
                                   : .dateTime.year().month(.abbreviated).day())
}

/// The web's separator rule (TIME_SEPARATOR_GAP_MS): a message opens the feed
/// or follows a day change → dated separator; >15 min gap → time-only; else none.
public enum TimeSeparator: Equatable {
    case dated
    case timeOnly
}

public func timeSeparator(at seconds: Int64, previous: Int64?) -> TimeSeparator? {
    guard let previous else { return .dated }
    let cal = Calendar.current
    let newDay = !cal.isDate(Date(timeIntervalSince1970: TimeInterval(seconds)),
                             inSameDayAs: Date(timeIntervalSince1970: TimeInterval(previous)))
    if newDay { return .dated }
    if seconds - previous > 15 * 60 { return .timeOnly }
    return nil
}

/// "0:42" / "3:07" / "1:02:09" — chat.js formatDuration.
public func formatDuration(_ secs: Double) -> String {
    let t = max(0, Int(secs.rounded()))
    let h = t / 3600, m = (t % 3600) / 60, s = t % 60
    let mm = h > 0 ? String(format: "%02d", m) : String(m)
    let ss = String(format: "%02d", s)
    return h > 0 ? "\(h):\(mm):\(ss)" : "\(mm):\(ss)"
}
