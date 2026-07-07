using Eleven.Core;
using Microsoft.UI.Xaml;
using Microsoft.Windows.AppLifecycle;
using Windows.ApplicationModel.Activation;

namespace Eleven;

// App entry point. Owns the single window and the persisted workspace list, and
// routes external activation — the elevenmessenger:// invite scheme and WNS push —
// into the running UI. Mirrors the role of ios/LChat/LChatApp.swift.
public partial class App : Application
{
    public static MainWindow? Window { get; private set; }

    // The main window's HWND — WinUI 3 desktop pickers/dialogs must be associated
    // with it (WinRT.Interop.InitializeWithWindow).
    public static nint WindowHandle { get; private set; }

    // Persisted workspaces (each with its identity keypair) live in the Credential
    // Locker — the Windows analog of the iOS Keychain (see CredentialStore).
    public static AppState State { get; } = new(new CredentialStore());

    public App() => InitializeComponent();

    protected override void OnLaunched(Microsoft.UI.Xaml.LaunchActivatedEventArgs args)
    {
        Window = new MainWindow();
        WindowHandle = WinRT.Interop.WindowNative.GetWindowHandle(Window);
        Window.Activate();

        // Cold-start activation (a tapped invite link / push), then live ones.
        HandleActivation(AppInstance.GetCurrent().GetActivatedEventArgs());
        AppInstance.GetCurrent().Activated += (_, e) =>
            Window?.DispatcherQueue.TryEnqueue(() => HandleActivation(e));
    }

    private static void HandleActivation(AppActivationArguments? args)
    {
        if (args is null) return;
        switch (args.Kind)
        {
            case ExtendedActivationKind.Protocol when args.Data is ProtocolActivatedEventArgs p:
                // elevenmessenger://add?url=<invite link> → reduce to the https link.
                var link = InviteLink.FromOpenedUrl(p.Uri.ToString());
                if (link is not null) Window?.HandleInviteLink(link);
                break;

            case ExtendedActivationKind.Push
                when args.Data is Microsoft.Windows.PushNotifications.PushNotificationReceivedEventArgs pe:
                // Cold/background raw push: decrypt on-device + toast (mirrors LChatNSE).
                PushManager.HandleRaw(pe.Payload);
                pe.GetDeferral()?.Complete();
                break;
        }
    }
}
