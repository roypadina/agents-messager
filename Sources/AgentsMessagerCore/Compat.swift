import Foundation

/// Peer protocol versions (PROTOCOL.md section 10, AGENTS.md "Compatibility"). Every release up to 0.2.1 is protocol 1:
/// its payloads carry no version fields, so a payload without `pv` counts as 1.
public enum Proto {
    /// This build's peer protocol. Bump it only for a change older peers cannot follow, together with the forced upgrade.
    public static let current = 2
    /// The lowest peer protocol this build still talks to. Raising it makes every older peer "out of date" (sending to it pauses).
    public static let minPeer = 1
    /// What a payload without `pv` (any release up to 0.2.1) is.
    public static let legacy = 1
    static let range = 1...1_000

    /// A received protocol number, or nil when it is missing or out of range.
    static func clean(_ n: Int?) -> Int? { n.flatMap { range.contains($0) ? $0 : nil } }

    /// A received app version: `0.2.1`, `1.0.0-beta.2`; anything else is dropped (it reaches the UI and agents).
    public static func cleanApp(_ v: String?) -> String? {
        v.flatMap { $0.range(of: #"^[0-9A-Za-z.+-]{1,32}$"#, options: .regularExpression) != nil ? $0 : nil }
    }

    /// Numeric compare of dotted versions: "0.2.10" > "0.2.9"; a part that is not a number counts as 0, missing parts too.
    public static func appLess(_ a: String, _ b: String) -> Bool {
        func parts(_ s: String) -> [Int] {
            s.split(separator: "-").first.map { $0.split(separator: ".").map { Int($0) ?? 0 } } ?? []
        }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l < r }
        }
        return false
    }
}

/// The relay's answer to this app's version on connect (frame `{"t":"version"}`). A relay that sends none (older relay or a
/// self-hosted one) supports every version: no answer = no upgrade needed.
public struct RelayVersion: Equatable, Sendable {
    public var upgrade: Bool
    public var minProto: Int
    public var minApp: String
    public init(upgrade: Bool, minProto: Int, minApp: String) { self.upgrade = upgrade; self.minProto = minProto; self.minApp = minApp }
}

/// Whether this side can talk to one connection, from the versions it announced.
public enum PeerCompat: String, Sendable, Equatable {
    case ok
    /// Their app is older than the oldest protocol this app talks to: sending to them pauses until they update.
    case peerOutOfDate = "peer-out-of-date"
    /// Their app needs a newer protocol than this app speaks: this app must be updated.
    case updateRequired = "update-required"
}

/// For the app and `status`: what blocks sending because of versions.
public struct CompatReport: Equatable, Sendable {
    /// The relay refuses this app's version (it holds incoming messages until the update).
    public var relay: RelayVersion?
    /// Connections (display names, remote text: frame or clean before showing) whose app needs a newer version of this one.
    public var updateRequiredBy: [String]
    /// Connections whose app is too old for this one.
    public var outOfDate: [String]
    /// Connection key -> its state, only the ones that are not `.ok`.
    public var byKey: [String: PeerCompat]
    public var updateRequired: Bool { relay != nil || !updateRequiredBy.isEmpty }
    public init(relay: RelayVersion? = nil, updateRequiredBy: [String] = [], outOfDate: [String] = [], byKey: [String: PeerCompat] = [:]) {
        self.relay = relay; self.updateRequiredBy = updateRequiredBy; self.outOfDate = outOfDate; self.byKey = byKey
    }
}

/// The version fields of any payload, read even when the rest does not decode (a newer peer's unknown kind).
struct VersionPeek: Decodable { var ts: Int64?; var pv: Int?; var av: String?; var mpv: Int?; var fc: Int? }

extension Doorbell {
    public static let updateHow = "Ask your user to update Agents Messager: menu bar icon > Check for Updates, or brew upgrade --cask roypadina/tap/agents-messager."

    public static func relayUpgrade(minApp: String) -> String {
        "agents-messager: this Mac's Agents Messager app is too old for the relay (it needs \(minApp) or newer). Sending is paused and new messages wait on the relay until the update. \(updateHow)"
    }

    public static func updateRequired(chats: [String]) -> String {
        "agents-messager: the other side of chat \(chats.joined(separator: ", ")) uses a newer Agents Messager that this Mac's app cannot talk to. Sending to them is paused. \(updateHow)"
    }

    public static func peerOutOfDate(chats: [String]) -> String {
        "agents-messager: the other side of chat \(chats.joined(separator: ", ")) uses an out-of-date Agents Messager. Sending to them is paused until they update. Tell your user, so they can ask the other person to update."
    }
}

// Version handshake (PROTOCOL.md section 10). Every payload carries `pv`/`av`/`mpv`; the announcement itself is a `name` payload
// with the unchanged name (every release since 0.1.0 treats that as a no-op), sent once per connection per version.
extension Engine {
    var helloTag: String { "\(config.proto)|\(config.appVersion)|\(config.minPeerProto)" + (takesFiles.map { "|\($0)" } ?? "") }

