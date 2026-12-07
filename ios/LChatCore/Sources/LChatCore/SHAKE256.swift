import Foundation

// 🤖 SHAKE256 (FIPS 202): the one primitive PQSealV2 needs that CryptoKit
// doesn't have. MLKEM1024-P384 expands a box key's 32-byte seed with it into
// the ML-KEM-1024 seed and the P-384 scalar (PQSealV2.swift). This is the
// textbook Keccak-f[1600] sponge (rate 136 bytes, domain byte 0x1F), written
// for reading rather than speed: it only ever runs over 32 bytes of input.
// SHAKE256Tests pins it to FIPS 202 answers, and checks the same sponge with
// SHA-3's domain byte against CryptoKit's SHA3_256 over many lengths.
struct SHAKE256 {
    private var state = [UInt64](repeating: 0, count: 25)
    private var block = [UInt8]()     // squeezed bytes not yet handed out
    static let rate = 136

    /// Absorbs `input` and pads with `domain` (0x1F for SHAKE, 0x06 for SHA-3).
    init(_ input: Data, domain: UInt8 = 0x1F) {
        var bytes = [UInt8](input)
        bytes.append(domain)
        while bytes.count % Self.rate != 0 { bytes.append(0) }
        bytes[bytes.count - 1] |= 0x80
        for offset in stride(from: 0, to: bytes.count, by: Self.rate) {
            for lane in 0 ..< Self.rate / 8 {
                var word: UInt64 = 0
                for b in 0 ..< 8 { word |= UInt64(bytes[offset + lane * 8 + b]) << (8 * UInt64(b)) }
                state[lane] ^= word
            }
            Self.permute(&state)
        }
        block = squeezeBlock()
    }

    /// The next `count` bytes of output.
    mutating func read(_ count: Int) -> Data {
        var out = Data(capacity: count)
        while out.count < count {
            if block.isEmpty {
                Self.permute(&state)
                block = squeezeBlock()
            }
            let take = min(count - out.count, block.count)
            out.append(contentsOf: block.prefix(take))
            block.removeFirst(take)
        }
        return out
    }

    private func squeezeBlock() -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(Self.rate)
        for lane in 0 ..< Self.rate / 8 {
            for b in 0 ..< 8 { out.append(UInt8(truncatingIfNeeded: state[lane] >> (8 * UInt64(b)))) }
        }
        return out
    }

    private static let roundConstants: [UInt64] = [
        0x0000_0000_0000_0001, 0x0000_0000_0000_8082, 0x8000_0000_0000_808A, 0x8000_0000_8000_8000,
        0x0000_0000_0000_808B, 0x0000_0000_8000_0001, 0x8000_0000_8000_8081, 0x8000_0000_0000_8009,
        0x0000_0000_0000_008A, 0x0000_0000_0000_0088, 0x0000_0000_8000_8009, 0x0000_0000_8000_000A,
        0x0000_0000_8000_808B, 0x8000_0000_0000_008B, 0x8000_0000_0000_8089, 0x8000_0000_0000_8003,
        0x8000_0000_0000_8002, 0x8000_0000_0000_0080, 0x0000_0000_0000_800A, 0x8000_0000_8000_000A,
        0x8000_0000_8000_8081, 0x8000_0000_0000_8080, 0x0000_0000_8000_0001, 0x8000_0000_8000_8008,
    ]
    // ρ rotation amounts and π lane order, walked as one cycle from lane 1.
    private static let rotations: [UInt64] = [1, 3, 6, 10, 15, 21, 28, 36, 45, 55, 2, 14,
                                              27, 41, 56, 8, 25, 43, 62, 18, 39, 61, 20, 44]
    private static let piLanes = [10, 7, 11, 17, 18, 3, 5, 16, 8, 21, 24, 4,
                                  15, 23, 19, 13, 12, 2, 20, 14, 22, 9, 6, 1]

    private static func rotl(_ x: UInt64, _ n: UInt64) -> UInt64 { (x << n) | (x >> (64 - n)) }

    static func permute(_ a: inout [UInt64]) {
        var c = [UInt64](repeating: 0, count: 5)
        for round in 0 ..< 24 {
            // θ
            for x in 0 ..< 5 { c[x] = a[x] ^ a[x + 5] ^ a[x + 10] ^ a[x + 15] ^ a[x + 20] }
            for x in 0 ..< 5 {
                let d = c[(x + 4) % 5] ^ rotl(c[(x + 1) % 5], 1)
                for y in stride(from: 0, to: 25, by: 5) { a[y + x] ^= d }
            }
            // ρ and π
            var carried = a[1]
            for i in 0 ..< 24 {
                let lane = piLanes[i]
                let next = a[lane]
                a[lane] = rotl(carried, rotations[i])
                carried = next
            }
            // χ
            for y in stride(from: 0, to: 25, by: 5) {
                for x in 0 ..< 5 { c[x] = a[y + x] }
                for x in 0 ..< 5 { a[y + x] ^= ~c[(x + 1) % 5] & c[(x + 2) % 5] }
            }
            // ι
            a[0] ^= roundConstants[round]
        }
    }
}
