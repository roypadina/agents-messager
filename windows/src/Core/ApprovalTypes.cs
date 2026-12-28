using System.Collections.Immutable;
using System.Diagnostics;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace AgentsMessager;

public sealed record ApprovalChoice
{
    public enum ChoiceKind { Once, Until, Always, Deny }

    private ApprovalChoice(ChoiceKind kind, double? seconds = null) => (Kind, Seconds) = (kind, seconds);

    public ChoiceKind Kind { get; }
    public double? Seconds { get; }
    public static ApprovalChoice Once { get; } = new(ChoiceKind.Once);
    public static ApprovalChoice Until(double seconds) => new(ChoiceKind.Until, seconds);
    public static ApprovalChoice Always { get; } = new(ChoiceKind.Always);
    public static ApprovalChoice Deny { get; } = new(ChoiceKind.Deny);
}

public sealed record ApprovalRequest(string Id, string SessionId, string Token, string Agent, string Name, string Cwd,
    string? ChatId, string Topic, string With, bool Remembers, DateTimeOffset At, string? Stable,
    ApprovalChange? Change = null,  // set: the agent wants to change this (`ChatId` is null then)
    bool Twin = false,  // another running agent has the same session id: only "once" or "no" makes sense
    string? Person = null)  // the other person's key; null for a change
{
    public override string ToString() => nameof(ApprovalRequest);
}

/// <summary>A change to the user's own settings that needs a yes, once per change.</summary>
public sealed record ApprovalChange
{
    public enum ChangeKind { Folder, MyName, Unblock, Block, Remove }

    internal const string Folders = "folder|", Names = "name|", Unblocks = "unblock|";

    private ApprovalChange(ChangeKind kind, string value, string token) => (Kind, Value, Token) = (kind, value, Text.Canonical(token));

    public ChangeKind Kind { get; }
    /// <summary>What the pop-up shows: the folder, the new name, or who is unblocked.</summary>
    public string Value { get; }
    internal string Token { get; }

    /// <summary>Take it off the excluded list.</summary>
    public static ApprovalChange Folder(string folder) => new(ChangeKind.Folder, folder, Folders + folder);
    public static ApprovalChange MyName(string name) => new(ChangeKind.MyName, name, Names + name);
    public static ApprovalChange Unblock(string key, string name) => new(ChangeKind.Unblock, name, Unblocks + key);

    public static ApprovalChange Block(string key, string name) => new(ChangeKind.Block, name, "block|" + key);
    public static ApprovalChange Remove(string key, string name) => new(ChangeKind.Remove, name, "remove|" + key);
    /// <summary>Everything that can be asked about one connection.</summary>
    internal static bool About(string key, string token) => token == Unblock(key, "").Token || token == Block(key, "").Token || token == Remove(key, "").Token;

    /// <summary>For the agent: what the user has to allow, how to go on after a yes, what stays after a no.</summary>
    internal (string What, string Again, string Kept) Words => Kind switch
    {
        ChangeKind.Folder => ("taking this folder off the excluded list", "include_folder again with the same folder", "the folder stays on the excluded list"),
        ChangeKind.MyName => ("changing your user's name", "set_my_name again with the same name", "your user's name stays as it is"),
        ChangeKind.Block => ("blocking this connection", "block_connection again", "the connection stays as it is"),
        ChangeKind.Remove => ("removing this connection", "remove_connection again", "the connection stays as it is"),
        _ => ("unblocking this connection", "unblock_connection again", "the connection stays blocked"),
    };
}

public sealed record SavedApproval(string Id, string Agent, string Name, string ChatId, string Topic, string With,
    DateTimeOffset? Until, bool Remembers, string? Stable);

/// <summary>What a wide approval lets every agent on this computer use: one session, or every session with one person (later ones too, and starting new ones). Never a name: a person is their key.</summary>
public sealed record ApprovalScope
{
    private ApprovalScope(string? chat, string? person) => (Chat, Person) = (chat, person);

    public string? Chat { get; }
    public string? Person { get; }
    public static ApprovalScope Session(string chat) => new(chat, null);
    public static ApprovalScope EverySession(string person) => new(null, person);
    public override string ToString() => nameof(ApprovalScope);
}

/// <summary>"Every agent on this computer", for one session or one person. Set and taken back by the user in the app only.</summary>
public sealed record WideApproval(string Id, ApprovalScope Scope, string Topic, string With, DateTimeOffset? Until)
{
    public override string ToString() => nameof(WideApproval);
}

public sealed record AllowedAgent(string Id, string ChatId, string Agent, string Name, string? Stable, string? Cwd,
    AllowedAgent.ApprovalKind Kind, bool Remembers, bool Live)
{
    public sealed record ApprovalKind
    {
        public enum Mode { Once, Until, Always, Wide }

        private ApprovalKind(Mode kind, DateTimeOffset? expiration = null, ApprovalScope? scope = null) => (Kind, Expiration, Scope) = (kind, expiration, scope);

        public Mode Kind { get; }
        public DateTimeOffset? Expiration { get; }
        public static ApprovalKind Once { get; } = new(Mode.Once);
        public static ApprovalKind Until(DateTimeOffset expiration) => new(Mode.Until, expiration);
        public static ApprovalKind Always { get; } = new(Mode.Always);
        /// <summary>In it because every agent may; the user takes back the wide approval, not this row.</summary>
        public ApprovalScope? Scope { get; }
        public static ApprovalKind Wide(ApprovalScope scope) => new(Mode.Wide, null, scope);
    }
}

