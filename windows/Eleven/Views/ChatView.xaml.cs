using Eleven.Core;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.Storage.Pickers;
using Windows.System;
using Windows.UI.Core;
// Disambiguate from System.Threading.Thread (in the default implicit usings).
using Thread = Eleven.Core.Thread;

namespace Eleven.Views;

// One thread's feed: a WebView2 running chat.js in embed mode + a native composer.
// The composer forwards typed text to window.lchatNative.sendText and staged photos
// to stageAttachment; reply/edit banners + errors mirror the web feed's posts back.
// Mirrors ios/LChat/Views/ChatView.swift.
public sealed partial class ChatView : UserControl
{
    private WebBridge? _bridge;

    public ChatView() => InitializeComponent();

    /// Open a thread. Rebuilds the embed feed for the new thread's key. (A per-thread
    /// WebView2 cache — the iOS FeedWebCache optimization — is a later refinement.)
    public async void Load(SavedInstance instance, Thread thread, string myUserId, string? instanceKeyB64)
    {
        EmptyState.Visibility = Visibility.Collapsed;
        ComposerHost.Visibility = Visibility.Visible;
        HeaderTitle.Text = thread.Title;
        HeaderAvatar.DisplayName = thread.Title;
        HeaderAvatar.ProfilePicture = null;
        _ = LoadHeaderAvatarAsync(thread);

        ResetBanners();
        Input.Text = "";
        UpdateSendEnabled();

        _bridge = new WebBridge(Feed, instance, thread, myUserId, instanceKeyB64);
        _bridge.ErrorRaised += msg => Dispatch(() => ShowError(msg));
        _bridge.ReplyingChanged += r => Dispatch(() => OnReplyingChanged(r));
        _bridge.EditingChanged += t => Dispatch(() => OnEditingChanged(t));
        _bridge.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName == nameof(WebBridge.AttachmentStaged)) Dispatch(UpdateSendEnabled);
        };
        await _bridge.StartAsync();
    }

    public void ShowEmpty()
    {
        EmptyState.Visibility = Visibility.Visible;
        ComposerHost.Visibility = Visibility.Collapsed;
        HeaderTitle.Text = "";
        HeaderAvatar.DisplayName = "";
    }

    private async Task LoadHeaderAvatarAsync(Thread thread)
    {
        if (thread.Avatar is null) return;
        var img = await AvatarLoader.LoadAsync(thread.Avatar);
        if (img is not null && HeaderTitle.Text == thread.Title) HeaderAvatar.ProfilePicture = img;
    }

    // ---- composer ----

    private void Input_TextChanged(object sender, TextChangedEventArgs e)
    {
        UpdateSendEnabled();
        _ = _bridge?.TypingAsync(!string.IsNullOrWhiteSpace(Input.Text));
    }

    private void Input_PreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key != VirtualKey.Enter) return;
        // Desktop: Enter sends, Shift+Enter inserts a newline (matches the web app).
        var shift = InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Shift)
            .HasFlag(CoreVirtualKeyStates.Down);
        if (shift) return;
        e.Handled = true;
        _ = SendAsync();
    }

    private void Send_Click(object sender, RoutedEventArgs e) => _ = SendAsync();

    private async Task SendAsync()
    {
        if (_bridge is null) return;
        var text = Input.Text;
        if (await _bridge.SendTextAsync(text)) Input.Text = ""; // clear only if the feed accepted it
    }

    private async void Attach_Click(object sender, RoutedEventArgs e)
    {
        if (_bridge is null) return;
        var picker = new FileOpenPicker { ViewMode = PickerViewMode.Thumbnail };
        picker.FileTypeFilter.Add(".jpg");
        picker.FileTypeFilter.Add(".jpeg");
        picker.FileTypeFilter.Add(".png");
        picker.FileTypeFilter.Add(".gif");
        picker.FileTypeFilter.Add(".webp");
        // WinUI 3 desktop: pickers must be associated with the window's HWND.
        WinRT.Interop.InitializeWithWindow.Initialize(picker, App.WindowHandle);

        var file = await picker.PickSingleFileAsync();
        if (file is null) return;
        var buffer = await Windows.Storage.FileIO.ReadBufferAsync(file);
        var bytes = new byte[buffer.Length];
        Windows.Storage.Streams.DataReader.FromBuffer(buffer).ReadBytes(bytes);
        var b64 = Convert.ToBase64String(bytes); // standard alphabet; the web decodes with atob
        var type = file.ContentType is { Length: > 0 } ct ? ct : "image/jpeg";
        await _bridge.StageAttachmentAsync(b64, file.Name, type);
    }

    private void UpdateSendEnabled() =>
        SendButton.IsEnabled = !string.IsNullOrWhiteSpace(Input.Text) || (_bridge?.AttachmentStaged ?? false);

    // ---- banners (mirror the web feed's reply/edit/error state) ----

    private void OnReplyingChanged((string Name, string Snippet)? r)
    {
        if (r is null) { ReplyBanner.IsOpen = false; return; }
        ReplyBanner.Title = $"Replying to {r.Value.Name}";
        ReplyBanner.Message = r.Value.Snippet;
        ReplyBanner.IsOpen = true;
    }

    private void OnEditingChanged(string? prefilled)
    {
        if (prefilled is null) { EditBanner.IsOpen = false; return; }
        EditBanner.IsOpen = true;
        Input.Text = prefilled;
        Input.SelectionStart = prefilled.Length;
        Input.Focus(FocusState.Programmatic);
    }

    private void ShowError(string msg)
    {
        ErrorBanner.Message = msg;
        ErrorBanner.IsOpen = true;
    }

    private void ReplyBanner_Closed(InfoBar sender, InfoBarClosedEventArgs args) => _ = _bridge?.CancelReplyAsync();
    private void EditBanner_Closed(InfoBar sender, InfoBarClosedEventArgs args) => _ = _bridge?.CancelEditAsync();

    private void ResetBanners()
    {
        ReplyBanner.IsOpen = false;
        EditBanner.IsOpen = false;
        ErrorBanner.IsOpen = false;
    }

    private void Dispatch(Action a) => DispatcherQueue.TryEnqueue(() => a());
}
