namespace AgentsMessager;

/// <summary>Wires the same engine, relay and local socket for the daemon and the app.</summary>
public sealed class Runtime
{
    public Home Home { get; }
    public Engine Engine { get; }
    public RelayClient Relay { get; }
    internal AgentHost Host { get; }

    /// <summary>Only connect to the relay once the local listener has started.</summary>
    public static async Task<Runtime> Start(Action<string> log, Home? home = null, Action? onChange = null,
        Action<string>? onRequest = null)
    {
        home ??= Home.Current;
        var relayUrl = Identity.LoadOrCreate(home).Relay;
        if (!Uri.TryCreate(relayUrl, UriKind.RelativeOrAbsolute, out var origin))
            throw new AMError("bad relay url in identity.json");

        var relay = new RelayClient(origin);
        try
        {
            var config = new EngineConfig { ExcludedFolders = AppSettings.Load(home).Folders };
            var adapters = new WakeAdapters(home, log);
            var engine = new Engine(relay, home, wakeRunner: adapters.Runner(log), adapterTraits: adapters.Traits, config: config);
            var host = new AgentHost(engine, log);
            host.Start(home.File("agent.sock"));
            try
            {
                await engine.SetObservers(onChange, onRequest);
                await engine.Start();
            }
            catch
            {
                host.Stop();
                throw;
            }
            return new Runtime(home, engine, relay, host);
        }
        catch
        {
            relay.Dispose();
            throw;
        }
    }

    private Runtime(Home home, Engine engine, RelayClient relay, AgentHost host)
    {
        Home = home;
        Engine = engine;
        Relay = relay;
        Host = host;
    }

    public async Task Stop()
    {
        try { await Engine.Stop(); }  // Keep sessions for restart by stopping the engine before their sockets close.
        finally
        {
            try { Host.Stop(); }
            finally { Relay.Dispose(); }
        }
    }
}
