using System.Runtime.CompilerServices;

namespace AgentsMessager.Tests;

/// <summary>
/// One test class runs per processor, and many tests block their pool thread (they use the synchronous client, or wait for a
/// child process). At the start of a run they held every thread, a new one comes only about once a second, and a server in the
/// same process could not accept within the client's 3 seconds. Threads are made only when needed.
/// </summary>
internal static class TestPool
{
#pragma warning disable CA2255 // it must be there before the first test of whichever class runs first
    [ModuleInitializer]
    internal static void Use() => ThreadPool.SetMinThreads(200, 200);
#pragma warning restore CA2255
}