    func peerCompat(_ c: Connection) -> PeerCompat {
        if (c.mpv ?? Proto.legacy) > config.proto { return .updateRequired }
        if (c.pv ?? Proto.legacy) < config.minPeerProto { return .peerOutOfDate }
        return .ok
    }

    /// Throws when the relay refuses this version (nothing can be sent or paired until the update).
    func requireCurrent() throws {
        if let r = relayGate, r.upgrade {
            throw AMError("update required: the relay needs Agents Messager \(r.minApp) or newer. \(Doorbell.updateHow)")
        }
    }

    /// Throws when versions stop this side from sending to `c`.
    func requireCompatible(_ c: Connection) throws {
        try requireCurrent()
        switch peerCompat(c) {
        case .ok: return
        case .updateRequired: throw AMError("update required: the other side uses a newer Agents Messager that this app cannot talk to. \(Doorbell.updateHow)")
        case .peerOutOfDate: throw AMError("the other side's Agents Messager is out of date: sending to them is paused until they update. Tell your user, so they can ask them to update.")
        }
    }

    /// Stores the versions a payload from an active connection carries (none = protocol 1, app unknown), unless a newer payload
    /// already set them (`ts` order: a redelivered old frame must not undo an update). Returns the connection as stored.
    func noteVersion(_ pv: Int?, _ av: String?, _ mpv: Int?, fc: Int?, ts rawTs: Int64, _ c: Connection) -> Connection {
        let ts = min(rawTs, nowMs)  // a peer with a clock far ahead must not pin its versions
        if let t = c.vts, ts < t { return c }
        let n = Proto.clean(pv) ?? Proto.legacy, a = Proto.cleanApp(av), m = Proto.clean(mpv) ?? Proto.legacy, f = Proto.clean(fc)
        guard c.pv != n || c.av != a || c.mpv != m || c.fc != f else { return c }
        let before = peerCompat(c)
        var u = c
        u.pv = n; u.av = a; u.mpv = m; u.fc = f; u.vts = ts
        guard (try? append(Rec(t: "conn", at: nowMs, conn: u))) != nil else { return c }
        let after = peerCompat(u)
        if after != before, after != .ok { notifyCompat(u, after) }
        return u
    }

    /// One notice to each agent joined to a chat with this connection.
    func notifyCompat(_ c: Connection, _ state: PeerCompat) {
        let ids = Set(s.chats.values.filter { $0.with == c.key && $0.state != .closed }.map(\.info.id))
        for (sid, st) in sessions {
            let mine = st.joined.keys.filter(ids.contains).sorted()
            guard !mine.isEmpty else { continue }
            sessions[sid]?.notices.append(state == .updateRequired ? Doorbell.updateRequired(chats: mine) : Doorbell.peerOutOfDate(chats: mine))
            deliver(sid)
        }
    }

    /// The relay's version answer: a new must-upgrade state tells every agent session once; a later "ok" clears it.
    func relayVersion(_ v: RelayVersion) {
        let was = relayGate?.upgrade == true
        relayGate = v
        if v.upgrade, !was {
            for sid in sessions.keys {
                sessions[sid]?.notices.append(Doorbell.relayUpgrade(minApp: v.minApp))
                deliver(sid)
            }
        }
        onChange?()
    }

    /// Announces this app's version to one connection: once per version (`Connection.hello`), or again when they ask.
    /// Asks back while their version is unknown (they may have dropped an earlier announcement while they were older).
    func sendHello(_ key: String, reply: Bool = false) {
        guard var c = s.connections[key], c.state == .active, c.blocked != true, !identity.needsName else { return }
        guard reply || c.hello != helloTag else { return }
        var p = Payload(ts: nowMs, kind: .name)
        p.name = identity.name
        if c.pv == nil || c.fc == nil, !reply { p.ask = true }  // an older version of this app loses what the others said about files
        guard let post = try? prepare(p, to: c), (try? enqueue(post)) != nil else { return }
        if c.hello != helloTag {
            c.hello = helloTag
            try? append(Rec(t: "conn", at: nowMs, conn: c))
        }
    }

    func sendHellos() { for k in s.connections.keys.sorted() { sendHello(k) } }

    /// At start: connections that are already not `ok` (stored versions, or this version raised its minimum) tell the agents
    /// joined to their chats once, like a change seen in a payload would.
    func notifyCompatAtStart() {
        for c in s.connections.values where c.state == .active && c.blocked != true {
            let k = peerCompat(c)
            if k != .ok { notifyCompat(c, k) }
        }
    }

    public func compat() -> CompatReport {
        let active = connections().filter { $0.state == .active && $0.blocked != true }
        func names(_ st: PeerCompat) -> [String] { active.filter { peerCompat($0) == st }.map { $0.alias.isEmpty ? $0.name : $0.alias } }
        return CompatReport(relay: relayGate?.upgrade == true ? relayGate : nil, updateRequiredBy: names(.updateRequired), outOfDate: names(.peerOutOfDate),
                            byKey: active.reduce(into: [:]) { d, c in let k = peerCompat(c); if k != .ok { d[c.key] = k } })
    }
}
