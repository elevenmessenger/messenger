import Foundation

// 🤖 The Swift twin of web/static/flow.js: the interpreter for the
// conversation scripts (docs/conversation-scripts.md) — the JSON documents
// that ARE Eleven's onboarding conversations (setup.flow.js, welcome.flow.js).
// The docs promised "the document the server will ship to native
// interpreters"; this is that interpreter. Byte-identical copies of the flow
// data are bundled in Flows/ (drift-gated by test/flow.test.mjs), and the two
// engines are held together by mirrored tests (FlowEngineTests ↔
// test/flow.test.mjs) — change semantics on one side and the other changes in
// the same PR.
//
// Same shape as flow.js: a pure-data walker over steps (entries, skipIf,
// bubbles, chips, inputs, effects with result branching, settle polls), with
// ALL side effects behind the io surface — say, ask, verbs, records, delays.
// The engine never touches the network, crypto, or UI.

// MARK: - FlowJSON: a minimal dynamic JSON value for the flow documents

public indirect enum FlowJSON: Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([FlowJSON])
    case object([String: FlowJSON])

    public init(any: Any?) {
        switch any {
        case nil, is NSNull: self = .null
        case let n as NSNumber:
            if CFGetTypeID(n as CFTypeRef) == CFBooleanGetTypeID() { self = .bool(n.boolValue) }
            else { self = .number(n.doubleValue) }
        case let s as String: self = .string(s)
        case let a as [Any]: self = .array(a.map { FlowJSON(any: $0) })
        case let o as [String: Any]: self = .object(o.mapValues { FlowJSON(any: $0) })
        default: self = .null
        }
    }

    public static func parse(_ data: Data) -> FlowJSON? {
        guard let any = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        return FlowJSON(any: any)
    }

    public subscript(key: String) -> FlowJSON {
        if case .object(let o) = self { return o[key] ?? .null }
        return .null
    }

    public var arrayValue: [FlowJSON] {
        if case .array(let a) = self { return a }
        return []
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var isNull: Bool { self == .null }

    var truthy: Bool {
        switch self {
        case .null: return false
        case .bool(let b): return b
        case .number(let n): return n != 0 && !n.isNaN
        case .string(let s): return !s.isEmpty
        case .array(let a): return !a.isEmpty
        case .object: return true
        }
    }

    var display: String {
        switch self {
        case .string(let s): return s
        case .number(let n):
            if n.isFinite, n == n.rounded(), abs(n) < 9e15 { return String(Int64(n)) }
            return String(n)
        case .bool(let b): return b ? "true" : "false"
        default: return ""
        }
    }
}

// MARK: - the environment

// The flow's env: template/condition state plus the bridge closures. Dotted
// paths resolve exactly as flow.js does — "done"/"done.X" through the io,
// "vars.*" and "space.*" into their dictionaries, "bridge.*" through closures
// (called), everything else through `flags` ("native", "suggested",
// "inviterName", …; closures allowed for live reads like accessBackedUp).
@MainActor
public final class FlowEnv {
    public var vars: [String: FlowJSON] = [:]
    public var space: [String: FlowJSON] = [:]
    public var flags: [String: FlowJSON] = [:]
    /// Live lookups (bridge.myName, accessBackedUp, …) — resolved per read.
    public var live: [String: () -> FlowJSON] = [:]
    var ack = ""
    var resumed = false
    /// Set by the engine on entry to each step ("done" resolves through it).
    var currentStepDone: () -> Bool = { false }
    var doneOf: (String) -> Bool = { _ in false }
    public var onEnd: () -> Void = {}

    public init() {}

    func resolve(_ path: String) -> FlowJSON {
        if path == "done" { return .bool(currentStepDone()) }
        if path.hasPrefix("done.") { return .bool(doneOf(String(path.dropFirst(5)))) }
        if path == "resumed" { return .bool(resumed) }
        let parts = path.split(separator: ".").map(String.init)
        guard let first = parts.first else { return .null }
        var cur: FlowJSON
        if first == "vars" {
            cur = .object(vars)
        } else if first == "space" {
            cur = .object(space)
        } else if first == "bridge", parts.count > 1, let fn = live["bridge." + parts[1]] {
            return fn()
        } else if let fn = live[path] {
            return fn()
        } else if let fn = live[first] {
            cur = fn()
            for p in parts.dropFirst() { cur = cur[p] }
            return cur
        } else if let v = flags[first] {
            cur = v
        } else {
            return .null
        }
        for p in parts.dropFirst() { cur = cur[p] }
        return cur
    }
}