public sealed class ApprovalWait(string notice, bool denied) : Exception(notice), IEquatable<ApprovalWait>
{
    public string Notice => Message;
    public bool Denied { get; } = denied;

    public bool Equals(ApprovalWait? other) => other is not null && Denied == other.Denied && Text.Same(Notice, other.Notice);
    public override bool Equals(object? obj) => Equals(obj as ApprovalWait);
    public override int GetHashCode() => HashCode.Combine(AgentsMessager.Text.Canonical(Notice), Denied);
    public override string ToString() => Notice;
}

internal sealed record ApprovalGrant
{
    public override string ToString() => nameof(ApprovalGrant);

    public required string Id { get; init; }
    public required string Key { get; init; }
    public required string Chat { get; init; }
    public required string Agent { get; init; }
    public required string Name { get; init; }
    public long? Until { get; init; }
    public required long At { get; init; }
    public bool? Ephemeral { get; init; }
    public string? Stable { get; init; }
    public string? Cwd { get; init; }
}

/// <summary>A wide approval as stored. A scope this version does not know allows nothing, so a later version can add a narrower one.</summary>
internal sealed record ApprovalRule
{
    internal const string Session = "session", EverySession = "person";

    public override string ToString() => nameof(ApprovalRule);

    public required string Id { get; init; }
    public required string Scope { get; init; }
    public required string Person { get; init; }  // their key, for a session too: the rule ends with the connection
    public string? Chat { get; init; }  // of a `session`
    public long? Until { get; init; }  // ms; null = always
    public required long At { get; init; }

    /// <summary>`chat` null: a new session with that person.</summary>
    internal bool Covers(string? chat, string person, long now) => Person == person && !(Until <= now) && Scope switch
    {
        Session => Chat is not null && Chat == chat,
        EverySession => Chat is null,
        _ => false
    };

    [JsonIgnore]
    internal ApprovalScope? Target => Scope switch
    {
        Session when Chat is not null => ApprovalScope.Session(Chat),
        EverySession when Chat is null => ApprovalScope.EverySession(Person),
        _ => null
    };
}

// A separate file lets older apps save settings without overwriting approvals.
// `Rules` stands apart from `Grants`: a version before wide approvals reads the grants, knows nothing of the rules, and asks.
internal sealed record ApprovalFile : IJsonOnDeserialized
{
    public bool? Enabled { get; init; }
    public ImmutableList<ApprovalGrant>? Grants { get; init; }
    public ImmutableList<ApprovalRule>? Rules { get; init; }

    public static string Path(Home home) => home.File("approvals.json");

    /// <summary>The file is there but was not understood: the gate is on without grants, and `Save` keeps the file aside.</summary>
    [JsonIgnore] public bool Failed { get; init; }

    public static ApprovalFile Load(Home home)
    {
        for (var tries = 1; ; tries++)
        {
            try
            {
                if (Files.ReadIfExists(Path(home)) is not { } data)
                    return new ApprovalFile();
                return CoreJson.TryDecode(data, CoreJson.Wire.ApprovalFile) ?? new ApprovalFile { Enabled = true, Failed = true };
            }
            catch (AMError) when (tries < 5)
            {
                Thread.Sleep(100);  // a virus scanner or a backup holds a file only for a moment
            }
            catch (AMError)
            {
                return new ApprovalFile { Enabled = true, Failed = true };
            }
        }
    }

    /// <summary>`keepOld`: the file on disk was never understood, so a copy stays as `approvals.json.damaged`. A copy, not a rename: a missing file means "off".</summary>
    public void Save(Home home, bool keepOld)
    {
        var path = Path(home);
        try
        {
            if (keepOld && File.Exists(path))
                Files.Retrying(Stopwatch.GetTimestamp(), () => File.Copy(path, path + ".damaged", overwrite: true));
        }
        catch (Exception e) when (Files.IsFileError(e))
        {
            throw new AMError($"cannot read {path}");
        }
        Files.WriteAtomic(CoreJson.Encode(this, CoreJson.Wire.ApprovalFile), path);
    }

    void IJsonOnDeserialized.OnDeserialized()
    {
        if (Grants?.Any(grant => grant is null) == true || Rules?.Any(rule => rule is null) == true)
            throw new JsonException();
    }
}

public static partial class Doorbell
{
    internal static string Approved(string chat) =>
        $"agents-messager: your user approved this agent for session {chat}. Use join_chat, read_chat and send_message in it now.";

    internal static string Approved(ApprovalChange c) => $"agents-messager: your user approved {c.Words.What}. Call {c.Words.Again}.";

    internal static string Denied(ApprovalChange c) =>
        $"agents-messager: your user said no: {c.Words.Kept}. Do not retry or work around it; tell your user.";

    internal const string ApprovedNew =
        "agents-messager: your user approved starting that new session. Call create_chat again with the same user and title.";

    internal static string Denied(string subject) =>
        $"agents-messager: your user denied this agent access to {subject}. You cannot read or send in it. Do not retry or work around it; tell your user.";

    internal static string Revoked(string chat) =>
        $"agents-messager: your user took back this agent's approval for session {chat}. Your next call in it waits for approval again.";

    internal const string Overtaken =
        "agents-messager: your earlier request is closed: the setting was changed meanwhile. Look at it first, and ask again only if it is still needed.";

    internal const string GateOff = "agents-messager: your user no longer asks to approve agents. Retry what you were doing.";
}
