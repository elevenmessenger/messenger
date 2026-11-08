import Foundation
import Security

// 🤖 Phrase sign-in — the word generator and the strength counter that
// decides whether a phrase may be saved. The native twin of
// home/web/static/phrasewords.js; home/test/phrase.vectors.json's strength
// cases pin the two (PhraseVectorTests).
//
// There is NO password-strength estimator here, on purpose. Strength is
// counted: every random word is one uniform draw from the 7,776-word EFF list
// (12.925 bits); a word the person types earns zero. Keeping K random words
// out of D ever drawn leaks the choice of which to keep, so we subtract
// log2(C(D, K)):
//
//     bits = WORD_BITS · K − log2(C(D, K))
//
// D counts every random word ever drawn: the initial draw, every reroll,
// every added box. Six kept of seven drawn comes to 74.74 bits — the floor.
//
// A slot is one box. A slot's text may itself contain "-" (the EFF list has
// drop-down, felt-tip, t-shirt, yo-yo); normalise keeps internal dashes, and
// the minimum length counts the letters and digits in the slot's whole
// normalised text, never dash-separated pieces of it.
public enum PhraseWords {
    public static let floorBits = 74.7
    public static let wordBits = log2(7776.0)
    public static let minWordLength = 3
    public static let defaultWords = 7

    /// The EFF large wordlist, bundled (Words/eff-large-wordlist.txt, with its
    /// provenance header). Loaded once; a missing resource is a build bug, so
    /// it traps rather than ever drawing from a short list.
    public static let words: [String] = {
        guard let url = Bundle.module.url(forResource: "eff-large-wordlist", withExtension: "txt",
                                          subdirectory: "Words"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            fatalError("PhraseWords: the bundled wordlist is missing")
        }
        let list = text.split(separator: "\n", omittingEmptySubsequences: true)
            .filter { !$0.hasPrefix("#") }
            .map(String.init)
        precondition(list.count == 7776, "PhraseWords: the wordlist must hold 7,776 words")
        return list
    }()

    /// Largest multiple of the list size that fits in 2^32; draws at or above
    /// it are discarded so every word is equally likely (no modulo bias).
    static let limit = UInt32((UInt64(1) << 32) / 7776 * 7776 - 1) // inclusive max

    /// A uniform uint32 from the system CSPRNG.
    public static func secureUInt32() -> UInt32 {
        var v: UInt32 = 0
        let ok = withUnsafeMutableBytes(of: &v) {
            SecRandomCopyBytes(kSecRandomDefault, 4, $0.baseAddress!)
        }
        precondition(ok == errSecSuccess, "PhraseWords: the system random source failed")
        return v
    }

    /// One uniform draw. `rand` is injectable for tests.
    public static func randomWord(_ rand: () -> UInt32 = secureUInt32) -> String {
        while true {
            let v = rand()
            if v <= limit { return words[Int(v % 7776)] }
        }
    }

    // ---- the card's state ------------------------------------------------------

    public struct Slot: Equatable, Codable {
        public var text: String
        /// Drawn at random (counts toward strength) vs typed ("yours", earns 0).
        public var random: Bool
        public init(text: String, random: Bool) {
            self.text = text
            self.random = random
        }
    }

    public struct State: Equatable {
        public var slots: [Slot]
        /// Every random word ever drawn — never refunded.
        public var drawn: Int
        public init(slots: [Slot], drawn: Int) {
            self.slots = slots
            self.drawn = drawn
        }

        public static func fresh(_ rand: () -> UInt32 = secureUInt32) -> State {
            State(slots: (0..<defaultWords).map { _ in Slot(text: randomWord(rand), random: true) },
                  drawn: defaultWords)
        }

        /// ↻: a new random word in box i (one more draw).
        public func rerolled(_ i: Int, _ rand: () -> UInt32 = secureUInt32) -> State {
            var s = self
            s.slots[i] = Slot(text: randomWord(rand), random: true)
            s.drawn += 1
            return s
        }

        /// Typing over a box makes it "yours" — unless it's put back exactly
        /// as drawn, in which case the random word (and its strength) stands.
        public func typed(_ i: Int, _ text: String) -> State {
            var s = self
            let c = slots[i]
            if !(c.random && c.text == text) { s.slots[i] = Slot(text: text, random: false) }
            return s
        }

