using System.Text.Json;
using Eleven.Core;
using Xunit;

namespace Eleven.Tests;

// The cross-implementation gate: the C# identity crypto must decode the exact same
// vectors the web (crypto.js) produced and the Swift client (Crypto.swift) consumes.
// If any of these fail, the wire format drifted and threads/pushes stop opening on
// Windows — regenerate the fixtures (`node test/threadkey.test.mjs --emit`) and fix
// all three implementations in the same change.
public class CryptoVectorTests
{
    private static string VectorPath(string name) => Path.Combine(AppContext.BaseDirectory, "vectors", name);

    private static JsonElement Load(string name) =>
        JsonDocument.Parse(File.ReadAllText(VectorPath(name))).RootElement;

    [Fact]
    public void UnwrapsThreadKeyVector()
    {
        var v = Load("thread-key-vector.json");
        var got = Base64Url.Encode(Ecies.Unwrap(
            v.GetProperty("wrappedB64").GetString()!,
            v.GetProperty("privPkcs8B64").GetString()!));
        Assert.Equal(v.GetProperty("expectedThreadKeyB64").GetString(), got);
    }

    [Fact]
    public void DecryptsPushBlobVector()
    {
        var v = Load("push-blob-vector.json");
        var key = GroupKey.FromBase64Url(v.GetProperty("keyB64").GetString()!);
        var payload = key.DecryptJson<MessagePayload>(v.GetProperty("blob").GetString()!);
        Assert.Equal(v.GetProperty("expectName").GetString(), payload.Name);
        Assert.Equal(v.GetProperty("expectText").GetString(), payload.Text);
    }

    [Fact]
    public void WrapUnwrapRoundTrips()
    {
        var (pub, priv) = Ecies.GenerateUserKeypair();
        var raw = Ecies.RandomAesKey();
        var wrapped = Ecies.Wrap(raw, pub);
        Assert.Equal(raw, Ecies.Unwrap(wrapped, priv));
    }

    [Fact]
    public void WrapToKnownWebKeyUnwrapsInCSharp()
    {
        // The vector's pubRawB64 + privPkcs8B64 are a matched WebCrypto keypair. A
        // fresh C# wrap to that (web) public key must open with that (web) private key.
        var v = Load("thread-key-vector.json");
        var raw = Ecies.RandomAesKey();
        var wrapped = Ecies.Wrap(raw, v.GetProperty("pubRawB64").GetString()!);
        Assert.Equal(raw, Ecies.Unwrap(wrapped, v.GetProperty("privPkcs8B64").GetString()!));
    }

    [Fact]
    public void GroupKeyRoundTripsJsonStringAndBytes()
    {
        var key = new GroupKey(Ecies.RandomAesKey());

        var blob = key.EncryptJson(new GroupNamePayload { Name = "Weekend plans 🎉" });
        Assert.Equal("Weekend plans 🎉", key.DecryptJson<GroupNamePayload>(blob).Name);

        Assert.Equal("Alice", key.DecryptString(key.EncryptString("Alice")));

        var bytes = new byte[] { 0, 1, 2, 250, 251, 252, 255 };
        Assert.Equal(bytes, key.DecryptBytes(key.EncryptBytes(bytes)));
    }
}

public class InviteLinkTests
{
    [Fact]
    public void ParsesHttpsJoinLink()
    {
        var r = InviteLink.ParseJoinLink("https://chat.example.com/join/join#e1.ABCDEF");
        Assert.NotNull(r);
        Assert.Equal("https://chat.example.com", r!.Value.Origin);
    }

    [Fact]
    public void KeepsPortInOrigin()
    {
        var r = InviteLink.ParseJoinLink("http://localhost:8080/join/join#e1.ABC");
        Assert.Equal("http://localhost:8080", r!.Value.Origin);
    }

    [Fact]
    public void RejectsLegacyKFragment()
    {
        Assert.Null(InviteLink.ParseJoinLink("https://host/join/x#k=deadbeef"));
    }

    [Fact]
    public void RejectsMissingFragment()
    {
        Assert.Null(InviteLink.ParseJoinLink("https://host/join/x"));
    }

    [Fact]
    public void ExtractsLinkFromCustomScheme()
    {
        var link = InviteLink.FromOpenedUrl("elevenmessenger://add?url=https%3A%2F%2Fhost%2Fjoin%2Fjoin%23e1.ABC");
        Assert.Equal("https://host/join/join#e1.ABC", link);
    }

    [Fact]
    public void PassesThroughRawHttpsUrl()
    {
        var link = InviteLink.FromOpenedUrl("https://host/join/join#e1.ABC");
        Assert.Equal("https://host/join/join#e1.ABC", link);
    }
}
