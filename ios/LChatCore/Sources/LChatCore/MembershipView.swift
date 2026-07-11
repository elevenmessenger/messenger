import SwiftUI

// 🤖 The member's paid-access surface — the native twin of showMembership in
// web/static/shell.js. It lists the access levels a member can subscribe to,
// shows their current subscription and its exact state, and lets them change,
// cancel, or fix payment. Shared by iOS and Mac so the two can't drift.
//
// Design stance (matches the web): calm and never a dark pattern. The signature
// is the DATED PROMISE — every ending/lapsing state names the exact day access
// runs to ("Your access ends on 5 February 2026"), and cancelling is framed as
// "you keep it until then," not "you lose it now." State is carried by an icon
// AND words, never colour alone. One accent (the brand tint) marks the single
// loud action per card; everything else is quiet.
//
// Checkout and the billing portal are hosted by Stripe: those actions return a
// URL we open in the browser. Payment completes there; the entitlement (and the
// level key) arrive back via the webhook, so the member pulls to refresh — or
// reopens this sheet — to see the change.
public struct MembershipView: View {
    @ObservedObject var store: ThreadStore
    @Environment(\.openURL) private var openURL

    private enum Phase {
        case loading
        case loaded([TierRow])
    }
    @State private var phase: Phase = .loading
    @State private var working: String?          // tier id mid-action (disables buttons)
    @State private var status: String?           // inline status line (never a toast)
    @State private var cancelTarget: TierRow?    // drives the dated cancel confirmation
    @State private var changeFrom: TierRow?      // drives the change-level sheet

