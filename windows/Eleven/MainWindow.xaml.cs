using Eleven.Core;
using Eleven.Views;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
// Disambiguate from System.Threading.Thread (in the default implicit usings).
using Thread = Eleven.Core.Thread;

namespace Eleven;

// The three-pane shell: a server rail → thread list → chat pane. Translates the iOS
// RootView / Mac RootView to Windows. Switching a workspace loads its sidebar (names
// + previews decrypted natively); selecting a thread mounts the embed feed.
public sealed partial class MainWindow : Window
{
    private WorkspaceViewModel? _active;

    public MainWindow()
    {
        InitializeComponent();
        Title = "Eleven";
        SystemBackdrop = new MicaBackdrop(); // modern Windows 11 material
        ExtendsContentIntoTitleBar = true;

        Rail.ItemsSource = App.State.Instances;
        if (App.State.Instances.Count > 0) Rail.SelectedIndex = 0;
        else ShowNoWorkspaces();

        _ = PushManager.RegisterAllAsync(); // best-effort WNS registration for saved workspaces
    }

    private void ShowNoWorkspaces()
    {
        ListTitle.Text = "Eleven";
        Chat.ShowEmpty();
    }

    private async void Rail_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (Rail.SelectedItem is not SavedInstance inst) return;
        _active = new WorkspaceViewModel(inst);
        ThreadList.ItemsSource = _active.Threads;
        ListTitle.Text = inst.DisplayName;
        Chat.ShowEmpty();
        ListProgress.Visibility = Visibility.Visible;
        await _active.RefreshAsync();
        ListProgress.Visibility = Visibility.Collapsed;
        ListTitle.Text = _active.InstanceName;
    }

    private void ThreadList_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_active is null || ThreadList.SelectedItem is not Thread t) return;
        _active.MarkRead(t);
        Chat.Load(_active.Instance, t, _active.MyUserId, _active.InstanceKeyB64);
    }

    private async void AddWorkspace_Click(object sender, RoutedEventArgs e) => await ShowJoinDialogAsync(null);

    private async void NewChat_Click(object sender, RoutedEventArgs e)
    {
        if (_active is not null) await ShowNewChatDialogAsync(_active);
    }

    /// Entry from a tapped elevenmessenger:// invite link (App.HandleActivation).
    public void HandleInviteLink(string link) => _ = ShowJoinDialogAsync(link);

    private async Task ShowJoinDialogAsync(string? prefillLink)
    {
        var join = new JoinView(prefillLink);
        var dlg = new ContentDialog
        {
            Title = "Add a workspace",
            Content = join,
            CloseButtonText = "Cancel",
            XamlRoot = Content.XamlRoot,
        };
        join.Joined += inst =>
        {
            App.State.Add(inst);
            dlg.Hide();
            Rail.SelectedItem = App.State.Instances.FirstOrDefault(i => i.Origin == inst.Origin);
            _ = PushManager.RegisterAllAsync();
        };
        await dlg.ShowAsync();
    }

    private async Task ShowNewChatDialogAsync(WorkspaceViewModel ws)
    {
        var view = new NewChatView(ws);
        var dlg = new ContentDialog
        {
            Title = "New chat",
            Content = view,
            CloseButtonText = "Cancel",
            XamlRoot = Content.XamlRoot,
        };
        view.Created += async threadId =>
        {
            dlg.Hide();
            await ws.RefreshAsync();
            var t = ws.Threads.FirstOrDefault(x => x.Id == threadId);
            if (t is not null) ThreadList.SelectedItem = t;
        };
        await dlg.ShowAsync();
    }
}
