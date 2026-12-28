using System.Collections.Immutable;
using System.Globalization;
using System.Text.Json.Nodes;

namespace AgentsMessager;

internal sealed record CLIGlobals(bool Json = false, bool Help = false, string? Session = null, string? Agent = null);

internal sealed class CLIUsage(string text) : AMError(text)
{
    internal string Text => Message;
}

internal abstract record CLIParsed
{
    private CLIParsed() { }

    // Text arguments of "-" are left for the runner to read from stdin.
    internal sealed record Request(OpDef Op, JsonObject Args, CLIGlobals Globals) : CLIParsed;
    internal sealed record Wait(CLIGlobals Globals) : CLIParsed;
    internal sealed record Help(string Text, CLIGlobals Globals) : CLIParsed;
    internal sealed record Usage(string Text, CLIGlobals Globals) : CLIParsed;
}

public sealed partial record OpDef
{
    internal ImmutableList<string> Words => Id.Split('.').ToImmutableList();
    internal string Path => string.Join(" ", Words);
    internal ImmutableList<OpArg> Positionals => Args.FindAll(a => a.Positional);
}

public sealed partial record OpArg
{
    internal string FlagName => Flag ?? "--" + Name.Replace('_', '-');
    internal string Shown => Positional ? $"<{Name}>" : FlagName;
}

internal static class CLIParse
{
    internal const int MaxText = 40000;

    // Preserve the order of first appearance in the op table.
    internal static ImmutableList<string> Groups => AgentsMessager.Ops.Table
        .Where(op => op.Id.Contains('.')).Select(op => op.Words[0]).Distinct(StringComparer.Ordinal).ToImmutableList();

    internal static string CanonGroup(string w) => w is "session" or "sessions" ? "chats" : w;

    internal static ImmutableList<OpDef> Ops(string group) =>
        AgentsMessager.Ops.Table.FindAll(op => op.Id.Contains('.') && op.Words[0] == group);

    internal static ImmutableList<OpDef> TopLevel => AgentsMessager.Ops.Table.FindAll(op => !op.Id.Contains('.'));

    internal static (string Name, string? Value) SplitFlag(string x)
    {
        var equals = x.IndexOf('=');
        return x.StartsWith("--", StringComparison.Ordinal) && equals >= 0
            ? (x[..equals], x[(equals + 1)..])
            : (x, null);
    }

    internal static bool ScanGlobal(IReadOnlyList<string> t, ref int i, ref CLIGlobals g)
    {
        switch (t[i])
        {
            case "--json": g = g with { Json = true }; break;
            case "--help":
            case "-h": g = g with { Help = true }; break;
            default:
                var (name, inline) = SplitFlag(t[i]);
                if (name is not ("--session" or "--agent"))
                    return false;
                var value = TakeValue(t, ref i, name, inline);
                if (name == "--session")
                {
                    if (Text.Count(value) is < 1 or > 200)
                        throw new CLIUsage("--session needs 1 to 200 characters");
                    g = g with { Session = value };
                }
                else
                {
                    if (value.Length == 0)
                        throw new CLIUsage("--agent needs a label");
                    g = g with { Agent = value };
                }
                break;
        }
        i++;
        return true;
    }

    // These flags count even if another error comes first.
    internal static CLIGlobals Prescan(IReadOnlyList<string> t)
    {
        var head = t.TakeWhile(s => s != "--");
        return new CLIGlobals(Json: head.Contains("--json"), Help: head.Any(s => s is "--help" or "-h"));
    }

    internal static ImmutableList<string> Closest(string w, IReadOnlyList<string> all)
    {
        if (w.Length == 0)
            return all.ToImmutableList();

        var lower = w.ToLowerInvariant();
        var threshold = Math.Max(2, Text.Count(w) / 3);
        var scored = all.Select(candidate =>
        {
            var other = candidate.ToLowerInvariant();
            var distance = other.Contains(lower, StringComparison.Ordinal) || lower.Contains(other, StringComparison.Ordinal)
                ? 0 : Distance(lower, other);
            return (candidate, distance);
        }).Where(score => score.distance <= threshold)
            .OrderBy(score => score.distance)
            .ThenBy(score => score.candidate, StringComparer.Ordinal)
            .Take(3).Select(score => score.candidate).ToImmutableList();
        return scored.Count == 0 ? all.ToImmutableList() : scored;
    }

