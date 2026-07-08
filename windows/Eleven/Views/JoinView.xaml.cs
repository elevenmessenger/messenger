using System.Text.Json.Nodes;
using Eleven.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Web.WebView2.Core;

namespace Eleven.Views;

// Add-a-workspace flow. Validates a pasted invite link (native branding preview),
// then delegates the keypair setup + claim to the web join page (join.js) in a
// WebView2 with window.__lchatEmbed = true — exactly as ios/LChat/Views/JoinView.swift
// delegates to a WKWebView. join.js posts {joined:{token,name,userPub,userPriv}} back
// (via the WebView2 channel, thanks to the shell.js/join.js bridge tweak); we build a
// SavedInstance from it. The private key lands in the Credential Locker, never here.
public sealed partial class JoinView : UserControl
{
    public event Action<SavedInstance>? Joined;

    private (string Origin, Uri JoinUrl)? _parsed;

    public JoinView(string? prefillLink)
    {
        InitializeComponent();
        if (!string.IsNullOrWhiteSpace(prefillLink)) LinkInput.Text = prefillLink!.Trim();
    }

    private async void LinkInput_TextChanged(object sender, TextChangedEventArgs e)
    {
        ErrorBar.IsOpen = false;
        Branding.Visibility = Visibility.Collapsed;
        ContinueButton.IsEnabled = false;

        _parsed = InviteLink.ParseJoinLink(LinkInput.Text);
        if (_parsed is null) return;
        ContinueButton.IsEnabled = true;

        // Public branding (name + optional photo) — shown before any key exists.
        try
        {
            var api = new LChatApi(new Uri(_parsed.Value.Origin), "");
            var (name, hasAvatar) = await api.ServerInfoAsync();
            if (_parsed is null) return; // link changed while we fetched
            BrandName.Text = name;
            BrandAvatar.DisplayName = name;
            BrandAvatar.ProfilePicture = null;
            if (hasAvatar)
            {
                var bytes = await api.ServerAvatarAsync();
                if (bytes is not null) BrandAvatar.ProfilePicture = await AvatarLoader.BitmapFromBytesAsync(bytes);
            }
            Branding.Visibility = Visibility.Visible;
        }
        catch { /* branding is best-effort; joining still works */ }
    }

    private async void Continue_Click(object sender, RoutedEventArgs e)
    {
        if (_parsed is null) return;
        InputPanel.Visibility = Visibility.Collapsed;
        JoinWeb.Visibility = Visibility.Visible;
        try
        {
            await JoinWeb.EnsureCoreWebView2Async();
            var core = JoinWeb.CoreWebView2;
            core.Settings.IsWebMessageEnabled = true;
            core.WebMessageReceived += OnJoinMessage;
            await core.AddScriptToExecuteOnDocumentCreatedAsync("window.__lchatEmbed = true;");
            core.Navigate(_parsed.Value.JoinUrl.ToString());
        }
        catch
        {
            InputPanel.Visibility = Visibility.Visible;
            JoinWeb.Visibility = Visibility.Collapsed;
            ErrorBar.Message = "Couldn't open the join page. Try again.";
            ErrorBar.IsOpen = true;
        }
    }

    private void OnJoinMessage(CoreWebView2 sender, CoreWebView2WebMessageReceivedEventArgs e)
    {
        JsonObject? joined;
        try { joined = JsonNode.Parse(e.WebMessageAsJson)?["joined"]?.AsObject(); } catch { return; }
        if (joined is null || _parsed is null) return;

        var inst = new SavedInstance
        {
            Origin = _parsed.Value.Origin,
            DeviceToken = joined["token"]?.ToString() ?? "",
            ScreenName = joined["name"]?.ToString() ?? "",
            UserPub = joined["userPub"]?.ToString() ?? "",
            UserPriv = joined["userPriv"]?.ToString() ?? "",
        };
        if (string.IsNullOrEmpty(inst.DeviceToken) || string.IsNullOrEmpty(inst.UserPriv)) return;
        DispatcherQueue.TryEnqueue(() => Joined?.Invoke(inst));
    }
}
