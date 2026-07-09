import Foundation

// 🤖 Cards — the native third of the card contract (web/static/cards.js ·
// internal/bot/card.go). A card is a small, bounded declarative document a bot
// attaches to a chat message ({ …payload, card }); this file parses and
// normalizes it, CardView.swift renders it in SwiftUI. The contract is
// test/event-vectors/cards.json (bundled as Fixtures/cards-vector.json, byte-
// checked against the canonical copy by test/cards.test.mjs): anything
// unknown or malformed FAILS CLOSED — normalize returns nil and the client
// renders the message's plain text instead, which is why `text` is a
// mandatory fallback on any card-carrying message.

/// A decoded JSON tree — MessagePayload.card arrives as arbitrary JSON that
/// must survive Codable round-trips without a fixed schema (the whole point
/// of fail-closed evolution is that we can't know future shapes).
public enum JSONValue: Codable, Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case null
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? c.decode(Double.self) {
            self = .number(n)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([JSONValue].self) {
            self = .array(a)
        } else if let o = try? c.decode([String: JSONValue].self) {
            self = .object(o)
        } else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .number(let n): try c.encode(n)
        case .bool(let b): try c.encode(b)
        case .null: try c.encodeNil()
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    var stringValue: String? { if case .string(let s) = self { return s }; return nil }
    var arrayValue: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
    var objectValue: [String: JSONValue]? { if case .object(let o) = self { return o }; return nil }
}

public struct CardChip: Equatable, Sendable {
    public let label: String
    public let url: String
}

public struct CardKVRow: Equatable, Sendable {
    public let key: String
    public let value: String
}

public indirect enum CardBlock: Equatable, Sendable {
    case heading(text: String, sub: String?)
    case text(String)
    case item(text: String, source: String?, url: String?)
    case list([String])
    case kv([CardKVRow])
    case divider
    case section(title: String?, blocks: [CardBlock])
    case chips([CardChip])
}

public struct Card: Equatable, Sendable {
    public static let schema = 1

    // Bounds — part of the contract; the web and Go validators enforce the
    // same numbers. (Length caps count UTF-16 code units, matching JS
    // string.length; the vectors don't pin multibyte boundary cases.)
    static let maxBlocks = 32
    static let maxListItems = 32
    static let maxKVRows = 16
    static let maxChips = 4
    static let maxText = 4000
    static let maxLabel = 200
    static let maxURL = 2048

    public let blocks: [CardBlock]

    /// Validates a payload's card into its canonical form, or nil — the
    /// fail-closed signal to show the plain-text fallback.
    public static func normalize(_ v: JSONValue?) -> Card? {
        guard let obj = v?.objectValue else { return nil }
        guard case .number(let s)? = obj["schema"], s == Double(schema) else { return nil }
        guard let blocks = normalizeBlocks(obj["blocks"], allowSection: true), !blocks.isEmpty else { return nil }
        return Card(blocks: blocks)
    }

    private static func str(_ v: JSONValue?, _ max: Int) -> String? {
        guard let s = v?.stringValue, !s.isEmpty, s.utf16.count <= max else { return nil }
        return s
    }

    /// Distinguishes "absent" (ok → nil) from "present but wrong" (fail →
    /// .some(nil) is unrepresentable, so this returns (value, ok)).
    private static func optStr(_ obj: [String: JSONValue], _ key: String, _ max: Int) -> (String?, Bool) {
        guard let v = obj[key], v != .null else { return (nil, true) }
        guard let s = v.stringValue, s.utf16.count <= max else { return (nil, false) }
        return (s.isEmpty ? nil : s, true)
    }

    private static func httpsURL(_ v: JSONValue?) -> String? {
        guard let s = str(v, maxURL) else { return nil }
        let lower = s.lowercased()
        guard lower.hasPrefix("https://") || lower.hasPrefix("http://") else { return nil }
        return s
    }

    private static func normalizeBlocks(_ v: JSONValue?, allowSection: Bool) -> [CardBlock]? {
        guard let list = v?.arrayValue, !list.isEmpty, list.count <= maxBlocks else { return nil }
        var out: [CardBlock] = []
        for b in list {
            guard let n = normalizeBlock(b, allowSection: allowSection) else { return nil }
            out.append(n)
        }
        return out
    }

