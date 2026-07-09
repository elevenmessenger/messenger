import SwiftUI

// 🤖 The native renderer for schema-described apps: assembles the schema's
// main list view (composer, summary, search, sections, rows with grace rings)
// and its detail ("show") view from stock SwiftUI components, styled to the
// platform's HIG idiom — inset-grouped lists, pull-down search, swipe and
// context-menu actions, ContentUnavailableView empty states on iOS; a hover
// pane on the Mac. One renderer for every schema — the app-specific part is
// ALL in the JSON (docs/app-schema.md).
//
// Destructive actions (role "destructive") always confirm first, via a
// confirmation dialog naming the item — whether triggered by swipe, context
// menu, a row button, or a detail-view button.
public struct SchemaAppView: View {
    @ObservedObject var store: SchemaAppStore
    @State private var input = ""
    @State private var query = ""
    @State private var collapsed: [String: Bool] = [:]
    @State private var detail: DetailTarget?
    @State private var sending = false
    @State private var pendingConfirm: PendingConfirm?
    #if os(macOS)
    @State private var hoveredRow: String?
    #endif

    private struct DetailTarget: Identifiable {
        let id: String
        let item: AppJSON
    }

    // A destructive action awaiting its confirm. `verb` is the action's own
    // label ("Remove", "Cancel reminder") so the dialog button says exactly
    // what will happen.
    struct PendingConfirm: Identifiable {
        let id = UUID()
        let verb: String
        let itemTitle: String
        let action: String
        let item: AppJSON
        let closesDetail: Bool
    }

    public init(store: SchemaAppStore) {
        self.store = store
    }

    private var view: AppJSON { store.schema["views"]["main"] }
    private var hasSearch: Bool { !view["search"].isNull }
    private var refreshSeconds: Double { max(SchemaEngine.num(view["refreshSeconds"]), 0) }

    public var body: some View {
        Group {
            if refreshSeconds > 0 {
                // A periodic timeline keeps relative labels ("in 2h") honest.
                TimelineView(.periodic(from: .now, by: refreshSeconds)) { context in
                    content(now: context.date.timeIntervalSince1970 * 1000)
                }
            } else {
                content(now: Date().timeIntervalSince1970 * 1000)
            }
        }
        .sheet(item: $detail) { target in
            SchemaDetailView(store: store, item: target.item)
        }
        .confirmationDialog(
            confirmTitle,
            isPresented: Binding(get: { pendingConfirm != nil },
                                 set: { if !$0 { pendingConfirm = nil } }),
            titleVisibility: .visible
        ) {
            if let pending = pendingConfirm {
                Button(pending.verb, role: .destructive) {
                    let item = pending.item
                    let action = pending.action
                    if pending.closesDetail { detail = nil }
                    pendingConfirm = nil
                    Task { await store.run(action, item: item) }
                }
                Button("Cancel", role: .cancel) { pendingConfirm = nil }
            }
        }
    }

    private var confirmTitle: String {
        guard let pending = pendingConfirm else { return "" }
        return pending.itemTitle.isEmpty
            ? "\(pending.verb)?"
            : "\(pending.verb) “\(pending.itemTitle)”?"
    }

    /// Every destructive trigger funnels through here; non-destructive actions
    /// run straight away.
    private func run(_ action: String, label: String, destructive: Bool,
                     item: AppJSON, now: Double, closesDetail: Bool = false) {
        guard destructive else {
            Task { await store.run(action, item: item) }
            return
        }
        pendingConfirm = PendingConfirm(
            verb: label.isEmpty ? "Remove" : label,
            itemTitle: SchemaEngine.rowModel(store.schema, item: item, now: now).title,
            action: action, item: item, closesDetail: closesDetail)
    }

    @ViewBuilder private func content(now: Double) -> some View {
        let model = SchemaEngine.listModel(store.schema, state: store.state, now: now,
                                           query: query, collapsed: collapsed)
        list(model: model, now: now)
            #if os(iOS)
            .listStyle(.insetGrouped)
            #else
            .listStyle(.inset)
            #endif
            .animation(.default, value: store.state)
            .modifier(SearchModifier(enabled: hasSearch, query: $query))
    }

