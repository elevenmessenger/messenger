import Foundation

// 🤖 The Swift twin of web/static/apps/schema-engine.js: the interpreter for
// the declarative app schema (docs/app-schema.md) that renders To-do and
// Reminders (and any schema-described app) with native components. The two
// engines MUST behave identically — they are drift-gated by the shared event
// vectors (test/event-vectors/*) and by mirrored tests (SchemaEngineTests /
// test/schema-engine.test.mjs). Change semantics here and the JS twin changes
// in the same PR.
//
// Schemas are plain JSON, so the engine works over a dynamic JSON value type
// (AppJSON) rather than per-app Codable structs — one interpreter for every
// schema-described app, exactly like the JS side.

// MARK: - AppJSON: a dynamic JSON value

public indirect enum AppJSON: Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([AppJSON])
    case object([String: AppJSON])

    /// Build from a JSONSerialization value. NSNumber wraps both booleans and
    /// numbers — CFBoolean detection keeps `true` ≠ `1`, matching JS strict
    /// equality and the vectors' expected shapes.
    public init(any: Any?) {
        switch any {
        case nil, is NSNull:
            self = .null
        case let n as NSNumber:
            if CFGetTypeID(n as CFTypeRef) == CFBooleanGetTypeID() {
                self = .bool(n.boolValue)
            } else {
                self = .number(n.doubleValue)
            }
        case let s as String:
            self = .string(s)
        case let a as [Any]:
            self = .array(a.map { AppJSON(any: $0) })
        case let o as [String: Any]:
            self = .object(o.mapValues { AppJSON(any: $0) })
        default:
            self = .null
        }
    }

    public static func parse(_ data: Data) -> AppJSON? {
        guard let any = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        return AppJSON(any: any)
    }

    /// Back to a JSONSerialization tree (for encrypting outgoing events).
    public var anyValue: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .number(let n):
            // Emit whole numbers as integers so an emitted `{"when": 170…000}`
            // matches the web's JSON byte-for-byte (no trailing ".0").
            if n.isFinite, n == n.rounded(), abs(n) < 9e15 { return Int64(n) }
            return n
        case .string(let s): return s
        case .array(let a): return a.map(\.anyValue)
        case .object(let o): return o.mapValues(\.anyValue)
        }
    }

    public subscript(key: String) -> AppJSON {
        if case .object(let o) = self { return o[key] ?? .null }
        return .null
    }

    public var arrayValue: [AppJSON] {
        if case .array(let a) = self { return a }
        return []
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var objectValue: [String: AppJSON]? {
        if case .object(let o) = self { return o }
        return nil
    }

    public var isNull: Bool { self == .null }
}

// MARK: - the engine

public enum SchemaEngine {

    // MARK: scope + values

    /// The evaluation scope: named roots ("event", "item", "state", "now",
    /// "input", "newId", "sid", "parsed", "items", "buckets"), looked up by
    /// dotted path — the Swift form of the JS scope object.
    public struct Scope {
        public var roots: [String: AppJSON] = [:]
        public init(_ roots: [String: AppJSON] = [:]) { self.roots = roots }

        func lookup(_ path: String) -> AppJSON {
            var parts = path.split(separator: ".").map(String.init)
            guard !parts.isEmpty else { return .null }
            var cur = roots[parts.removeFirst()] ?? .null
            for p in parts { cur = cur[p] }
            return cur
        }
    }

    static func truthy(_ v: AppJSON) -> Bool {
        switch v {
        case .null: return false
        case .bool(let b): return b
        case .number(let n): return n != 0 && !n.isNaN
        case .string(let s): return !s.isEmpty
        case .array(let a): return !a.isEmpty
        case .object: return true
        }
    }

    static func num(_ v: AppJSON) -> Double {
        switch v {
        case .number(let n): return n
        case .bool(let b): return b ? 1 : 0
        case .string(let s): return Double(s) ?? 0
        default: return 0
        }
    }