    private static func normalizeBlock(_ v: JSONValue, allowSection: Bool) -> CardBlock? {
        guard let m = v.objectValue, let kind = m["b"]?.stringValue else { return nil }
        switch kind {
        case "heading":
            guard let text = str(m["text"], maxLabel) else { return nil }
            let (sub, ok) = optStr(m, "sub", maxLabel)
            guard ok else { return nil }
            return .heading(text: text, sub: sub)
        case "text":
            guard let text = str(m["text"], maxText) else { return nil }
            return .text(text)
        case "item":
            guard let text = str(m["text"], maxText) else { return nil }
            let (source, ok) = optStr(m, "source", maxLabel)
            guard ok else { return nil }
            var url: String?
            if let u = m["url"], u != .null {
                guard let valid = httpsURL(u) else { return nil }
                url = valid
            }
            return .item(text: text, source: source, url: url)
        case "list":
            guard let items = m["items"]?.arrayValue, !items.isEmpty, items.count <= maxListItems else { return nil }
            var out: [String] = []
            for it in items {
                guard let s = str(it, maxText) else { return nil }
                out.append(s)
            }
            return .list(out)
        case "kv":
            guard let rows = m["rows"]?.arrayValue, !rows.isEmpty, rows.count <= maxKVRows else { return nil }
            var out: [CardKVRow] = []
            for r in rows {
                guard let pair = r.arrayValue, pair.count == 2,
                      let k = str(pair[0], maxLabel), let val = str(pair[1], maxText) else { return nil }
                out.append(CardKVRow(key: k, value: val))
            }
            return .kv(out)
        case "divider":
            return .divider
        case "section":
            guard allowSection else { return nil } // one level of nesting, no more
            let (title, ok) = optStr(m, "title", maxLabel)
            guard ok, let blocks = normalizeBlocks(m["blocks"], allowSection: false) else { return nil }
            return .section(title: title, blocks: blocks)
        case "chips":
            guard let chips = m["chips"]?.arrayValue, !chips.isEmpty, chips.count <= maxChips else { return nil }
            var out: [CardChip] = []
            for c in chips {
                guard let cm = c.objectValue,
                      let label = str(cm["label"], maxLabel),
                      let url = httpsURL(cm["url"]) else { return nil } // v1 chips are links only
                out.append(CardChip(label: label, url: url))
            }
            return .chips(out)
        default:
            return nil // unknown block type → the whole card fails closed
        }
    }

    /// The canonical JSON form — what the vectors' `want` holds. Used by the
    /// contract tests to compare across implementations.
    public func canonical() -> JSONValue {
        .object(["schema": .number(Double(Self.schema)),
                 "blocks": .array(blocks.map { $0.canonical() })])
    }
}

extension CardBlock {
    func canonical() -> JSONValue {
        switch self {
        case .heading(let text, let sub):
            var o: [String: JSONValue] = ["b": .string("heading"), "text": .string(text)]
            if let sub { o["sub"] = .string(sub) }
            return .object(o)
        case .text(let text):
            return .object(["b": .string("text"), "text": .string(text)])
        case .item(let text, let source, let url):
            var o: [String: JSONValue] = ["b": .string("item"), "text": .string(text)]
            if let source { o["source"] = .string(source) }
            if let url { o["url"] = .string(url) }
            return .object(o)
        case .list(let items):
            return .object(["b": .string("list"), "items": .array(items.map(JSONValue.string))])
        case .kv(let rows):
            return .object(["b": .string("kv"),
                            "rows": .array(rows.map { .array([.string($0.key), .string($0.value)]) })])
        case .divider:
            return .object(["b": .string("divider")])
        case .section(let title, let blocks):
            var o: [String: JSONValue] = ["b": .string("section"),
                                          "blocks": .array(blocks.map { $0.canonical() })]
            if let title { o["title"] = .string(title) }
            return .object(o)
        case .chips(let chips):
            return .object(["b": .string("chips"),
                            "chips": .array(chips.map { .object(["label": .string($0.label), "url": .string($0.url)]) })])
        }
    }
}
