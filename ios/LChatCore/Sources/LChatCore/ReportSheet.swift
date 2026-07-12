import SwiftUI

// The report sheet (issue #578) — the native twin of the web's openReportSheet
// (shell.js): a required category, the quoted message when one is reported,
// optional words, sealed by THIS client to each admin's public key and posted
// as opaque blobs. The server keeps only queue metadata (who reported whom,
// where) — it cannot read a report, and the sheet says plainly that admins
// will. Shared by iOS and Mac; presented from a message's Report action (with
// the message as evidence) or a profile card's Report button (no evidence).
// The admin QUEUE stays web-only, like level management — this sheet only
// files.

/// The one reported message a report carries (web: content.evidence[0]) — a
/// client-side snapshot of what the reporter saw. Testimony, not proof;
/// admins read it and use their judgment.
public struct ReportEvidence: Sendable {
    public let sid: Int64
    public let uid: String
    public let name: String
    public let ts: Int64
    public let text: String
    public let attachments: [String]

    public init(sid: Int64, uid: String, name: String, ts: Int64,
                text: String, attachments: [String]) {
        self.sid = sid
        self.uid = uid
        self.name = name
        self.ts = ts
        self.text = text
        self.attachments = attachments
    }

    /// Snapshot a feed message — the exact fields the web sends (chat.js
    /// reportMessage → shell.js's evidence entry), attachment names only.
    public init(message m: ChatFeedModel.Message) {
        self.init(sid: m.id,
                  uid: m.raw.uid ?? "",
                  name: m.name,
                  ts: m.raw.ts ?? 0,
                  text: m.text,
                  attachments: m.attachments.map { $0.name ?? $0.type ?? "attachment" })
    }
}

public struct ReportSheet: View {
    @ObservedObject var store: ThreadStore
    let uid: String
    /// The thread the report is about ("" for a person report from a profile
    /// card — the web's exact split).
    let threadID: String
    /// The thread's client-side display name; rides INSIDE the sealed content
    /// so admins see where without the server learning names.
    let threadName: String
    let evidence: ReportEvidence?

    @Environment(\.dismiss) private var dismiss

    @State private var category: String? // "spam" | "harassment" | "other"
    @State private var note = ""
    @State private var alsoMute = false
    @State private var alsoBlock = false
    @State private var sending = false
    @State private var sent = false
    @State private var errorText: String?

    public init(store: ThreadStore, uid: String, threadID: String = "",
                threadName: String = "", evidence: ReportEvidence? = nil) {
        self.store = store
        self.uid = uid
        self.threadID = threadID
        self.threadName = threadName
        self.evidence = evidence
    }

    // The familiar triad, matching the web's radio chips.
    private static let categories: [(id: String, label: String)] = [
        ("spam", "Spam"), ("harassment", "Harassment"), ("other", "Something else"),
    ]

    private var who: String {
        let n = store.displayName(for: uid)
        return n.isEmpty ? "them" : n
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Report \(who)")
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            // Category — required before Send enables (the web's rule).
            HStack(spacing: 6) {
                ForEach(Self.categories, id: \.id) { cat in
                    categoryChip(cat.id, cat.label)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Reason")

            // The quoted evidence — shown so the reporter knows exactly what
            // travels (web's .report-quote).
            if let ev = evidence, !ev.text.isEmpty || !ev.attachments.isEmpty {
                (Text("\(who): ").bold()
                    + Text(ev.text.isEmpty ? ev.attachments.joined(separator: ", ") : ev.text))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(.quaternary)
                            .frame(width: 3)
                    }
            }

            TextEditor(text: $note)
                .font(.body)
                .frame(minHeight: 64, maxHeight: 96)
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(.quaternary, lineWidth: 1))
                .overlay(alignment: .topLeading) {
                    if note.isEmpty {
                        Text("Anything the admins should know (optional)")
                            .font(.body)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 14)
                            .allowsHitTesting(false)
                    }
                }
                .onChange(of: note) { _, v in
                    if v.count > 1000 { note = String(v.prefix(1000)) } // web's maxLength
                }
                .accessibilityLabel("Anything the admins should know (optional)")