    static func str(_ v: AppJSON) -> String {
        switch v {
        case .string(let s): return s
        case .number(let n):
            if n.isFinite, n == n.rounded(), abs(n) < 9e15 { return String(Int64(n)) }
            return String(n)
        case .bool(let b): return b ? "true" : "false"
        default: return ""
        }
    }

    /// A schema value: literals pass through, "$path" strings resolve against
    /// the scope ("$$x" escapes a literal dollar), and {"add"|"sub": [a,b]}
    /// are the only computed forms. Objects/arrays evaluate recursively.
    public static func evalValue(_ v: AppJSON, _ scope: Scope) -> AppJSON {
        switch v {
        case .string(let s):
            if s.hasPrefix("$$") { return .string(String(s.dropFirst())) }
            if s.hasPrefix("$") { return scope.lookup(String(s.dropFirst())) }
            return v
        case .array(let a):
            return .array(a.map { evalValue($0, scope) })
        case .object(let o):
            if let args = o["add"]?.arrayValue, o.count == 1, args.count == 2 {
                return .number(num(evalValue(args[0], scope)) + num(evalValue(args[1], scope)))
            }
            if let args = o["sub"]?.arrayValue, o.count == 1, args.count == 2 {
                return .number(num(evalValue(args[0], scope)) - num(evalValue(args[1], scope)))
            }
            return .object(o.mapValues { evalValue($0, scope) })
        default:
            return v
        }
    }

    // MARK: conditions

    public static func evalCond(_ c: AppJSON, _ scope: Scope) -> Bool {
        guard case .object(let o) = c else { return c.isNull } // absent condition = true
        if let v = o["truthy"] { return truthy(evalValue(v, scope)) }
        if let v = o["not"] { return !evalCond(v, scope) }
        if let v = o["all"] { return v.arrayValue.allSatisfy { evalCond($0, scope) } }
        if let v = o["any"] { return v.arrayValue.contains { evalCond($0, scope) } }
        if let v = o["eq"] { let a = v.arrayValue; return a.count == 2 && evalValue(a[0], scope) == evalValue(a[1], scope) }
        if let v = o["empty"] { return !truthy(evalValue(v, scope)) }
        if let v = o["gt"] { let a = v.arrayValue; return a.count == 2 && num(evalValue(a[0], scope)) > num(evalValue(a[1], scope)) }
        if let v = o["gte"] { let a = v.arrayValue; return a.count == 2 && num(evalValue(a[0], scope)) >= num(evalValue(a[1], scope)) }
        if let v = o["lt"] { let a = v.arrayValue; return a.count == 2 && num(evalValue(a[0], scope)) < num(evalValue(a[1], scope)) }
        if let v = o["lte"] { let a = v.arrayValue; return a.count == 2 && num(evalValue(a[0], scope)) <= num(evalValue(a[1], scope)) }
        return false
    }

    private static func condHolds(_ c: AppJSON, _ scope: Scope) -> Bool {
        c.isNull ? true : evalCond(c, scope)
    }

    // MARK: templates

    /// "in 2h" / "5m ago" / "now" — the exact strings remind.js relTime makes.
    public static func relTime(when: Double, now: Double) -> String {
        var diff = when - now
        let past = diff < 0
        diff = abs(diff)
        let mins = (diff / 60000).rounded()
        if mins < 1 { return "now" }
        let s: String
        if mins < 60 { s = String(Int(mins)) + "m" }
        else if mins < 1440 { s = String(Int((mins / 60).rounded())) + "h" }
        else { s = String(Int((mins / 1440).rounded())) + "d" }
        return past ? s + " ago" : "in " + s
    }

