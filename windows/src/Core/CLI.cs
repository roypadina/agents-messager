using System.Collections;
using System.Globalization;
using System.Net;
using System.Runtime.InteropServices;
using System.Text.Json.Nodes;

namespace AgentsMessager;

public static partial class CLI
{
    internal static string Help => CLIHelp.Top();

    internal static void Say(string s) =>
        Console.Error.Write($"{DateTimeOffset.UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture)} {s}\n");

    internal static void Out(string s) => Console.Out.Write(s + "\n");

    public static Task<int> Run(IReadOnlyList<string> args) =>
        Run(args, CurrentEnvironment(), Environment.CurrentDirectory, new CLIIO());

    public static async Task<int> Run(IReadOnlyList<string> args, IReadOnlyDictionary<string, string> env, string cwd, CLIIO io)
    {
        switch (args.FirstOrDefault())
        {
            case "--version":
            case "-v":
                io.Out(AppInfo.Version);
                return 0;
            case "help":
                var rest = args.Skip(1).ToArray();
                if (rest is ["--markdown"])
                {
                    io.Out(CLIHelp.Markdown());
                    return 0;
                }
                if (rest.Length > 0)
                {
                    if (CLIHelp.PlumbingHelp(rest[0]) is { } text)
                    {
                        io.Out(text);
                        return 0;
                    }
                    return await Client([.. rest, "--help"], env, cwd, io);
                }
                io.Out(Help);
                return 0;
            case "--help":
            case "-h":
                io.Out(Help);
                return 0;
            case null:
                io.Out(Help);
                return 2;
            case "daemon":
                return await Daemon();
            case "doctor":
                return await Doctor();
            case "mcp":
                using (var input = Console.OpenStandardInput())
                using (var output = Console.OpenStandardOutput())
                    MCPServer.Stdio().Serve(input, output);
                return 0;
            case "hook":
                return Hooks.Main(args.Skip(1).ToArray());
            case "instructions":
                return Instructions(args.Skip(1).ToArray(), io);
            case "test":
                return Test(args.Skip(1).ToArray());
            case "setup":
                return Setup(args.Skip(1).ToArray());
            default:
                return await Client(args, env, cwd, io);
        }
    }

    // Here --agent picks an instructions file instead of naming a session.
    internal static int Instructions(IReadOnlyList<string> args, CLIIO io)
    {
        var g = new CLIGlobals();
        var i = 0;
        var hint = "usage: agents-messager " + CLIHelp.InstructionsUsage;
        try
        {
            while (i < args.Count)
                if (!CLIParse.ScanGlobal(args, ref i, ref g))
                    throw new CLIUsage($"unexpected argument `{Text.Prefix(args[i], 40)}` for `instructions`");
        }
        catch (CLIUsage e)
        {
            return Fail(CLIParse.Usage(e.Text, hint), 2, g.Json, io);
        }

        if (g.Help)
        {
            io.Out(CLIHelp.PlumbingHelp("instructions") ?? "");
            return 0;
        }
        var agent = g.Agent ?? "generic";
        if (AgentInstructions.Text(agent) is not { } text)
            return Fail(CLIParse.Usage($"unknown agent `{Text.Prefix(agent, 40)}`: use claude, codex or generic", hint), 2, g.Json, io);
        io.Out(g.Json ? JsonLine(new JsonObject
        {
            ["ok"] = true, ["data"] = new JsonObject { ["agent"] = agent, ["text"] = text }, ["exit"] = 0
        }) : text);
        return 0;
    }

