using System.Net.Http.Json;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Eleven.Core;

// Thin REST client for the lchat HTTP API — the portable port of ios/LChat/
// LChatAPI.swift. Every data endpoint is token-gated; the device token rides in the
// query string (GET) or JSON body (POST), exactly as the web client sends it (there
// is no Authorization-header path for participant auth). The server only ever sees
// ciphertext, opaque blob ids, and wrapped key blobs it cannot open.
//
// The live message stream (/ws) and message send/react/edit are handled inside the
// WebView2 embed feed (shell.js), NOT here — this client covers identity, roster,
// threads, keys, blobs, and the unread cursor.
public sealed class LChatApi(Uri baseUri, string token, HttpClient? http = null)
{
    private readonly HttpClient _http = http ?? Shared;
    private static readonly HttpClient Shared = new();

    private static readonly JsonSerializerOptions Json = new()
    {
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
    };

    public Uri BaseUri => baseUri;
    public string Token => token;

    // MARK: identity / roster

    /// Registers (idempotently) this device's user public key in the roster.
    public Task EnsurePubkeyAsync(string publicKey) =>
        PostAsync("/api/pubkey", new { token, public_key = publicKey });

    public async Task<List<RosterEntry>> RosterAsync()
    {
        var r = await GetAsync<RosterResp>("/api/roster");
        return r?.Roster ?? [];
    }

    // MARK: threads / keys

    public async Task<List<ServerThread>> ThreadsAsync()
    {
        var r = await GetAsync<ThreadsResp>("/api/threads");
        return r?.Threads ?? [];
    }

    /// The caller's wrapped instance key (for member avatars), or null if not granted.
    public async Task<string?> InstanceKeyWrappedAsync()
    {
        var r = await GetAsync<InstanceKeyResp>("/api/instance-key");
        return string.IsNullOrEmpty(r?.Wrapped) ? null : r!.Wrapped;
    }

    /// Messages in a thread after a cursor id — used to count unread (the feed itself
    /// is rendered by the WebView2 embed).
    public async Task<List<ServerMessage>> MessagesAsync(string thread, long after)
    {
        var r = await GetAsync<MessagesResp>("/api/messages",
            ("thread", thread), ("after", after.ToString()));
        return r?.Messages ?? [];
    }

    /// Creates a thread (self/dm/group) with the per-member wrapped keys. Returns the
    /// new (or, for a deduped DM, existing) thread id. members = [{user_id, wrapped}].
    public async Task<string?> CreateThreadAsync(string kind, string nameBlob, IEnumerable<ThreadMemberKey> members)
    {
        var body = new { token, kind, name_blob = nameBlob, members };
        var r = await PostAsync<CreateThreadResp>("/api/threads", body);
        return r?.ThreadId;
    }

    /// Pin/unpin a chat for this user (server-synced across their devices).
    public Task SetPinnedAsync(string thread, bool pinned) =>
        PostAsync($"/api/threads/{Uri.EscapeDataString(thread)}/pinned", new { token, pinned });

    /// Close (hidden=true) / reopen (hidden=false) a chat for this user.
    public Task SetHiddenAsync(string thread, bool hidden) =>
        PostAsync($"/api/threads/{Uri.EscapeDataString(thread)}/hidden", new { token, hidden });

    /// Publish our own display name, encrypted under the instance key.
    public Task SetLabelAsync(string labelBlob) =>
        PostAsync("/api/label", new { token, label_blob = labelBlob });

    /// Point our profile avatar at an already-uploaded encrypted blob.
    public Task SetAvatarAsync(string blobId) =>
        PostAsync("/api/avatar", new { token, blob_id = blobId });

    // MARK: instance-key grants

    /// Wrap the instance key to members who don't yet hold it. grants = [{user_id, wrapped}].
    public Task GrantInstanceKeyAsync(IEnumerable<ThreadMemberKey> grants) =>
        PostAsync("/api/instance-key", new { token, grants });

    // MARK: blobs / uploads

    /// Uploads encrypted bytes (raw octet-stream). `thread` lets the server GC blobs;
    /// the blob id itself lives inside the encrypted message. Returns the blob id.
    public async Task<string?> UploadAsync(byte[] encrypted, string? thread = null)
    {
        var q = thread is null
            ? new[] { ("token", token) }
            : new[] { ("token", token), ("thread", thread) };
        using var content = new ByteArrayContent(encrypted);
        content.Headers.ContentType = new("application/octet-stream");
        using var resp = await _http.PostAsync(Url("/api/upload", q), content);
        if (!resp.IsSuccessStatusCode) return null;
        var r = await resp.Content.ReadFromJsonAsync<UploadResp>();
        return r?.Id;
    }

