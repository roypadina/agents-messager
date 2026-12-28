import Foundation

public struct RelayMessage: Sendable, Equatable {
    public var id: Int
    public var ts: Int64
    public var body: String
    /// sha256hex of the sender's Bearer token, as the relay reports it; nil from a relay that does not send it.
    public var tok: String?
    public init(id: Int, ts: Int64, body: String, tok: String? = nil) { self.id = id; self.ts = ts; self.body = body; self.tok = tok }
}

public enum PostResult: Sendable, Equatable {
    case ok(Int)
    /// 403: unknown box, or unknown / used-up / expired token.
    case forbidden
    /// 413: body over 65536 bytes.
    case tooLarge
    /// Network error, 429, 5xx, anything else: try again later.
    case retry(String)
}

/// The relay's answer about a file (PROTOCOL.md section 11).
public enum FileAnswer: Sendable, Equatable {
    case ok(Data)
    /// It will not work by trying again: the status and the relay's word. 404 to `fileCreate` = a relay from before files.
    case no(Int, String)
    /// Network error, 429, 5xx.
    case retry(String)
}

/// The engine's view of the relay. Real = `RelayClient`; tests use `FakeRelay` transports.
public protocol RelayTransport: AnyObject, Sendable {
    /// true = connected, false = disconnected. Set before `start`.
    var onConnectionChange: (@Sendable (Bool) -> Void)? { get set }
    /// The relay's answer to this app's version (frame `version`); never called by a relay that does not send one. Set before `start`.
    var onRelayVersion: (@Sendable (RelayVersion) -> Void)? { get set }
    /// Connects to my own box and calls `onFrame` serially, in id order, for every waiting and every new message.
    func start(box: String, readToken: String, onFrame: @escaping @Sendable (RelayMessage) async -> Void)
    /// Best effort: an ack lost on a dead socket just means the message is delivered again (engine dedupes).
    func ack(_ id: Int)
    /// Resolve on the relay's `ok` frame; throw after 15 s without one.
    func allow(hash: String, uses: Int?, exp: Int64?) async throws
    func revoke(hash: String) async throws
    /// POST to someone's box. `relayOrigin` is used for scheme, host and port only.
    func post(relayOrigin: URL, box: String, token: String, body: Data) async -> PostResult
    /// Files in someone's box, with my send token there.
    func fileCreate(relayOrigin: URL, box: String, token: String, id: String, bytes: Int, pieces: Int) async -> FileAnswer
    func filePut(relayOrigin: URL, box: String, token: String, id: String, n: Int, data: Data) async -> FileAnswer
    func fileTakeBack(relayOrigin: URL, box: String, token: String, id: String) async
    /// Files in my own box.
    func fileGet(id: String, n: Int) async -> FileAnswer
    func fileDelete(id: String) async
    func stop()
}
