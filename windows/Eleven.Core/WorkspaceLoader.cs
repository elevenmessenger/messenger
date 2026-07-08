namespace Eleven.Core;

// Per-thread read state (last-seen message time) — just timestamps, no secrets. The
// app backs this with ApplicationData LocalSettings; tests use an in-memory stub.
public interface IReadState
{
    long LastSeen(string instanceId, string threadId);
    void SetLastSeen(string instanceId, string threadId, long at);
}

// A per-thread AES key + decrypted title, parked for the push background task so an
// inbound WNS notification's ciphertext can be decrypted on-device (mirrors iOS
// SharedThreadKeys, consumed by LChatNSE). The app stores these securely; the
// loader just hands them over as it unwraps.
public sealed record ParkedThreadKey(byte[] Key, string Title, string Origin, bool Group);

public interface IThreadKeyStore
{
    void Save(string threadId, ParkedThreadKey entry);
}

// The per-instance sidebar model — the UI-free port of ios/LChat/ThreadStore.swift.
// Fetches the thread list, unwraps each thread's key natively (ECIES, via the user
// private key held only on-device), and decrypts just enough — group names +
// last-message previews — to render the sidebar. The message feed itself is rendered
// by the WebView2 embed, handed only the active thread's already-unwrapped key; this
// loader never gives the webview the private key.
public sealed class WorkspaceLoader
{
    private static readonly IReadState NullReadState = new NoReadState();

    public SavedInstance Instance { get; }
    public string MyUserId { get; private set; }
    public string InstanceName { get; private set; } = "";
    public string? InstanceKeyB64 { get; private set; } // for member avatars; null until granted
    public IReadOnlyList<RosterEntry> Roster { get; private set; } = [];

    private readonly LChatApi _api;
    private readonly IReadState _readState;
    private readonly IThreadKeyStore? _keyStore;
    private Dictionary<string, string> _rosterLabels = new();

    public WorkspaceLoader(SavedInstance instance, IReadState? readState = null,
        IThreadKeyStore? keyStore = null, HttpClient? http = null)
    {
        Instance = instance;
        MyUserId = instance.MyUserId;
        _readState = readState ?? NullReadState;
        _keyStore = keyStore;
        _api = new LChatApi(instance.BaseUri ?? throw new ArgumentException("bad origin"),
            instance.DeviceToken, http);
    }

    public LChatApi Api => _api;

    /// The photo source for a roster member — their profile photo (instance-key
    /// encrypted), or null if none / we lack the key. For the new-chat picker.
    public AvatarSource? AvatarFor(RosterEntry entry) => MemberAvatar(entry.Avatar);

    private AvatarSource? MemberAvatar(string? blobId)
    {
        if (string.IsNullOrEmpty(blobId) || InstanceKeyB64 is null || Instance.BaseUri is null) return null;
        return new AvatarSource(blobId, InstanceKeyB64, Instance.BaseUri, Instance.DeviceToken);
    }

    private AvatarSource? ThreadAvatar(string kind, string? threadAvatar, byte[] threadKey,
        IReadOnlyList<string> members, IReadOnlyDictionary<string, string> rosterAvatars)
    {
        switch (kind)
        {
            case "group":
                if (string.IsNullOrEmpty(threadAvatar) || Instance.BaseUri is null) return null;
                return new AvatarSource(threadAvatar, Base64Url.Encode(threadKey), Instance.BaseUri, Instance.DeviceToken);
            case "self":
                return MemberAvatar(rosterAvatars.GetValueOrDefault(MyUserId));
            default: // dm
                var other = members.FirstOrDefault(m => m != MyUserId) ?? "";
                return MemberAvatar(rosterAvatars.GetValueOrDefault(other));
        }
    }

