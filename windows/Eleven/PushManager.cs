using System.Text;
using System.Text.Json.Nodes;
using Eleven.Core;
using Microsoft.Windows.AppNotifications;
using Microsoft.Windows.AppNotifications.Builder;
using Microsoft.Windows.PushNotifications;

namespace Eleven;

// WNS push, the Windows analog of ios/LChat PushManager + LChatNSE. The pipeline is
// E2EE-preserving end to end: the server pushes only the ciphertext blob + thread id
// (see wns.go); the app parks each thread's key (ThreadKeyStore) and decrypts the
// notification on-device, then raises a toast. The server/WNS only ever forward the
// same sealed bytes — never plaintext, never a usable key.
//
// GATED on external provisioning (like the iOS APNs .p8): a channel needs the Azure
// AAD app that backs WNS for this package. Until AzureAppObjectId is set, registration
// no-ops — everything else in the app works; you just don't get background pushes
// (the live WebSocket in the embed feed still delivers messages while open).
public static class PushManager
{
    // The Azure AAD app Object ID that backs WNS for this app. See windows/README.md
    // §"Push (WNS)". Empty = not configured. Auth only, not a decryption key.
    private static readonly Guid AzureAppObjectId = Guid.Empty;

    private static readonly ThreadKeyStore Keys = new();
    private static bool _started;

    /// Register (once) for toasts + push, request a WNS channel, and hand its URI to
    /// every saved workspace so the server can push to it. Best-effort.
    public static async Task RegisterAllAsync()
    {
        EnsureNotificationsRegistered();
        if (AzureAppObjectId == Guid.Empty) return; // WNS not provisioned yet

        try
        {
            EnsurePushStarted();
            var result = await PushNotificationManager.Default.CreateChannelAsync(AzureAppObjectId);
            if (result.Status != PushNotificationChannelStatus.CompletedSuccess) return;

            var uri = result.Channel.Uri.ToString();
            foreach (var inst in App.State.Instances)
            {
                if (inst.BaseUri is null) continue;
                await new LChatApi(inst.BaseUri, inst.DeviceToken).WnsSubscribeAsync(uri);
            }
        }
        catch { /* best-effort; a server without WNS configured simply no-ops */ }
    }

    // Register the app for App (toast) notifications so we can raise + be activated by
    // them. Safe to call more than once.
    private static void EnsureNotificationsRegistered()
    {
        try { AppNotificationManager.Default.Register(); } catch { }
    }

    private static void EnsurePushStarted()
    {
        if (_started) return;
        _started = true;
        var mgr = PushNotificationManager.Default;
        mgr.PushReceived += (_, e) =>
        {
            // Foreground raw push while the window is minimized/background: decrypt +
            // toast. (When the chat is open the live WebSocket already delivered it.)
            HandleRaw(e.Payload);
            e.GetDeferral()?.Complete();
        };
        mgr.Register();
    }

    /// Decrypt a raw push payload ({thread, blob}) with the on-device parked thread
    /// key and raise a toast. If anything is missing we drop it silently — plaintext
    /// never leaves the device and we never surface ciphertext. Called from the
    /// foreground handler and from cold/background Push activation (App.xaml.cs).
    public static void HandleRaw(byte[] payload)
    {
        try
        {
            var json = JsonNode.Parse(Encoding.UTF8.GetString(payload))?.AsObject();
            var threadId = json?["thread"]?.ToString();
            var blob = json?["blob"]?.ToString();
            if (threadId is null || blob is null) return;

            var parked = Keys.Lookup(threadId);
            if (parked is null) return;

            var msg = new GroupKey(parked.Key).DecryptJson<MessagePayload>(blob);
            var body = string.IsNullOrEmpty(msg.Text)
                ? (msg.Attachments is { Count: > 0 } ? "📷 Attachment" : "")
                : msg.Text!;
            if (parked.Group && !string.IsNullOrEmpty(msg.Name)) body = $"{msg.Name}: {body}";

            var toast = new AppNotificationBuilder()
                .AddText(parked.Title)
                .AddText(body)
                .BuildNotification();
            AppNotificationManager.Default.Show(toast);
        }
        catch { /* missing key / bad blob → show nothing rather than leak anything */ }
    }
}
