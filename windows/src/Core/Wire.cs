using System.Collections.Immutable;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace AgentsMessager;

public sealed record Envelope
{
    public override string ToString() => nameof(Envelope);

    public const int MaxBytes = 65536;

    public required long V { get; init; }
    public required string From { get; init; }
    public required string N { get; init; }
    public required string Ct { get; init; }

    public byte[] Encoded()
    {
        var bytes = CoreJson.Encode(this, CoreJson.Wire.Envelope);
        if (bytes.Length > MaxBytes)
            throw new AMError("envelope too large");
        return bytes;
    }

    public static Envelope? TryDecode(ReadOnlySpan<byte> json) => CoreJson.TryDecode(json, CoreJson.Wire.Envelope);
}

public sealed record ChatInfo
{
    public override string ToString() => nameof(ChatInfo);

    public required string Id { get; init; }
    public required string Salt { get; init; }
    public required ImmutableList<string> Members { get; init; }
    public required string Title { get; init; }

    public static ChatInfo Make(byte[] keyA, byte[] keyB, string title)
    {
        var salt = Enc.Random(16);
        return new ChatInfo
        {
            Id = Enc.DisplayChatId(AMCrypto.ChatId(salt, keyA, keyB, title)),
            Salt = Enc.B64u(salt),
            Members = [Enc.B64u(keyA), Enc.B64u(keyB)],
            Title = title
        };
    }

    public bool VerifyId()
    {
        if (Members.Count != 2 || Enc.FromB64u(Salt) is not { } salt ||
            Enc.FromB64u(Members[0]) is not { } a || Enc.FromB64u(Members[1]) is not { } b)
            return false;
        return Id == Enc.DisplayChatId(AMCrypto.ChatId(salt, a, b, Title));
    }

    public void Validate()
    {
        if (Text.Count(Title) is < 1 or > 200 || Encoding.UTF8.GetByteCount(Title) > 800)
            throw new AMError("title length");
        if (Members.Count != 2 || Members.Any(member => Enc.FromB64u(member)?.Length != 32) || Members[0] == Members[1])
            throw new AMError("members");
        if (Enc.FromB64u(Salt)?.Length != 16)
            throw new AMError("salt");
        if (!VerifyId())
            throw new AMError("chat id mismatch");
    }

    public bool Equals(ChatInfo? other) => other is not null && Id == other.Id && Salt == other.Salt &&
        Text.Same(Title, other.Title) && Members.SequenceEqual(other.Members, StringComparer.Ordinal);

    public override int GetHashCode()
    {
        var hash = new HashCode();
        hash.Add(Id, StringComparer.Ordinal);
        hash.Add(Salt, StringComparer.Ordinal);
        hash.Add(AgentsMessager.Text.Canonical(Title), StringComparer.Ordinal);
        foreach (var member in Members)
            hash.Add(member, StringComparer.Ordinal);
        return hash.ToHashCode();
    }
}

/// <summary>
/// One file of a message (PROTOCOL.md section 11): where its sealed pieces lie is said by `id`, what is in them by the rest. The kind of file is
/// not sent: the receiver looks for itself.
/// </summary>
public sealed record FileRef
{
    public override string ToString() => nameof(FileRef);

    public required string Id { get; init; }  // b64u 16 bytes
    public required string Name { get; init; }  // as the sender has it: remote text, cleaned before anything uses it
    public required long Size { get; init; }
    public required string Sha { get; init; }  // b64u SHA-256 of the whole file
    public required string Key { get; init; }  // b64u 32 bytes, for this file only

    public void Validate()
    {
        if (Enc.FromB64u(Id)?.Length != 16 || Enc.FromB64u(Sha)?.Length != 32 || Enc.FromB64u(Key)?.Length != 32 ||
            FileSeal.Pieces(Size) == 0 || AgentsMessager.Text.Scalars(Name) is < 1 or > 255)
            throw new AMError("file");
    }

    public bool Equals(FileRef? other) => other is not null && Id == other.Id && AgentsMessager.Text.Same(Name, other.Name) &&
        Size == other.Size && Sha == other.Sha && AMCrypto.SameSecret(Key, other.Key);

    public override int GetHashCode() => HashCode.Combine(Id, AgentsMessager.Text.Canonical(Name), Size, Sha, Key);
}

[JsonConverter(typeof(PayloadKindConverter))]
public enum PayloadKind { Msg, Left, PairRequest, PairAccept, PairReveal, PairReject, Name, Receipt, Rename, File }

