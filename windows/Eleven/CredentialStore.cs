using System.Text.Json;
using Eleven.Core;
using Windows.Security.Credentials;

namespace Eleven;

// Persists saved workspaces — each carrying its identity keypair, incl. the
// load-bearing PRIVATE key — in the Windows Credential Locker (PasswordVault). This
// is the Windows analog of the iOS Keychain (ios/LChat/Keychain.swift): OS-managed,
// per-user, encrypted at rest. The private key is the only thing that can unwrap a
// thread key and there is no server-side copy, so it never leaves here except as a
// single already-unwrapped thread key handed to a WebView2 (never the private key).
//
// PasswordVault requires MSIX package identity (which this app has). We store one
// credential per workspace (keyed by origin) rather than one giant blob, to stay
// well under the per-credential size limit and make removal atomic.
public sealed class CredentialStore
{
    private const string Resource = "com.eleven.client";

    public List<SavedInstance> Load()
    {
        var vault = new PasswordVault();
        var result = new List<SavedInstance>();
        IReadOnlyList<PasswordCredential> creds;
        try { creds = vault.FindAllByResource(Resource); }
        catch { return result; } // FindAllByResource throws when the resource is empty
        foreach (var c in creds)
        {
            try
            {
                c.RetrievePassword();
                var inst = JsonSerializer.Deserialize<SavedInstance>(c.Password);
                if (inst is not null && !string.IsNullOrEmpty(inst.Origin)) result.Add(inst);
            }
            catch { /* skip a corrupt entry rather than lose the rest */ }
        }
        return result;
    }

    /// Replace the stored set with `instances` (add/remove/reorder are all just a
    /// re-save of the whole list from AppState).
    public void Save(IReadOnlyList<SavedInstance> instances)
    {
        var vault = new PasswordVault();
        try
        {
            foreach (var c in vault.FindAllByResource(Resource)) vault.Remove(c);
        }
        catch { /* nothing stored yet */ }

        foreach (var inst in instances)
            vault.Add(new PasswordCredential(Resource, inst.Origin, JsonSerializer.Serialize(inst)));
    }
}