        /// A typed word in a new box at i.
        public func inserting(_ i: Int, _ text: String) -> State {
            var s = self
            s.slots.insert(Slot(text: text, random: false), at: i)
            return s
        }

        /// "Add a word": a new random box at the end (one more draw).
        public func addingRandom(_ rand: () -> UInt32 = secureUInt32) -> State {
            var s = self
            s.slots.append(Slot(text: randomWord(rand), random: true))
            s.drawn += 1
            return s
        }

        /// Removing a box never refunds a draw: D stays.
        public func removing(_ i: Int) -> State {
            var s = self
            s.slots.remove(at: i)
            return s
        }

        /// A box's text after a keystroke. A space ends a word and opens a new
        /// box, so typed words land in their own boxes around the random ones
        /// (phrasecard.js's input handler). Returns the new state and the box
        /// that should hold focus.
        public func editing(_ i: Int, to value: String) -> (state: State, focus: Int) {
            let isSpace: (Character) -> Bool = { $0.unicodeScalars.allSatisfy(Phrase.isJSWhitespace) }
            guard value.contains(where: isSpace) else { return (typed(i, value), i) }
            if value.allSatisfy(isSpace) { return (typed(i, ""), i) }
            // JS's value.split(/\s+/): runs collapse, and a leading or
            // trailing run leaves an empty word at that end.
            var parts = value.split(whereSeparator: isSpace).map(String.init)
            if let first = value.first, isSpace(first) { parts.insert("", at: 0) }
            if let last = value.last, isSpace(last) { parts.append("") }
            var s = self
            var at = i
            var focusTo: Int?
            if parts.first == "" {
                parts.removeFirst()
                s.slots.insert(Slot(text: "", random: false), at: i)
                at = i + 1
                focusTo = i
            }
            let head = parts.removeFirst()
            s = s.typed(at, head)
            for (j, w) in parts.enumerated() { s.slots.insert(Slot(text: w, random: false), at: at + 1 + j) }
            return (s, focusTo ?? at + parts.count)
        }

        /// The boxes joined — normalise before deriving.
        public var assembled: String { slots.map(\.text).joined(separator: "-") }
        public var canonical: String { Phrase.normalise(assembled) }
        public var strength: Strength { PhraseWords.strength(self) }
    }

    // ---- strength ----------------------------------------------------------------

    public enum Problem: String { case tooWeak = "too-weak", emptySlot = "empty-slot", shortWord = "short-word" }

    public struct Strength: Equatable {
        public let bits: Double
        public let randomKept: Int
        public let problems: [Problem]
        public var ok: Bool { problems.isEmpty }
        /// How full the meter is, 0…1.
        public var fraction: Double { min(1, max(0, bits / floorBits)) }
    }

    /// log2(C(d, k)) as a sum of ratios; no factorials, so no overflow.
    static func log2Choose(_ d: Int, _ k: Int) -> Double {
        guard k > 0 else { return 0 }
        var sum = 0.0
        for i in 1...k { sum += log2(Double(d - k + i) / Double(i)) }
        return sum
    }

    /// "Three letters" means three Unicode letters or digits; dashes and
    /// punctuation don't count, so "!!!" and "a-b" are too short while
    /// "t-shirt" is fine (JS's [\p{L}\p{N}] with the u flag).
    static func letterDigitCount(_ text: String) -> Int {
        text.unicodeScalars.filter { s in
            switch s.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber:
                return true
            default:
                return false
            }
        }.count
    }

    public static func strength(_ state: State) -> Strength {
        let k = state.slots.filter(\.random).count
        let d = max(state.drawn, k)
        let bits = k == 0 ? 0 : wordBits * Double(k) - log2Choose(d, k)
        var problems: [Problem] = []
        if bits < floorBits { problems.append(.tooWeak) }
        var empty = false
        var short = false
        for slot in state.slots {
            let norm = Phrase.normalise(slot.text)
            if norm.isEmpty { empty = true } else if letterDigitCount(norm) < minWordLength { short = true }
        }
        if empty { problems.append(.emptySlot) }
        if short { problems.append(.shortWord) }
        return Strength(bits: bits, randomKept: k, problems: problems)
    }
}
