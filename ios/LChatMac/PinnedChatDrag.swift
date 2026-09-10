import AppKit
import SwiftUI
import UniformTypeIdentifiers
import OSLog

private let pinnedChatType = UTType(exportedAs: "com.elevenmessenger.pinned-chat", conformingTo: .data)
private let pinDragLog = Logger(subsystem: "com.elevenmessenger.messenger", category: "PinnedChatDrag")
private struct PinnedChatDrag: Codable {
    let space: String
    let id: String
}

/// SwiftUI row drop regions can be shadowed by the keep-alive panes and the
/// window's attachment catcher. Register row geometry with that same catcher
/// instead, so only a visible, active pinned row can receive the drop.
struct PinnedChatDragModifier: ViewModifier {
    let id: String
    let space: String
    let enabled: Bool
    let move: (String, String, Bool) -> Void

    @ViewBuilder func body(content: Content) -> some View {
        if enabled {
            content
                .overlay { PinnedChatDropTarget(id: id, space: space, move: move) }
                .onDrag {
                    pinDragLog.debug("Drag started")
                    let data = (try? JSONEncoder().encode(PinnedChatDrag(space: space, id: id))) ?? Data()
                    let provider = NSItemProvider()
                    provider.registerDataRepresentation(forTypeIdentifier: pinnedChatType.identifier,
                                                        visibility: .all) { completion in
                        completion(data, nil)
                        return nil
                    }
                    return provider
                }
        } else {
            content
        }
    }
}

private struct PinnedChatDropTarget: NSViewRepresentable {
    let id: String
    let space: String
    let move: (String, String, Bool) -> Void

    func makeNSView(context: Context) -> PinnedChatTargetView {
        let view = PinnedChatTargetView()
        PinnedChatDropRouter.shared.targets.add(view)
        return view
    }

    func updateNSView(_ view: PinnedChatTargetView, context: Context) {
        view.id = id
        view.space = space
        view.move = move
    }

    static func dismantleNSView(_ view: PinnedChatTargetView, coordinator: ()) {
        PinnedChatDropRouter.shared.targets.remove(view)
    }
}

private final class PinnedChatTargetView: NSView {
    var id = ""
    var space = ""
    var move: (String, String, Bool) -> Void = { _, _, _ in }
    var insertionAfter: Bool? { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let insertionAfter else { return }
        NSColor.controlAccentColor.setFill()
        NSRect(x: 0, y: insertionAfter ? bounds.maxY - 2 : 0,
               width: bounds.width, height: 2).fill()
    }
}

/// One window-level destination, with weak references to currently mounted
/// pinned rows. Leaving the section or cancelling never changes saved order.
final class PinnedChatDropRouter {
    static let shared = PinnedChatDropRouter()
    static let pasteboardType = NSPasteboard.PasteboardType(pinnedChatType.identifier)
    fileprivate let targets = NSHashTable<PinnedChatTargetView>.weakObjects()
    private weak var highlighted: PinnedChatTargetView?

    func accepts(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.availableType(from: [Self.pasteboardType]) != nil
    }

    func clear() {
        highlighted?.insertionAfter = nil
        highlighted = nil
    }

    private func destination(_ sender: NSDraggingInfo) -> (PinnedChatDrag, PinnedChatTargetView, Bool)? {
        guard let data = sender.draggingPasteboard.data(forType: Self.pasteboardType),
              let drag = try? JSONDecoder().decode(PinnedChatDrag.self, from: data) else { return nil }
        for view in targets.allObjects {
            guard view.window === sender.draggingDestinationWindow,
                  !view.isHiddenOrHasHiddenAncestor, view.space == drag.space, view.id != drag.id else { continue }
            let point = view.convert(sender.draggingLocation, from: nil)
            guard view.bounds.contains(point), view.visibleRect.contains(point) else { continue }
            return (drag, view, point.y > view.bounds.midY)
        }
        return nil
    }

    func update(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let (_, view, after) = destination(sender) else { clear(); return [] }
        if highlighted !== view {
            clear()
            highlighted = view
            pinDragLog.debug("Entered visible pinned row")
        }
        view.insertionAfter = after
        return .move
    }

    func perform(_ sender: NSDraggingInfo) -> Bool {
        defer { clear() }
        guard let (drag, view, after) = destination(sender) else { return false }
        pinDragLog.debug("Delivering pinned reorder")
        view.move(drag.id, view.id, after)
        return true
    }
}
