import Foundation

// 🤖 The words for Eleven's closing plans beat — the Swift twin of
// web/static/planbook.js (same rules, same en-IE test cases in
// PlanBookTests.swift and test/planbook.test.mjs, so web and native say the
// same thing). Pure: no network, no UI.
//
// Input is home's public price book (GET <home>/api/pricebook):
//   { tiers: [{ key, name, label, eur?, per_seat?, min_seats?, business?,
//               storage_bytes?, storage_bytes_per_seat? }],
//     free_storage_bytes? }
// Prices and allowances are CONFIG (docs/tier-economics.md), never code:
// every figure comes out of the book, formatted for the reader's locale, with
// counts pluralised. Every tier is annual-only today, so a numeric sticker
// reads "a year"; a tier without a numeric `eur` falls back to its
// operator-written `label` verbatim.
public enum PlanBook {
    public struct Tier: Decodable, Equatable {
        public var key: String?
        public var name: String?
        public var label: String?
        public var eur: Double?
        public var per_seat: Bool?
        public var min_seats: Int?
        public var business: Bool?
        public var storage_bytes: Double?
        public var storage_bytes_per_seat: Double?

        public init(key: String? = nil, name: String? = nil, label: String? = nil, eur: Double? = nil,
                    per_seat: Bool? = nil, min_seats: Int? = nil, business: Bool? = nil,
                    storage_bytes: Double? = nil, storage_bytes_per_seat: Double? = nil) {
            self.key = key; self.name = name; self.label = label; self.eur = eur
            self.per_seat = per_seat; self.min_seats = min_seats; self.business = business
            self.storage_bytes = storage_bytes; self.storage_bytes_per_seat = storage_bytes_per_seat
        }
    }

    public struct Book: Decodable, Equatable {
        public var tiers: [Tier]?
        public var free_storage_bytes: Double?
        public init(tiers: [Tier]? = nil, free_storage_bytes: Double? = nil) {
            self.tiers = tiers; self.free_storage_bytes = free_storage_bytes
        }
    }

    /// What the flow's bridge reads: the bulleted paid-plan list ("" = none to
    /// talk through) and the free tier's allowance ("" = not published).
    public struct Beat: Equatable {
        public var list: String
        public var freeStorage: String
    }

    /// Decimal units, matching how storage is priced and enforced (internal/cloud/meter.go's
    /// parseByteSize — 1 GB = 1e9 bytes). "" for nothing to say.
    public static func formatStorage(_ bytes: Double?, locale: Locale) -> String {
        guard let b = bytes, b > 0 else { return "" }
        let (unit, div): (String, Double) = b >= 1e12 ? ("TB", 1e12) : b >= 1e9 ? ("GB", 1e9) : ("MB", 1e6)
        let f = NumberFormatter()
        f.locale = locale
        f.numberStyle = .decimal
        f.maximumFractionDigits = 1
        return (f.string(from: NSNumber(value: b / div)) ?? "") + " " + unit
    }

    /// A sticker in the reader's locale — cents only when there are cents
    /// (€5.50, €11, €0.11).
    public static func formatEuros(_ eur: Double, locale: Locale) -> String {
        let whole = Int((eur * 100).rounded()) % 100 == 0
        let f = NumberFormatter()
        f.locale = locale
        f.numberStyle = .currency
        f.currencyCode = "EUR"
        f.minimumFractionDigits = whole ? 0 : 2
        f.maximumFractionDigits = whole ? 0 : 2
        return f.string(from: NSNumber(value: eur)) ?? ""
    }

    static func formatCount(_ n: Int, locale: Locale) -> String {
        let f = NumberFormatter()
        f.locale = locale
        f.numberStyle = .decimal
        return f.string(from: NSNumber(value: n)) ?? String(n)
    }

    /// One tier's price, said plainly (planbook.js planPriceText's twin).
    public static func priceText(_ t: Tier, locale: Locale) -> String {
        guard let eur = t.eur, eur > 0 else { return t.label ?? "" }
        var out = formatEuros(eur, locale: locale)
        if t.per_seat == true {
            out += t.business == true ? " per person a year" : " per member a year"
            let min = t.min_seats ?? 0
            if min > 1 {
                out += " (" + formatEuros(eur * Double(min), locale: locale) + " minimum, covering the first "
                    + formatCount(min, locale: locale) + " members)"
            }
        } else {
            out += " a year"
        }
        if t.business == true { out += ", excl. VAT" }
        return out
    }

    /// What a tier holds — flat, or per person on a per-seat tier.
    public static func storageText(_ t: Tier, locale: Locale) -> String {
        let per = formatStorage(t.storage_bytes_per_seat, locale: locale)
        if !per.isEmpty { return per + " of storage per " + (t.business == true ? "person" : "member") }
        let flat = formatStorage(t.storage_bytes, locale: locale)
        return flat.isEmpty ? "" : flat + " of storage"
    }

    /// One bullet — "• Family: €5.50 a year · 5 GB of storage"; nil when the
    /// book can't describe the tier (no name, no price).
    public static func line(_ t: Tier, locale: Locale) -> String? {
        let price = priceText(t, locale: locale)
        guard let name = t.name, !name.isEmpty, !price.isEmpty else { return nil }
        let storage = storageText(t, locale: locale)
        return "• " + name + ": " + price + (storage.isEmpty ? "" : " · " + storage)
    }

    public static func beat(_ book: Book?, locale: Locale) -> Beat {
        let lines = (book?.tiers ?? []).compactMap { line($0, locale: locale) }
        return Beat(list: lines.joined(separator: "\n"),
                    freeStorage: formatStorage(book?.free_storage_bytes, locale: locale))
    }

    /// Home's plans picker for THIS space — the upgrade deep link home already
    /// honours (#upgrade=<host>; it waits through sign-in, for the creator).
    public static func plansPageURL(home: URL, host: String) -> URL? {
        guard !host.isEmpty else { return nil }
        var s = home.absoluteString
        while s.hasSuffix("/") { s.removeLast() }
        let h = host.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: ".-"))) ?? host
        return URL(string: s + "/#upgrade=" + h)
    }
}
