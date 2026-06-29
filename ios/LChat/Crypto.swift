import Foundation
import CryptoKit

// All message/attachment encryption happens on-device with the group's AES-GCM
// key, which lives only in the invite link's #fragment. The server sees nothing
// but the opaque blobs produced here — the exact same contract as web/static/
// crypto.js, and the wire format is byte-identical:
//
//   blob = iv(12) || ciphertext || tag(16)
//
// WebCrypto's AES-GCM output is ciphertext||tag and crypto.js prepends the IV,
// which is precisely CryptoKit's `AES.GCM.SealedBox.combined` (nonce||ct||tag).
// So blobs round-trip in both directions without any custom framing.

enum CryptoError: Error {
    case badKey
    case badBlob
    case sealFailed
}

struct GroupKey {
    private let key: SymmetricKey

    /// Imports a 256-bit key from the base64url string carried in `#k=…`.
    init(base64url: String) throws {
        guard let raw = Data(base64urlEncoded: base64url), raw.count == 32 else {
            throw CryptoError.badKey
        }
        key = SymmetricKey(data: raw)
    }

    // MARK: JSON payloads (chat messages)

    func decryptJSON<T: Decodable>(_ type: T.Type, blob: String) throws -> T {
        let data = try decrypt(base64urlBlob: blob)
        return try JSONDecoder().decode(T.self, from: data)
    }

    func encryptJSON<T: Encodable>(_ value: T) throws -> String {
        let data = try JSONEncoder().encode(value)
        return try encrypt(data).base64urlEncodedString()
    }

    // MARK: Binary payloads (attachments)

    /// Decrypts raw `iv||ct||tag` bytes (attachment downloads are octet-stream,
    /// not base64).
    func decryptBytes(_ combined: Data) throws -> Data {
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            return try AES.GCM.open(box, using: key)
        } catch {
            throw CryptoError.badBlob
        }
    }

    /// Encrypts raw bytes to `iv||ct||tag` for upload.
    func encryptBytes(_ plaintext: Data) throws -> Data {
        try encrypt(plaintext)
    }

    // MARK: Internals

    private func decrypt(base64urlBlob: String) throws -> Data {
        guard let combined = Data(base64urlEncoded: base64urlBlob) else {
            throw CryptoError.badBlob
        }
        return try decryptBytes(combined)
    }

    private func encrypt(_ plaintext: Data) throws -> Data {
        // seal() picks a fresh random 12-byte nonce — exactly what the web does.
        let box = try AES.GCM.seal(plaintext, using: key)
        guard let combined = box.combined else { throw CryptoError.sealFailed }
        return combined
    }
}

extension Data {
    /// Decodes base64url (`-`/`_`, no padding), the encoding crypto.js uses.
    init?(base64urlEncoded s: String) {
        var str = s.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while str.count % 4 != 0 { str += "=" }
        self.init(base64Encoded: str)
    }

    func base64urlEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