// MARK: - input.confirm: an answer that reads as something else

// A name step accepts anything — which is right (people are called all sorts)
// but means an email address typed into "what should everyone here call you?"
// sails through and becomes the name the whole space sees. `input.confirm`
// asks first: nothing is recorded and no effect runs until the person says
// yes, and the flow author writes the confirming step like any other.
// Whole-string only, so "Ada @ the shop" stays a name.
// Twin: looksLikeEmail in web/static/flow.js.
func looksLikeEmail(_ raw: String) -> Bool {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let at = s.firstIndex(of: "@"), at != s.startIndex else { return false }
    let local = s[s.startIndex..<at]
    let domain = s[s.index(after: at)...]
    guard !domain.isEmpty, !local.contains(" "), !domain.contains(" "), !domain.contains("@") else { return false }
    guard let dot = domain.lastIndex(of: "."), dot != domain.startIndex else { return false }
    return domain[domain.index(after: dot)...].count >= 2
}

// confirmNeeded: does this answer trip the step's confirm rule? An unknown
// `when` never fires — a flow document from a newer build must degrade to
// today's behaviour, not to a step nobody can leave.
func confirmNeeded(_ confirm: FlowJSON, answer: String) -> Bool {
    guard let target = confirm["goto"].stringValue, !target.isEmpty else { return false }
    return confirm["when"].stringValue == "email" && looksLikeEmail(answer)
}

// MARK: - the name-step answer cleaner (input.clean == "name")

// People answer a conversational "what should folks here call you?"
// conversationally — "I'm Dermot", "hi, my name is Ana." — and the raw reply
// used to become their screen name verbatim (a real member spent days as
// "I'm Dermot"). Strip one leading greeting, one leading preamble, and any
// trailing punctuation; if stripping eats everything, keep the trimmed
// original — never clean a name to nothing. Prefix lists are matched on a
// lowercased, straight-apostrophe copy (iOS keyboards type ’), longest
// preamble first so "i'm called" wins over "i'm".
// Twin: cleanNameAnswer in web/static/flow.js.
private let nameGreetings = ["hiya", "howdy", "hello", "hey", "hi"]
private let namePreambles = [
    "you can call me", "everyone calls me", "people call me", "they call me",
    "i'm called", "i am called", "my name is", "my name's", "the name's",
    "name is", "name's", "call me", "i am", "i'm", "im", "it's", "its",
]

func cleanNameAnswer(_ raw: String) -> String {
    let original = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    var s = original
    func lower() -> String { s.lowercased().replacingOccurrences(of: "\u{2019}", with: "'") }
    for g in nameGreetings {
        guard lower().hasPrefix(g) else { continue }
        // The greeting must end at punctuation-or-space ("hi," yes, "hilary" no).
        var i = s.index(s.startIndex, offsetBy: g.count)
        if i < s.endIndex, ",.!".contains(s[i]) { i = s.index(after: i) }
        if i < s.endIndex, s[i] == " " {
            s = String(s[s.index(after: i)...]).trimmingCharacters(in: .whitespaces)
        }
        break
    }
    let l = lower()
    for p in namePreambles where l.hasPrefix(p + " ") {
        s = String(s.dropFirst(p.count + 1)).trimmingCharacters(in: .whitespaces)
        break
    }
    while let last = s.last, ".!,;:".contains(last) { s.removeLast() }
    s = s.trimmingCharacters(in: .whitespaces)
    return s.isEmpty ? original : s
}

// MARK: - the io surface

/// One tappable chip on a bubble. `spentLabel` is its past-tense form once
/// tapped; `isStale` ties liveness to the step (finish-line chips stay live).
/// `trailing` right-aligns the chip — the quiet alternative path (the quick
/// form) sits apart from the step's primary answers.
@MainActor
public final class FlowChip: Identifiable {
    public let id = UUID()
    public let label: String
    public let spentLabel: String?
    public let trailing: Bool
    public let isStale: () -> Bool
    public let run: () -> Void
    init(label: String, spentLabel: String?, trailing: Bool = false, isStale: @escaping () -> Bool, run: @escaping () -> Void) {
        self.label = label
        self.spentLabel = spentLabel
        self.trailing = trailing
        self.isStale = isStale
        self.run = run
    }
}