    public init(store: ThreadStore) { self.store = store }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                switch phase {
                case .loading:
                    HStack { Spacer(); ProgressView(); Spacer() }.padding(.top, 40)
                case .loaded(let tiers):
                    content(tiers)
                }
            }
            .padding()
            .frame(maxWidth: 560, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Membership")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { await load() }
        .refreshable { await load() }
        .confirmationDialog(cancelPrompt, isPresented: cancelPresented, titleVisibility: .visible) {
            if let t = cancelTarget {
                Button("Cancel subscription", role: .destructive) { cancel(t) }
            }
            Button("Keep it", role: .cancel) {}
        }
        .sheet(item: $changeFrom) { from in
            ChangeLevelSheet(from: from, others: sellable(currentTiers).filter { $0.id != from.id }) { to in
                changeFrom = nil
                change(from: from, to: to)
            }
        }
    }

    // MARK: Content

    @ViewBuilder private func content(_ tiers: [TierRow]) -> some View {
        let sellableTiers = sellable(tiers)
        let subscribed = tiers.filter(\.subscribed)
        let canSubscribe = sellableTiers.filter { !$0.subscribed }

        if let status {
            Text(status)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.updatesFrequently)
        }

        if sellableTiers.isEmpty && subscribed.isEmpty {
            Text("This space doesn't offer paid access levels.")
                .foregroundStyle(.secondary)
                .padding(.top, 24)
        } else {
            Text("Subscriptions are handled securely by Stripe. You can change or cancel anytime.")
                .font(.footnote)
                .foregroundStyle(.secondary)

            // Your subscription(s) — current state, dated.
            ForEach(subscribed) { planCard($0, isCurrent: true, others: sellableTiers) }

            // Levels available to subscribe to (not already subscribed).
            if !canSubscribe.isEmpty {
                if !subscribed.isEmpty {
                    Text("Other access levels")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                        .padding(.top, 4)
                }
                ForEach(canSubscribe) { planCard($0, isCurrent: false, others: sellableTiers) }
            }
        }
    }

    // A single access level as a card: name + price, a dated state line for a
    // current subscription, and the right actions for that state.
    @ViewBuilder private func planCard(_ t: TierRow, isCurrent: Bool, others: [TierRow]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if isCurrent {
                Text("Your plan")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .textCase(.uppercase)
                    .accessibilityHidden(true)
            }
            HStack(alignment: .firstTextBaseline) {
                Text(t.name ?? "Access level")
                    .font(.headline)
                Spacer(minLength: 8)
                if let price = t.priceText {
                    (Text(price).font(.headline)
                        + Text(" / \(t.pricePer)").font(.subheadline).foregroundColor(.secondary))
                }
            }
            if isCurrent { stateLine(t) }
            actions(t, others: others)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.secondaryBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isCurrent ? Color.accentColor.opacity(0.35) : Color.clear, lineWidth: 1)
        )
    }

    // The dated status sentence — icon (shape) AND words, never colour alone.
    @ViewBuilder private func stateLine(_ t: TierRow) -> some View {
        let status = t.status ?? ""
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            switch status {
            case "active":
                Image(systemName: "checkmark.seal.fill").foregroundStyle(.secondary)
                Text(t.paid_until != nil ? "Renews on \(dateStr(t.paid_until))" : "Active")
            case "past_due":
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("Payment didn't go through — access ends \(dateStr(t.grace_deadline)) unless it's fixed.")
            default: // canceled / ending
                Image(systemName: "calendar").foregroundStyle(.secondary)
                Text("Your access ends on \(dateStr(t.grace_deadline ?? t.paid_until)).")
            }
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }

    // The action buttons appropriate to a level's state. Exactly one loud
    // (accent) action per card; the rest are quiet.
    @ViewBuilder private func actions(_ t: TierRow, others: [TierRow]) -> some View {
        let busy = working != nil
        let status = t.status ?? ""
        HStack(spacing: 10) {
            if !t.subscribed {
                loud("Subscribe", busy: busy) { act(t.id) { await store.subscribeTier(t.id) } }
            } else if status == "active" {
                if others.contains(where: { $0.id != t.id }) {
                    quiet("Change level", busy: busy) { changeFrom = t }
                }
                quiet("Cancel", busy: busy) { cancelTarget = t }
                quiet("Manage billing", busy: busy) { act(t.id) { await store.tierPortal(t.id) } }
            } else if status == "past_due" {
                loud("Update payment", busy: busy) { act(t.id) { await store.tierPortal(t.id) } }
                quiet("Manage billing", busy: busy) { act(t.id) { await store.tierPortal(t.id) } }
            } else { // ending — offer to resume (un-cancels the same sub, no new charge)
                loud("Resume", busy: busy) { act(t.id) { await store.resumeTier(t.id) } }
                quiet("Manage billing", busy: busy) { act(t.id) { await store.tierPortal(t.id) } }
            }
            Spacer(minLength: 0)
            if working == t.id { ProgressView().controlSize(.small) }
        }
        .padding(.top, 2)
    }

    private func loud(_ label: String, busy: Bool, _ tap: @escaping () -> Void) -> some View {
        Button(label, action: tap)
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .disabled(busy)
    }

    private func quiet(_ label: String, busy: Bool, _ tap: @escaping () -> Void) -> some View {
        Button(label, action: tap)
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .disabled(busy)
    }

    // MARK: State + actions

    private var currentTiers: [TierRow] {
        if case .loaded(let t) = phase { return t }
        return []
    }

    private func sellable(_ tiers: [TierRow]) -> [TierRow] { tiers.filter(\.sellable) }

    private var cancelPresented: Binding<Bool> {
        Binding(get: { cancelTarget != nil }, set: { if !$0 { cancelTarget = nil } })
    }

    // Dated promise, not a threat: name the exact day access continues to.
    private var cancelPrompt: String {
        guard let t = cancelTarget else { return "Cancel your subscription?" }
        let until = dateStr(t.paid_until)
        let name = t.name ?? "this level"
        return until.isEmpty
            ? "Cancel your \(name) subscription?"
            : "You'll keep \(name) until \(until). Cancel your subscription?"
    }

    private func load() async {
        let tiers = await store.membershipTiers()
        phase = .loaded(tiers)
    }

    // Run a billing action, following a hosted URL when one comes back.
    private func act(_ id: String, _ fn: @escaping () async -> LChatAPI.BillingResult) {
        working = id
        status = nil
        Task {
            let result = await fn()
            working = nil
            switch result {
            case .url(let u):
                openURL(u)
                status = "Continue in your browser, then pull to refresh here."
            case .ok:
                status = "Done."
                await load()
            case .failed:
                status = "Something went wrong — try again."
            }
        }
    }

    private func cancel(_ t: TierRow) {
        working = t.id
        status = "Cancelling…"
        Task {
            let result = await store.cancelTierSub(t.id)
            working = nil
            if case .ok = result {
                status = "Cancelled — you keep access until it ends."
                await load()
            } else {
                status = "Couldn't cancel — try again."
            }
        }
    }

    private func change(from: TierRow, to: TierRow) {
        working = from.id
        status = "Switching…"
        Task {
            let result = await store.changeTier(from: from.id, to: to.id)
            working = nil
            if case .ok = result {
                status = "Switched."
                await load()
            } else {
                status = "Couldn't switch — try again."
            }
        }
    }

    private func dateStr(_ unix: Int64?) -> String {
        guard let u = unix, u > 0 else { return "" }
        return Date(timeIntervalSince1970: Double(u))
            .formatted(.dateTime.day().month(.wide).year())
    }
}

// Change to another sellable level — a small picker sheet. Switching adjusts the
// next bill for the difference (Stripe prorates); confirmed on the parent.
private struct ChangeLevelSheet: View {
    let from: TierRow
    let others: [TierRow]
    let onPick: (TierRow) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirming: TierRow?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(others, id: \.id) { t in
                        Button { confirming = t } label: {
                            HStack {
                                Text(t.name ?? "Access level").foregroundStyle(.primary)
                                Spacer()
                                if let price = t.priceText {
                                    Text("\(price) / \(t.pricePer)").foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } footer: {
                    Text("You're on \(from.name ?? "this level"). Switching adjusts your next bill for the difference.")
                }
            }
            .navigationTitle("Change level")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .confirmationDialog(
                confirming.map { "Switch to \($0.name ?? "this level")\($0.priceText.map { " (\($0) / \(confirming!.pricePer))" } ?? "")?" } ?? "",
                isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                titleVisibility: .visible
            ) {
                if let t = confirming {
                    Button("Switch") { onPick(t) }
                }
                Button("Keep current", role: .cancel) {}
            }
        }
    }
}

// A cross-platform "grouped card" fill — the native equivalent of the web's
// .plan-card background, adapting to light/dark.
extension Color {
    static var secondaryBackground: Color {
        #if os(iOS)
        return Color(uiColor: .secondarySystemBackground)
        #else
        return Color(nsColor: .underPageBackgroundColor)
        #endif
    }
}
