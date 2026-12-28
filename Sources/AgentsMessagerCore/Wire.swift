import Foundation

public struct Envelope: Codable, Equatable, Sendable {
    public static let maxBytes = 65536
    public var v: Int
    public var from: String
    public var n: String
    public var ct: String

    /// The POST body; throws when it would exceed the relay limit.
    public func encoded() throws -> Data {
        let data = try JSONEncoder().encode(self)
        guard data.count <= Self.maxBytes else { throw AMError("envelope too large") }
        return data
    }
}

public struct ChatInfo: Codable, Equatable, Sendable {
    public var id: String
    public var salt: String
    public var members: [String]
    public var title: String

    public init(id: String, salt: String, members: [String], title: String) {
        self.id = id; self.salt = salt; self.members = members; self.title = title
    }

    /// New chat: fresh salt, id computed.
    public static func make(keyA: Data, keyB: Data, title: String) -> ChatInfo {
        let salt = Enc.random(16)
        return ChatInfo(id: Enc.displayChatId(AMCrypto.chatId(salt: salt, keyA: keyA, keyB: keyB, title: title)),
                        salt: Enc.b64u(salt), members: [Enc.b64u(keyA), Enc.b64u(keyB)], title: title)
    }

    /// True when `id` equals the id recomputed from salt, members and title.
    public func verifyId() -> Bool {
        guard members.count == 2, let s = Enc.fromB64u(salt), let a = Enc.fromB64u(members[0]), let b = Enc.fromB64u(members[1])
        else { return false }
        return id == Enc.displayChatId(AMCrypto.chatId(salt: s, keyA: a, keyB: b, title: title))  // exact dashed form only
    }

    func validate() throws {
        guard (1...200).contains(title.count), title.utf8.count <= 800 else { throw AMError("title length") }
        guard members.count == 2, members.allSatisfy({ Enc.fromB64u($0)?.count == 32 }), members[0] != members[1] else { throw AMError("members") }
        guard Enc.fromB64u(salt)?.count == 16 else { throw AMError("salt") }
        guard verifyId() else { throw AMError("chat id mismatch") }
    }
}

/// One file of a message (PROTOCOL.md section 11): where its sealed pieces lie is said by `id`, what is in them by the rest. The kind of file is
/// not sent: the receiver looks for itself.
public struct FileRef: Codable, Equatable, Sendable {
    public var id: String  // b64u 16 bytes
    public var name: String  // as the sender has it: remote text, cleaned before anything uses it
    public var size: Int
    public var sha: String  // b64u SHA-256 of the whole file
    public var key: String  // b64u 32 bytes, for this file only

    func validate() throws {
        guard Enc.fromB64u(id)?.count == 16, Enc.fromB64u(sha)?.count == 32, Enc.fromB64u(key)?.count == 32, FileSeal.pieces(size) > 0,
              (1...255).contains(name.unicodeScalars.count) else { throw AMError("file") }
    }
}

/// One struct for all kinds; which fields are required depends on `kind` (see `validate`).
public struct Payload: Codable, Equatable {
    public enum Kind: String, Codable { case msg, left, pairRequest = "pair-request", pairAccept = "pair-accept", pairReveal = "pair-reveal", pairReject = "pair-reject", name, receipt, rename, file }

    public var id: String
    public var ts: Int64
    public var kind: Kind
    public var chat: ChatInfo?
    public var agent: String?
    public var text: String?
    public var reason: String?
    public var invite: String?
    public var name: String?
    public var box: String?
    public var relay: String?
    public var token: String?
    public var nonce: String?
    public var k: String?  // pair-request v2: link secret, b64u 16 bytes
    public var t: String?  // pair-accept / pair-reject v2: transcript hash, b64u 32 bytes
    public var rc: Bool?  // msg: the sender understands `receipt` frames (older versions drop an unknown kind, so none is sent to them)
    public var ids: [String]?  // receipt: ids of the receiver's messages that an agent on the sender's side has now seen
    // Version fields (PROTOCOL.md section 10), on every payload since protocol 2; older versions ignore them, absent = protocol 1.
    public var pv: Int?  // the sender's peer protocol
    public var av: String?  // the sender's app version
    public var mpv: Int?  // the lowest peer protocol the sender still talks to
    public var fc: Int?  // the sender takes files, up to this many MB (section 11); absent = it does not, or cannot
    public var files: [FileRef]?  // msg: the files that belong to it
    public var file: String?  // file: which file of the RECEIVER of this frame
    public var state: String?  // file: saved | refused
    public var ask: Bool?  // name (version hello): the sender does not know my version yet, answer with a hello

