import Foundation
import UniformTypeIdentifiers

// Dragging a photo/video OUT of the feed onto the Finder/desktop. An
// NSItemProvider file representation rather than Transferable's
// FileRepresentation: the latter's drag promise is named after the TYPE
// (a file called "Data" lands on the desktop) — the provider's suggestedName
// carries the attachment's real filename per item. The load handler runs only
// when a drop actually lands: fetch + decrypt (usually a BlobDataCache hit),
// write to a temp file, hand it over. Writing plaintext here is the same
// deliberate-user-export as the Save flows.
public struct AttachmentDragItem {
    public let filename: String
    public let contentType: UTType
    public let fetch: @Sendable () async -> Data?

    public init(filename: String, mimeType: String?, isImage: Bool,
                fetch: @escaping @Sendable () async -> Data?) {
        self.filename = filename
        self.contentType = mimeType.flatMap { UTType(mimeType: $0) }
            ?? (isImage ? .jpeg : .mpeg4Movie)
        self.fetch = fetch
    }

    public func makeProvider() -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = filename
        let filename = filename
        let fetch = fetch
        provider.registerFileRepresentation(forTypeIdentifier: contentType.identifier,
                                            fileOptions: [], visibility: .all) { completion in
            Task {
                guard let data = await fetch() else {
                    completion(nil, false, CocoaError(.fileNoSuchFile))
                    return
                }
                do {
                    let dir = FileManager.default.temporaryDirectory
                        .appending(path: UUID().uuidString, directoryHint: .isDirectory)
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let url = dir.appending(path: filename)
                    try data.write(to: url)
                    completion(url, false, nil)
                } catch {
                    completion(nil, false, error)
                }
            }
            return nil
        }
        return provider
    }
}