    @ViewBuilder private func list(model: SchemaEngine.ListModel, now: Double) -> some View {
        List {
            composerSection(summary: model.summary)
            #if os(macOS)
            if hasSearch {
                searchField
                    .listRowSeparator(.hidden)
            }
            #endif
            ForEach(model.sections) { section in
                self.section(section, now: now)
            }
            if !model.empty.isEmpty {
                emptyState(model.empty)
            }
        }
    }

    // MARK: composer

    @ViewBuilder private func composerSection(summary: String) -> some View {
        if case .object = view["composer"] {
            Section {
                HStack(spacing: 10) {
                    TextField(view["composer"]["placeholder"].stringValue ?? "", text: $input)
                        .textFieldStyle(.plain)
                        .onSubmit(submit)
                        .onChange(of: input) { store.hintText = nil }
                    Button(action: submit) {
                        Image(systemName: "plus.circle.fill")
                            .font(.title2)
                            .symbolRenderingMode(.hierarchical)
                    }
                    .buttonStyle(.borderless)
                    .disabled(sending || input.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityLabel(view["composer"]["button"].stringValue ?? "Add")
                }
                .padding(.vertical, 2)
            } footer: {
                // The hint explains the grammar; a failed parse replaces it
                // with direction (inline, in layout — never a floating toast).
                if let problem = store.hintText {
                    Text(problem).foregroundStyle(.orange)
                } else {
                    composerFooter(summary: summary)
                }
            }
        } else if !summary.isEmpty {
            Section { EmptyView() } footer: { Text(summary) }
        }
    }

    @ViewBuilder private func composerFooter(summary: String) -> some View {
        let hint = view["composer"]["hint"].stringValue ?? ""
        if !hint.isEmpty && !summary.isEmpty {
            Text(hint + "\n" + summary)
        } else if !hint.isEmpty {
            Text(hint)
        } else if !summary.isEmpty {
            Text(summary)
        }
    }

    private func submit() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let action = view["composer"]["action"].stringValue else { return }
        if case .number(let maxLength) = view["composer"]["maxLength"], text.count > Int(maxLength) { return }
        sending = true
        Task {
            await store.run(action, input: text)
            // Keep unparseable text in place for correction; clear on success.
            if store.hintText == nil { input = "" }
            sending = false
        }
    }

