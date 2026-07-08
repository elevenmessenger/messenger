using System.Security.Cryptography;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;

namespace Eleven.Core;

// All message/attachment encryption happens on-device with per-thread AES-GCM keys;
// the server only ever sees the opaque blobs produced here. This is a byte-for-byte
// port of the *identity* crypto — the same contract as web/static/crypto.js and
// ios/LChat/Crypto.swift. The wire format is identical in all three:
//
//   blob = iv(12) || ciphertext || tag(16)
//
// WebCrypto's AES-GCM output is ciphertext||tag with the IV prepended by crypto.js;
// CryptoKit's SealedBox.combined is nonce||ct||tag; .NET's AesGcm keeps ct and tag
// separate, so we concatenate/split around the 12-byte IV to match exactly.
//
// Only the identity crypto lives here (ECIES key-unwrap + AES-GCM for sidebar
// previews/titles/labels/avatars, and thread creation). All *message-content* crypto
// stays single-sourced in chat.js, reached through the WebView2 embed feed.

public sealed class CryptoException(string message) : Exception(message);

// A shared AES-256-GCM key: a thread key, the per-instance key, or a group key.
// Encrypts/decrypts JSON payloads, bare JSON strings (screen names), and raw bytes
// (attachments/avatars) — the three shapes web/static/crypto.js produces.
public sealed class GroupKey
{
    private const int NonceSize = 12; // 96-bit IV, matching WebCrypto/CryptoKit
    private const int TagSize = 16;   // 128-bit GCM tag

    // JSON.stringify-compatible: compact, insertion order, raw UTF-8 (no \uXXXX or
    // HTML escaping), and null-valued optional fields omitted (chat.js never emits
    // them). What matters for interop is the exact plaintext bytes we (en/de)crypt.
    internal static readonly JsonSerializerOptions Json = new()
    {
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
        DefaultIgnoreCondition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull,
    };

    private readonly byte[] _key;

    public GroupKey(byte[] rawKey)
    {
        if (rawKey.Length != 32) throw new CryptoException("bad key");
        _key = rawKey;
    }

    /// Imports a 32-byte key from a base64url string.
    public static GroupKey FromBase64Url(string b64) => new(Base64Url.Decode(b64));

    /// The raw 32-byte key material (e.g. to hand a WebView2 embed feed).
    public string ToBase64Url() => Base64Url.Encode(_key);

    // MARK: raw bytes (attachments / avatars) — no JSON

    /// Encrypts raw bytes to combined `iv || ct || tag`.
    public byte[] EncryptBytes(ReadOnlySpan<byte> plaintext)
    {
        Span<byte> nonce = stackalloc byte[NonceSize];
        RandomNumberGenerator.Fill(nonce); // fresh random IV, exactly like seal()/WebCrypto
        var outBuf = new byte[NonceSize + plaintext.Length + TagSize];
        nonce.CopyTo(outBuf);
        var ct = outBuf.AsSpan(NonceSize, plaintext.Length);
        var tag = outBuf.AsSpan(NonceSize + plaintext.Length, TagSize);
        using var gcm = new AesGcm(_key, TagSize);
        gcm.Encrypt(nonce, plaintext, ct, tag);
        return outBuf;
    }

    /// Decrypts combined `iv || ct || tag` bytes.
    public byte[] DecryptBytes(ReadOnlySpan<byte> combined)
    {
        if (combined.Length < NonceSize + TagSize) throw new CryptoException("bad blob");
        var nonce = combined[..NonceSize];
        var tag = combined[^TagSize..];
        var ct = combined[NonceSize..^TagSize];
        var pt = new byte[ct.Length];
        using var gcm = new AesGcm(_key, TagSize);
        try
        {
            gcm.Decrypt(nonce, ct, tag, pt);
        }
        catch (CryptographicException)
        {
            throw new CryptoException("decrypt failed");
        }
        return pt;
    }