    internal static async Task<int> Daemon()
    {
        try
        {
            var home = Home.Current;
            var runtime = await Runtime.Start(Say, home, onRequest: chat => Say($"request: new messages in chat {chat} that no session has joined"));
            try
            {
                var engine = runtime.Engine;
                using var testServer = OpenTestSocket(home, engine);
                Say($"daemon up: home {home.Path}, relay {engine.Identity.Relay}, box {Text.Prefix(engine.Identity.Box, 6)}..., test socket {(testServer is null ? "false" : "true")}");

                var signal = new TaskCompletionSource<int>(TaskCreationOptions.RunContinuationsAsynchronously);
                using var terminate = PosixSignalRegistration.Create(PosixSignal.SIGTERM, context =>
                {
                    context.Cancel = true;
                    signal.TrySetResult(15);
                });
                using var interrupt = PosixSignalRegistration.Create(PosixSignal.SIGINT, context =>
                {
                    context.Cancel = true;
                    signal.TrySetResult(2);
                });
                Say(FormattableString.Invariant($"signal {await signal.Task}: shutting down"));
            }
            finally
            {
                await runtime.Stop();
            }
            return 0;
        }
        catch (Exception e)
        {
            Say($"daemon failed: {e.Message}");
            return 1;
        }
    }

    private static AgentSocketServer? OpenTestSocket(Home home, Engine engine)
    {
#if DEBUG // Test verbs can confirm pairings in-process. Only a debug test home may expose them.
        if (home.IsTestHome)
        {
            // Home refuses the Mac app's data folder. Only Windows has a default home this engine can use.
            if (OperatingSystem.IsWindows() && ReadIdentity(new Home(Home.DefaultPath)) is { } real &&
                (real.Box == engine.Identity.Box || AMCrypto.SameSecret(StoredPrivateKey(real), engine.Identity.PrivateKey)))
            {
                Say("test home shares the default home's identity: test.sock not opened");
                return null;
            }
            return new AgentSocketServer(home.File("test.sock"), (_, line) => TestVerbs.Handle(engine, line));
        }
#endif
        return null;
    }

#if DEBUG
    private static string? StoredPrivateKey(Identity identity)
    {
        const string protectedPrefix = "dpapi:";
        if (!identity.PrivateKey.StartsWith(protectedPrefix, StringComparison.Ordinal))
            return identity.PrivateKey;
        try { return Identity.Protector.Unprotect(identity.PrivateKey[protectedPrefix.Length..]); }
        catch (Exception) { return null; }
    }
#endif

    internal static int Setup(IReadOnlyList<string> args)
    {
        var parts = new List<AgentsMessager.Setup.Part>();
        var dry = false;
        var uninstall = args.FirstOrDefault() == "uninstall";
        foreach (var arg in args.Skip(uninstall ? 1 : 0))
        {
            switch (arg)
            {
                case "--claude": parts.Add(AgentsMessager.Setup.Part.Claude); break;
                case "--codex": parts.Add(AgentsMessager.Setup.Part.Codex); break;
                case "--cli": parts.Add(AgentsMessager.Setup.Part.Cli); break;
                case "--dry-run": dry = true; break;
                default:
                    Console.Error.Write($"agents-messager setup: unknown argument {arg}\n{Help}\n");
                    return 2;
            }
        }
        var setup = new AgentsMessager.Setup(dryRun: dry);
        var result = uninstall ? setup.Uninstall(parts) : setup.Install(parts);
        Out(result.Text);
        return result.Ok ? 0 : 1;
    }

