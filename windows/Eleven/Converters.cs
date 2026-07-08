using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Data;

namespace Eleven;

// bool → Visibility for x:Bind in XAML. (WinUI ships no built-in one, and `x:Load`
// with a binding isn't supported inside a DataTemplate — it crashes the XAML
// compiler — so a converter is the portable way to show/hide a templated element.)
public sealed partial class BoolToVisibilityConverter : IValueConverter
{
    public object Convert(object value, System.Type targetType, object parameter, string language) =>
        value is bool b && b ? Visibility.Visible : Visibility.Collapsed;

    public object ConvertBack(object value, System.Type targetType, object parameter, string language) =>
        value is Visibility v && v == Visibility.Visible;
}
