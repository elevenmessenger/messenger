import SwiftUI

// 🤖 The native renderer for schema-described apps: assembles the schema's
// main list view (composer, summary, search, sections, rows with grace rings)
// and its detail ("show") view from stock SwiftUI components. One renderer for
// every schema — the app-specific part is ALL in the JSON (docs/app-schema.md).
// Shared by iOS and the Mac (LChatCore is platform-neutral; the few
// platform-specific affordances are #if'd).
public struct SchemaAppView: View {
    @ObservedObject var store: SchemaAppStore
    @State private var input = ""
    @State private var query = ""
    @State private var collapsed: [String: Bool] = [:]
    @State private var detail: DetailTarget?
    @State private var sending = false

    private struct DetailTarget: Identifiable {
        let id: String
        let item: AppJSON
    }

    public init(store: SchemaAppStore) {
        self.store = store
    }

    private var view: AppJSON { store.schema["views"]["main"] }
    private var hasSearch: Bool { !view["search"].isNull }
    private var refreshSeconds: Double { max(SchemaEngine.num(view["refreshSeconds"]), 0) }

    public var body: some View {
        // A periodic timeline keeps relative labels ("in 2h") and grace rings
        // honest; schemas without live labels redraw only on state changes.
        Group {
            if refreshSeconds > 0 {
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
    }

    @ViewBuilder private func content(now: Double) -> some View {
        let model = SchemaEngine.listModel(store.schema, state: store.state, now: now,
                                           query: query, collapsed: collapsed)
        VStack(spacing: 0) {
            header(model: model)
            List {
                ForEach(model.sections) { section in
                    self.section(section, now: now)
                }
                if !model.empty.isEmpty {
                    Text(model.empty)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 12)
                        .listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
        }
    }

    // MARK: composer + summary + search

    @ViewBuilder private func header(model: SchemaEngine.ListModel) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if case .object = view["composer"] {
                composer
            }
            if let hint = store.hintText {
                // Inline feedback, occupying layout space — never a floating toast.
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if !model.summary.isEmpty {
                Text(model.summary)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            if hasSearch {
                searchField
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                TextField(view["composer"]["placeholder"].stringValue ?? "", text: $input)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(submit)
                    .onChange(of: input) { store.hintText = nil }
                Button(view["composer"]["button"].stringValue ?? "Add", action: submit)
                    .buttonStyle(.borderedProminent)
                    .disabled(sending || input.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if let hint = view["composer"]["hint"].stringValue {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func submit() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let action = view["composer"]["action"].stringValue else { return }
        if let maxLength = view["composer"]["maxLength"].stringValue.flatMap(Int.init) ?? intOrNil(view["composer"]["maxLength"]),
           text.count > maxLength { return }
        sending = true
        Task {
            await store.run(action, input: text)
            // Keep unparseable text in place for correction (the hint explains);
            // clear on success.
            if store.hintText == nil { input = "" }
            sending = false
        }
    }

    private func intOrNil(_ v: AppJSON) -> Int? {
        if case .number(let n) = v { return Int(n) }
        return nil
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Search", text: $query)
                .textFieldStyle(.plain)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5)))
    }

    // MARK: sections

    @ViewBuilder private func section(_ section: SchemaEngine.ListSection, now: Double) -> some View {
        if section.collapsible {
            if !section.rows.isEmpty {
                Section {
                    if !section.collapsed {
                        ForEach(section.rows) { row in
                            self.row(row, now: now)
                        }
                    }
                } header: {
                    Button {
                        collapsed[section.id] = !section.collapsed
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: section.collapsed ? "chevron.right" : "chevron.down")
                                .font(.caption2.weight(.semibold))
                            Text(section.title)
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
        } else {
            ForEach(section.rows) { row in
                self.row(row, now: now)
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

        HStack(alignment: .center, spacing: 10) {
            if case .object = rowSpec["leading"] {
                leading(rowSpec["leading"], item: item, grace: listRow.grace, now: now)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(model.title)
                    .strikethrough(model.strike)
                    .foregroundStyle(model.muted ? Color.secondary : Color.primary)
                if !model.subtitle.isEmpty {
                    Text(model.subtitle)
                        .font(.caption)
                        .foregroundStyle(model.accent ? Color.accentColor : Color.secondary)
                        .fontWeight(model.accent ? .semibold : .regular)
                }
                if !model.note.isEmpty {
                    Text(model.note)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if listRow.grace, SchemaEngine.truthy(rowSpec["graceRing"]), rowSpec["leading"].isNull {
                // Apps without a leading check show the standalone settling ring.
                GraceRing(item: item, schema: store.schema, now: now, size: 18)
            }
            ForEach(Array(rowSpec["trailing"].arrayValue.enumerated()), id: \.offset) { _, button in
                trailingButton(button, item: item)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if let tapAction {
                Task { await store.run(tapAction, item: item) }
            } else if tapDetail {
                detail = DetailTarget(id: listRow.id, item: item)
            }
        }
        .contextMenu {
            if hasDetail, !tapDetail {
                Button("Details") { detail = DetailTarget(id: listRow.id, item: item) }
            }
            ForEach(Array(rowSpec["trailing"].arrayValue.enumerated()), id: \.offset) { _, button in
                if let action = button["action"].stringValue {
                    Button(button["label"].stringValue ?? "", role: button["role"].stringValue == "destructive" ? .destructive : nil) {
                        Task { await store.run(action, item: item) }
                    }
                }
            }
        }
        #if os(iOS)
        .swipeActions(edge: .trailing) {
            ForEach(Array(rowSpec["trailing"].arrayValue.enumerated()), id: \.offset) { _, button in
                if button["role"].stringValue == "destructive", let action = button["action"].stringValue {
                    Button(role: .destructive) {
                        Task { await store.run(action, item: item) }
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
                    GraceRing(item: item, schema: store.schema, now: now, size: 20, showCheck: true)
                } else {
                    ZStack {
                        Circle()
                            .strokeBorder(on ? Color.accentColor : Color.secondary.opacity(0.5), lineWidth: 1.5)
                            .background(Circle().fill(on ? Color.accentColor : Color.clear))
                        if on {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }
                    .frame(width: 20, height: 20)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(on ? "Reopen" : "Mark done")
        }
    }

    @ViewBuilder private func trailingButton(_ spec: AppJSON, item: AppJSON) -> some View {
        if let action = spec["action"].stringValue {
            Button {
                Task { await store.run(action, item: item) }
            } label: {
                if let glyph = spec["glyph"].stringValue {
                    Text(glyph)
                        .font(.system(size: 17))
                        .foregroundStyle(.secondary)
                } else {
                    Text(spec["label"].stringValue ?? "")
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(spec["label"].stringValue ?? "")
        }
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
                                    Task {
                                        await store.run(button.action, item: item)
                                        if button.dismiss { dismiss() }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(model?.title ?? "")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            #else
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .frame(minWidth: 340, minHeight: 320)
            #endif
        }
    }
}