    internal static int Test(IReadOnlyList<string> args)
    {
#if !DEBUG
        Console.Error.Write("agents-messager test: not in this build (test verbs exist only in debug builds).\n");
        return 2;
#else
        const string refusal = "agents-messager test: refused. Set AGENTS_MESSAGER_HOME to a non-default test folder; pairing confirm, block, remove and terminate belong to the app window.\n";
        if (string.IsNullOrEmpty(Environment.GetEnvironmentVariable("AGENTS_MESSAGER_HOME")))
        {
            Console.Error.Write(refusal);
            return 2;
        }

        Home home;
        try { home = Home.Current; }
        catch (AMError)
        {
            Console.Error.Write(refusal);
            return 2;
        }
        if (!home.IsTestHome)
        {
            Console.Error.Write(refusal);
            return 2;
        }
        if (args.Count == 0)
        {
            Out(TestVerbs.Usage);
            return 2;
        }

        try
        {
            var reply = AgentSocketClient.Call(home.File("test.sock"), new JsonObject
            {
                ["verb"] = args[0], ["args"] = new JsonArray(args.Skip(1).Select(a => (JsonNode?)JsonValue.Create(a)).ToArray())
            });
            Out(SocketJson.String(reply["text"]) ?? "");
            return SocketJson.Bool(reply["ok"]) == true ? 0 : 1;
        }
        catch (AgentSocketError.NotRunning)
        {
            Console.Error.Write("no daemon on this test home (run `agents-messager daemon` first)\n");
            return 3;
        }
        catch (Exception e)
        {
            Console.Error.Write(e.Message + "\n");
            return 1;
        }
#endif
    }

    internal static async Task<int> Doctor()
    {
        Home home;
        try { home = Home.Current; }
        catch (AMError e)
        {
            Out("FAIL  " + e.Message);
            return 1;
        }

        var bad = false;
        void Line(bool ok, string s)
        {
            Out((ok ? "ok    " : "FAIL  ") + s);
            bad |= !ok;
        }

        Out($"home: {home.Path}" + (home.IsTestHome ? " (test home)" : ""));
        var relay = Identity.DefaultRelay;
        if (ReadIdentity(home) is { } identity)
        {
            Line(true, $"identity: {identity.Name}, box {Text.Prefix(identity.Box, 6)}...");
            relay = identity.Relay;
        }
        else
        {
            Line(false, "identity: missing or unreadable (the daemon creates it)");
        }

        if (Uri.TryCreate(relay + "/v1/health", UriKind.Absolute, out var url))
        {
            using var client = new HttpClient { Timeout = TimeSpan.FromSeconds(8) };
            var healthy = false;
            try
            {
                using var response = await client.GetAsync(url);
                healthy = response.StatusCode == HttpStatusCode.OK;
            }
            catch (Exception e) when (e is HttpRequestException or OperationCanceledException or NotSupportedException) { }
            Line(healthy, $"relay: {relay} " + (healthy ? "healthy" : "not reachable"));
        }
        else
        {
            Line(false, $"relay: invalid url {relay}");
        }

        var socket = home.File("agent.sock");
        try
        {
            using var connection = AgentSocketClient.Connect(socket);
            Line(true, $"socket: listening at {socket}");
        }
        catch (AgentSocketError.Io e) when (OperatingSystem.IsWindows())
        {
            Line(false, "socket: " + e.Message);
        }
        catch (AgentSocketError)
        {
            Line(false, $"socket: nobody listens at {socket}");
        }

        var wake = WakeAdapters.Doctor();
        if (OperatingSystem.IsWindows()) Out("info  " + wake.Text);  // known, nothing to repair
        else Line(wake.Ok, wake.Text);
        foreach (var (ok, text) in new AgentsMessager.Setup().Status())
        {
            // Any other agent can use CLI or MCP without the Claude Code or Codex wiring.
            if (!ok && (text.StartsWith("claude plugin", StringComparison.Ordinal) || text.StartsWith("codex block", StringComparison.Ordinal)))
                Out("info  " + text);
            else
                Line(ok, text);
        }
        return bad ? 1 : 0;
    }

    private static Identity? ReadIdentity(Home home)
    {
        try
        {
            return Files.ReadIfExists(home.IdentityPath) is { } data ? CoreJson.TryDecode(data, CoreJson.Wire.Identity) : null;
        }
        catch (Exception e) when (e is AMError or IOException or UnauthorizedAccessException or InvalidOperationException)
        {
            return null;
        }
    }

    private static Dictionary<string, string> CurrentEnvironment() =>
        Environment.GetEnvironmentVariables().Cast<DictionaryEntry>()
            .ToDictionary(entry => (string)entry.Key, entry => (string)entry.Value!,
                OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal);
}