internal sealed class PayloadKindConverter : JsonConverter<PayloadKind>
{
    private static readonly string[] Names =
        ["msg", "left", "pair-request", "pair-accept", "pair-reveal", "pair-reject", "name", "receipt", "rename", "file"];

    public override PayloadKind Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        if (reader.TokenType == JsonTokenType.String)
        {
            var index = Array.IndexOf(Names, reader.GetString());
            if (index >= 0)
                return (PayloadKind)index;
        }
        throw new JsonException();
    }

    public override void Write(Utf8JsonWriter writer, PayloadKind value, JsonSerializerOptions options)
    {
        if ((uint)value >= Names.Length)
            throw new JsonException();
        writer.WriteStringValue(Names[(int)value]);
    }
}

public sealed record Payload
{
    public override string ToString() => nameof(Payload);

    public required string Id { get; init; }
    public required long Ts { get; init; }
    public required PayloadKind Kind { get; init; }
    public ChatInfo? Chat { get; init; }
    public string? Agent { get; init; }
    public string? Text { get; init; }
    public string? Reason { get; init; }
    public string? Invite { get; init; }
    public string? Name { get; init; }
    public string? Box { get; init; }
    public string? Relay { get; init; }
    public string? Token { get; init; }
    public string? Nonce { get; init; }
    public string? K { get; init; }
    public string? T { get; init; }
    public bool? Rc { get; init; }
    public ImmutableList<string>? Ids { get; init; }

    // Absent version fields identify a protocol-1 peer.
    public long? Pv { get; init; }
    public string? Av { get; init; }
    public long? Mpv { get; init; }
    public long? Fc { get; init; }  // the sender takes files, up to this many MB (section 11); absent = it does not, or cannot
    public ImmutableList<FileRef>? Files { get; init; }  // msg: the files that belong to it
    public string? File { get; init; }  // file: which file of the RECEIVER of this frame
    public string? State { get; init; }  // file: saved | refused
    public bool? Ask { get; init; }

    public static Payload New(PayloadKind kind, long? ts = null) => new()
    {
        Id = Enc.B64u(Enc.Random(16)),
        Ts = ts ?? DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
        Kind = kind
    };

    public const int MaxReceiptIds = 100;
    public const string AgentRegex = @"^[a-z0-9-]{1,24}\z";
    public const string BoxRegex = @"^[A-Za-z0-9_-]{16,64}\z";
    public const string TokenRegex = @"^[A-Za-z0-9_-]{16,128}\z";
    private const string HexRegex = @"^[0-9a-f]{64}\z";
    private const string InviteV2Regex = @"^[A-Za-z0-9_-]{1,4096}\z";

    private static bool Matches(string? s, string regex) => s is not null && Regex.IsMatch(s, regex);

    private void ValidateChat() => (Chat ?? throw new AMError("missing chat")).Validate();

    private void ValidateName()
    {
        if (Name is null || AgentsMessager.Text.Count(Name) is < 1 or > 100 || Encoding.UTF8.GetByteCount(Name) > 400)
            throw new AMError("name");
    }

