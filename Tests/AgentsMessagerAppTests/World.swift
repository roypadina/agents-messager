import AgentsMessagerCore
import AgentsMessagerTestSupport
import XCTest
@testable import AgentsMessager

/// The user-presence gate without Touch ID: answers `allow`, records every reason it was asked with, and can act while "asking".
final class FakePresence: UserPresence {
    var allow = true
    private(set) var reasons: [String] = []
    var whileAsking: (() async -> Void)?
    func verify(reason: String) async -> Bool {
        reasons.append(reason)
        await whileAsking?()
        return allow
    }
}

/// Two or more engines on one in-memory relay, each with the view model the app would build on it.
@MainActor
final class World {
    struct Peer {
        let engine: Engine
        let home: Home
        let model: AppModel
        let gate: FakePresence
        var key: String { engine.identity.publicKeyB64u }
    }

    let relay = FakeRelay()
    var dirs: [URL] = []
    var copied: [String] = []

    func tearDown() { for d in dirs { try? FileManager.default.removeItem(at: d) } }

    /// The same data home started again (an app restart), after `p.engine.stop()`.
    func reopen(_ p: Peer) async throws -> Peer { try await peer("", home: p.home) }

    func peer(_ name: String, proto: Int = Proto.current, minPeer: Int = Proto.minPeer, home existing: Home? = nil) async throws -> Peer {
        let home = existing ?? Home(url: FileManager.default.temporaryDirectory.appendingPathComponent("am-app-\(UUID().uuidString)"))
        if existing == nil { dirs.append(home.url) }
        var config = EngineConfig()
        config.retryBase = 0.02
        config.excludedFolders = []
        config.filesFolder = home.url.appendingPathComponent("saved")  // never the real Downloads
        config.proto = proto; config.minPeerProto = minPeer
        let engine = try Engine(home: home, name: name, transport: relay.transport(), config: config)
        try await engine.start()
        let defaults = UserDefaults(suiteName: "am-app-tests-\(UUID().uuidString)")!
        let gate = FakePresence()
        return Peer(engine: engine, home: home, model: AppModel(engine: engine, home: home, defaults: defaults, presence: gate, copy: { [unowned self] in copied.append($0) }),
                    gate: gate)
    }

    func eventually(_ what: String, timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line, _ cond: () async -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if await cond() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("timeout waiting for \(what)", file: file, line: line)
    }

    /// `a` invites, `b` opens the link (engine level); returns both pairings once the code is showing.
    func reveal(_ a: Peer, _ b: Peer) async throws -> (a: PairingInfo, b: PairingInfo, invite: InviteInfo) {
        let inv = try await a.engine.createInvite(for: "friend")
        _ = try await b.engine.openInvite(link: inv.link)
        var pa: PairingInfo?, pb: PairingInfo?
        await eventually("code on both sides") {
            pa = await a.engine.pairings().first { $0.state == "revealed" }
            pb = await b.engine.pairings().first { $0.state == "revealed" }
            return pa != nil && pb != nil
        }
        return (try XCTUnwrap(pa), try XCTUnwrap(pb), inv)
    }

    /// Engine-level pairing: `a` invites, `b` opens the link, both confirm. `a` knows `b` as `bAlias`, `b` knows `a` as `aAlias`.
    func pair(_ a: Peer, _ b: Peer, aliasOfB: String, aliasOfA: String) async throws {
        let link = try await a.engine.createInvite(for: aliasOfB).link
        _ = try await b.engine.openInvite(link: link)
        var pa: PairingInfo?, pb: PairingInfo?
        await eventually("code on both sides") {
            pa = await a.engine.pairings().first { $0.state == "revealed" }
            pb = await b.engine.pairings().first { $0.state == "revealed" }
            return pa != nil && pb != nil
        }
        guard let pa, let pb else { return }
        try await a.engine.confirmPairing(id: pa.id, code: pa.code, alias: aliasOfB)
        try await b.engine.confirmPairing(id: pb.id, code: pb.code, alias: aliasOfA)
        await eventually("both active") {
            let x = await a.engine.connections().first?.state, y = await b.engine.connections().first?.state
            return x == .active && y == .active
        }
    }

    /// `from` opens a chat to its connection `alias` as a session; returns the chat id once `to` has it.
    func openChat(from: Peer, to: Peer, alias: String, title: String, text: String, session: String = "b1") async throws -> String {
        await from.engine.hello(SessionInfo(id: session, agent: "claude", cwd: "/tmp/demo/\(session)"))
        let r = try await from.engine.create(alias: alias, title: title, text: text, agent: "claude", session: session)
        await eventually("chat arrives") { await to.engine.chats().contains { $0.info.id == r.chatId } }
        return r.chatId
    }
}