    private static int Distance(string word, string candidate)
    {
        var row = Enumerable.Range(0, candidate.Length + 1).ToArray();
        var i = 0;
        var remaining = word.AsSpan();
        while (!remaining.IsEmpty)
        {
            var length = StringInfo.GetNextTextElementLength(remaining);
            var element = remaining[..length];
            remaining = remaining[length..];
            var previous = row[0];
            row[0] = ++i;
            for (var j = 1; j < row.Length; j++)
            {
                var current = row[j];
                var equal = element.Length == 1 && element[0] == candidate[j - 1];
                row[j] = Math.Min(Math.Min(current + 1, row[j - 1] + 1), previous + (equal ? 0 : 1));
                previous = current;
            }
        }
        return row[^1];
    }

    internal static string Usage(string msg, string hint = "") =>
        $"agents-messager: {msg}" + (hint.Length == 0 ? "" : "\n" + hint);

    internal static JsonNode Convert(OpArg a, string v)
    {
        switch (a.Kind)
        {
            case OpArgKind.String:
            case OpArgKind.Text:
                return JsonValue.Create(v);
            case OpArgKind.Paths:
                return new JsonArray(JsonValue.Create(v));
            case OpArgKind.Int:
                if (!TryWholeNumber(v, out var n))
                    throw new CLIUsage($"{a.Shown} needs a whole number, got '{Text.Prefix(v, 40)}'");
                if (a.Range is { } r && (n < r.Min || n > r.Max))
                    throw new CLIUsage(FormattableString.Invariant($"{a.Shown} must be {r.Min} to {r.Max}"));
                return n is >= int.MinValue and <= int.MaxValue ? JsonValue.Create((int)n) : JsonValue.Create(n);
            case OpArgKind.Bool:
                if (v is not ("true" or "false"))
                    throw new CLIUsage($"{a.Shown} takes no value (or true/false)");
                return JsonValue.Create(v == "true");
            default:
                throw new CLIUsage("bad arguments");
        }
    }

    internal static bool TryWholeNumber(string value, out long number)
    {
        number = 0;
        return !value.Contains('\0') &&
            long.TryParse(value, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out number);
    }

