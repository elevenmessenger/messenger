import SwiftUI

// 🤖 The sign-up step's screens, one copy for iOS and the Mac (WayIn decides
// when; each platform hosts them and supplies its own buttons). Two warnings
// and a tick stand between a person and skipping: with one device's key, a
// lost phone is a lost account. The words are LockoutCopy, the web's own.
public struct WayInView<Primary: ButtonStyle, Secondary: ButtonStyle>: View {
    @ObservedObject var model: WayIn
    let deviceNoun: String
    let doors: PhraseConfirmDoors
    let primaryStyle: Primary
    let secondaryStyle: Secondary
    @State private var understood = false
    @State private var making = false
    @AccessibilityFocusState private var titleFocused: Bool

    public init(model: WayIn, deviceNoun: String = HomeDeviceKey.deviceNoun, doors: PhraseConfirmDoors,
                primaryStyle: Primary, secondaryStyle: Secondary) {
        self.model = model
        self.deviceNoun = deviceNoun
        self.doors = doors
        self.primaryStyle = primaryStyle
        self.secondaryStyle = secondaryStyle
    }

    public var body: some View {
        VStack(spacing: 14) {
            Image(systemName: model.step == .ask ? "key.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 64, height: 64)
                .background(tint.opacity(0.14), in: Circle())
                .accessibilityHidden(true)
            switch model.step {
            case .none: EmptyView()
            case .ask: ask
            case .skip: skip
            case .sure: sure
            }
        }
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity)
        .onChange(of: model.step) { _, _ in
            understood = false
            titleFocused = true
        }
        .sheet(isPresented: $making) {
            PhraseMakeSheet(mode: .make, doors: doors) { saved in
                making = false
                if saved { model.finish() }
            }
        }
    }

    private var tint: Color { model.step == .ask ? .accentColor : .orange }

    @ViewBuilder private var ask: some View {
        title("way.title")
        line(model.manyDevices ? LockoutCopy.t("way.sub.devices")
             : LockoutCopy.t("way.sub.phraseOnly", ["device": deviceNoun]))
        VStack(spacing: 10) {
            Button(LockoutCopy.t("way.makePhrase")) { making = true }.buttonStyle(primaryStyle)
            Button(LockoutCopy.t("way.skip")) { model.skip() }.buttonStyle(secondaryStyle)
        }
        .padding(.top, 10)
    }

    @ViewBuilder private var skip: some View {
        title("skip.title")
        line(model.words("skip.warn", device: deviceNoun))
        line(LockoutCopy.t("skip.later"))
        VStack(spacing: 10) {
            Button(LockoutCopy.t("skip.add")) { model.back() }.buttonStyle(primaryStyle)
            Button(LockoutCopy.t("skip.anyway")) { model.skipAnyway() }.buttonStyle(secondaryStyle)
        }
        .padding(.top, 10)
    }

    @ViewBuilder private var sure: some View {
        title("sure.title")
        line(model.words("sure.warn", device: deviceNoun))
        Toggle(LockoutCopy.t("sure.tick"), isOn: $understood)
            #if os(macOS)
            .toggleStyle(.checkbox)
            #endif
            .padding(.vertical, 6)
        VStack(spacing: 10) {
            Button(LockoutCopy.t("skip.add")) { model.back() }.buttonStyle(primaryStyle)
            Button(LockoutCopy.t("sure.go"), role: .destructive) { model.finish() }
                .buttonStyle(secondaryStyle)
                .disabled(!understood)
                .opacity(understood ? 1 : 0.45)
        }
    }

    private func title(_ id: String) -> some View {
        Text(LockoutCopy.t(id))
            .font(.title2.weight(.semibold))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($titleFocused)
    }

    private func line(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// When a host should look: at launch, when a save owes the step, on each
/// return to the app, and when the session changes under it.
public struct WayInWatcher: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    let model: WayIn

    public init(model: WayIn) { self.model = model }

    public func body(content: Content) -> some View {
        content
            .task { await model.check() }
            .onReceive(NotificationCenter.default.publisher(for: WayIn.didChange)) { _ in Task { await model.check() } }
            .onReceive(NotificationCenter.default.publisher(for: HomeSessionStore.didChange)) { _ in model.sessionChanged() }
            .onChange(of: scenePhase) { _, phase in if phase == .active { Task { await model.check() } } }
    }
}
