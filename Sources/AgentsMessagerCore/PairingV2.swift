import CryptoKit
import Foundation

/// Pairing v2 invite (docs: PAIRING-V2.md section 2). No send token inside: it is derived from `k`.
public struct InviteV2: Codable, Equatable {
    public var v: Int
    public var relay: String?  // nil = `Identity.defaultRelay`, left out of the link
    public var box: String
    public var key: String  // inviter public key, b64u
    public var k: String  // link secret, b64u of 16 bytes
    public var c: String  // commitment to the inviter's nonce, b64u of 32 bytes
    public var exp: Int64  // ms
    public var name: String

    public init(v: Int = 2, relay: String? = nil, box: String, key: String, k: String, c: String, exp: Int64, name: String) {
        self.v = v; self.relay = relay == Identity.defaultRelay ? nil : relay
        self.box = box; self.key = key; self.k = k; self.c = c; self.exp = exp; self.name = name
    }

    static let maxLifetimeMs: Int64 = 3 * 86_400_000 + 3_600_000  // 72 h + 1 h slack
    public static let linkPrefix = "agents-messager://pair#"
    public static let webBase = "https://roypadina.github.io/agents-messager/"
    public static let olderVersion = "This invite is from an older version of Agents Messager. Ask for a new one."

    /// Debug builds (tests, a local dev relay) may use loopback; a release build never does.
    #if DEBUG
    public static var localRelaysAllowed = true
    #else
    public static let localRelaysAllowed = false
    #endif

    /// https to a named public host; origin only: no userinfo, path, query or fragment. Loopback, private, link-local and numeric hosts are refused
    /// (an invite or request must not make the app post to something on this Mac or this network); debug builds still allow `http://localhost`.
    public static func relayAllowed(_ relay: String, allowLocal: Bool = localRelaysAllowed) -> Bool {
        guard let u = URLComponents(string: relay), let host = u.encodedHost?.lowercased(), !host.isEmpty else { return false }  // ASCII form: an IDN host is checked as punycode
        guard u.user == nil, u.password == nil, u.query == nil, u.fragment == nil, u.path.isEmpty || u.path == "/" else { return false }
        if allowLocal, u.scheme == "http", host == "localhost" || host == "127.0.0.1" { return true }
        guard u.scheme == "https", !host.contains(":") else { return false }  // no IPv6 literal
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.allSatisfy({ !$0.isEmpty }), let tld = labels.last else { return false }
        // the last label must be a real TLD (letters, or punycode): `127.1`, `0x7f.1`, `2130706433` and `10.0.0.5` are numbers in disguise
        guard tld.range(of: #"^([a-z]{2,63}|xn--[a-z0-9-]{1,59})$"#, options: .regularExpression) != nil else { return false }
        if ["localhost", "local", "localdomain", "internal", "lan", "home", "corp", "intranet", "arpa"].contains(String(tld)) || labels.contains("localhost") { return false }
        return true
    }

    public var resolvedRelay: String { relay ?? Identity.defaultRelay }

    public func encoded() throws -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]  // same invite = same string
        return Enc.b64u(try e.encode(self))
    }
    public func appLink() throws -> String { Self.linkPrefix + (try encoded()) }
    public func webLink(base: String = InviteV2.webBase) throws -> String { base + "#" + (try encoded()) }

    /// Builds an invite with `c` computed from the inviter's nonce `nI`.
    public static func make(relay: String = Identity.defaultRelay, box: String, keyRaw: Data, nI: Data, k: Data, exp: Int64, name: String) -> InviteV2 {
        InviteV2(relay: relay, box: box, key: Enc.b64u(keyRaw), k: Enc.b64u(k), c: Enc.b64u(commitment(nI: nI, keyRaw: keyRaw, k: k)),
                 exp: exp, name: name)
    }

    /// The relay send token: b64u(HMAC-SHA256(key: k, "agents-messager send v2")), 43 chars.
    public static func sendToken(k: Data) -> String {
        Enc.b64u(Data(HMAC<SHA256>.authenticationCode(for: Data("agents-messager send v2".utf8), using: SymmetricKey(data: k))))
    }

    /// What the inviter allows on its box and uses as the local invite id.
    public static func inviteHash(k: Data) -> String { Engine.hash(sendToken(k: k)) }

    public static func commitment(nI: Data, keyRaw: Data, k: Data) -> Data {
        Data(SHA256.hash(data: Data("agents-messager commit v2".utf8) + nI + keyRaw + k))
    }

    public func validate(now: Date = Date()) throws {
        guard v != 1 else { throw AMError(Self.olderVersion) }
        guard v == 2 else { throw AMError("invite version") }
        guard Enc.fromB64u(key)?.count == 32 else { throw AMError("invite key") }
        guard Enc.fromB64u(k)?.count == 16 else { throw AMError("invite k") }
        guard Enc.fromB64u(c)?.count == 32 else { throw AMError("invite c") }
        guard box.range(of: Payload.boxRegex, options: .regularExpression) != nil else { throw AMError("invite box") }
        guard (1...100).contains(name.count) else { throw AMError("invite name") }
        guard Self.relayAllowed(resolvedRelay) else { throw AMError("invite relay") }
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        guard exp > nowMs else { throw AMError("invite expired") }
        guard exp <= nowMs + Self.maxLifetimeMs else { throw AMError("invite exp") }  // also keeps `exp + 1 day` from overflowing
    }

    /// Accepts the bare b64u string, the app link, or an https URL carrying the invite in its fragment. Returns the exact b64u
    /// string too: it is bound into the code, so it must not be re-encoded.
    public static func parse(_ input: String, now: Date = Date()) throws -> (invite: InviteV2, inviteString: String) {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.utf8.count <= 4096 else { throw AMError("invite unreadable") }
        var b64 = t
        if let hash = t.firstIndex(of: "#") {
            guard t.hasPrefix("https://") || t.hasPrefix("agents-messager://") else { throw AMError("invite unreadable") }
            b64 = String(t[t.index(after: hash)...])
        }
        struct Probe: Decodable { var v: Int }
        guard let data = Enc.fromB64u(b64), let probe = try? JSONDecoder().decode(Probe.self, from: data) else { throw AMError("invite unreadable") }
        guard probe.v != 1 else { throw AMError(olderVersion) }
        guard let invite = try? JSONDecoder().decode(InviteV2.self, from: data) else { throw AMError("invite unreadable") }
        try invite.validate(now: now)
        return (invite, b64)
    }
}
