using System.Text.Json;
using System.Text.Json.Nodes;
using CommunityToolkit.Mvvm.ComponentModel;
using Eleven.Core;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Web.WebView2.Core;
// Disambiguate from System.Threading.Thread (in the default implicit usings).
using Thread = Eleven.Core.Thread;

namespace Eleven;

// Drives one thread's embed feed. The message *feed* is the web client (shell.js /
// chat.js) running in a WebView2 in embed mode — so rendering, reactions, edits,
// replies, typing and attachments ship from one codebase — while the native shell
// provides the title and composer. Mirrors ios/LChat ChatView.WebBridge; the web
// contract is identical (the shell.js tweak makes nativePost() reach WebView2).
//
// E2E is preserved and tightened: native unwrapped this thread's AES key with the
// on-device private key and seeds ONLY that key via window.__lchatEmbed. chat.js does
// all message crypto with it. The webview never sees the user private key or any
// other thread's key, so a single thread's page can't reach another's content.
public sealed partial class WebBridge : ObservableObject
{
    private readonly WebView2 _web;
    private readonly SavedInstance _instance;
    private readonly Thread _thread;
    private readonly string _myUserId;
    private readonly string? _instanceKeyB64;
    private bool _ready;

    [ObservableProperty] private bool _attachmentStaged;

    public event Action<string>? ErrorRaised;
    public event Action<(string Name, string Snippet)?>? ReplyingChanged;
    public event Action<string?>? EditingChanged; // prefilled text, or null to clear

    public WebBridge(WebView2 web, SavedInstance instance, Thread thread, string myUserId, string? instanceKeyB64)
    {
        _web = web;
        _instance = instance;
        _thread = thread;
        _myUserId = myUserId;
        _instanceKeyB64 = instanceKeyB64;
    }

    public async Task StartAsync()
    {
        await _web.EnsureCoreWebView2Async();
        var core = _web.CoreWebView2;
        core.Settings.AreDefaultContextMenusEnabled = false;
        core.Settings.IsWebMessageEnabled = true;
        core.WebMessageReceived += OnWebMessage;
        // Open target=_blank links (link cards, YouTube) in the system browser.
        core.NewWindowRequested += (sender, e) =>
        {
            e.Handled = true;
            if (Uri.TryCreate(e.Uri, UriKind.Absolute, out var u)) _ = Windows.System.Launcher.LaunchUriAsync(u);
        };

        // Seed the embed payload at document start — shell.js reads window.__lchatEmbed
        // as its module evaluates, before navigation resolves. Only THIS thread's key
        // (already unwrapped natively) crosses over; never the user private key.
        var seed = new JsonObject
        {
            ["token"] = _instance.DeviceToken,
            ["name"] = _instance.ScreenName,
            ["myUserId"] = _myUserId,
            ["threadId"] = _thread.Id,
            ["threadKey"] = _thread.ThreadKeyB64,
        };
        if (_instanceKeyB64 is not null) seed["instanceKey"] = _instanceKeyB64;
        await core.AddScriptToExecuteOnDocumentCreatedAsync($"window.__lchatEmbed = {seed.ToJsonString()};");

        core.Navigate(new Uri(_instance.BaseUri!, "/").ToString());
        _ready = true;
    }

    private void OnWebMessage(CoreWebView2 sender, CoreWebView2WebMessageReceivedEventArgs e)
    {
        JsonObject? msg;
        try { msg = JsonNode.Parse(e.WebMessageAsJson)?.AsObject(); } catch { return; }
        if (msg is null) return;

        if (msg.TryGetPropertyValue("error", out var err) && err is not null)
            ErrorRaised?.Invoke(err.ToString());
        if (msg.TryGetPropertyValue("staged", out var st) && st is JsonValue sv)
            AttachmentStaged = sv.GetValue<bool>();
        if (msg.ContainsKey("replying"))
        {
            var r = msg["replying"];
            ReplyingChanged?.Invoke(r is null
                ? null
                : (r["name"]?.ToString() ?? "", r["snippet"]?.ToString() ?? ""));
        }
        if (msg.ContainsKey("editing"))
        {
            var ed = msg["editing"];
            EditingChanged?.Invoke(ed?["text"]?.ToString());
        }
    }

    // ---- native → web (window.lchatNative.*) ----

    /// Returns whether the text was accepted (socket open + something to send), so the
    /// native field knows whether to clear itself.
    public async Task<bool> SendTextAsync(string text)
    {
        if (!_ready) return false;
        var r = await _web.CoreWebView2.ExecuteScriptAsync(
            $"(window.lchatNative && window.lchatNative.sendText({JsonSerializer.Serialize(text)})) || false");
        return r == "true";
    }

    public Task TypingAsync(bool hasText) =>
        Eval($"window.lchatNative && window.lchatNative.typing({Bool(hasText)})");

    /// Stage a photo for the composer (standard-alphabet base64 bytes). The web layer
    /// downscales + re-encodes (stripping EXIF/GPS) and encrypts on the one upload path.
    public Task StageAttachmentAsync(string standardB64, string name, string type)
    {
        var att = new JsonObject { ["b64"] = standardB64, ["name"] = name, ["type"] = type };
        return Eval($"window.lchatNative && window.lchatNative.stageAttachment({att.ToJsonString()})");
    }

    public Task CancelReplyAsync() => Eval("window.lchatNative && window.lchatNative.cancelReply()");
    public Task CancelEditAsync() => Eval("window.lchatNative && window.lchatNative.cancelEdit()");
    public Task DidAttachAsync(bool force) => Eval($"window.lchatNative && window.lchatNative.didAttach({Bool(force)})");

    private static string Bool(bool b) => b ? "true" : "false";

    private async Task Eval(string js)
    {
        if (_ready) await _web.CoreWebView2.ExecuteScriptAsync(js);
    }
}
