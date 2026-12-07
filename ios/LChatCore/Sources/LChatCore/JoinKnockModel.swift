import Foundation

// 🤖 The open-join-link card's state, shared by the iOS and Mac sheets (each
// draws it its own way). One link's life: read the link, ask (or join), wait,
// and hand the finished SavedInstance back. A request this device already
// sent resumes its wait instead of asking again.
@MainActor
public final class JoinKnockModel: ObservableObject {
    public enum Phase: Equatable {
        case loading
        /// The link can't take a request (or this one ended): say why.
        case closed(String)
        case form
        case sending
        case waiting
        /// Approved: the space is being stood up on this device.
        case joining
    }

    @Published public private(set) var phase: Phase = .loading
    @Published public private(set) var mode: JoinKnockMode = .ask
    @Published public private(set) var error: String?
    /// The waiting card's live line ("Waiting for an admin…").
    @Published public private(set) var status = JoinKnockCopy.waitingStatus

    private let link: AskLink?
    private var info: JoinKnock.Info?
    private var poller: Task<Void, Never>?
    /// Called once with the finished space.
    public var onJoined: ((SavedInstance) -> Void)?

    /// nil makes an inert model, for a sheet showing some other kind of link.
    public init(link: AskLink?) {
        self.link = link
    }

    public func start() async {
        guard let link else { return }
        if let pending = JoinKnock.parked(for: link) {
            wait(on: pending)
            return
        }
        phase = .loading
        do {
            let i = try await JoinKnock.info(link)
            info = i
            mode = i.mode
            phase = .form
        } catch {
            phase = .closed((error as? LocalizedError)?.errorDescription ?? JoinKnockCopy.cantReach)
        }
    }

    public func send(name: String, note: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let link, let info, !name.isEmpty, phase == .form else { return }
        phase = .sending
        error = nil
        do {
            let (pending, approved) = try await JoinKnock.knock(
                link, info: info, name: name,
                note: note.trimmingCharacters(in: .whitespacesAndNewlines))
            if let uid = approved {
                await finish(pending, userId: uid)
            } else {
                wait(on: pending)
            }
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? JoinKnockCopy.didntGoThrough
            phase = (error as? JoinKnockError)?.message == JoinKnockCopy.closed(reason: "closed")
                ? .closed(JoinKnockCopy.closed(reason: "closed")) : .form
        }
    }

    /// The card went away: stop checking. The request stays parked, and the
    /// app's foreground check finishes it once approved.
    public func stop() {
        poller?.cancel()
        poller = nil
    }

    private func wait(on pending: PendingKnock) {
        phase = .waiting
        stop()
        let started = Date()
        poller = Task { [weak self] in
            while !Task.isCancelled {
                let result = await JoinKnock.status(pending)
                guard let self, !Task.isCancelled else { return }
                switch result {
                case .approved(let uid):
                    await self.finish(pending, userId: uid)
                    return
                case .declined:
                    JoinKnock.unpark(pending)
                    self.phase = .closed(JoinKnockCopy.declined)
                    return
                case .expired:
                    JoinKnock.unpark(pending)
                    self.phase = .closed(JoinKnockCopy.expired)
                    return
                case .pending:
                    self.status = JoinKnockCopy.waitingStatus
                case .unreachable:
                    self.status = JoinKnockCopy.waitingOffline
                }
                let delay = JoinKnock.pollDelay(elapsed: Date().timeIntervalSince(started))
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    private func finish(_ pending: PendingKnock, userId: String) async {
        phase = .joining
        if let inst = await JoinKnock.finish(pending, userId: userId) {
            onJoined?(inst)
        } else {
            // The foreground check got there first: the space is already in
            // the app's list, so there's nothing left for this card to do.
            phase = .closed("")
        }
    }
}