    /// Fetch + decrypt the whole sidebar. Returns the sorted rows (pinned first, then
    /// recency), mirroring shell.js boot()/ThreadStore.refresh.
    public async Task<List<Thread>> RefreshAsync()
    {
        await _api.EnsurePubkeyAsync(Instance.UserPub);

        var people = await _api.RosterAsync();
        if (string.IsNullOrEmpty(MyUserId))
            MyUserId = people.FirstOrDefault(e => e.PublicKey == Instance.UserPub)?.UserId ?? "";

        GroupKey? instanceKey = null;
        var wrappedIk = await _api.InstanceKeyWrappedAsync();
        if (wrappedIk is not null && TryUnwrap(wrappedIk, out var ikRaw))
        {
            InstanceKeyB64 = Base64Url.Encode(ikRaw);
            instanceKey = new GroupKey(ikRaw);
        }

        // Screen names arrive encrypted under the instance key (label_blob); decrypt
        // into .Label. Bots / not-yet-migrated people keep their plaintext one.
        if (instanceKey is not null)
        {
            foreach (var e in people)
            {
                if (string.IsNullOrEmpty(e.LabelBlob)) continue;
                try
                {
                    var name = instanceKey.DecryptString(e.LabelBlob);
                    if (!string.IsNullOrEmpty(name)) e.Label = name;
                }
                catch (CryptoException) { /* leave the plaintext label */ }
            }
        }
        Roster = people;
        _rosterLabels = people.GroupBy(e => e.UserId).ToDictionary(g => g.Key, g => g.First().Label);
        var rosterAvatars = people.Where(e => !string.IsNullOrEmpty(e.Avatar))
            .GroupBy(e => e.UserId).ToDictionary(g => g.Key, g => g.First().Avatar!);

        InstanceName = (await _api.ServerInfoAsync()).Name;

        var rows = new List<Thread>();
        foreach (var t in await _api.ThreadsAsync())
        {
            if (string.IsNullOrEmpty(t.Wrapped) || !TryUnwrap(t.Wrapped, out var raw)) continue; // no key → skip
            var key = new GroupKey(raw);

            var preview = "";
            var lastMine = false;
            if (!string.IsNullOrEmpty(t.LastBlob) && TryDecrypt<MessagePayload>(key, t.LastBlob, out var p))
            {
                preview = Preview.Text(t.Kind, p);
                // A chat whose latest message is ours isn't unread. Old payloads have
                // no uid; fall back to the screen name (mirrors ownMessage in ui.js).
                if (!string.IsNullOrEmpty(p.Uid) && !string.IsNullOrEmpty(MyUserId))
                    lastMine = p.Uid == MyUserId;
                else if (!string.IsNullOrEmpty(p.Name))
                    lastMine = p.Name == _rosterLabels.GetValueOrDefault(MyUserId);
            }
            var lastAt = t.LastAt ?? 0;
            var title = ThreadTitle(t, key);

            // Park the key + title for the push background task.
            _keyStore?.Save(t.Id, new ParkedThreadKey(raw, title, Instance.Origin, t.Kind == "group"));

            var members = t.Members ?? [];
            rows.Add(new Thread
            {
                Id = t.Id,
                Kind = t.Kind,
                Title = title,
                Preview = preview,
                LastAt = lastAt,
                Unread = !lastMine && lastAt > _readState.LastSeen(Instance.Id, t.Id),
                Pinned = t.Pinned ?? false,
                Hidden = t.Hidden ?? false,
                Members = members,
                ThreadKeyB64 = Base64Url.Encode(raw),
                Avatar = ThreadAvatar(t.Kind, t.Avatar, raw, members, rosterAvatars),
            });
        }
        rows.Sort(Order);
        return rows;
    }

    // Pinned chats first, then most-recent activity — mirrors the web list.
    public static int Order(Thread a, Thread b)
    {
        if (a.Pinned != b.Pinned) return a.Pinned ? -1 : 1;
        return b.LastAt.CompareTo(a.LastAt);
    }

