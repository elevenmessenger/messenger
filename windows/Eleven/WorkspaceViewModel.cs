using System.Collections.ObjectModel;
using CommunityToolkit.Mvvm.ComponentModel;
using Eleven.Core;
// Disambiguate from System.Threading.Thread (in the default implicit usings).
using Thread = Eleven.Core.Thread;

namespace Eleven;

// The UI-facing wrapper around Eleven.Core's WorkspaceLoader: an observable thread
// list for one workspace, backed by LocalSettings read-state and the Credential
// Locker thread-key store. Mirrors the observable half of ios/LChat ThreadStore.
public sealed partial class WorkspaceViewModel : ObservableObject
{
    private readonly WorkspaceLoader _loader;

    public SavedInstance Instance { get; }
    public ObservableCollection<Thread> Threads { get; } = new();

    [ObservableProperty] private bool _loading;
    [ObservableProperty] private string _instanceName = "";

    public WorkspaceViewModel(SavedInstance instance)
    {
        Instance = instance;
        InstanceName = instance.DisplayName;
        _loader = new WorkspaceLoader(instance, new LocalReadState(), new ThreadKeyStore());
    }

    public string MyUserId => _loader.MyUserId;
    public string? InstanceKeyB64 => _loader.InstanceKeyB64;
    public IReadOnlyList<RosterEntry> Roster => _loader.Roster;

    public async Task RefreshAsync()
    {
        Loading = true;
        try
        {
            var rows = await _loader.RefreshAsync();
            InstanceName = _loader.InstanceName;

            // Persist identity fields resolved during the load (mirrors AppState.note).
            if (Instance.MyUserId != _loader.MyUserId || Instance.GroupName != _loader.InstanceName)
            {
                Instance.MyUserId = _loader.MyUserId;
                Instance.GroupName = _loader.InstanceName;
                App.State.Note(Instance);
            }

            Threads.Clear();
            foreach (var t in rows.Where(t => !t.Hidden)) Threads.Add(t); // closed chats stay off the list
        }
        finally { Loading = false; }
    }

    public Task<string?> CreateChatAsync(IReadOnlyList<string> others, string? groupName) =>
        _loader.CreateChatAsync(others, groupName);

    public void MarkRead(Thread thread)
    {
        _loader.MarkRead(thread);
        var i = IndexOf(thread);
        if (i >= 0 && Threads[i].Unread) Threads[i] = Threads[i] with { Unread = false };
    }

    public async Task SetPinnedAsync(Thread thread, bool pinned)
    {
        var i = IndexOf(thread);
        if (i >= 0) Threads[i] = Threads[i] with { Pinned = pinned };
        await _loader.Api.SetPinnedAsync(thread.Id, pinned);
    }

    public async Task SetHiddenAsync(Thread thread, bool hidden)
    {
        var i = IndexOf(thread);
        if (i >= 0 && hidden) Threads.RemoveAt(i);
        await _loader.Api.SetHiddenAsync(thread.Id, hidden);
    }

    private int IndexOf(Thread t)
    {
        for (var i = 0; i < Threads.Count; i++) if (Threads[i].Id == t.Id) return i;
        return -1;
    }
}