    internal static CLIParsed Parse(IReadOnlyList<string> t)
    {
        var g = Prescan(t);
        var command = new List<int>(2);
        string? word = null;
        try
        {
            var end = t.TakeWhile(s => s != "--").Count();
            var i = 0;
            while (i < end)
            {
                if (ScanGlobal(t, ref i, ref g))
                    continue;
                if (t[i].StartsWith('-') && t[i] != "-")
                    break;
                command.Add(i);
                word ??= CanonGroup(t[i]);
                i++;
                if (command.Count != 1 || !Groups.Contains(word))
                    break;
            }
        }
        catch (CLIUsage e)
        {
            return new CLIParsed.Usage(Usage(e.Text), g);
        }

        if (word is null)
            return g.Help ? new CLIParsed.Help(CLIHelp.Top(), g) : new CLIParsed.Usage(CLIHelp.Top(), g);
        if (word == "wait")
            return ParseWait(t.Where((_, i) => i != command[0]).ToArray());

        OpDef? op;
        if (Groups.Contains(word))
        {
            if (command.Count < 2)
                return g.Help ? new CLIParsed.Help(CLIHelp.Group(word), g)
                    : new CLIParsed.Usage(Usage($"`{word}` needs a verb", CLIHelp.Group(word)), g);

            var verb = t[command[1]];
            op = AgentsMessager.Ops.ById.GetValueOrDefault($"{word}.{verb}");
            if (op is null)
            {
                var near = Closest(verb, Ops(word).Select(o => o.Words[1]).ToArray());
                return new CLIParsed.Usage(Usage($"unknown verb `{word} {verb}`. Closest: " +
                    string.Join(", ", near.Select(s => $"{word} {s}")),
                    $"Run `agents-messager {word} --help` for the verbs."), g);
            }
        }
        else
        {
            op = TopLevel.Find(o => o.Id == word);
        }

        if (op is null)
        {
            var all = Groups.Concat(TopLevel.Select(o => o.Id)).Concat(CLIHelp.Plumbing.Select(p => p.Name)).ToArray();
            return new CLIParsed.Usage(Usage($"unknown command `{Text.Prefix(word, 40)}`. Closest: " +
                string.Join(", ", Closest(word, all)), "Run `agents-messager help` for all commands."), g);
        }
        if (g.Help)
            return new CLIParsed.Help(CLIHelp.Detail(op), g);

        try
        {
            var values = new JsonObject();
            var pos = new List<string>();
            var ended = false;
            for (var i = 0; i < t.Count;)
            {
                if (command.Contains(i))
                {
                    i++;
                    continue;
                }
                var x = t[i];
                if (!ended)
                {
                    if (x == "--")
                    {
                        ended = true;
                        i++;
                        continue;
                    }
                    if (ScanGlobal(t, ref i, ref g))
                        continue;
                    if (x.StartsWith("--", StringComparison.Ordinal))
                    {
                        var (name, inline) = SplitFlag(x);
                        var a = op.Args.Find(a => !a.Positional && a.FlagName == name) ??
                            throw new CLIUsage($"unknown option `{Text.Prefix(name, 40)}` for `{op.Path}` (a value that starts with -- goes after `--`)");
                        var value = a.Kind == OpArgKind.Bool ? inline ?? "true" : TakeValue(t, ref i, a.Shown, inline);
                        values[a.Name] = Convert(a, value);
                        i++;
                        continue;
                    }
                }
                pos.Add(x);
                i++;
            }

            var slots = op.Positionals;
            var rest = new List<string>();
            if (slots.LastOrDefault()?.Kind == OpArgKind.Paths && pos.Count >= slots.Count)
            {
                rest = pos[(slots.Count - 1)..];
                pos = pos[..(slots.Count - 1)];
            }
            if (pos.Count > slots.Count)
            {
                var quote = slots.LastOrDefault()?.Kind == OpArgKind.Text ? " (quote the text, or use - to read it from stdin)" : "";
                throw new CLIUsage($"unexpected argument `{Text.Prefix(pos[slots.Count], 40)}`" + quote);
            }
            foreach (var (a, value) in slots.Zip(pos))
                values[a.Name] = Convert(a, value);
            if (rest.Count != 0)
                values[slots[^1].Name] = new JsonArray(rest.Select(v => (JsonNode?)JsonValue.Create(v)).ToArray());
            if (op.Args.Find(a => a.Required && !values.ContainsKey(a.Name)) is { } missing)
                throw new CLIUsage($"missing {missing.Shown}");
            return new CLIParsed.Request(op, values, g);
        }
        catch (CLIUsage e)
        {
            return new CLIParsed.Usage(Usage(e.Text,
                $"usage: {CLIHelp.UsageLine(op)}\nrun `agents-messager {op.Path} --help` for details"), g);
        }
    }

    internal static CLIParsed ParseWait(IReadOnlyList<string> t)
    {
        var g = Prescan(t);
        var i = 0;
        try
        {
            while (i < t.Count && t[i] != "--")
                if (!ScanGlobal(t, ref i, ref g))
                    throw new CLIUsage($"unexpected argument `{Text.Prefix(t[i], 40)}` for `wait`");
        }
        catch (CLIUsage e)
        {
            if (!g.Help)
                return new CLIParsed.Usage(Usage(e.Text, $"usage: {CLIHelp.WaitUsage}"), g);
        }
        return g.Help ? new CLIParsed.Help(CLIHelp.WaitHelp, g) : new CLIParsed.Wait(g);
    }

    private static string TakeValue(IReadOnlyList<string> t, ref int i, string name, string? inline)
    {
        if (inline is not null)
            return inline;
        if (i + 1 >= t.Count)
            throw new CLIUsage($"{name} needs a value");
        return t[++i];
    }
}
