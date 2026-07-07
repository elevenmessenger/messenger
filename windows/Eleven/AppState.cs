using System.Collections.ObjectModel;
using CommunityToolkit.Mvvm.ComponentModel;
using Eleven.Core;

namespace Eleven;

// The persisted list of workspaces (server + identity), backed by the Credential
// Locker. Mirrors AppState in ios/LChat/LChatApp.swift. Add/remove/reorder/note all
// re-save the whole set.
public sealed partial class AppState(CredentialStore store) : ObservableObject
{
    public ObservableCollection<SavedInstance> Instances { get; } = new(store.Load());

    public void Add(SavedInstance inst)
    {
        var existing = Instances.FirstOrDefault(i => i.Origin == inst.Origin);
        if (existing is not null) Instances.Remove(existing); // re-adding an origin refreshes it
        Instances.Add(inst);
        Persist();
    }

    public void Remove(SavedInstance inst)
    {
        var existing = Instances.FirstOrDefault(i => i.Origin == inst.Origin);
        if (existing is not null) { Instances.Remove(existing); Persist(); }
    }

    public void Move(int from, int to)
    {
        if (from == to) return;
        Instances.Move(from, to);
        Persist();
    }

    /// Persist fields resolved after a load (MyUserId, GroupName).
    public void Note(SavedInstance inst) => Persist();

    private void Persist() => store.Save(Instances.ToList());
}
