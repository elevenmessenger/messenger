namespace Eleven.Core;

// base64url (RFC 4648, unpadded) — the single encoding crypto.js uses for every
// key, blob, id, and wire field. `-`/`_` instead of `+`/`/`, no `=` padding. Mirrors
// the helpers in web/static/crypto.js and the Data extension in ios/LChat/Crypto.swift.
public static class Base64Url
{
    public static string Encode(ReadOnlySpan<byte> bytes) =>
        Convert.ToBase64String(bytes).Replace('+', '-').Replace('/', '_').TrimEnd('=');

    public static byte[] Decode(string s)
    {
        string t = s.Replace('-', '+').Replace('_', '/');
        // Re-pad to a multiple of 4 so Convert.FromBase64String accepts it.
        switch (t.Length % 4)
        {
            case 2: t += "=="; break;
            case 3: t += "="; break;
        }
        return Convert.FromBase64String(t);
    }
}