    /// The absolute form ("Sat 4 Jul at 23:16") — the same shape the native
    /// chat projection already uses (AppChatProjection.absTime). One shared
    /// formatter: allocation is the expensive part, and formatting through an
    /// existing DateFormatter is thread-safe on every OS we ship (folds run
    /// detached).
    private static let absTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEE d MMM 'at' HH:mm"
        return f
    }()

    public static func absTime(_ ms: Double) -> String {
        absTimeFormatter.string(from: Date(timeIntervalSince1970: ms / 1000))
    }

    static func applyFilter(_ v: AppJSON, _ filter: String, _ scope: Scope) -> String {
        switch filter {
        case "count": return String(v.arrayValue.count)
        case "reltime": return relTime(when: num(v), now: num(scope.roots["now"] ?? .null))
        case "abstime": return absTime(num(v))
        case "number": return str(.number(num(v)))
        default: return str(v)
        }
    }

    /// Interpolates "{path}" / "{path|filter}" against the scope; "{{" escapes.
    public static func template(_ tpl: String, _ scope: Scope) -> String {
        var out = ""
        let chars = Array(tpl)
        var i = 0
        while i < chars.count {
            if chars[i] == "{" {
                if i + 1 < chars.count, chars[i + 1] == "{" {
                    out.append("{")
                    i += 2
                    continue
                }
                guard let end = chars[i...].firstIndex(of: "}") else {
                    out.append(String(chars[i...]))
                    break
                }
                let expr = String(chars[(i + 1)..<end])
                let parts = expr.split(separator: "|", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                let v = scope.lookup(parts.first ?? "")
                out += parts.count > 1 ? applyFilter(v, parts[1], scope) : str(v)
                i = end + 1
            } else {
                out.append(chars[i])
                i += 1
            }
        }
        return out
    }

    // MARK: state & fold

    static func zero(for type: String?) -> AppJSON {
        switch type {
        case "string": return .string("")
        case "bool": return .bool(false)
        case "number", "time": return .number(0)
        default: return .null
        }
    }

    /// Coerce a folded value to its declared field type; missing/null becomes
    /// the zero value — the schema form of the reducers' `e.ts || 0`.
    static func coerce(_ v: AppJSON, to type: String?) -> AppJSON {
        if v.isNull { return zero(for: type) }
        switch type {
        case "string": return .string(str(v))
        case "bool": return .bool(truthy(v))
        case "number", "time": return .number(num(v))
        default: return v
        }
    }

    public static func initialState(_ schema: AppJSON) -> AppJSON {
        var out: [String: AppJSON] = [:]
        for key in (schema["state"].objectValue ?? [:]).keys {
            out[key] = .array([])
        }
        return .object(out)
    }

    static func collectionKey(_ schema: AppJSON, _ name: String) -> String {
        schema["state"][name]["key"].stringValue ?? "id"
    }

    static func fieldType(_ schema: AppJSON, _ collection: String, _ field: String) -> String? {
        schema["state"][collection]["fields"][field].stringValue
    }

    /// Fold one decrypted event into state via the schema's declarative ops.
    /// Unknown types and failed `require` guards return state unchanged; `add`
    /// dedupes by the collection key; `update`/`remove` on a missing id no-op.
    public static func fold(_ schema: AppJSON, state: AppJSON, event: AppJSON) -> AppJSON {
        guard let type = event["type"].stringValue else { return state }
        let spec = schema["events"][type]
        guard !spec.isNull else { return state }
        let scope = Scope(["event": event, "state": state])
        for r in spec["require"].arrayValue {
            if !truthy(evalValue(r, scope)) { return state }
        }
        var next = state
        for op in spec["fold"].arrayValue {
            next = applyFoldOp(schema, next, op, event: event)
        }
        return next
    }

    static func applyFoldOp(_ schema: AppJSON, _ state: AppJSON, _ op: AppJSON, event: AppJSON) -> AppJSON {
        let scope = Scope(["event": event, "state": state])
        var out = state.objectValue ?? [:]

        if case .object(let add) = op["add"] {
            guard let name = add["to"]?.stringValue else { return state }
            var list = state[name].arrayValue
            var item: [String: AppJSON] = [:]
            for (field, v) in add["item"]?.objectValue ?? [:] {
                item[field] = coerce(evalValue(v, scope), to: fieldType(schema, name, field))
            }
            let keyField = collectionKey(schema, name)
            let itemKey = item[keyField] ?? .null
            if !list.contains(where: { $0[keyField] == itemKey }) {
                list.append(.object(item))
            }
            out[name] = .array(list)
            return .object(out)
        }

        if case .object(let update) = op["update"] {
            guard let name = update["in"]?.stringValue else { return state }
            let keyField = collectionKey(schema, name)
            let id = evalValue(update["id"] ?? .null, scope)
            let list = state[name].arrayValue.map { item -> AppJSON in
                guard item[keyField] == id, var obj = item.objectValue else { return item }
                for (field, v) in update["set"]?.objectValue ?? [:] {
                    obj[field] = coerce(evalValue(v, scope), to: fieldType(schema, name, field))
                }
                return .object(obj)
            }
            out[name] = .array(list)
            return .object(out)
        }

        if case .object(let remove) = op["remove"] {
            guard let name = remove["from"]?.stringValue else { return state }
            let keyField = collectionKey(schema, name)
            let id = evalValue(remove["id"] ?? .null, scope)
            out[name] = .array(state[name].arrayValue.filter { $0[keyField] != id })
            return .object(out)
        }

        if case .object(let move) = op["move"] {
            guard let name = move["in"]?.stringValue else { return state }
            let keyField = collectionKey(schema, name)
            let id = evalValue(move["id"] ?? .null, scope)
            let list = state[name].arrayValue
            guard let from = list.firstIndex(where: { $0[keyField] == id }) else {
                out[name] = .array(list)
                return .object(out)
            }
            // `after` names the item this one now follows; ""/missing = the
            // list's start. An unknown `after` id (removed concurrently) is a
            // no-op — the rule is pinned in the JS twin; keep them identical.
            let after = str(evalValue(move["after"] ?? .null, scope))
            var next = list
            let moved = next.remove(at: from)
            var to = 0
            if !after.isEmpty {
                guard let anchor = next.firstIndex(where: { str($0[keyField]) == after }) else {
                    out[name] = .array(list)
                    return .object(out)
                }
                to = anchor + 1
            }
            next.insert(moved, at: to)
            out[name] = .array(next)
            return .object(out)
        }

        if case .object(let sort) = op["sort"] {
            guard let name = sort["in"]?.stringValue, let by = sort["by"]?.stringValue else { return state }
            let dir: Double = sort["dir"]?.stringValue == "desc" ? -1 : 1
            // Index tiebreak = stable on every runtime (Swift's sort isn't
            // guaranteed stable; the JS twin decorates identically).
            let decorated = state[name].arrayValue.enumerated().map { ($0.offset, $0.element) }
            let sorted = decorated.sorted { a, b in
                let av = num(a.1[by]), bv = num(b.1[by])
                if av != bv { return (av - bv) * dir < 0 }
                return a.0 < b.0
            }
            out[name] = .array(sorted.map(\.1))
            return .object(out)
        }

        return state
    }

    // MARK: partition (the grace-period buckets)

    public struct Buckets {
        public var active: [AppJSON] = []
        public var grace: [AppJSON] = []
        public var archived: [AppJSON] = []
    }

    /// Split the primary collection by completion timestamp — derived from the
    /// clock at render time, never by a timer mutating state. A flagged item
    /// with no timestamp (legacy data) reads as long-archived.
    public static func partition(_ schema: AppJSON, state: AppJSON, now: Double) -> Buckets {
        let items = state[schema["collection"].stringValue ?? "items"].arrayValue
        var b = Buckets()
        guard case .object = schema["partition"] else {
            b.active = items
            return b
        }
        let flag = schema["partition"]["flag"].stringValue ?? ""
        let atField = schema["partition"]["at"].stringValue ?? ""
        let graceMs = num(schema["partition"]["graceMs"])
        for item in items {
            let at = truthy(item[flag]) ? max(num(item[atField]), 1) : 0
            if at == 0 { b.active.append(item) }
            else if now - at < graceMs { b.grace.append(item) }
            else { b.archived.append(item) }
        }
        return b
    }

    // MARK: the list render model

    public struct ListRow: Identifiable {
        public let id: String       // the item's key value
        public let item: AppJSON
        public let grace: Bool
    }

    public struct ListSection: Identifiable {
        public let id: String
        public let title: String
        public let collapsible: Bool
        public let collapsed: Bool
        /// Manual reorder: the action a drag runs ("" = not reorderable, or
        /// suppressed while searching). `descending` tells the renderer how a
        /// visual drop maps to the array anchor.
        public let reorder: String
        public let descending: Bool
        public let rows: [ListRow]
    }

    public struct ListModel {
        public var summary = ""
        public var sections: [ListSection] = []
        public var empty = ""
    }

    /// Resolve the main view against state + the clock + transient UI state
    /// (search query, collapsed overrides) into a plain description the
    /// renderer draws directly — the Swift twin of listModel() in JS.
    public static func listModel(_ schema: AppJSON, state: AppJSON, now: Double,
                                 query: String = "", collapsed: [String: Bool] = [:]) -> ListModel {
        var model = ListModel()
        let view = schema["views"]["main"]
        guard !view.isNull else { return model }
        let collection = schema["collection"].stringValue ?? "items"
        let items = state[collection].arrayValue
        let buckets = partition(schema, state: state, now: now)
        let keyField = collectionKey(schema, collection)
        let scope = Scope([
            "state": state, "items": state[collection], "now": .number(now),
            "buckets": .object(["active": .array(buckets.active), "grace": .array(buckets.grace), "archived": .array(buckets.archived)]),
        ])

        for c in view["summary"].arrayValue {
            if condHolds(c["if"], scope) {
                model.summary = template(c["text"].stringValue ?? "", scope)
                break
            }
        }

        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let searchFields = view["search"]["fields"].arrayValue.compactMap(\.stringValue)
        func matches(_ item: AppJSON) -> Bool {
            if q.isEmpty { return true }
            return searchFields.contains { str(item[$0]).lowercased().contains(q) }
        }

        let graceKeys = Set(buckets.grace.map { str($0[keyField]) })
        // AppJSON isn't Hashable; index items by key value (unique per item).
        var indexByKey: [String: Int] = [:]
        for (i, item) in items.enumerated() { indexByKey[str(item[keyField])] = i }

        for s in view["sections"].arrayValue {
            let sources: [String] = {
                if let one = s["source"].stringValue { return [one] }
                return s["source"].arrayValue.compactMap(\.stringValue)
            }()
            var rows: [AppJSON] = []
            for name in sources {
                switch name {
                case "active": rows += buckets.active
                case "grace": rows += buckets.grace
                case "archived": rows += buckets.archived
                default: break
                }
            }
            rows = rows.filter(matches)
            if let by = s["order"]["by"].stringValue {
                let dir: Double = s["order"]["dir"].stringValue == "desc" ? -1 : 1
                let decorated = rows.map { (indexByKey[str($0[keyField])] ?? 0, $0) }
                rows = decorated.sorted { a, b in
                    let av = by == "_index" ? Double(a.0) : num(a.1[by])
                    let bv = by == "_index" ? Double(b.0) : num(b.1[by])
                    if av != bv { return (av - bv) * dir < 0 }
                    return a.0 < b.0
                }.map(\.1)
            }
            let sid = s["id"].stringValue ?? ""
            let isCollapsible = truthy(s["collapsible"])
            let isCollapsed = isCollapsible ? (collapsed[sid] ?? truthy(s["collapsed"])) : false
            var titleScope = scope
            titleScope.roots["count"] = .number(Double(rows.count))
            model.sections.append(ListSection(
                id: sid,
                title: s["title"].stringValue.map { template($0, titleScope) } ?? "",
                collapsible: isCollapsible,
                collapsed: isCollapsed,
                reorder: q.isEmpty ? (s["reorder"]["action"].stringValue ?? "") : "",
                descending: s["order"]["dir"].stringValue == "desc",
                rows: rows.map { ListRow(id: str($0[keyField]), item: $0, grace: graceKeys.contains(str($0[keyField]))) }
            ))
        }

        let visibleRows = model.sections.filter { !$0.collapsible }.reduce(0) { $0 + $1.rows.count }
        if visibleRows == 0 {
            for c in view["empty"].arrayValue {
                if condHolds(c["if"], scope) {
                    model.empty = template(c["text"].stringValue ?? "", scope)
                    break
                }
            }
        }
        return model
    }

    // MARK: one row's presentation

    public struct RowModel {
        public var title = ""
        public var strike = false
        public var muted = false
        public var subtitle = ""
        public var accent = false
        public var note = ""
    }

    public static func rowModel(_ schema: AppJSON, item: AppJSON, now: Double) -> RowModel {
        let row = schema["views"]["main"]["row"]
        let scope = Scope(["item": item, "now": .number(now)])
        var out = RowModel()
        if case .object = row["title"] {
            out.title = template(row["title"]["text"].stringValue ?? "", scope)
            out.strike = row["title"]["strike"].isNull ? false : evalCond(row["title"]["strike"], scope)
            out.muted = row["title"]["muted"].isNull ? false : evalCond(row["title"]["muted"], scope)
        }
        for c in row["subtitle"].arrayValue {
            if condHolds(c["if"], scope) {
                out.subtitle = template(c["text"].stringValue ?? "", scope)
                out.accent = c["accent"].isNull ? false : evalCond(c["accent"], scope)
                break
            }
        }
        for c in row["note"].arrayValue {
            if condHolds(c["if"], scope) {
                out.note = template(c["text"].stringValue ?? "", scope)
                break
            }
        }
        return out
    }

    // MARK: the detail ("show") view model

    public struct DetailDefinition: Identifiable {
        public let id = UUID()
        public let term: String
        public let value: String
    }

    public struct DetailButton: Identifiable {
        public let id = UUID()
        public let label: String
        public let action: String
        public let destructive: Bool
        public let dismiss: Bool
    }

    public enum DetailSection: Identifiable {
        case definitions([DetailDefinition])
        case text(String)
        case buttons([DetailButton])
        public var id: String {
            switch self {
            case .definitions(let d): return "defs:" + d.map(\.term).joined(separator: ",")
            case .text(let t): return "text:" + t
            case .buttons(let b): return "btns:" + b.map(\.label).joined(separator: ",")
            }
        }
    }

    public struct DetailModel {
        public var title = ""
        public var sections: [DetailSection] = []
    }

    public static func detailModel(_ schema: AppJSON, item: AppJSON, now: Double) -> DetailModel? {
        let view = schema["views"]["detail"]
        guard !view.isNull else { return nil }
        let scope = Scope(["item": item, "now": .number(now)])
        var model = DetailModel(title: template(view["title"].stringValue ?? "", scope))
        for s in view["sections"].arrayValue {
            switch s["kind"].stringValue {
            case "definitions":
                let rows = s["rows"].arrayValue.filter { condHolds($0["if"], scope) }.map {
                    DetailDefinition(term: $0["term"].stringValue ?? "", value: template($0["value"].stringValue ?? "", scope))
                }
                if !rows.isEmpty { model.sections.append(.definitions(rows)) }
            case "text":
                if condHolds(s["if"], scope) {
                    let body = template(s["body"].stringValue ?? "", scope)
                    if !body.isEmpty { model.sections.append(.text(body)) }
                }
            case "buttons":
                let buttons = s["items"].arrayValue.filter { condHolds($0["if"], scope) }.map {
                    DetailButton(label: $0["label"].stringValue ?? "",
                                 action: $0["action"].stringValue ?? "",
                                 destructive: $0["role"].stringValue == "destructive",
                                 dismiss: truthy($0["dismiss"]))
                }
                if !buttons.isEmpty { model.sections.append(.buttons(buttons)) }
            default:
                break
            }
        }
        return model
    }

    // MARK: actions

    /// Run a named action. `item` binds a row action's `$item`; `input` binds
    /// the composer's `$input` (already trimmed); `extra` carries any
    /// trigger-specific bindings (a reorder's `$after`). `$newId` is minted
    /// once per run so a schedule step and the emit recording its sid share
    /// the id.
    @discardableResult
    @MainActor
    public static func runAction(_ schema: AppJSON, name: String,
                                 item: AppJSON = .null, input: String = "",
                                 extra: [String: AppJSON] = [:],
                                 io: SchemaActionIO) async -> Bool {
        let action = schema["actions"][name]
        guard !action.isNull else { return false }
        var scope = Scope([
            "item": item,
            "input": .string(input),
            "newId": .string(io.newId()),
            "sid": .string(""),
            "parsed": .null,
        ])
        for (k, v) in extra { scope.roots[k] = v }
        for r in action["require"].arrayValue {
            if !truthy(evalValue(r, scope)) { return false }
        }
        for step in action["steps"].arrayValue {
            if !step["if"].isNull, !evalCond(step["if"], scope) { continue }
            if case .object(let parse) = step["parse"] {
                let text = str(evalValue(parse["text"] ?? .null, scope))
                guard let parsed = io.parse(kind: parse["kind"]?.stringValue ?? "", text: text) else {
                    if let hint = parse["onFail"]?["hint"].stringValue { io.hint(hint) }
                    return false
                }
                scope.roots["parsed"] = parsed
            } else if case .object(let sched) = step["schedule"] {
                let at = num(evalValue(sched["at"] ?? .null, scope))
                let event = evalValue(sched["event"] ?? .null, scope)
                let sid = await io.schedule(event: event, atMs: at)
                scope.roots["sid"] = .string(sid ?? "")
            } else if !step["unschedule"].isNull {
                await io.unschedule(str(evalValue(step["unschedule"], scope)))
            } else if !step["emit"].isNull {
                _ = await io.emit(evalValue(step["emit"], scope))
            }
        }
        return true
    }

    // MARK: ticker rules

    /// Evaluate the schema's per-item timed rules (Reminders' client-side
    /// fallback firing) and return the events now due. `fired` is the host's
    /// per-session dedupe set for `once` rules — pass the same set every tick.
    public static func tickerRules(_ schema: AppJSON, state: AppJSON, now: Double,
                                   fired: inout Set<String>) -> [AppJSON] {
        let ticker = schema["ticker"]
        guard !ticker.isNull else { return [] }
        let collection = schema["collection"].stringValue ?? "items"
        let keyField = collectionKey(schema, collection)
        var out: [AppJSON] = []
        for rule in ticker["perItem"].arrayValue {
            for item in state[collection].arrayValue {
                let scope = Scope(["item": item, "now": .number(now)])
                guard evalCond(rule["if"], scope) else { continue }
                let dedupe = str(item[keyField])
                if truthy(rule["once"]) {
                    if fired.contains(dedupe) { continue }
                    fired.insert(dedupe)
                }
                out.append(evalValue(rule["emit"], scope))
            }
        }
        return out
    }
}

/// The io surface a host provides to run schema actions — emit/schedule/
/// unschedule are the app-event transport (SchemaAppStore implements them over
/// the same wire the web uses); parse runs a named parser (kind "reminder" →
/// ReminderParse); hint surfaces inline feedback (never a floating toast).
/// Main-actor: actions are user gestures acting on main-actor state.
@MainActor
public protocol SchemaActionIO: AnyObject {
    func emit(_ event: AppJSON) async -> Bool
    func schedule(event: AppJSON, atMs: Double) async -> String?
    func unschedule(_ sid: String) async
    func newId() -> String
    func parse(kind: String, text: String) -> AppJSON?
    func hint(_ text: String)
}
