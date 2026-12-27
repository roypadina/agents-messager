using System.Collections;
using System.ComponentModel;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;

namespace AgentsMessager.App;

/// <summary>Shows build(snapshot()) and builds again only when the snapshot changed.</summary>
internal sealed class Live<T> : ContentControl where T : notnull
{
    public Live(INotifyPropertyChanged model, Func<T> snapshot, Func<T, UIElement> build, Action? beforeUpdate = null)
    {
        Focusable = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        var current = snapshot();
        Content = build(current);

        var pending = false;
        void Update(object? sender, PropertyChangedEventArgs e) => Queue();
        void Queue()
        {
            if (pending) return;
            pending = true;
            Dispatcher.BeginInvoke(DispatcherPriority.DataBind, () =>
            {
                pending = false;
                if (!IsLoaded) return;
                var next = snapshot();
                if (EqualityComparer<T>.Default.Equals(current, next)) return;
                current = next;
                var focus = LiveFocus.Capture(this);
                beforeUpdate?.Invoke();
                Content = build(next);
                focus?.Restore(this, bringIntoView: beforeUpdate is null);
            });
        }

        Loaded += (_, _) => { model.PropertyChanged += Update; Queue(); };
        Unloaded += (_, _) => model.PropertyChanged -= Update;
    }
}

/// <summary>A live snapshot whose rows compare by value, in display order.</summary>
internal readonly struct Rows<T>(IReadOnlyList<T> items) : IReadOnlyList<T>, IEquatable<Rows<T>>
{
    private readonly IReadOnlyList<T> values = items;
    public int Count => values.Count;
    public T this[int index] => values[index];
    public IEnumerator<T> GetEnumerator() => values.GetEnumerator();
    IEnumerator IEnumerable.GetEnumerator() => GetEnumerator();
    public bool Equals(Rows<T> other) => ReferenceEquals(values, other.values) || values.SequenceEqual(other.values);
    public override bool Equals(object? obj) => obj is Rows<T> other && Equals(other);
    public override int GetHashCode() => Count;
}

internal sealed record LiveFocus(FrameworkElement Element, string Id, string Name)
{
    public static LiveFocus? Capture(FrameworkElement root)
    {
        if (Keyboard.FocusedElement is not FrameworkElement focus || !root.IsAncestorOf(focus)) return null;
        return new(focus, AutomationProperties.GetAutomationId(focus), AutomationProperties.GetName(focus));
    }

    public void Restore(FrameworkElement root, bool bringIntoView = true)
    {
        root.Dispatcher.BeginInvoke(DispatcherPriority.Loaded, () =>
        {
            // A refresh in the background must not pull focus into this section.
            if (!root.IsVisible || Keyboard.FocusedElement is FrameworkElement current &&
                (root.IsAncestorOf(current) || current is not Window && current.IsVisible && current != Element))
                return;
            RequestBringIntoViewEventHandler keepScroll = (_, e) => e.Handled = true;
            if (!bringIntoView) root.RequestBringIntoView += keepScroll;
            try
            {
                if (root.IsAncestorOf(Element) && Element.Focus()) return;
                var target = Descendants(root).OfType<FrameworkElement>().FirstOrDefault(e => e.Focusable && e.IsEnabled && e.IsVisible &&
                    (Id.Length > 0 ? AutomationProperties.GetAutomationId(e) == Id : Name.Length > 0 && AutomationProperties.GetName(e) == Name));
                target?.Focus();
            }
            finally { if (!bringIntoView) root.RequestBringIntoView -= keepScroll; }
        });
    }

    public static IEnumerable<DependencyObject> Descendants(DependencyObject root)
    {
        for (var i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++)
        {
            var child = VisualTreeHelper.GetChild(root, i);
            yield return child;
            foreach (var nested in Descendants(child)) yield return nested;
        }
    }
}
