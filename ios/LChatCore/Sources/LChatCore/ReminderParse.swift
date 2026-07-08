import Foundation

// 🤖 The native port of remind.js's parseReminder — the pure "<text> <when>"
// splitter behind /remind and the Reminders default command. Same three shapes,
// same order, same rejections (ReminderParseTests pins parity against the web
// test vectors):
//   "… | 2026-08-01[ 14:00]"   explicit date/time after a bar
//   "… in 2h" / "in 45m …"     relative from now (time may lead or trail)
//   "… at 15:30" / "at 9:00 …" next occurrence of that clock time
// Times are epoch MILLISECONDS (the web's currency); `now` is injectable so
// tests are deterministic. Clock/date shapes resolve in LOCAL time, like the
// web ("at 9:00" means the user's 9am).
//
// Port gotchas this file deliberately handles (each caught by review):
// - Digits are [0-9], NOT \d: ICU \d matches every Unicode decimal digit
//   ("٥"), which Swift's numeric inits then reject — JS \d is ASCII-only, and
//   a parser must never be able to crash the app, so no force-unwraps either.
// - Years below 100 are rejected: JS new Date(26,…) means 1926 and fails the
//   round-trip check, so "0026-08-01" must not become 26 AD here.
// - Interior trims strip newlines too (JS .trim() does): a multi-line draft
//   must split identically on both platforms.
public enum ReminderParse {
    public struct Parsed: Equatable {
        public let text: String
        public let when: Double // epoch ms
    }

    // remind.js REMIND_UNIT, verbatim.
    static let unitPattern = "seconds?|secs?|s|minutes?|mins?|m|hours?|hrs?|h|days?|d|weeks?|w"

    static func unitMs(_ u: String) -> Double {
        let l = u.lowercased()
        if l.range(of: "^(seconds?|secs?|s)$", options: .regularExpression) != nil { return 1000 }
        if l.range(of: "^(minutes?|mins?|m)$", options: .regularExpression) != nil { return 60000 }
        if l.range(of: "^(hours?|hrs?|h)$", options: .regularExpression) != nil { return 3_600_000 }
        if l.range(of: "^(days?|d)$", options: .regularExpression) != nil { return 86_400_000 }
        if l.range(of: "^(weeks?|w)$", options: .regularExpression) != nil { return 604_800_000 }
        return 0
    }

    // The next wall-clock occurrence of h:m — today if still ahead, else tomorrow.
    static func nextClockTime(h: Int, m: Int, now: Double) -> Double? {
        guard h <= 23, m <= 59 else { return nil }
        let cal = Calendar.current
        let base = Date(timeIntervalSince1970: now / 1000)
        guard let at = cal.date(bySettingHour: h, minute: m, second: 0, of: base) else { return nil }
        var t = at.timeIntervalSince1970 * 1000
        if t <= now { t += 86_400_000 }
        return t
    }

    // "YYYY-MM-DD" or "YYYY-MM-DD HH:MM" (T or space), local time; bare dates
    // default to 09:00. Out-of-range parts are REJECTED, never rolled over
    // (2026-06-31 must not become July 1) — verified by round-tripping the
    // components, the same rigor as the web's Date checks.
    static func parseAbsolute(_ str: String) -> Double? {
        guard let m = firstMatch(#"^([0-9]{4})-([0-9]{2})-([0-9]{2})(?:[ T]([0-9]{1,2}):([0-9]{2}))?$"#, in: str),
              let y = Int(m[1]), let mo = Int(m[2]), let d = Int(m[3]) else { return nil }
        let h = m[4].isEmpty ? 9 : (Int(m[4]) ?? -1)
        let min = m[5].isEmpty ? 0 : (Int(m[5]) ?? -1)
        // y >= 100: JS's new Date(y,…) maps 0–99 to 1900+y and then fails its
        // round-trip check — a sub-100 year is a typo to reject, not 26 AD.
        guard y >= 100, (1...12).contains(mo), (1...31).contains(d),
              (0...23).contains(h), (0...59).contains(min) else { return nil }
        var comps = DateComponents()
        comps.year = y; comps.month = mo; comps.day = d; comps.hour = h; comps.minute = min
        let cal = Calendar.current
        guard let dt = cal.date(from: comps) else { return nil }
        let back = cal.dateComponents([.year, .month, .day], from: dt)
        guard back.year == y, back.month == mo, back.day == d else { return nil }
        return dt.timeIntervalSince1970 * 1000
    }

    public static func parse(_ raw: String, now: Double = Date().timeIntervalSince1970 * 1000) -> Parsed? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        // Slack phrasing is "/remind me …" — drop a leading standalone "me"
        // (whole word: "meeting" keeps its me-).
        s = s.replacingOccurrences(of: #"^me\b\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        // Explicit "<text> | <absolute>" form.
        if let bar = s.firstIndex(of: "|") {
            let text = String(s[..<bar]).trimmingCharacters(in: .whitespacesAndNewlines)
            let when = parseAbsolute(String(s[s.index(after: bar)...]).trimmingCharacters(in: .whitespacesAndNewlines))
            guard !text.isEmpty, let when else { return nil }
            return Parsed(text: text, when: when)
        }

        // The "when" can lead ("in 10s to do X") or trail ("do X in 10s").
        var when: Double?
        var rest: String?
        if let m = firstMatch("^in\\s+([0-9]+)\\s*(\(unitPattern))\\b\\s*(.*)$", in: s), let n = Double(m[1]) {
            let ms = unitMs(m[2])
            guard ms > 0 else { return nil }
            when = now + n * ms
            rest = m[3]
        } else if let m = firstMatch("^(.*?)\\s+in\\s+([0-9]+)\\s*(\(unitPattern))\\s*$", in: s), let n = Double(m[2]) {
            let ms = unitMs(m[3])
            guard ms > 0 else { return nil }
            when = now + n * ms
            rest = m[1]
        } else if let m = firstMatch(#"^at\s+([0-9]{1,2}):([0-9]{2})\b\s*(.*)$"#, in: s),
                  let h = Int(m[1]), let min = Int(m[2]) {
            when = nextClockTime(h: h, m: min, now: now)
            rest = m[3]
        } else if let m = firstMatch(#"^(.*?)\s+at\s+([0-9]{1,2}):([0-9]{2})\s*$"#, in: s),
                  let h = Int(m[2]), let min = Int(m[3]) {
            when = nextClockTime(h: h, m: min, now: now)
            rest = m[1]
        }

        // isFinite: an absurd digit string overflows Double to +inf, which the
        // web ends up dropping in the fold (JSON null) — natively we reject it
        // here so the composer asks for a real time instead of no-opping.
        guard let when, when.isFinite, var text = rest else { return nil }
        text = text.replacingOccurrences(of: #"^to\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : Parsed(text: text, when: when)
    }

    // Case-insensitive regex helper: group strings by index ("" for no-match groups).
    private static func firstMatch(_ pattern: String, in s: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (0..<m.numberOfRanges).map { i in
            let r = m.range(at: i)
            return r.location == NSNotFound ? "" : ns.substring(with: r)
        }
    }
}
