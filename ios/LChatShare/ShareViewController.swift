import UIKit
import UniformTypeIdentifiers

// 🤖 The share-sheet receiver: images (and a video) shared from Photos or
// anywhere land in an app-group inbox; the main app notices on next
// activation and asks which chat to send them to. The extension itself never
// touches keys or the network — it only ferries bytes across the app-group
// boundary, so the E2E posture is unchanged (encryption happens in the app,
// exactly as if the image had been picked from the composer).
final class ShareViewController: UIViewController {
    static let appGroup = "group.com.elevenmessenger.messenger"

    private let label = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        label.text = "Saving…"
        label.font = .preferredFont(forTextStyle: .headline)
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 20),
        ])
        Task { await ingest() }
    }

    private func ingest() async {
        guard let inbox = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: Self.appGroup)?
            .appendingPathComponent("share-inbox", isDirectory: true) else {
            finish("Couldn't save — open Eleven and try attaching instead.")
            return
        }
        try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        var saved = 0
        for item in extensionContext?.inputItems.compactMap({ $0 as? NSExtensionItem }) ?? [] {
            for provider in item.attachments ?? [] {
                for type in [UTType.image, UTType.movie] where
                    provider.hasItemConformingToTypeIdentifier(type.identifier) {
                    if await save(provider, as: type, into: inbox) { saved += 1 }
                    break
                }
            }
        }
        finish(saved > 0 ? "Saved — open Eleven to choose a chat."
                         : "Nothing shareable found.")
    }

    private func save(_ provider: NSItemProvider, as type: UTType, into inbox: URL) async -> Bool {
        await withCheckedContinuation { cont in
            provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                guard let url else {
                    // Some sources hand data, not files (e.g. screenshots).
                    provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
                        guard let data else { return cont.resume(returning: false) }
                        let ext = type == .movie ? "mp4" : "jpg"
                        let dest = inbox.appendingPathComponent(UUID().uuidString + "." + ext)
                        cont.resume(returning: (try? data.write(to: dest)) != nil)
                    }
                    return
                }
                let dest = inbox.appendingPathComponent(
                    UUID().uuidString + "-" + url.lastPathComponent)
                cont.resume(returning: (try? FileManager.default.copyItem(at: url, to: dest)) != nil)
            }
        }
    }

    private func finish(_ message: String) {
        label.text = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil)
        }
    }
}