    public init(id: String = Enc.b64u(Enc.random(16)), ts: Int64 = Int64(Date().timeIntervalSince1970 * 1000), kind: Kind) {
        self.id = id; self.ts = ts; self.kind = kind
    }

    public static let maxReceiptIds = 100
    public static let agentRegex = #"^[a-z0-9-]{1,24}$"#
    public static let boxRegex = #"^[A-Za-z0-9_-]{16,64}$"#
    static let hexRegex = #"^[0-9a-f]{64}$"#
    static let tokenRegex = #"^[A-Za-z0-9_-]{16,128}$"#
    static let reasons: Set<String> = ["terminated", "declined", "removed"]
    static let rejectReasons: Set<String> = ["declined", "mismatch", "conflict", "used", "cancelled"]
    static let fileStates: Set<String> = ["saved", "refused"]
    static let inviteV2Regex = #"^[A-Za-z0-9_-]{1,4096}$"#

    func matches(_ s: String?, _ regex: String) -> Bool { s?.range(of: regex, options: .regularExpression) != nil }

    /// Contract limits (PROTOCOL.md section 3). Does not check ts freshness or duplicates: that is the engine's receive check.
    public func validate() throws {
        guard Enc.fromB64u(id)?.count == 16 else { throw AMError("id") }
        switch kind {
        case .msg:
            try chat.unwrapped("chat").validate()
            guard matches(agent, Self.agentRegex) else { throw AMError("agent") }
            guard let text, text.count <= 40000 else { throw AMError("text") }
            if let files {
                guard (1...FileStage.maxFiles).contains(files.count), Set(files.map(\.id)).count == files.count else { throw AMError("files") }
                for f in files { try f.validate() }
            }
        case .left:
            try chat.unwrapped("chat").validate()
            guard let reason, Self.reasons.contains(reason) else { throw AMError("reason") }
        case .pairRequest:
            if k != nil {  // v2
                guard Enc.fromB64u(k ?? "")?.count == 16 else { throw AMError("k") }
                guard matches(invite, Self.inviteV2Regex) else { throw AMError("invite") }
            } else {
                guard matches(invite, Self.hexRegex) else { throw AMError("invite") }
            }
            guard matches(box, Self.boxRegex) else { throw AMError("box") }
            guard let name, (1...100).contains(name.count), name.utf8.count <= 400 else { throw AMError("name") }
            guard let relay, InviteV2.relayAllowed(relay) else { throw AMError("relay") }
            guard matches(token, Self.tokenRegex) else { throw AMError("token") }
            guard Enc.fromB64u(nonce ?? "")?.count == 16 else { throw AMError("nonce") }
        case .pairReveal:
            guard Enc.fromB64u(nonce ?? "")?.count == 16 else { throw AMError("nonce") }
            guard matches(token, Self.tokenRegex) else { throw AMError("token") }
        case .pairAccept:
            if t != nil {  // v2
                guard Enc.fromB64u(t ?? "")?.count == 32 else { throw AMError("t") }
            } else {
                guard matches(token, Self.tokenRegex) else { throw AMError("token") }
            }
            guard let name, (1...100).contains(name.count), name.utf8.count <= 400 else { throw AMError("name") }
        case .receipt:
            try chat.unwrapped("chat").validate()
            guard let ids, (1...Self.maxReceiptIds).contains(ids.count), ids.allSatisfy({ Enc.fromB64u($0)?.count == 16 }) else { throw AMError("ids") }
        case .file:
            try chat.unwrapped("chat").validate()
            guard Enc.fromB64u(file ?? "")?.count == 16 else { throw AMError("file") }
            guard let state, Self.fileStates.contains(state) else { throw AMError("state") }
        case .rename:  // shared topic changed: `chat` is the chat as created (its title stays the id's input), `text` the new title
            try chat.unwrapped("chat").validate()
            guard let text, (1...200).contains(text.count), text.utf8.count <= 800 else { throw AMError("text") }
        case .name:
            guard let name, (1...100).contains(name.count), name.utf8.count <= 400 else { throw AMError("name") }
        case .pairReject:
            if let t { guard Enc.fromB64u(t)?.count == 32 else { throw AMError("t") } }
            guard let reason, Self.rejectReasons.contains(reason) else { throw AMError("reason") }
        }
    }
}

private extension Optional {
    func unwrapped(_ what: String) throws -> Wrapped {
        guard let self else { throw AMError("missing \(what)") }
        return self
    }
}
