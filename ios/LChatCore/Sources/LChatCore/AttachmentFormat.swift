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

/// ui.js fileAllowed: a non-image file may be attached only when its extension
/// is on the allowlist (the safety guard — executables/scripts have no entry).
public func fileAllowed(_ name: String?) -> Bool {
    fileIcons[fileExt(name)] != nil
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

/// "0:42" / "3:07" / "1:02:09" — chat.js formatDuration.
public func formatDuration(_ secs: Double) -> String {
    let t = max(0, Int(secs.rounded()))
    let h = t / 3600, m = (t % 3600) / 60, s = t % 60
    let mm = h > 0 ? String(format: "%02d", m) : String(m)
    let ss = String(format: "%02d", s)
    return h > 0 ? "\(h):\(mm):\(ss)" : "\(mm):\(ss)"
}