/// Extra presentation riding a said line (mirrors makeSay's extra).
public struct FlowSayExtra: Sendable {
    public var key: String?
    public var hint: String?
    public var attachHint: String?
    /// The composer's inset field label ("Your name:") — the "To:" pattern.
    public var label: String?
    public var local = false
    public var imgToken: String?
    public var imgAlt = ""
    public var imgRound = false
    public init() {}
}

/// A composer answer: the typed text plus any image attachment (photo steps).
public struct FlowAnswer: Sendable {
    public var text: String
    public var imageAttachment: [String: String]? // {id, type} when an image rode along
    public init(text: String, imageAttachment: [String: String]? = nil) {
        self.text = text
        self.imageAttachment = imageAttachment
    }
}

/// What the engine needs from its host — the exact io contract flow.js takes.
/// All methods are MainActor; say/verb/record are async (pacing, network).
@MainActor
public protocol FlowIO: AnyObject {
    /// Speak one line (persist unless extra.local), with optional chips.
    func say(_ text: String, chips: [FlowChip]?, extra: FlowSayExtra) async
    /// Arm the one-shot answer waiter: the next composer send is the answer.
    func ask(_ handler: @escaping (FlowAnswer) -> Void)
    func cancelAnswer()
    /// Run a bridge verb; nil/true → "ok", false → "error", string verbatim.
    func verb(_ name: String, args: [FlowJSON]) async -> FlowJSON
    /// Persist a completed step (the ✓ line): the app's `.step` event.
    func record(step: String, label: String, value: String) async
    /// Whether a step already recorded (folded from the thread's history).
    func done(_ step: String) -> Bool
    /// Schedule fn after ms (settle polls, chip probes).
    func delay(ms: Double, _ fn: @escaping () -> Void)
}

// MARK: - the engine

@MainActor
public final class FlowEngine {
    let flow: FlowJSON
    let env: FlowEnv
    weak var ioRef: AnyObject?
    let io: FlowIO
    private var steps: [String: (step: FlowJSON, next: String?)] = [:]
    private var currentGo = OnceStep()

    public init(flow: FlowJSON, env: FlowEnv, io: FlowIO) {
        self.flow = flow
        self.env = env
        self.io = io
        let list = flow["steps"].arrayValue
        for (i, s) in list.enumerated() {
            guard let id = s["id"].stringValue else { continue }
            let next = i + 1 < list.count ? list[i + 1]["id"].stringValue : nil
            steps[id] = (s, next)
        }
        env.doneOf = { [weak self] id in self?.io.done(id) ?? false }
    }

    // One-tap-wins step guard (flow.js onceStep).
    final class OnceStep {
        var taken = false
        func callAsFunction(_ fn: () -> Void) {
            if taken { return }
            taken = true
            fn()
        }
    }

    // MARK: conditions & templates (mirrors evalCond/template/renderText)

    public func evalCond(_ expr: FlowJSON) -> Bool {
        switch expr {
        case .null: return true
        case .bool(let b): return b
        case .object(let o):
            if let all = o["all"] { return all.arrayValue.allSatisfy { evalCond($0) } }
            if let any = o["any"] { return any.arrayValue.contains { evalCond($0) } }
            return false
        case .string(let s):
            let neg = s.hasPrefix("!")
            let v = env.resolve(neg ? String(s.dropFirst()) : s)
            return neg ? !v.truthy : v.truthy
        default:
            return false
        }
    }