    /// Downloads an encrypted blob's raw bytes (caller decrypts with the right key).
    public async Task<byte[]?> BlobAsync(string id)
    {
        using var resp = await _http.GetAsync(Url($"/api/blob/{Uri.EscapeDataString(id)}", [("token", token)]));
        return resp.IsSuccessStatusCode ? await resp.Content.ReadAsByteArrayAsync() : null;
    }

    // MARK: public branding (no token — shown before any key exists)

    /// The instance display name plus whether a server photo is set.
    public async Task<(string Name, bool HasAvatar)> ServerInfoAsync()
    {
        var r = await GetAsync<GroupResp>("/api/group", authed: false);
        return (r?.Name ?? "lchat", r?.Avatar ?? false);
    }

    /// The instance's public branding photo bytes, or null if none.
    public async Task<byte[]?> ServerAvatarAsync()
    {
        using var resp = await _http.GetAsync(new Uri(baseUri, "/api/server-avatar"));
        if (!resp.IsSuccessStatusCode) return null;
        var bytes = await resp.Content.ReadAsByteArrayAsync();
        return bytes.Length > 0 ? bytes : null;
    }

    // MARK: push (WNS)

    /// Register this device's WNS channel URI so the server can push to it. See
    /// wns.go on the server side. Best-effort; a server without WNS configured no-ops.
    public Task WnsSubscribeAsync(string channelUri) =>
        PostAsync("/api/wns/subscribe", new { token, channel_uri = channelUri });

    public Task WnsUnsubscribeAsync(string channelUri) =>
        PostAsync("/api/wns/unsubscribe", new { token, channel_uri = channelUri });

    // MARK: plumbing

    private Uri Url(string path, IEnumerable<(string, string)>? query = null)
    {
        var b = new UriBuilder(new Uri(baseUri, path));
        var pairs = (query ?? [("token", token)])
            .Select(kv => $"{Uri.EscapeDataString(kv.Item1)}={Uri.EscapeDataString(kv.Item2)}");
        b.Query = string.Join("&", pairs);
        return b.Uri;
    }

    private async Task<T?> GetAsync<T>(string path, params (string, string)[] query)
    {
        try
        {
            return await _http.GetFromJsonAsync<T>(Url(path, query.Length > 0 ? query : null), Json);
        }
        catch { return default; }
    }

    private async Task<T?> GetAsync<T>(string path, bool authed)
    {
        try
        {
            var url = authed ? Url(path) : new Uri(baseUri, path);
            return await _http.GetFromJsonAsync<T>(url, Json);
        }
        catch { return default; }
    }

    private async Task PostAsync(string path, object body)
    {
        try { using var _ = await _http.PostAsJsonAsync(new Uri(baseUri, path), body, Json); }
        catch { /* best-effort, like the iOS client */ }
    }

    private async Task<T?> PostAsync<T>(string path, object body)
    {
        try
        {
            using var resp = await _http.PostAsJsonAsync(new Uri(baseUri, path), body, Json);
            return resp.IsSuccessStatusCode ? await resp.Content.ReadFromJsonAsync<T>(Json) : default;
        }
        catch { return default; }
    }

    // Response envelopes
    private sealed record RosterResp([property: JsonPropertyName("roster")] List<RosterEntry>? Roster);
    private sealed record ThreadsResp([property: JsonPropertyName("threads")] List<ServerThread>? Threads);
    private sealed record InstanceKeyResp([property: JsonPropertyName("wrapped")] string? Wrapped);
    private sealed record MessagesResp([property: JsonPropertyName("messages")] List<ServerMessage>? Messages);
    private sealed record CreateThreadResp([property: JsonPropertyName("thread_id")] string? ThreadId);
    private sealed record UploadResp([property: JsonPropertyName("id")] string? Id);
    private sealed record GroupResp(
        [property: JsonPropertyName("name")] string? Name,
        [property: JsonPropertyName("avatar")] bool? Avatar);
}

// [{user_id, wrapped}] — a member and their thread/instance key wrapped to their pubkey.
public sealed record ThreadMemberKey(
    [property: JsonPropertyName("user_id")] string UserId,
    [property: JsonPropertyName("wrapped")] string Wrapped);
