namespace AgentsMessager;

/// <summary>
/// The Swift engine is an `actor`: one piece of work at a time, and other work may enter wherever it awaits. This gives C# the
/// same rule. Everything that touches an actor's state runs inside <see cref="On(Action)"/>; code between two awaits is never
/// interrupted, and after an await it continues on the actor again. Never `ConfigureAwait(false)` in actor code: it leaves the actor.
/// </summary>
public abstract class Actor
{
    private readonly TaskScheduler scheduler = new ConcurrentExclusiveSchedulerPair().ExclusiveScheduler;

    /// <summary>True while the caller already runs on this actor (then calls run at once, like a call inside a Swift actor).</summary>
    protected internal bool IsCurrent => TaskScheduler.Current == scheduler;

    protected internal Task On(Action work) => On(() => { work(); return true; });

    protected internal Task<T> On<T>(Func<T> work)
    {
        if (!IsCurrent) return Task.Factory.StartNew(work, CancellationToken.None, TaskCreationOptions.DenyChildAttach, scheduler);
        try { return Task.FromResult(work()); }
        catch (Exception e) { return Task.FromException<T>(e); }
    }

    protected internal Task On(Func<Task> work) => IsCurrent
        ? work() : Task.Factory.StartNew(work, CancellationToken.None, TaskCreationOptions.DenyChildAttach, scheduler).Unwrap();

    protected internal Task<T> On<T>(Func<Task<T>> work) => IsCurrent
        ? work() : Task.Factory.StartNew(work, CancellationToken.None, TaskCreationOptions.DenyChildAttach, scheduler).Unwrap();

    protected static Task<T> Off<T>(Func<Task<T>> work) => Task.Run(work);
    protected static Task Off(Func<Task> work) => Task.Run(work);

    /// <summary>Swift's `Task { await self.work() }`: queued on the actor, starts after the code that is running now reaches an await.</summary>
    protected internal void Spawn(Func<Task> work) =>
        _ = Task.Factory.StartNew(work, CancellationToken.None, TaskCreationOptions.DenyChildAttach, scheduler);
}
