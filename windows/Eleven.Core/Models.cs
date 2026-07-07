using System.Text.Json.Serialization;

namespace Eleven.Core;

// A saved instance (workspace) on this device. Identity is per-instance: each gets
// its own ECDH P-256 keypair. The PRIVATE key is the load-bearing secret, so the
// whole record lives in the Windows Credential Locker (CredentialStore) — never in
// plain settings. `UserPriv` feeds the native ECIES unwrap (Crypto.cs) to open
// per-thread keys for the sidebar; it is NEVER handed to a WebView2, which only ever
// receives a single already-unwrapped thread key. Mirrors ios/LChat Models.swift.
public sealed class SavedInstance
{
    [JsonPropertyName("origin")] public string Origin { get; set; } = "";        // scheme://host[:port]
    [JsonPropertyName("deviceToken")] public string DeviceToken { get; set; } = ""; // transport auth (NOT a key)
    [JsonPropertyName("screenName")] public string ScreenName { get; set; } = "";  // our display name here
    [JsonPropertyName("userPub")] public string UserPub { get; set; } = "";        // base64url uncompressed P-256 public
    [JsonPropertyName("userPriv")] public string UserPriv { get; set; } = "";      // base64url PKCS#8 private — secret
    [JsonPropertyName("myUserId")] public string MyUserId { get; set; } = "";      // roster user_id, resolved on first load
    [JsonPropertyName("groupName")] public string GroupName { get; set; } = "";    // cached instance name for the rail

    // One identity per instance per device (v1). The origin is the stable handle.
    [JsonIgnore] public string Id => Origin;
    [JsonIgnore] public Uri? BaseUri => Uri.TryCreate(Origin, UriKind.Absolute, out var u) ? u : null;

    /// A human label for the switcher until the real group name loads.
    [JsonIgnore] public string DisplayName => string.IsNullOrEmpty(GroupName) ? (BaseUri?.Host ?? "lchat") : GroupName;

    /// The server's host (dropping a leading www.), for the switcher subtitle.
    [JsonIgnore]
    public string HostLabel
    {
        get
        {
            var h = BaseUri?.Host ?? Origin;
            return h.StartsWith("www.", StringComparison.Ordinal) ? h[4..] : h;
        }
    }
}

// ---- server JSON (opaque blobs only; the server can't read or unwrap any of it) ----

public sealed class ServerThread
{
    [JsonPropertyName("id")] public string Id { get; set; } = "";
    [JsonPropertyName("kind")] public string Kind { get; set; } = ""; // "self" | "dm" | "group"
    [JsonPropertyName("name_blob")] public string? NameBlob { get; set; }
    [JsonPropertyName("created_at")] public long? CreatedAt { get; set; }
    [JsonPropertyName("wrapped")] public string? Wrapped { get; set; } // our thread key, wrapped to our pubkey
    [JsonPropertyName("members")] public List<string>? Members { get; set; }
    [JsonPropertyName("last_blob")] public string? LastBlob { get; set; }
    [JsonPropertyName("last_at")] public long? LastAt { get; set; }
    [JsonPropertyName("avatar")] public string? Avatar { get; set; }
    [JsonPropertyName("pinned")] public bool? Pinned { get; set; }
    [JsonPropertyName("hidden")] public bool? Hidden { get; set; }
}

public sealed class RosterEntry
{
    [JsonPropertyName("user_id")] public string UserId { get; set; } = "";
    [JsonPropertyName("label")] public string Label { get; set; } = "";      // display name; decrypted from label_blob
    [JsonPropertyName("label_blob")] public string? LabelBlob { get; set; }  // name encrypted under the instance key
    [JsonPropertyName("public_key")] public string PublicKey { get; set; } = "";
    [JsonPropertyName("avatar")] public string? Avatar { get; set; }
    [JsonPropertyName("is_agent")] public bool? IsAgentRaw { get; set; }

    [JsonIgnore] public bool IsAgent => IsAgentRaw ?? false;
}

// GET /api/messages row (used only to count unread; the feed is rendered by the
// WebView2 embed). Opaque to the server.
public sealed class ServerMessage
{
    [JsonPropertyName("id")] public long Id { get; set; }
    [JsonPropertyName("created_at")] public long CreatedAt { get; set; }
    [JsonPropertyName("blob")] public string Blob { get; set; } = "";
}

// ---- decrypted payloads (native decrypts only previews + group/thread names) ----

// The decrypted message body — same shape chat.js builds before encrypt(). Native
// needs name/text/attachments for the sidebar preview, and uid (the sender's user
// id, carried inside the ciphertext) to spot our own messages.
public sealed class MessagePayload
{
    [JsonPropertyName("uid")] public string? Uid { get; set; }
    [JsonPropertyName("name")] public string? Name { get; set; }
    [JsonPropertyName("text")] public string? Text { get; set; }
    [JsonPropertyName("attachments")] public List<Attachment>? Attachments { get; set; }
}

public sealed class Attachment
{
    [JsonPropertyName("id")] public string Id { get; set; } = "";
    [JsonPropertyName("name")] public string? Name { get; set; }
    [JsonPropertyName("type")] public string? Type { get; set; }

    [JsonIgnore] public bool IsImage => Type?.StartsWith("image/", StringComparison.Ordinal) ?? false;
}

// A group's encrypted name payload (thread.name_blob → this). Also the shape we
// encrypt when creating a group ({name}).
public sealed class GroupNamePayload
{
    [JsonPropertyName("name")] public string? Name { get; set; }
}

// A self-thread's encrypted name payload: a mini-app thread (To-do, Reminders, …)
// carries the app id and, for newer web clients, its display title.
public sealed class AppThreadPayload
{
    [JsonPropertyName("app")] public string? App { get; set; }
    [JsonPropertyName("title")] public string? Title { get; set; }
}

// ---- sidebar view model ----

// Where a native avatar circle fetches its photo: the encrypted blob id plus the
// AES key to open it — the instance key for a member's profile photo, the thread
// key for a group photo — and the transport bits to reach /api/blob. Pure data;
// AvatarLoader turns it into an image. Mirrors avatarFor/threadAvatarFor in chat.js.
public sealed record AvatarSource(string BlobId, string KeyB64, Uri BaseUri, string Token);

// One row in the native thread sidebar — fully decrypted, ready to render.
public sealed record Thread
{
    public required string Id { get; init; }
    public required string Kind { get; init; }        // "self" | "dm" | "group"
    public required string Title { get; init; }        // "Notes" / the other person / the group name
    public string Preview { get; init; } = "";         // last-message snippet
    public long LastAt { get; init; }                  // seconds; drives ordering + relative time
    public bool Unread { get; init; }
    public bool Pinned { get; init; }
    public bool Hidden { get; init; }                  // user "closed" this chat
    public IReadOnlyList<string> Members { get; init; } = [];
    public required string ThreadKeyB64 { get; init; } // unwrapped — handed to the WebView2 feed
    public AvatarSource? Avatar { get; init; }
}

public static class Preview
{
    // A one-line snippet for the sidebar: "Name: text" in groups, just text in DMs —
    // mirrors previewText in web/static/chat.js and ios/LChat Models.swift.
    public static string Text(string kind, MessagePayload payload)
    {
        var body = System.Text.RegularExpressions.Regex
            .Replace(payload.Text ?? "", "\\s+", " ")
            .Trim();
        if (body.Length == 0 && payload.Attachments is { Count: > 0 }) body = "📷 Photo";
        if (kind == "group" && !string.IsNullOrEmpty(payload.Name)) return $"{payload.Name}: {body}";
        return body;
    }
}