    #if os(macOS)
    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)
            // No focus ring / white field-editor chrome — the capsule itself
            // is the affordance, and it must stay quiet when focused.
            TextField("Search", text: $query)
                .textFieldStyle(.plain)
                .focusEffectDisabled()
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5)))
    }
    #endif

    // MARK: empty state

    // A quiet inline line, exactly the web's .remind-empty register — never a
    // full-pane empty state: other sections (Previous reminders) may still
    // have content, and the pane shouldn't shout about an empty list.
    private func emptyState(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 16)
            .listRowSeparator(.hidden)
            #if os(iOS)
            .listRowBackground(Color.clear)
            #endif
    }

    // MARK: sections

    @ViewBuilder private func section(_ section: SchemaEngine.ListSection, now: Double) -> some View {
        if section.rows.isEmpty {
            EmptyView()
        } else if section.collapsible {
            Section {
                if !section.collapsed {
                    ForEach(section.rows) { row in
                        self.row(row, now: now)
                    }
                }
            } header: {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        collapsed[section.id] = !section.collapsed
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(section.title)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .rotationEffect(.degrees(section.collapsed ? 0 : 90))
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .textCase(nil)
                .accessibilityLabel("\(section.title), \(section.collapsed ? "collapsed" : "expanded")")
            }
        } else {
            Section {
                ForEach(section.rows) { row in
                    self.row(row, now: now)
                }
            } header: {
                if !section.title.isEmpty {
                    Text(section.title).textCase(nil)
                }
            }
        }
    }

    // MARK: rows

    @ViewBuilder private func row(_ listRow: SchemaEngine.ListRow, now: Double) -> some View {
        let item = listRow.item
        let model = SchemaEngine.rowModel(store.schema, item: item, now: now)
        let rowSpec = view["row"]
        let tapAction = rowSpec["tap"]["action"].stringValue
        let tapDetail = SchemaEngine.truthy(rowSpec["tap"]["detail"])
        let hasDetail = !store.schema["views"]["detail"].isNull

        HStack(alignment: .center, spacing: 12) {
            if case .object = rowSpec["leading"] {
                leading(rowSpec["leading"], item: item, grace: listRow.grace, now: now)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(model.title)
                    .strikethrough(model.strike)
                    .foregroundStyle(model.muted ? Color.secondary : Color.primary)
                if !model.subtitle.isEmpty {
                    Text(model.subtitle)
                        .font(.subheadline)
                        .foregroundStyle(model.accent ? Color.accentColor : Color.secondary)
                        .fontWeight(model.accent ? .medium : .regular)
                }
                if !model.note.isEmpty {
                    Text(model.note)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 0)
            if listRow.grace, SchemaEngine.truthy(rowSpec["graceRing"]), rowSpec["leading"].isNull {
                // Apps without a leading check show the standalone settling ring.
                GraceRing(item: item, schema: store.schema, now: now, size: 18)
            }
            #if os(macOS)
            // The Mac reveals row actions on hover (there's no swipe); iOS
            // rows stay clean — swipe and the context menu carry them.
            ForEach(Array(rowSpec["trailing"].arrayValue.enumerated()), id: \.offset) { _, button in
                trailingButton(button, item: item, now: now)
                    .opacity(hoveredRow == listRow.id ? 1 : 0)
            }
            #endif
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        #if os(macOS)
        .onHover { inside in
            hoveredRow = inside ? listRow.id : (hoveredRow == listRow.id ? nil : hoveredRow)
        }
        #endif
        .onTapGesture {
            if let tapAction {
                Task { await store.run(tapAction, item: item) }
            } else if tapDetail {
                detail = DetailTarget(id: listRow.id, item: item)
            }
        }
        .contextMenu {
            if hasDetail, !tapDetail {
                Button {
                    detail = DetailTarget(id: listRow.id, item: item)
                } label: {
                    Label("Details", systemImage: "info.circle")
                }
            }
            ForEach(Array(rowSpec["trailing"].arrayValue.enumerated()), id: \.offset) { _, button in
                if let action = button["action"].stringValue {
                    let destructive = button["role"].stringValue == "destructive"
                    Button(role: destructive ? .destructive : nil) {
                        run(action, label: button["label"].stringValue ?? "",
                            destructive: destructive, item: item, now: now)
                    } label: {
                        Label(button["label"].stringValue ?? "",
                              systemImage: destructive ? "trash" : "circle")
                    }
                }
            }
        }
        #if os(iOS)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            ForEach(Array(rowSpec["trailing"].arrayValue.enumerated()), id: \.offset) { _, button in
                if button["role"].stringValue == "destructive", let action = button["action"].stringValue {
                    // Swipe reveals the verb; the tap still confirms before
                    // anything is destroyed (allowsFullSwipe off for the same
                    // reason).
                    Button(role: .destructive) {
                        run(action, label: button["label"].stringValue ?? "",
                            destructive: true, item: item, now: now)
                    } label: {
                        Label(button["label"].stringValue ?? "Remove", systemImage: "trash")
                    }
                }
            }
        }
        #endif
    }

    @ViewBuilder private func leading(_ spec: AppJSON, item: AppJSON, grace: Bool, now: Double) -> some View {
        if spec["kind"].stringValue == "check" {
            let on = SchemaEngine.truthy(SchemaEngine.evalValue(spec["on"], .init(["item": item])))
            Button {
                if let action = spec["action"].stringValue {
                    Task { await store.run(action, item: item) }
                }
            } label: {
                if grace, SchemaEngine.truthy(view["row"]["graceRing"]) {
                    GraceRing(item: item, schema: store.schema, now: now, size: 22, showCheck: true)
                } else {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(on ? Color.accentColor : Color.secondary.opacity(0.6))
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .buttonStyle(.borderless)
            .frame(width: 24, height: 24)
            .accessibilityLabel(on ? "Reopen" : "Mark done")
        }
    }

    #if os(macOS)
    @ViewBuilder private func trailingButton(_ spec: AppJSON, item: AppJSON, now: Double) -> some View {
        if let action = spec["action"].stringValue {
            let destructive = spec["role"].stringValue == "destructive"
            Button {
                run(action, label: spec["label"].stringValue ?? "",
                    destructive: destructive, item: item, now: now)
            } label: {
                Image(systemName: destructive ? "xmark.circle.fill" : "circle")
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(spec["label"].stringValue ?? "")
        }
    }
    #endif
}

// Pull-down search on iOS (the platform idiom inside a navigation stack); the
// Mac pane draws its own compact field instead, so this is a no-op there.
private struct SearchModifier: ViewModifier {
    let enabled: Bool
    @Binding var query: String

    func body(content: Content) -> some View {
        #if os(iOS)
        if enabled {
            content.searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic))
        } else {
            content
        }
        #else
        content
        #endif
    }
}

