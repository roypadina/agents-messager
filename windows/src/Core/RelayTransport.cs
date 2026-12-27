namespace AgentsMessager;

/// <param name="Tok">sha256hex of the sender's Bearer token, as the relay reports it; null from a relay that does not send it.</param>
public sealed record RelayMessage(long Id, long Ts, string Body, string? Tok = null)
{
    public override string ToString() => nameof(RelayMessage);
}

public abstract record PostResult
{
    private PostResult() { }
    public sealed record Ok(long Id) : PostResult;
    /// <summary>403: unknown box, or unknown / used-up / expired token.</summary>
    public sealed record Forbidden : PostResult;
    /// <summary>413: body over 65536 bytes.</summary>
    public sealed record TooLarge : PostResult;
    /// <summary>Network error, 429, 5xx, anything else: try again later.</summary>
    public sealed record Retry(string Why) : PostResult;
}

/// <summary>The engine's view of the relay. Real = `RelayClient`; tests use `FakeRelay` transports.</summary>
public interface IRelayTransport
{
    /// <summary>true = connected, false = disconnected. Set before `Start`.</summary>
    Action<bool>? OnConnectionChange { get; set; }
    /// <summary>The relay's answer to this app's version (frame `version`); never called by a relay that does not send one. Set before `Start`.</summary>
    Action<RelayVersion>? OnRelayVersion { get; set; }
    /// <summary>Connects to my own box and calls `onFrame` serially, in id order, for every waiting and every new message.</summary>
    void Start(string box, string readToken, Func<RelayMessage, Task> onFrame);
    /// <summary>Best effort: an ack lost on a dead socket just means the message is delivered again (the engine dedupes).</summary>
    void Ack(long id);
    /// <summary>Resolves on the relay's `ok` frame; throws after 15 s without one.</summary>
    Task Allow(string hash, int? uses, long? exp);
    Task Revoke(string hash);
    /// <summary>POST to someone's box. Only scheme, host and port of `relayOrigin` are used.</summary>
    Task<PostResult> Post(Uri relayOrigin, string box, string token, byte[] body);
    void Stop();
}

/// <summary>The relay's answer to this app's version on connect. No answer (an older or self-hosted relay) = no upgrade needed.</summary>
public sealed record RelayVersion(bool Upgrade, int MinProto, string MinApp);