            // Honest copy — testimony, not proof; admins see what you send.
            Text("Your report goes to this space's admins, including the message above and what you write. Reports can't be verified automatically — admins read them and use their judgment.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            // One tap to also stop seeing them (hidden once already muted).
            if !store.mutedPeople.contains(uid) {
                Toggle("Also mute \(who)", isOn: $alsoMute)
                    .toggleStyle(.switch)
            }

            // …or to also cut contact entirely (hidden once already blocked).
            // Checking it wins over Also-mute on send — block implies mute.
            if !store.blockedPeople.contains(uid) {
                Toggle("Also block \(who) (mutes, ends your DM, stops new contact)",
                       isOn: $alsoBlock)
                    .toggleStyle(.switch)
            }

            // Status + actions — all inline, never an alert or a toast.
            if sent {
                Text("Sent. The admins will take it from here.")
                    .font(.callout.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 2)
            } else {
                if let errorText {
                    Text(errorText)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button(sending ? "Sending…" : "Send report") { send() }
                        .buttonStyle(.borderedProminent)
                        .disabled(category == nil || sending)
                }
            }
        }
        .padding(24)
        .frame(minWidth: 320, idealWidth: 400, maxWidth: 440)
    }

    // One radio chip — capsule buttons like the web's .report-cat row, the
    // pick carried by tint AND the checkmark (state is never color alone).
    private func categoryChip(_ id: String, _ label: String) -> some View {
        let on = category == id
        return Button {
            category = id
        } label: {
            HStack(spacing: 4) {
                if on { Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)) }
                Text(label).font(.system(size: 13, weight: .medium))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7) // keeps the target ≥24pt tall
            .background(Capsule().fill(on ? AnyShapeStyle(.tint.opacity(0.18))
                                          : AnyShapeStyle(.primary.opacity(0.06))))
            .overlay(Capsule().strokeBorder(on ? AnyShapeStyle(.tint)
                                               : AnyShapeStyle(.quaternary), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? [.isSelected] : [])
    }

    private func send() {
        guard let category, !sending, !sent else { return }
        sending = true
        errorText = nil
        Task {
            // Seal to every admin (the server requires ≥1 blob and checks
            // each target's role). The reported name inside the content is
            // the PUBLISHED roster label, like the web — a report leaves this
            // device, so my private nickname for them must not.
            let admins = store.reportableAdmins
            let reportedLabel = store.roster.first { $0.user_id == uid }?.label ?? ""
            guard !admins.isEmpty,
                  let content = Self.contentData(
                      category: category,
                      text: note.trimmingCharacters(in: .whitespacesAndNewlines),
                      reportedUID: uid, reportedName: reportedLabel,
                      threadName: threadName, evidence: evidence)
            else {
                sending = false
                errorText = "Couldn't send — try again"
                return
            }
            var blobs: [[String: String]] = []
            for a in admins {
                guard let sealed = try? ECIES.seal(bytes: content,
                                                   recipientPubB64: a.public_key) else {
                    sending = false
                    errorText = "Couldn't send — try again"
                    return
                }
                blobs.append(["admin_id": a.user_id, "blob": sealed])
            }
            switch await store.fileReport(reportedID: uid, threadID: threadID, blobs: blobs) {
            case .ok:
                // Fire-and-forget like the web: the mute/block applies
                // locally as soon as it lands; block WINS over mute (it
                // already implies one), the web's exact else-if.
                if alsoBlock { Task { await store.setPersonBlocked(uid: uid, on: true) } }
                else if alsoMute { Task { await store.setPersonMuted(uid: uid, muted: true) } }
                sending = false
                sent = true
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                dismiss()
            case .tooMany:
                sending = false
                errorText = "Too many reports just now — try later"
            case .failed:
                sending = false
                errorText = "Couldn't send — try again"
            }
        }
    }

    // The sealed content — the cross-platform contract (shell.js
    // openReportSheet builds the identical shape): {v, category, text,
    // reported:{uid,name}, threadName, evidence?}. `evidence` is omitted
    // entirely for a person report, like the web's undefined key.
    static func contentData(category: String, text: String,
                            reportedUID: String, reportedName: String,
                            threadName: String, evidence: ReportEvidence?) -> Data? {
        struct Reported: Encodable { let uid: String; let name: String }
        struct Evidence: Encodable {
            let sid: Int64; let uid: String; let name: String
            let ts: Int64; let text: String; let attachments: [String]
        }
        struct Content: Encodable {
            let v: Int; let category: String; let text: String
            let reported: Reported; let threadName: String
            let evidence: [Evidence]?
        }
        let ev = evidence.map {
            [Evidence(sid: $0.sid, uid: $0.uid, name: $0.name,
                      ts: $0.ts, text: $0.text, attachments: $0.attachments)]
        }
        return try? JSONEncoder().encode(Content(
            v: 1, category: category, text: text,
            reported: Reported(uid: reportedUID, name: reportedName),
            threadName: threadName, evidence: ev))
    }
}