// MARK: - the grace ring: a depleting countdown over the linger window

// The native form of the web's todo/remind SVG ring: drains linearly over the
// remaining grace window (animation picks up mid-countdown on repaint, like
// the web's negative animation-delay).
struct GraceRing: View {
    let item: AppJSON
    let schema: AppJSON
    let now: Double
    var size: CGFloat
    var showCheck = false
    @State private var progress: Double = 0 // 0 = full ring, 1 = drained

    var body: some View {
        let atField = schema["partition"]["at"].stringValue ?? ""
        let graceMs = max(SchemaEngine.num(schema["partition"]["graceMs"]), 1)
        let elapsed = max(0, now - SchemaEngine.num(item[atField]))
        let remaining = max(0, graceMs - elapsed)
        ZStack {
            Circle()
                .stroke(Color.secondary.opacity(0.3), lineWidth: 2)
            // Anchor the END at 12 o'clock and advance the start: the draining
            // edge sweeps CLOCKWISE, matching the web rings' negative
            // dashoffset (trimming the end instead retreats counterclockwise).
            Circle()
                .trim(from: progress, to: 1)
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
            if showCheck {
                Image(systemName: "checkmark")
                    .font(.system(size: size * 0.5, weight: .bold))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .frame(width: size, height: size)
        .onAppear {
            progress = elapsed / graceMs
            withAnimation(.linear(duration: remaining / 1000)) {
                progress = 1
            }
        }
    }
}

// MARK: - the detail ("show") view

struct SchemaDetailView: View {
    @ObservedObject var store: SchemaAppStore
    let item: AppJSON
    @Environment(\.dismiss) private var dismiss
    // The sheet owns its own confirm — a dialog on the presenting view can't
    // appear over a presented sheet.
    @State private var pending: SchemaAppView.PendingConfirm?

    var body: some View {
        let now = Date().timeIntervalSince1970 * 1000
        let model = SchemaEngine.detailModel(store.schema, item: item, now: now)
        NavigationStack {
            List {
                ForEach(model?.sections ?? []) { section in
                    switch section {
                    case .definitions(let rows):
                        Section {
                            ForEach(rows) { row in
                                LabeledContent(row.term, value: row.value)
                            }
                        }
                    case .text(let body):
                        Section {
                            Text(body)
                        }
                    case .buttons(let buttons):
                        Section {
                            ForEach(buttons) { button in
                                Button(button.label, role: button.destructive ? .destructive : nil) {
                                    if button.destructive {
                                        pending = .init(verb: button.label,
                                                        itemTitle: model?.title ?? "",
                                                        action: button.action, item: item,
                                                        closesDetail: button.dismiss)
                                    } else {
                                        Task {
                                            await store.run(button.action, item: item)
                                            if button.dismiss { dismiss() }
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .center)
                            }
                        }
                    }
                }
            }
            #if os(iOS)
            .listStyle(.insetGrouped)
            #endif
            .navigationTitle(model?.title ?? "")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            #if os(macOS)
            .frame(minWidth: 340, minHeight: 320)
            #endif
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #endif
        .confirmationDialog(
            pending.map { p in p.itemTitle.isEmpty ? "\(p.verb)?" : "\(p.verb) “\(p.itemTitle)”?" } ?? "",
            isPresented: Binding(get: { pending != nil },
                                 set: { if !$0 { pending = nil } }),
            titleVisibility: .visible
        ) {
            if let p = pending {
                Button(p.verb, role: .destructive) {
                    let action = p.action
                    let closes = p.closesDetail
                    pending = nil
                    Task {
                        await store.run(action, item: item)
                        if closes { dismiss() }
                    }
                }
                Button("Cancel", role: .cancel) { pending = nil }
            }
        }
    }
}
