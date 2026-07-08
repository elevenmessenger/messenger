using Eleven.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Eleven.Views;

// New chat / group picker. One person → a DM, several → a group. Delegates to
// WorkspaceViewModel.CreateChatAsync, which generates a fresh thread key, ECIES-wraps
// it to each member, and creates the thread server-side. Mirrors ios/LChat
// NewChatView + NewGroupView.
public sealed partial class NewChatView : UserControl
{
    public event Action<string>? Created; // new (or deduped) thread id

    private readonly WorkspaceViewModel _ws;

    public NewChatView(WorkspaceViewModel ws)
    {
        InitializeComponent();
        _ws = ws;
        // People only (agents/bots appear too, badged) — never ourselves.
        People.ItemsSource = ws.Roster.Where(r => r.UserId != ws.MyUserId).ToList();
    }

    private void People_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        var n = People.SelectedItems.Count;
        GroupName.Visibility = n > 1 ? Visibility.Visible : Visibility.Collapsed;
        CreateButton.IsEnabled = n > 0;
    }

    private async void Create_Click(object sender, RoutedEventArgs e)
    {
        var ids = People.SelectedItems.OfType<RosterEntry>().Select(r => r.UserId).ToList();
        if (ids.Count == 0) return;

        CreateButton.IsEnabled = false;
        ErrorBar.IsOpen = false;
        var name = ids.Count > 1 ? GroupName.Text : null;
        var threadId = await _ws.CreateChatAsync(ids, name);
        if (threadId is null)
        {
            ErrorBar.Message = "Couldn't start the chat. Try again.";
            ErrorBar.IsOpen = true;
            CreateButton.IsEnabled = true;
            return;
        }
        Created?.Invoke(threadId);
    }
}