    // MARK: base64url blobs

    public byte[] DecryptBlob(string blob) => DecryptBytes(Base64Url.Decode(blob));
    public string EncryptToBlob(ReadOnlySpan<byte> plaintext) => Base64Url.Encode(EncryptBytes(plaintext));

    // MARK: JSON payloads (message previews, group names)

    public T DecryptJson<T>(string blob)
    {
        var v = JsonSerializer.Deserialize<T>(DecryptBlob(blob), Json);
        return v ?? throw new CryptoException("bad json payload");
    }

    public string EncryptJson<T>(T value) =>
        EncryptToBlob(JsonSerializer.SerializeToUtf8Bytes(value, Json));

    /// Decrypts a blob whose plaintext is a bare JSON string — how the web encrypts
    /// screen names (`encrypt(instanceKey, name)` → JSON.stringify("Name")).
    public string DecryptString(string blob)
    {
        var s = JsonSerializer.Deserialize<string>(DecryptBlob(blob), Json);
        return s ?? throw new CryptoException("bad string payload");
    }

    /// Encrypts a bare string as a JSON string (for POST /api/label).
    public string EncryptString(string s) =>
        EncryptToBlob(JsonSerializer.SerializeToUtf8Bytes(s, Json));
}

// ECIES key-wrap, byte-compatible with web/static/crypto.js wrapThreadKey/
// unwrapThreadKey and ios/LChat/Crypto.swift `ECIES`.
//
// Each thread (and the per-instance key) has its own AES key, wrapped to each
// member's user public key. A wrapped blob is, base64url-encoded:
//
//   ephPub(65) || iv(12) || ciphertext || tag(16)
//
// where ephPub is an ephemeral P-256 public point (uncompressed / SEC1 `04||X||Y`).
// We recover the AES key with the user *private* key (PKCS#8): ECDH against ephPub
// giving the raw shared X coordinate, then HKDF-SHA256(salt = empty, info =
// "lchat-thread-wrap") to the same AES-GCM key the web derived, then AES-GCM-open.
// The web uses the same "lchat-thread-wrap" info for both thread keys and the
// instance key, so this one path covers both.
public static class Ecies
{
    private static readonly byte[] Info = Encoding.UTF8.GetBytes("lchat-thread-wrap");
    private const int PointSize = 65; // uncompressed P-256 point: 0x04 || X(32) || Y(32)

    /// A fresh random 256-bit AES key (for a new thread).
    public static byte[] RandomAesKey() => RandomNumberGenerator.GetBytes(32);

    /// Generates a user identity keypair. Returns (publicKey, privateKey) as base64url
    /// — public = uncompressed SEC1 point (65 bytes, WebCrypto `raw`); private = PKCS#8
    /// DER (WebCrypto `pkcs8`). Matches crypto.js `generateUserKeypair`. (Native join
    /// normally delegates to join.js in the webview; this is here for tests/parity.)
    public static (string publicKey, string privateKey) GenerateUserKeypair()
    {
        using var ec = ECDiffieHellman.Create(ECCurve.NamedCurves.nistP256);
        return (Base64Url.Encode(ExportUncompressedPoint(ec)), Base64Url.Encode(ec.ExportPkcs8PrivateKey()));
    }

    /// Wraps a raw 32-byte AES key to a recipient's user public key (base64url
    /// uncompressed point), producing the base64url blob `ephPub(65) || iv(12) ||
    /// ct || tag`. Used when starting a chat: the new key is wrapped to each member.
    public static string Wrap(byte[] rawKey, string recipientPubB64)
    {
        if (rawKey.Length != 32) throw new CryptoException("bad wrap");
        using var recipient = ImportPublicKey(Base64Url.Decode(recipientPubB64));
        using var eph = ECDiffieHellman.Create(ECCurve.NamedCurves.nistP256);
        byte[] aesKey = DeriveAesKey(eph, recipient.PublicKey);
        byte[] sealedBox = new GroupKey(aesKey).EncryptBytes(rawKey); // iv || ct || tag
        byte[] ephPub = ExportUncompressedPoint(eph);                 // 65-byte point

        var outBuf = new byte[PointSize + sealedBox.Length];
        Buffer.BlockCopy(ephPub, 0, outBuf, 0, PointSize);
        Buffer.BlockCopy(sealedBox, 0, outBuf, PointSize, sealedBox.Length);
        return Base64Url.Encode(outBuf);
    }