    /// Start a chat with the given other members (empty = "Notes" self thread, one =
    /// DM, more = group). Generates a fresh thread key, wraps it to every member
    /// (including us) via ECIES, encrypts the group name, and creates the thread; the
    /// server dedupes DMs. Returns the thread id, or null on error.
    public async Task<string?> CreateChatAsync(IReadOnlyList<string> others, string? groupName)
    {
        if (string.IsNullOrEmpty(MyUserId)) return null;
        var ids = new HashSet<string>(others) { MyUserId };

        var pubs = new Dictionary<string, string> { [MyUserId] = Instance.UserPub };
        foreach (var e in Roster)
            if (ids.Contains(e.UserId)) pubs[e.UserId] = e.PublicKey;
        if (!ids.All(pubs.ContainsKey)) return null; // missing a key for someone

        var raw = Ecies.RandomAesKey();
        var kind = others.Count == 0 ? "self" : (others.Count == 1 ? "dm" : "group");
        var nameBlob = "";
        if (kind == "group" && !string.IsNullOrWhiteSpace(groupName))
            nameBlob = new GroupKey(raw).EncryptJson(new GroupNamePayload { Name = groupName.Trim() });

        var members = new List<ThreadMemberKey>();
        foreach (var id in ids)
        {
            try { members.Add(new ThreadMemberKey(id, Ecies.Wrap(raw, pubs[id]))); }
            catch (CryptoException) { return null; }
        }

        return await _api.CreateThreadAsync(kind, nameBlob, members);
    }

    /// Clear a thread's unread state once it's opened.
    public void MarkRead(Thread thread) => _readState.SetLastSeen(Instance.Id, thread.Id, thread.LastAt);

    // Built-in mini-app display titles, for app-threads created before the title was
    // stored in name_blob. Keep in sync with each app's `title` in web/static/apps/*.js.
    private static readonly Dictionary<string, string> AppTitles = new()
    {
        ["todo"] = "To-do", ["remind"] = "Reminders", ["poll"] = "Poll",
        ["bookmarks"] = "Bookmarks", ["board"] = "Whiteboard", ["chat"] = "Chat",
    };

    private string ThreadTitle(ServerThread t, GroupKey key)
    {
        switch (t.Kind)
        {
            case "self":
                if (!string.IsNullOrEmpty(t.NameBlob) && TryDecrypt<AppThreadPayload>(key, t.NameBlob, out var app)
                    && !string.IsNullOrEmpty(app.App))
                    return app.Title ?? AppTitles.GetValueOrDefault(app.App) ?? Capitalize(app.App);
                return "Notes";
            case "dm":
                var other = (t.Members ?? []).FirstOrDefault(m => m != MyUserId) ?? "";
                return _rosterLabels.GetValueOrDefault(other) ?? "Someone";
            default:
                if (!string.IsNullOrEmpty(t.NameBlob) && TryDecrypt<GroupNamePayload>(key, t.NameBlob, out var g)
                    && !string.IsNullOrEmpty(g.Name))
                    return g.Name!;
                var names = (t.Members ?? []).Where(m => m != MyUserId)
                    .Select(m => _rosterLabels.GetValueOrDefault(m))
                    .Where(n => !string.IsNullOrEmpty(n)).Select(n => n!).ToList();
                return AutoGroupTitle(names);
        }
    }

    // "A" / "A & B" / "A, B & C" / "A, B & N more" — in lockstep with format.js.
    public static string AutoGroupTitle(IReadOnlyList<string> names) => names.Count switch
    {
        0 => "Group",
        1 => names[0],
        2 => $"{names[0]} & {names[1]}",
        3 => $"{names[0]}, {names[1]} & {names[2]}",
        _ => $"{names[0]}, {names[1]} & {names.Count - 2} more",
    };

    private static string Capitalize(string s) => s.Length == 0 ? s : char.ToUpperInvariant(s[0]) + s[1..];

    private bool TryUnwrap(string wrapped, out byte[] raw)
    {
        try { raw = Ecies.Unwrap(wrapped, Instance.UserPriv); return true; }
        catch (CryptoException) { raw = []; return false; }
    }

    private static bool TryDecrypt<T>(GroupKey key, string blob, out T value)
    {
        try { value = key.DecryptJson<T>(blob); return true; }
        catch (Exception) { value = default!; return false; }
    }

    private sealed class NoReadState : IReadState
    {
        public long LastSeen(string instanceId, string threadId) => 0;
        public void SetLastSeen(string instanceId, string threadId, long at) { }
    }
}
