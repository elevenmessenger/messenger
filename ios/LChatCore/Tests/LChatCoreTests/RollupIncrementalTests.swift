import XCTest
@testable import LChatCore

// 🤖 The live fold's fast paths against the slow, obviously-right versions
// they replaced. ChatFeedModel no longer re-sorts the list on every frame
// (foldOptimistic inserts by binary search) and skips the full reply-tally
// re-derivation when a change provably can't move it (rollup(_:claims:after:)).
// Both are only worth having if they are indistinguishable from the old
// behaviour, so this drives two lists in lockstep through seeded random
// sequences — the new fold + gated rollup, and the old sort-based fold + a
// full applyConverts/refreshReplyCounts after every step — and demands the
// two lists be identical after every operation.
final class RollupIncrementalTests: XCTestCase {
  typealias M = ChatFeedModel.Message

  // Seedable, so a failure reproduces (the system RNG isn't).
  struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
      state &+= 0x9E37_79B9_7F4A_7C15
      var z = state
      z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
      z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
      return z ^ (z >> 31)
    }
  }

  // foldOptimistic as it was before the binary-search rewrite: linear lookups
  // and a full sort on every upgrade and every new row.
  static func referenceFold(_ msg: M, pairCid: String?, pending: Bool, into list: inout [M]) {
    if !pending, let c = pairCid,
       let i = list.firstIndex(where: { $0.cid == c && $0.pending }) {
      var up = list[i]
      up.originID = up.viewID // the row keeps its identity (Message.viewID)
      up.id = msg.id
      up.at = msg.at
      up.pending = false
      up.slow = false
      up.cid = nil
      up.text = msg.text
      up.attachments = msg.attachments
      up.reply = msg.reply
      up.raw = msg.raw
      if !msg.reactions.isEmpty { up.reactions = msg.reactions }
      if msg.edited { up.edited = true }
      list[i] = up
      list.sort { $0.id < $1.id }
      return
    }
    if let i = list.firstIndex(where: { $0.id == msg.id }) {
      var m = msg
      if m.reactions.isEmpty { m.reactions = list[i].reactions }
      if !m.edited { m.edited = list[i].edited }
      if m.originID == nil { m.originID = list[i].originID }
      list[i] = m
    } else {
      list.append(msg)
      list.sort { $0.id < $1.id }
    }
  }

  static func fullRollup(_ list: inout [M], _ claims: [Int64: ChatFeedModel.ThreadConvert]) {
    ChatFeedModel.applyConverts(&list, claims)
    ChatFeedModel.refreshReplyCounts(&list)
  }

  func testIncrementalFoldAndRollupMatchFullRecompute() {
    var skips = 0, fullPasses = 0, midInserts = 0, upgrades = 0
    for seed in UInt64(1)...40 {
      var rng = SplitMix64(state: seed)
      var fast: [M] = []
      var ref: [M] = []
      var claims: [Int64: ChatFeedModel.ThreadConvert] = [:]
      var nextID: Int64 = 1000
      var used = Set<Int64>()
      var pendingSeq: Int64 = 0
      var inFlight: [String] = []      // cids sent but not yet echoed
      var sentCids: [Int64: String] = [:] // confirmed id → the cid it was sent under

      func roll(_ n: Int) -> Int { Int(rng.next() % UInt64(n)) }
      func freshID() -> Int64 { nextID += Int64(1 + roll(3)); used.insert(nextID); return nextID }
      // An unused id below the newest: an out-of-order arrival.
      func gapID() -> Int64? {
        for _ in 0..<8 {
          let id = Int64(1 + roll(Int(nextID)))
          if !used.contains(id) { used.insert(id); return id }
        }
        return nil
      }
      // nil, an inline quote, a thread reply to a loaded row, or a thread
      // reply whose root isn't loaded.
      func randomReply() -> ReplyRef? {
        switch roll(10) {
        case 0..<5: return nil
        case 5..<7:
          guard let t = fast.randomElement(using: &rng) else { return nil }
          return ReplyRef(id: t.id, name: t.name, snippet: "q")
        case 7..<9:
          guard let t = fast.randomElement(using: &rng) else { return nil }
          return ReplyRef(id: t.id, name: t.name, snippet: "q", thread: true)
        default:
          return ReplyRef(id: Int64(1 + roll(500)), thread: true)
        }
      }
      func message(_ id: Int64, reply: ReplyRef?, text: String) -> M {
        M(id: id, name: "n\(id % 5)", text: text, mine: id % 3 == 0, at: id,
          edited: false, reply: reply)
      }
      // One fold on both sides; the fast side rolls up through the gate.
      func fold(_ msg: M, pairCid: String?, pending: Bool) {
        let outcome = ChatFeedModel.foldOptimistic(msg, pairCid: pairCid, pending: pending,
                                                   into: &fast)
        if case .inserted(let i) = outcome {
          if i != fast.count - 1 { midInserts += 1 }
          if ChatFeedModel.insertIsInert(fast, at: i, claims: claims) { skips += 1 } else { fullPasses += 1 }
        } else {
          fullPasses += 1
        }
        if outcome == .upgraded { upgrades += 1 }
        ChatFeedModel.rollup(&fast, claims: claims, after: outcome.rollupChange)
        Self.referenceFold(msg, pairCid: pairCid, pending: pending, into: &ref)
        Self.fullRollup(&ref, claims)
      }

      for step in 0..<250 {
        switch roll(20) {
        case 0..<6: // a new message, newest of all
          let id = freshID()
          fold(message(id, reply: randomReply(), text: "t\(id)"), pairCid: nil, pending: false)
        case 6..<8: // an out-of-order arrival (history, a late frame)
          guard let id = gapID() else { continue }
          fold(message(id, reply: randomReply(), text: "t\(id)"), pairCid: nil, pending: false)
        case 8..<10: // a replay of a loaded row (re-pull / reconnect / echo)
          guard let t = fast.filter({ !$0.pending }).randomElement(using: &rng) else { continue }
          fold(message(t.id, reply: t.reply, text: t.text), pairCid: sentCids[t.id], pending: false)
        case 10..<12: // an optimistic send (synthetic pending id, sorts last)
          let id = (Int64(1) << 62) + pendingSeq
          let cid = "c\(seed)-\(pendingSeq)"
          pendingSeq += 1
          var m = message(id, reply: randomReply(), text: "mine\(id)")
          m.mine = true
          m.cid = cid
          m.pending = true
          m.sentAt = 42
          inFlight.append(cid)
          fold(m, pairCid: cid, pending: true)
        case 12..<14: // its echo — sometimes landing below rows already loaded
          guard !inFlight.isEmpty else { continue }
          let cid = inFlight.remove(at: roll(inFlight.count))
          guard let p = fast.first(where: { $0.cid == cid }) else { continue }
          let id = roll(3) == 0 ? (gapID() ?? freshID()) : freshID()
          sentCids[id] = cid
          var echo = message(id, reply: p.reply, text: p.text)
          echo.mine = true
          fold(echo, pairCid: cid, pending: false)
        case 14..<16: // a delete (plain row, root, reply or pending copy)
          guard !fast.isEmpty else { continue }
          let id = fast[roll(fast.count)].id
          var gone: [M] = []
          fast.removeAll { m in
            guard m.id == id else { return false }
            gone.append(m)
            return true
          }
          if gone.count == 1, gone[0].reply == nil, gone[0].movedTo == nil { skips += 1 } else { fullPasses += 1 }
          ChatFeedModel.rollup(&fast, claims: claims,
                               after: gone.count == 1 ? .removed(gone[0]) : .all)
          ref.removeAll { $0.id == id }
          Self.fullRollup(&ref, claims)
        case 16..<18: // a conversion of a loaded root's inline chain (or junk ids)
          guard let root = fast.randomElement(using: &rng) else { continue }
          var ids = ChatFeedModel.inlineChainIDs(in: fast, root: root.id)
          if ids.isEmpty || roll(4) == 0 {
            ids = (0..<(1 + roll(3))).compactMap { _ in fast.randomElement(using: &rng)?.id }
          }
          ChatFeedModel.claimConverts(&claims, root: root.id, ids: ids, at: freshID())
          ChatFeedModel.rollup(&fast, claims: claims, after: .all)
          Self.fullRollup(&ref, claims)
        default: // an edit: text only, one write, no rollup — as the model does it
          guard !fast.isEmpty else { continue }
          let id = fast[roll(fast.count)].id
          for i in fast.indices where fast[i].id == id {
            var m = fast[i]; m.text += "!"; m.edited = true; fast[i] = m
          }
          for i in ref.indices where ref[i].id == id {
            ref[i].text += "!"; ref[i].edited = true
          }
        }
        XCTAssertEqual(fast, ref, "seed \(seed) step \(step): fast fold diverged from the full recompute")
        XCTAssertEqual(fast.map(\.id), fast.map(\.id).sorted(), "seed \(seed) step \(step): list left unsorted")
        if fast != ref { return }
      }
    }
    // A gate that never opens (or never closes) would pass trivially.
    XCTAssertGreaterThan(skips, 0, "the rollup fast path never fired")
    XCTAssertGreaterThan(fullPasses, 0, "the full rollup never ran")
    XCTAssertGreaterThan(midInserts, 0, "no mid-list insert exercised")
    XCTAssertGreaterThan(upgrades, 0, "no echo upgrade exercised")
  }

  func testInsertNextToPendingTailDoesNotResort() {
    // A real message arriving while a send is in flight lands just above the
    // pending copy, and the gate skips the rollup for a plain message.
    var list: [M] = []
    ChatFeedModel.foldOptimistic(M(id: 10, name: "a", text: "a", mine: false, at: 1, edited: false),
                                 pairCid: nil, pending: false, into: &list)
    var p = M(id: 1 << 62, name: "me", text: "mine", mine: true, at: 2, edited: false)
    p.cid = "x"; p.pending = true
    ChatFeedModel.foldOptimistic(p, pairCid: "x", pending: true, into: &list)
    let outcome = ChatFeedModel.foldOptimistic(
      M(id: 20, name: "b", text: "b", mine: false, at: 3, edited: false),
      pairCid: nil, pending: false, into: &list)
    XCTAssertEqual(outcome, .inserted(1))
    XCTAssertEqual(list.map(\.id), [10, 20, 1 << 62])
    XCTAssertTrue(ChatFeedModel.insertIsInert(list, at: 1, claims: [:]))
  }
}