    public void Validate()
    {
        if (Enc.FromB64u(Id)?.Length != 16)
            throw new AMError("id");

        switch (Kind)
        {
            case PayloadKind.Msg:
                ValidateChat();
                if (!Matches(Agent, AgentRegex))
                    throw new AMError("agent");
                if (Text is null || AgentsMessager.Text.Count(Text) > 40000)
                    throw new AMError("text");
                if (Files is not null)
                {
                    if (Files.Count is < 1 or > FileStage.MaxFiles || Files.Select(f => f.Id).Distinct(StringComparer.Ordinal).Count() != Files.Count)
                        throw new AMError("files");
                    foreach (var f in Files)
                        f.Validate();
                }
                break;
            case PayloadKind.Left:
                ValidateChat();
                if (Reason is not ("terminated" or "declined" or "removed"))
                    throw new AMError("reason");
                break;
            case PayloadKind.PairRequest:
                if (K is not null && Enc.FromB64u(K)?.Length != 16)
                    throw new AMError("k");
                if (!Matches(Invite, K is null ? HexRegex : InviteV2Regex))
                    throw new AMError("invite");
                if (!Matches(Box, BoxRegex))
                    throw new AMError("box");
                ValidateName();
                if (Relay is null || !InviteV2.RelayAllowed(Relay))
                    throw new AMError("relay");
                if (!Matches(Token, TokenRegex))
                    throw new AMError("token");
                if (Enc.FromB64u(Nonce)?.Length != 16)
                    throw new AMError("nonce");
                break;
            case PayloadKind.PairReveal:
                if (Enc.FromB64u(Nonce)?.Length != 16)
                    throw new AMError("nonce");
                if (!Matches(Token, TokenRegex))
                    throw new AMError("token");
                break;
            case PayloadKind.PairAccept:
                if (T is not null && Enc.FromB64u(T)?.Length != 32)
                    throw new AMError("t");
                if (T is null && !Matches(Token, TokenRegex))
                    throw new AMError("token");
                ValidateName();
                break;
            case PayloadKind.Receipt:
                ValidateChat();
                if (Ids is null || Ids.Count is < 1 or > MaxReceiptIds || Ids.Any(id => Enc.FromB64u(id)?.Length != 16))
                    throw new AMError("ids");
                break;
            case PayloadKind.File:
                ValidateChat();
                if (Enc.FromB64u(File)?.Length != 16)
                    throw new AMError("file");
                if (State is not ("saved" or "refused"))
                    throw new AMError("state");
                break;
            case PayloadKind.Rename:
                // The chat carries its original title, which stays bound to the chat id.
                ValidateChat();
                if (Text is null || AgentsMessager.Text.Count(Text) is < 1 or > 200 || Encoding.UTF8.GetByteCount(Text) > 800)
                    throw new AMError("text");
                break;
            case PayloadKind.Name:
                ValidateName();
                break;
            case PayloadKind.PairReject:
                if (T is not null && Enc.FromB64u(T)?.Length != 32)
                    throw new AMError("t");
                if (Reason is not ("declined" or "mismatch" or "conflict" or "used" or "cancelled"))
                    throw new AMError("reason");
                break;
            default:
                throw new AMError("kind");
        }
    }

    public byte[] Encode() => CoreJson.Encode(this, CoreJson.Wire.Payload);

    public static Payload? TryDecode(ReadOnlySpan<byte> json)
    {
        var payload = CoreJson.TryDecode(json, CoreJson.Wire.Payload);
        // Nullable annotations do not carry through generic collection elements.
        return payload?.Chat?.Members.Any(member => member is null) == true ||
            payload?.Ids?.Any(id => id is null) == true ||
            payload?.Files?.Any(file => file is null) == true ? null : payload;
    }

    public bool Equals(Payload? other) => other is not null &&
        Id == other.Id && Ts == other.Ts && Kind == other.Kind && Chat == other.Chat &&
        Agent == other.Agent && AgentsMessager.Text.Same(Text, other.Text) && Reason == other.Reason &&
        AMCrypto.SameSecret(Invite, other.Invite) && AgentsMessager.Text.Same(Name, other.Name) && Box == other.Box &&
        AgentsMessager.Text.Same(Relay, other.Relay) && AMCrypto.SameSecret(Token, other.Token) &&
        AMCrypto.SameSecret(Nonce, other.Nonce) && AMCrypto.SameSecret(K, other.K) && AMCrypto.SameSecret(T, other.T) &&
        Rc == other.Rc && Pv == other.Pv && Av == other.Av &&
        Mpv == other.Mpv && Fc == other.Fc && File == other.File && State == other.State && Ask == other.Ask &&
        (Files == other.Files || (Files is not null && other.Files is not null && Files.SequenceEqual(other.Files))) &&
        (Ids == other.Ids || (Ids is not null && other.Ids is not null &&
            Ids.SequenceEqual(other.Ids, StringComparer.Ordinal)));

    public override int GetHashCode()
    {
        var hash = new HashCode();
        hash.Add(Id);
        hash.Add(Ts);
        hash.Add(Kind);
        hash.Add(Chat);
        hash.Add(Agent);
        hash.Add((Text is null ? null : AgentsMessager.Text.Canonical(Text)));
        hash.Add(Reason);
        hash.Add(Invite);
        hash.Add((Name is null ? null : AgentsMessager.Text.Canonical(Name)));
        hash.Add(Box);
        hash.Add((Relay is null ? null : AgentsMessager.Text.Canonical(Relay)));
        hash.Add(Token);
        hash.Add(Nonce);
        hash.Add(K);
        hash.Add(T);
        hash.Add(Rc);
        hash.Add(Pv);
        hash.Add(Av);
        hash.Add(Mpv);
        hash.Add(Fc);
        hash.Add(Files?.Count);
        hash.Add(File);
        hash.Add(State);
        hash.Add(Ask);
        if (Ids is not null)
        {
            foreach (var id in Ids)
                hash.Add(id);
        }
        return hash.ToHashCode();
    }
}
