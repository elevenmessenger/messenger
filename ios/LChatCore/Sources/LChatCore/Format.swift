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