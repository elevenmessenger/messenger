import LChatCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// 🤖 The share-sheet receiver, direct-send edition: shared images/videos get a
// native chat picker RIGHT IN the sheet — pick a chat and the files encrypt,
// upload and send from here (LChatCore: the same ThreadStore/ChatFeedModel the
// app uses; identities come from the shared keychain group, like the NSE's
// thread keys). Files are also parked in the app-group inbox first, so if the
// user cancels or a send fails, opening Eleven offers the picker as a fallback
// and nothing shared is ever lost.
final class ShareViewController: UIViewController {
    static let appGroup = "group.com.elevenmessenger.messenger"

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        Task { await start() }
    }

    private func start() async {
        let files = await ingest()
        let picker = SharePickerView(files: files) { [weak self] outcome in
            switch outcome {
            case .sent(let urls):
                ShareInboxLite.clear(urls)
                self?.extensionContext?.completeRequest(returningItems: nil)
            case .cancelled:
                // Keep the inbox copies — the app offers its picker next open.
                self?.extensionContext?.completeRequest(returningItems: nil)
            }
        }
        let host = UIHostingController(rootView: picker)
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }

    // Park every attachment in the app-group inbox (the no-data-loss floor).
    private func ingest() async -> [URL] {
        guard let inbox = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: Self.appGroup)?
            .appendingPathComponent("share-inbox", isDirectory: true) else { return [] }
        try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        var saved: [URL] = []
        for item in extensionContext?.inputItems.compactMap({ $0 as? NSExtensionItem }) ?? [] {
            for provider in item.attachments ?? [] {
                for type in [UTType.image, UTType.movie] where
                    provider.hasItemConformingToTypeIdentifier(type.identifier) {
                    if let url = await save(provider, as: type, into: inbox) { saved.append(url) }
                    break
                }
            }
        }
        return saved
    }

    private func save(_ provider: NSItemProvider, as type: UTType, into inbox: URL) async -> URL? {
        await withCheckedContinuation { cont in
            provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                if let url {
                    let dest = inbox.appendingPathComponent(
                        UUID().uuidString + "-" + url.lastPathComponent)
                    cont.resume(returning:
                        (try? FileManager.default.copyItem(at: url, to: dest)) != nil ? dest : nil)
                    return
                }
                provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
                    guard let data else { return cont.resume(returning: nil) }
                    let ext = type == .movie ? "mp4" : "jpg"
                    let dest = inbox.appendingPathComponent(UUID().uuidString + "." + ext)
                    cont.resume(returning: (try? data.write(to: dest)) != nil ? dest : nil)
                }
            }
        }
    }
}

// The extension's own copy of the inbox cleaner (the app has ShareInbox).
enum ShareInboxLite {
    static func clear(_ urls: [URL]) {
        for url in urls { try? FileManager.default.removeItem(at: url) }
    }
}

enum ShareOutcome {
    case sent([URL])
    case cancelled
}

struct SharePickerView: View {
    let files: [URL]
    let done: (ShareOutcome) -> Void

    struct Row: Identifiable {
        let instance: SavedInstance
        let thread: ChatThread
        let myUserId: String
        let serverLabel: String
        var id: String { instance.id + "|" + thread.id }
    }

    @State private var rows: [Row] = []
    @State private var loading = true
    @State private var sendingID: String?
    @State private var status: String?

    var body: some View {
        NavigationStack {
            Group {
                if loading {
                    ProgressView("Loading chats…")
                } else if rows.isEmpty {
                    Text(status ?? "No chats yet — open Eleven first.")
                        .foregroundStyle(.secondary)
                        .padding()
                } else {
                    List(rows) { row in
                        Button { send(row) } label: {
                            HStack(spacing: 10) {
                                ZStack {
                                    Circle().fill(.tint.opacity(0.15))
                                    Text(String(row.thread.title.prefix(1)).uppercased())
                                        .font(.system(size: 14, weight: .semibold))
                                }
                                .frame(width: 34, height: 34)
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(row.thread.title)
                                        .font(.body.weight(.medium)).lineLimit(1)
                                    Text(row.serverLabel)
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if sendingID == row.id { ProgressView() }
                            }
                            .contentShape(Rectangle())
                        }
                        .foregroundStyle(.primary)
                        .disabled(sendingID != nil)
                    }
                }
            }
            .navigationTitle(files.count == 1 ? "Send photo to…" : "Send \(files.count) items to…")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { done(.cancelled) }.disabled(sendingID != nil)
                }
            }
            .overlay(alignment: .bottom) {
                if let status, sendingID != nil {
                    Text(status).font(.footnote).foregroundStyle(.secondary).padding(8)
                }
            }
        }
        .task { await loadChats() }
    }

    @MainActor private func loadChats() async {
        for instance in InstancesStore.load() {
            let store = ThreadStore(instance: instance)
            await store.refresh()
            let label = instance.displayName
            rows += store.threads
                .filter { !$0.hidden && !$0.isApp }
                .map { Row(instance: instance, thread: $0,
                           myUserId: store.myUserId, serverLabel: label) }
        }
        loading = false
        if rows.isEmpty { status = "Couldn't load chats — open Eleven to send instead." }
    }

    @MainActor private func send(_ row: Row) {
        sendingID = row.id
        status = "Encrypting & uploading…"
        Task {
            let model = ChatFeedModel(instance: row.instance, thread: row.thread,
                                      myUserId: row.myUserId)
            var attachments: [Attachment] = []
            for url in files {
                guard let data = try? Data(contentsOf: url) else { continue }
                let ext = url.pathExtension.lowercased()
                let att: Attachment?
                if ["mp4", "mov", "m4v"].contains(ext) {
                    att = await model.uploadVideo(data, name: url.lastPathComponent,
                                                  mimeType: "video/mp4")
                } else {
                    att = await model.uploadImage(data, name: url.lastPathComponent)
                }
                if let att { attachments.append(att) }
            }
            guard !attachments.isEmpty,
                  await model.sendViaREST("", attachments: attachments) else {
                sendingID = nil
                status = "Couldn't send — open Eleven to try again."
                return
            }
            status = "Sent"
            done(.sent(files))
        }
    }
}
