using System.Collections.Immutable;
using System.ComponentModel;
using System.Runtime.CompilerServices;

namespace AgentsMessager.App;

/// <summary>Tells the windows which property changed. Swift publishes every assignment; here only a real change does, so a list on screen does not jump.</summary>
public abstract class Observable : INotifyPropertyChanged
{
    public event PropertyChangedEventHandler? PropertyChanged;

    protected virtual void Raise(string name) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));

    protected void Set<T>(ref T field, T value, [CallerMemberName] string name = "")
    {
        if (EqualityComparer<T>.Default.Equals(field, value))
            return;
        field = value;
        Raise(name);
    }

    /// <summary>Two immutable lists are only equal when they are the same object, so their items are compared.</summary>
    protected void SetList<T>(ref ImmutableList<T> field, ImmutableList<T> value, Func<T, T, bool>? same = null, [CallerMemberName] string name = "")
    {
        same ??= EqualityComparer<T>.Default.Equals;
        if (field.Count == value.Count && field.Zip(value, same).All(equal => equal))
            return;
        field = value;
        Raise(name);
    }
}
