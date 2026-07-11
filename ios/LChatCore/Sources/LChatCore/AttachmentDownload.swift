import Foundation
import UniformTypeIdentifiers

// 🤖 Preparing a received attachment to hand to the OS (Quick Look, the Files
// app, the share sheet). The blob's original name + MIME ride INSIDE the
// encrypted payload — never server metadata — so a safe on-disk filename is
// derived here from what the sender supplied. Native-only: the web leans on the
// browser's `<a download>` for the name and extension, so there's no JS mirror
// to keep in lockstep with (unlike AttachmentFormat's helpers).
public enum AttachmentDownload {
    /// A safe local filename for saving/previewing an attachment. Strips any
    /// directory path from the sender-controlled name, falls back to "file"
    /// when it's missing or empty, and appends an extension derived from the
    /// MIME type when the name carries none — so Quick Look and the share sheet
    /// can pick the right handler.
    public static func safeFilename(name: String?, mime: String?) -> String {
        // lastPathComponent drops separators (a name like "../../etc/passwd"
        // collapses to "passwd"); an all-dots/-slashes name yields "" and takes
        // the fallback.
        let raw = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var base = (raw as NSString).lastPathComponent
        if base.isEmpty || base == "." || base == ".." { base = "file" }
        // Keep the sender's extension when present; otherwise borrow one from
        // the MIME type so an extensionless upload still opens in the right app.
        let hasExt = !(base as NSString).pathExtension.isEmpty
        if !hasExt, let mime, !mime.isEmpty,
           let ext = UTType(mimeType: mime)?.preferredFilenameExtension {
            base += "." + ext
        }
        return base
    }
}
