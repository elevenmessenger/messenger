import SwiftUI

// 🤖 What signing out is about to cost when the saved list holds a different key
// to a space from one that's only on this device (SpaceKeys). The list keeps its
// own key, so no save will fix it, and "sign back in to get them back" isn't
// true of the chats that only this device's key opens. The person decides.
public struct KeysLost: Equatable {
    /// The spaces, as the app shows them, in its order. Never empty.
    public let names: [String]

    /// Nil when there's nothing to say.
    public init?(_ instances: [SavedInstance], keys: SpaceKeys = .load()) {
        names = keys.lost(instances).map(\.displayName)
        if names.isEmpty { return nil }
    }

    public func title(device: String) -> String {
        names.count == 1
            ? "This \(device)’s key to \(names[0]) isn’t saved"
            : "This \(device)’s keys to \(names.count.formatted()) spaces aren’t saved"
    }

    public func message(device: String) -> String {
        names.count == 1
            ? "Your account has a different key to \(names[0]). If you sign out, this \(device)’s key is removed, and chats that only it can open can’t be brought back."
            : "Your account has different keys to \(list). If you sign out, this \(device)’s keys are removed, and chats that only they can open can’t be brought back."
    }

    /// "Choir and Rowing", "Choir, Rowing and Book club". All of them, however
    /// many: these are the ones to go and look at first.
    var list: String { names.dropLast().joined(separator: ", ") + " and " + (names.last ?? "") }
}

extension SpaceKeys {
    /// The device's spaces that the list has another key to, while a key only
    /// this device holds would go when it signs out. A key made by joining here
    /// isn't one of them: the save before signing out takes it. Nor is a key no
    /// other has replaced since they started fresh: that save puts it back.
    func lost(_ instances: [SavedInstance]) -> [SavedInstance] {
        let only = unsaved(instances).filter {
            guard let space = spaces[$0.origin], let last = space.saved.last else { return false }
            return last != $0.userPub && space.joined != $0.userPub
        }
        return instances.filter { inst in only.contains { $0.origin == inst.origin } }
    }
}

public extension View {
    /// The question, on iPhone, iPad and the Mac. An alert, as the iPhone
    /// draws a confirmation dialog with no Cancel.
    func keysLostQuestion(_ lost: Binding<KeysLost?>, device: String, signOut: @escaping () -> Void) -> some View {
        alert(
            lost.wrappedValue?.title(device: device) ?? "",
            isPresented: Binding(get: { lost.wrappedValue != nil }, set: { if !$0 { lost.wrappedValue = nil } }),
            presenting: lost.wrappedValue
        ) { _ in
            Button(SignOutGuard.signOutAnyway, role: .destructive, action: signOut)
            Button("Cancel", role: .cancel) {}
        } message: { Text($0.message(device: device)) }
    }
}