    /// Unwraps a wrapped-key blob (base64url) with a user private key (base64url
    /// PKCS#8), returning the 32-byte raw AES key.
    public static byte[] Unwrap(string wrappedB64, string privPkcs8B64)
    {
        byte[] blob = Base64Url.Decode(wrappedB64);
        if (blob.Length <= PointSize + 12) throw new CryptoException("bad wrap");
        var ephPubRaw = blob.AsSpan(0, PointSize).ToArray();
        var sealedBox = blob.AsSpan(PointSize).ToArray(); // iv || ct || tag

        using var priv = ImportPrivateKey(Base64Url.Decode(privPkcs8B64));
        using var ephPub = ImportPublicKey(ephPubRaw);
        byte[] aesKey = DeriveAesKey(priv, ephPub.PublicKey);
        byte[] raw = new GroupKey(aesKey).DecryptBytes(sealedBox);
        if (raw.Length != 32) throw new CryptoException("bad wrap");
        return raw;
    }

    // ECDH → HKDF, the shared derivation both wrap and unwrap use. Critically, the
    // ECDH step returns the *raw* shared X coordinate (DeriveRawSecretAgreement),
    // matching WebCrypto's deriveBits — NOT DeriveKeyFromHash, which would hash it.
    private static byte[] DeriveAesKey(ECDiffieHellman self, ECDiffieHellmanPublicKey other)
    {
        byte[] shared = self.DeriveRawSecretAgreement(other);
        return HKDF.DeriveKey(HashAlgorithmName.SHA256, shared, outputLength: 32,
            salt: Array.Empty<byte>(), info: Info);
    }

    private static ECDiffieHellman ImportPublicKey(byte[] uncompressed)
    {
        if (uncompressed.Length != PointSize || uncompressed[0] != 0x04)
            throw new CryptoException("bad point");
        var prm = new ECParameters
        {
            Curve = ECCurve.NamedCurves.nistP256,
            Q = new ECPoint
            {
                X = uncompressed.AsSpan(1, 32).ToArray(),
                Y = uncompressed.AsSpan(33, 32).ToArray(),
            },
        };
        return ECDiffieHellman.Create(prm);
    }

    private static ECDiffieHellman ImportPrivateKey(byte[] pkcs8)
    {
        var ec = ECDiffieHellman.Create();
        try
        {
            ec.ImportPkcs8PrivateKey(pkcs8, out _);
        }
        catch (CryptographicException)
        {
            ec.Dispose();
            throw new CryptoException("bad private key");
        }
        return ec;
    }

    private static byte[] ExportUncompressedPoint(ECDiffieHellman ec)
    {
        var q = ec.ExportParameters(includePrivateParameters: false).Q;
        var outBuf = new byte[PointSize];
        outBuf[0] = 0x04;
        CopyRightAligned(q.X!, outBuf, 1, 32);
        CopyRightAligned(q.Y!, outBuf, 33, 32);
        return outBuf;
    }

    // P-256 coordinates are 32-byte big-endian; left-pad defensively in case a
    // leading zero byte was trimmed.
    private static void CopyRightAligned(byte[] src, byte[] dst, int offset, int size)
    {
        if (src.Length > size) throw new CryptoException("oversized coordinate");
        Buffer.BlockCopy(src, 0, dst, offset + (size - src.Length), src.Length);
    }
}
