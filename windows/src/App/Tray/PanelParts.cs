using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Diagnostics;
using PadinaDesign;
using static PadinaDesign.PD;

namespace AgentsMessager.App;

internal static class PanelParts
{
    internal static TextBlock Hint(string words, bool problem = false) => MainParts.Hint(words, problem);

    internal static TextBox Entry(string name, string value, Action<string> changed, string hint = "", bool mono = false)
    {
        var input = MainParts.Field(name, value, hint);
        if (mono) input.FlowDirection = FlowDirection.LeftToRight;
        input.TextChanged += (_, _) =>
        {
            if (mono) input.FlowDirection = FlowDirection.LeftToRight;
            changed(input.Text);
        };
        return input;
    }

    internal static TextBox Selectable(string name, string value, PDFont font) =>
        MainParts.Selectable(value, font, name);

    internal static UIElement KindLine(PDMark mark, string kind, string place, string? waiting = null)
    {
        var label = Text(kind, PDFont.SmallStrong, PDColor.MarkInk(mark));
        const string ink = PDColor.SecondaryInk;
        var end = waiting is null ? null : Text("· " + waiting, PDFont.Meta, ink).Margin(4);
        var line = new Grid { HorizontalAlignment = HorizontalAlignment.Left };
        // The place gets what the other words leave, and they follow it directly.
        line.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        line.ColumnDefinitions.Add(new ColumnDefinition());
        line.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var words = Said(place.Length == 0 ? "" : "· " + place, PDFont.Meta, ink, lines: 1);
        line.Children.Add(label.Margin(0, 0, 4));
        Grid.SetColumn(words, 1);
        line.Children.Add(words);
        if (end is not null) { Grid.SetColumn(end, 2); line.Children.Add(end); }
        return line;
    }

    internal static void WindowKeys(Window window, Action? settings = null, bool escape = false)
    {
        window.PreviewKeyDown += (_, e) =>
        {
            if (Keyboard.Modifiers == ModifierKeys.Control && e.Key == Key.OemComma && settings is not null)
                settings();
            else if ((Keyboard.Modifiers == ModifierKeys.Control && e.Key == Key.W) || (escape && e.Key == Key.Escape))
                window.Close();
            else return;
            e.Handled = true;
        };
    }

    internal static void Open(Uri uri, Action<string> error)
    {
        try { Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true })?.Dispose(); }
        catch (Exception e) when (e is System.ComponentModel.Win32Exception or InvalidOperationException)
        {
            // Shell errors can echo the entire mailto URL, including the invite.
            error("Could not open the link.");
        }
    }

    internal static void OpenReleases(AppModel model) => Open(new Uri(CompatText.ReleasesPage), message => model.Error = message);

    internal static PDStepBox StepBox(string step, PDButton action)
    {
        var words = Runs(PDFont.Body, ("First: ", PDColor.Ink, false), (step, PDColor.Ink, true));
        words.TextWrapping = TextWrapping.Wrap;
        return new(words, action);
    }

    internal static PDSetupSheet ReadingOrder(PDSetupSheet sheet)
    {
        var body = sheet.Children[2];
        var buttons = sheet.Children[1];
        KeyboardNavigation.SetTabNavigation(body, KeyboardNavigationMode.Local);
        KeyboardNavigation.SetTabNavigation(buttons, KeyboardNavigationMode.Local);
        KeyboardNavigation.SetTabIndex(body, 0);
        KeyboardNavigation.SetTabIndex(buttons, 1);
        return sheet;
    }

    internal static void FocusFirst(object sender, RoutedEventArgs _) =>
        ((FrameworkElement)sender).MoveFocus(new TraversalRequest(FocusNavigationDirection.First));

    internal static ScrollViewer Scroll(UIElement content, double maxHeight = double.PositiveInfinity) => new()
    {
        Content = content, MaxHeight = maxHeight, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Focusable = false
    };
}
