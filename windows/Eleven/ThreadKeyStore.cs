using System.Text.Json;
using System.Text.Json.Serialization;
using Eleven.Core;
using Windows.Security.Credentials;

namespace Eleven;

// Parks each thread's AES key + decrypted title so an inbound WNS push (which carries
// only ciphertext + a thread id, never plaintext) can be decrypted on-device by the
// background activator — the Windows analog of iOS SharedThreadKeys, consumed by the
// LChatNSE extension. Keys are secrets, so they live in the Credential Locker, keyed
// by thread id. Set from WorkspaceLoader as it unwraps; read by PushManager.
public sealed class ThreadKeyStore : IThreadKeyStore
{
    private const string Resource = "com.eleven.threadkeys";

    public void Save(string threadId, ParkedThreadKey entry)
    {
        var vault = new PasswordVault();
        try { vault.Remove(vault.Retrieve(Resource, threadId)); } catch { /* not present */ }
        var stored = new Stored(Base64Url.Encode(entry.Key), entry.Title, entry.Origin, entry.Group);
        vault.Add(new PasswordCredential(Resource, threadId, JsonSerializer.Serialize(stored)));
    }

    /// Look up a parked key for a pushed thread id (used by the push background task).
    public ParkedThreadKey? Lookup(string threadId)
    {
        var vault = new PasswordVault();
        try
        {
            var c = vault.Retrieve(Resource, threadId);
            c.RetrievePassword();
            var s = JsonSerializer.Deserialize<Stored>(c.Password);
            return s is null ? null : new ParkedThreadKey(Base64Url.Decode(s.KeyB64), s.Title, s.Origin, s.Group);
        }
        catch { return null; }
    }

    private sealed record Stored(
        [property: JsonPropertyName("k")] string KeyB64,
        [property: JsonPropertyName("t")] string Title,
        [property: JsonPropertyName("o")] string Origin,
        [property: JsonPropertyName("g")] bool Group);
}
