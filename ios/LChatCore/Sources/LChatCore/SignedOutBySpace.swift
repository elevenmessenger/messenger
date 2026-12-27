import SwiftUI

// 🤖 Told that a space has signed them out, and what to do about it: in a chat
// in place of the message box, and on the iPhone above the space's chats too
// (mockup 15). Everything already on the device stays readable.
//
// Said only when it's sure, on both counts:
//
//   - the space itself refused this device's token (SpaceKeys.isRefused). A
//     lost connection, a sleeping space, an error or the hosting edge's own 403
//     never count.
//   - their saved list was read after that and has no way back in. One that
//     works is taken instead, and one that couldn't be checked may yet be.
//
// So nobody is told while they're signed out of Eleven or their list is locked,
// as it can't be read. Remembered for this run only: a new one asks again.
@MainActor
public final class SignedOutBySpace: ObservableObject {
    public static let shared = SignedOutBySpace()
    /// Tokens. A space joined again has a new one, and isn't in here.
    @Published private(set) var tokens: Set<String> = []

    public func contains(_ inst: SavedInstance?) -> Bool { inst.map { tokens.contains($0.deviceToken) } ?? false }

    /// The list has just been read, and its keys to these spaces tried.
    func read(_ servers: [HomeVault.Server], for instances: [SavedInstance]) {
        let out = instances.filter { SpaceKeys.hasNoWayBack($0, in: servers) }.map(\.deviceToken)
        if !tokens.isSuperset(of: out) { tokens.formUnion(out) }
    }
}

extension SpaceKeys {
    /// The space refused this device, and refused the list's copy or there isn't one.
    static func hasNoWayBack(_ ours: SavedInstance, in servers: [HomeVault.Server]) -> Bool {
        guard isRefused(ours.deviceToken) else { return false }
        guard let c = servers.first(where: { $0.url == ours.origin })?.credentials,
              !c.userPriv.isEmpty, !c.token.isEmpty else { return true }
        return isRefused(c.token)
    }
}

/// The line itself. Whoever shows it gives it a background.
public struct SignedOutLine: View {
    public static let text = "This space has signed you out. To come back, ask one of its admins for a new invite."
    public init() {}

    public var body: some View {
        Text(Self.text)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .accessibilityIdentifier("signed-out-by-space")
    }
}