    public func template(_ s: String) -> String {
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "{" , let close = s[i...].firstIndex(of: "}") {
                let body = String(s[s.index(after: i)..<close])
                if body == "ack?" {
                    let a = env.ack
                    env.ack = ""
                    out += a.isEmpty ? "" : a + "\n\n"
                } else {
                    let parts = body.split(separator: "|", maxSplits: 1).map(String.init)
                    let v = env.resolve(parts[0].trimmingCharacters(in: .whitespaces))
                    if v.isNull || v.display.isEmpty {
                        out += parts.count > 1 ? parts[1] : ""
                    } else {
                        out += v.display
                    }
                }
                i = s.index(after: close)
            } else {
                out.append(s[i])
                i = s.index(after: i)
            }
        }
        return out
    }

    public func renderText(_ t: FlowJSON) -> String {
        switch t {
        case .string(let s): return template(s)
        case .array(let segs):
            return segs.map { seg -> String in
                if let str = seg.stringValue { return template(str) }
                if !seg["if"].isNull || !seg["text"].isNull {
                    return evalCond(seg["if"]) ? template(seg["text"].stringValue ?? "") : ""
                }
                return ""
            }.joined()
        case .object(let o):
            if o["if"] != nil {
                let branch = evalCond(o["if"] ?? .null) ? o["then"] : o["else"]
                return template(branch?.stringValue ?? "")
            }
            return ""
        default:
            return ""
        }
    }

    // "$answer"/"$answerText" read captured input; anything else templates.
    func valueOf(_ v: FlowJSON) -> FlowJSON {
        if let s = v.stringValue {
            if s == "$answer" { return env.vars["answer"] ?? .null }
            if s == "$answerText" { return env.vars["answerText"] ?? .null }
            return .string(template(s))
        }
        return v
    }

    func setPaths(_ sets: FlowJSON) {
        for (path, value) in sets.arrayPairs {
            let parts = path.split(separator: ".").map(String.init)
            let resolved: FlowJSON = value.stringValue != nil ? valueOf(value) : value
            if parts.first == "vars", parts.count == 2 {
                env.vars[parts[1]] = resolved
            } else if parts.count == 1 {
                env.flags[parts[0]] = resolved
            }
        }
    }

    // Map a verb result onto a branch key (flow.js resultKey).
    static func resultKey(_ r: FlowJSON) -> String {
        if r.isNull { return "ok" }
        if case .bool(let b) = r { return b ? "ok" : "error" }
        return r.display
    }

    // MARK: run

    public func start() {
        env.resumed = evalCond(flow["resumedIf"].isNull ? .bool(false) : flow["resumedIf"])
        // Strong self: the initial walk must survive even before the owner
        // stores the engine (asks/chips re-anchor through the owner after).
        if env.resumed,
           !(flow["resumeUnless"] != .null && evalCond(flow["resumeUnless"])),
           let line = flow["resumeSay"].stringValue {
            Task {
                var extra = FlowSayExtra()
                extra.local = true
                await self.io.say(line, chips: nil, extra: extra)
                await self.enter(self.flow["entry"].stringValue ?? "")
            }
        } else {
            Task {
                await self.enter(self.flow["entry"].stringValue ?? "")
            }
        }
    }

    // Actions shared by chips, `on` branches, and entries. True = we moved.
    @discardableResult
    func runActions(_ a: FlowJSON, stepId: String) async -> Bool {
        if a.isNull { return false }
        if !a["set"].isNull { setPaths(a["set"]) }
        if !a["record"].isNull {
            let rec = a["record"]
            let step = rec["step"].stringValue ?? stepId
            let value = rec["value"].isNull ? "" : valueOf(rec["value"]).display
            await io.record(step: step, label: renderText(rec["label"]), value: value)
        }
        if let ack = a["ack"].stringValue { env.ack = renderText(.string(ack)) }
        if let sayText = a["say"].stringValue {
            var extra = FlowSayExtra()
            extra.local = a["local"].truthy
            await io.say(renderText(.string(sayText)), chips: nil, extra: extra)
        }
        if !a["ask"].isNull {
            let text = a["ask"].stringValue ?? a["ask"]["text"].stringValue ?? ""
            await askIn(stepId: stepId, text: renderText(.string(text)))
            return true
        }
        if !a["gotoAsk"].isNull {
            let target = a["gotoAsk"]["step"].stringValue ?? stepId
            await askIn(stepId: target, text: renderText(.string(a["gotoAsk"]["text"].stringValue ?? "")))
            return true
        }
        if a["retry"].stringValue == "step" || a["retry"].truthy {
            await enter(stepId)
            return true
        }
        if let goto = a["goto"].stringValue {
            await enter(goto)
            return true
        }
        return false
    }

    func runEffect(stepId: String, effect: FlowJSON, argsOverride: [FlowJSON]? = nil) async {
        guard let step = steps[stepId]?.step else { return }
        let args = argsOverride ?? effect["args"].arrayValue.map { valueOf($0) }
        let r = await io.verb(effect["verb"].stringValue ?? "", args: args)
        let branch = step["on"][Self.resultKey(r)]
        if branch.isNull { return } // fire-and-forget verb
        let moved = await runActions(branch, stepId: stepId)
        if !moved { armInput(stepId: stepId) } // rejected input re-asks in place
    }

    func buildChips(stepId: String, go: OnceStep) -> [FlowChip]? {
        guard let step = steps[stepId]?.step else { return nil }
        let chips = step["chips"].arrayValue.filter { evalCond($0["if"]) }.map { c -> FlowChip in
            let advancing = !(c["advancing"] == .bool(false))
            let hasProbe = !c["probe"].isNull
            return FlowChip(
                label: renderText(c["label"]),
                spentLabel: c["spent"].stringValue,
                trailing: c["trailing"].truthy,
                isStale: (!advancing && !hasProbe) ? { false } : { go.taken },
                run: { [weak self] in
                    guard let self else { return }
                    let act: () -> Void = {
                        Task { @MainActor in
                            if c["cancelInput"].truthy { self.io.cancelAnswer() }
                            if !c["set"].isNull { self.setPaths(c["set"]) }
                            if !c["effect"].isNull {
                                _ = await self.io.verb(c["effect"]["verb"].stringValue ?? "",
                                                       args: c["effect"]["args"].arrayValue.map { self.valueOf($0) })
                            }
                            await self.runActions(c, stepId: stepId)
                        }
                    }
                    if !advancing {
                        act()
                        if hasProbe {
                            let after = c["probe"]["afterMs"].isNull ? 1500 : c["probe"]["afterMs"].numberValue
                            self.io.delay(ms: after) { [weak self] in
                                guard let self else { return }
                                if !self.evalCond(c["probe"]["unless"]) {
                                    go { Task { await self.enter(c["probe"]["goto"].stringValue ?? stepId) } }
                                }
                            }
                        }
                    } else {
                        go(act)
                    }
                })
        }
        return chips.isEmpty ? nil : chips
    }

    func armInput(stepId: String) {
        guard let step = steps[stepId]?.step, !step["input"].isNull else { return }
        let input = step["input"]
        let go = currentGo
        if input["kind"].stringValue == "text" {
            io.ask { [weak self] answer in
                guard let self else { return }
                go {
                    Task { @MainActor in
                        var text = answer.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        // Clean BEFORE the cap so a chatty preamble can't eat
                        // into it ("my name is " + 25 chars keeps the name).
                        if input["clean"].stringValue == "name" { text = cleanNameAnswer(text) }
                        if case .number(let maxLen) = input["maxLen"] { text = String(text.prefix(Int(maxLen))) }
                        self.env.vars["answer"] = .string(text)
                        if input["required"].truthy && text.isEmpty {
                            await self.enter(stepId)
                            return
                        }
                        // Confirm before accepting (input.confirm): the answer
                        // stays in vars.answer for the confirming step's chips.
                        if confirmNeeded(input["confirm"], answer: text),
                           let target = input["confirm"]["goto"].stringValue {
                            await self.enter(target)
                            return
                        }
                        if !step["effect"].isNull {
                            await self.runEffect(stepId: stepId, effect: step["effect"])
                        }
                    }
                }
            }
        } else if input["kind"].stringValue == "photo" {
            armPhoto(stepId: stepId, step: step, go: go)
        }
    }

    private func armPhoto(stepId: String, step: FlowJSON, go: OnceStep) {
        io.ask { [weak self] answer in
            guard let self else { return }
            guard let img = answer.imageAttachment else {
                Task { @MainActor in
                    var extra = FlowSayExtra()
                    extra.local = step["input"]["reject"]["local"].truthy
                    await self.io.say(self.renderText(step["input"]["reject"]["text"]), chips: nil, extra: extra)
                    self.armPhoto(stepId: stepId, step: step, go: go)
                }
                return
            }
            go {
                Task { @MainActor in
                    let text = answer.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.env.vars["answerText"] = .string(text)
                    await self.runEffect(stepId: stepId, effect: step["effect"],
                                         argsOverride: [.object(img.mapValues { .string($0) }), .string(text)])
                }
            }
        }
    }

    public func enter(_ id: String) async {
        guard let ctx = steps[id] else { return }
        let step = ctx.step
        env.currentStepDone = { [weak self] in self?.io.done(id) ?? false }

        // Entry branches: state that satisfies the step on arrival.
        for e in step["entries"].arrayValue {
            guard evalCond(e["if"]) else { continue }
            if !e["set"].isNull { setPaths(e["set"]) }
            if !io.done(id) {
                if !e["recordIfNew"].isNull {
                    await io.record(step: id, label: renderText(e["recordIfNew"]["label"]),
                                    value: e["recordIfNew"]["value"].stringValue ?? "")
                }
                if let line = e["sayIfNew"].stringValue {
                    await io.say(renderText(.string(line)), chips: nil, extra: FlowSayExtra())
                }
            }
            await enter(e["goto"].stringValue ?? ctx.next ?? "")
            return
        }
        if step["skipIf"].arrayValue.contains(where: { evalCond($0) }) {
            await enter(step["skipTo"].stringValue ?? ctx.next ?? "")
            return
        }

        // A step may persist itself on arrival (finish's completion marker).
        if !step["record"].isNull, !io.done(id) {
            await io.record(step: id, label: renderText(step["record"]["label"]),
                            value: step["record"]["value"].stringValue ?? "")
        }

        let go = OnceStep()
        currentGo = go

        if !step["effects"].isNull {
            for eff in step["effects"].arrayValue where evalCond(eff["if"]) {
                _ = await io.verb(eff["verb"].stringValue ?? "", args: eff["args"].arrayValue.map { valueOf($0) })
            }
        }

        let bubbles = step["bubbles"].arrayValue.filter { evalCond($0["if"]) }
        for (i, b) in bubbles.enumerated() {
            let last = i == bubbles.count - 1
            var extra = FlowSayExtra()
            if let key = b["key"].stringValue { extra.key = template(key) }
            extra.hint = b["hint"].stringValue
            extra.attachHint = b["attachHint"].stringValue
            extra.label = b["label"].stringValue
            extra.local = b["local"].truthy
            if let img = b["img"].stringValue {
                extra.imgToken = img
                extra.imgAlt = renderText(b["imgAlt"])
                extra.imgRound = b["imgRound"].truthy
            }
            await io.say(renderText(b["text"]), chips: last ? buildChips(stepId: id, go: go) : nil, extra: extra)
        }
        if bubbles.isEmpty, !step["chips"].isNull {
            await io.say("", chips: buildChips(stepId: id, go: go), extra: FlowSayExtra())
        }
        armInput(stepId: id)

        // Settle: wait for a condition to become true on its own, then re-enter.
        if !step["settle"].isNull, !evalCond(step["settle"]["when"]) {
            let period = step["settle"]["everyMs"].isNull ? 700 : step["settle"]["everyMs"].numberValue
            func tick() {
                if go.taken { return }
                if evalCond(step["settle"]["when"]) {
                    go { Task { await self.enter(step["settle"]["goto"].stringValue ?? id) } }
                    return
                }
                io.delay(ms: period, tick)
            }
            io.delay(ms: period, tick)
        }

        if let auto = step["auto"].stringValue {
            await enter(auto)
            return
        }
        if step["end"].truthy { env.onEnd() }
    }

    // A retry that re-asks with new text: one fresh line carrying the step's
    // chips + hint, then the input re-arms.
    func askIn(stepId: String, text: String) async {
        guard let step = steps[stepId]?.step else { return }
        let go = OnceStep()
        currentGo = go
        var extra = FlowSayExtra()
        if let src = step["bubbles"].arrayValue.last {
            extra.hint = src["hint"].stringValue
            extra.attachHint = src["attachHint"].stringValue
            extra.label = src["label"].stringValue
        }
        await io.say(text, chips: buildChips(stepId: stepId, go: go), extra: extra)
        armInput(stepId: stepId)
    }
}

private extension FlowJSON {
    var numberValue: Double {
        if case .number(let n) = self { return n }
        return 0
    }
    /// Ordered key/value pairs of an object (order not semantic for `set`).
    var arrayPairs: [(String, FlowJSON)] {
        if case .object(let o) = self { return o.map { ($0.key, $0.value) } }
        return []
    }
}
