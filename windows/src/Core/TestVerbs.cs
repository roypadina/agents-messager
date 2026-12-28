#if DEBUG
using System.Text.Json;
using System.Text.Json.Nodes;

namespace AgentsMessager;

// These human-only actions run in-process on the daemon's engine, on a debug test home's socket.
public static class TestVerbs
{
    public static string Usage { get; } = """
        verbs: invite [name] [hours] | open <link> | continue-pairing <id> | pairings | confirm <id> <alias> | reject <id> | revoke <inviteId> | alerts | dismiss-alert <id> |
        connections | chats | transcript <chat> | terminate <chat> | decline <chat> | block <alias> on|off | remove <alias> |
        continue <chat> | ask-join <chat> <sessionId> | sessions |
        files | files-answer <id> yes|no | files-allow send|save <alias> | own <alias> on|off | files-folder <path>
        """.Replace("\r\n", "\n", StringComparison.Ordinal);

    public static async Task<byte[]> Handle(Engine engine, byte[] line)
    {
        var request = SocketJson.ParseObject(line);
        if (SocketJson.String(request?["verb"]) is not { } verb)
            return Reply(false, "bad request");

        var args = (request?["args"] as JsonArray)?.Select(SocketJson.String).ToArray();
        try
        {
            var strings = args is not null && Array.IndexOf(args, null) < 0 ? Array.ConvertAll(args, a => a!) : [];
            var text = await Run(engine, verb, strings);
            return Reply(true, text);
        }
        catch (Exception e)
        {
            return Reply(false, e.Message);
        }
    }

    internal static async Task<string> Key(Engine engine, string alias)
    {
        var lower = alias.ToLowerInvariant();
        var connection = (await engine.Connections()).Find(c => c.Alias.Length > 0 && Text.Same(c.Alias.ToLowerInvariant(), lower));
        return connection?.Key ?? throw new AMError($"no connection named {alias}");
    }

    internal static long Hours(string s) =>
        CLIParse.TryWholeNumber(s, out var hours) ? hours : throw new AMError("hours must be a number\n" + Usage);

    internal static string Line(PairingInfo p) =>
        $"{p.Id}\t{p.Role}\t{p.State}\t{p.CodeDisplay}" + (p.Reason is { } reason ? "\t" + reason : "");

    public static async Task<string> Run(Engine engine, string verb, IReadOnlyList<string> args)
    {
        string Arg(int i) => i < args.Count ? args[i] : throw new AMError("missing argument\n" + Usage);

        switch (verb)
        {
            case "invite":
                var expires = args.Count > 1 ? Hours(args[1]) * 3600d : 72 * 3600d;
                var invite = await engine.CreateInvite(args.FirstOrDefault(), expires);
                return invite.Link + "\n" + invite.AppLink;
            case "open":
                return Line(await engine.OpenInvite(Arg(0)));
            case "continue-pairing":
                return Line(await engine.ContinuePairing(Arg(0)));
            case "pairings":
                return string.Join("\n", (await engine.Pairings()).Select(Line));
            case "confirm":
                // Keep the pairing's id and current code bound even when the test calls the engine directly.
                var pairing = (await engine.Pairings()).Find(p => p.Id == args.FirstOrDefault()) ??
                    throw new AMError("no such pairing");
                await engine.ConfirmPairing(pairing.Id, pairing.Code, Arg(1));
                return "ok";
            case "reject":
                await engine.RejectPairing(Arg(0));
                return "ok";
            case "revoke":
                await engine.RevokeInvite(Arg(0));
                return "ok";
            case "alerts":
                return string.Join("\n", (await engine.Alerts()).Select(a =>
                    $"{a.Id}\t{Raw(a.Kind)}\t{a.PeerName ?? "-"}\t{a.NameHint ?? "-"}"));
            case "dismiss-alert":
                await engine.DismissAlert(Arg(0));
                return "ok";
            case "connections":
                return string.Join("\n", (await engine.Connections()).Select(c =>
                    $"{(c.Alias.Length == 0 ? "-" : c.Alias)}\t{c.Name}\t{Raw(c.State)}" + (c.Blocked == true ? "\tblocked" : "")));
            case "chats":
                return string.Join("\n", (await engine.Chats()).Select(c =>
                    FormattableString.Invariant($"{c.Info.Id}\t{Raw(c.State)}\t{c.Messages.Count} msgs\t{c.Info.Title}")));
            case "transcript":
                return string.Join("\n", (await engine.Transcript(Arg(0))).Select(m =>
                    FormattableString.Invariant($"{m.Seq}\t{(m.Mine ? "me" : "them")}\t[{m.Agent}] {m.Text}")));
            case "terminate":
                await engine.Terminate(Arg(0));
                return "ok";
            case "decline":
                await engine.Decline(Arg(0));
                return "ok";
            case "continue":
                await engine.ContinueChat(Arg(0));
                return "ok";
            case "block":
                var block = Arg(1);
                if (block is not ("on" or "off"))
                    throw new AMError("block <alias> on|off");
                await engine.Block(await Key(engine, Arg(0)), block == "on");
                return "ok";
            case "remove":
                await engine.Remove(await Key(engine, Arg(0)));
                return "ok";
            case "ask-join":
                await engine.AskSessionToJoin(Arg(0), Arg(1));
                return "ok";
            case "sessions":
                return await engine.On(() => string.Join("\n", engine.Sessions.Values.Select(session =>
                    $"{session.Info.Id}\t{session.Info.Agent}\t{session.Info.Cwd}\twake=" +
                    string.Join(",", session.Info.Wake.Select(w => $"{w.Adapter}:{w.Target}")) +
                    "\tjoined=" + string.Join(",", session.Joined.Keys.Order(StringComparer.Ordinal)))));
            case "files":
                return string.Join("\n", (await engine.FileQuestions()).Select(q =>
                    $"{q.Id}\t{q.Use.Word()}\t{q.Chat}\t{(q.Plain ? "true" : "false")}\t" + string.Join("|", q.Items.Select(i => i.Name))));
            case "files-answer":
                var yes = Arg(1) == "yes";
                var question = (await engine.FileQuestions()).Find(q => q.Id == Arg(0)) ?? throw new AMError($"no question {Arg(0)}");
                if (question.Use == FileUse.Send)
                    await engine.AnswerSend(question.Id, yes);
                else if (yes)
                    await engine.SaveFiles(question.Chat, question.Message!);
                else
                    await engine.RefuseFiles(question.Chat, question.Message!);
                return "ok";
            case "files-allow":
                await engine.AllowFiles(FileWords.Parse<FileUse>(Arg(0)) ?? throw new AMError("send or save"), null, await Key(engine, Arg(1)));
                return "ok";
            case "own":
                await engine.SetOwnComputer(await Key(engine, Arg(0)), Arg(1) == "on");
                return "ok";
            case "files-folder":
                await engine.SetFileSettings(folder: Arg(0));
                return "ok";
            default:
                throw new AMError($"unknown verb {verb}\n" + Usage);
        }
    }

    private static string Raw<T>(T value) where T : struct, Enum =>
        JsonNamingPolicy.CamelCase.ConvertName(value.ToString());

    private static byte[] Reply(bool ok, string text) => SocketJson.Encode(new JsonObject { ["ok"] = ok, ["text"] = text });
}
#endif
