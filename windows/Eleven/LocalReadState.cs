using Eleven.Core;
using Windows.Storage;

namespace Eleven;

// Per-thread read state (last-seen message time). Just timestamps — no secrets — so
// LocalSettings is fine (keys + private material stay in the Credential Locker).
// Mirrors ReadState in ios/LChat/ThreadStore.swift.
public sealed class LocalReadState : IReadState
{
    private static readonly ApplicationDataContainer Settings = ApplicationData.Current.LocalSettings;

    private static string Key(string instanceId, string threadId) => $"seen|{instanceId}|{threadId}";

    public long LastSeen(string instanceId, string threadId) =>
        Settings.Values.TryGetValue(Key(instanceId, threadId), out var v) && v is long l ? l : 0;

    public void SetLastSeen(string instanceId, string threadId, long at) =>
        Settings.Values[Key(instanceId, threadId)] = at;
}
