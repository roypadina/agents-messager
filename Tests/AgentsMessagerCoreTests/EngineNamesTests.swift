import CryptoKit
import XCTest
@testable import AgentsMessagerCore
import AgentsMessagerTestSupport

/// Round 2: each user sets their own name; peers see it by default, updates reach them, the local alias wins on this side only.
final class EngineNamesTests: EngineTestCase {
    func testNoNameNoInvitesAndSettingItUnlocks() async throws {
        let h = Home(url: FileManager.default.temporaryDirectory.appendingPathComponent("am-engine-\(UUID().uuidString)"))
        dirs.append(h.url)
        let e = try await peer("", home: h)
        let needs = await e.e.identity.needsName
        XCTAssertTrue(needs)
        do { _ = try await e.e.createInvite(); XCTFail("invite without a name") } catch { XCTAssertTrue("\(error)".contains("name is not set"), "\(error)") }
        try await e.e.setMyName("  Dana K.  ")
        let after = await e.e.identity
        XCTAssertEqual(after.name, "Dana K."); XCTAssertFalse(after.needsName)
        _ = try await e.e.createInvite()
        let reloaded = try Identity.loadOrCreate(home: h)
        XCTAssertEqual(reloaded.name, "Dana K."); XCTAssertEqual(reloaded.nameConfirmed, true)
    }

    func testPeerSeesMyNameAndChangesReachIt() async throws {
        let (a, b) = try await paired()  // a knows b as "bob" (name Bob); b knows a as "alice" (name Alice)
        var seen = await a.e.connections().first { $0.key == b.pub }
        XCTAssertEqual(seen?.name, "Bob")
        try await b.e.setMyName("Bobby Tables")
        await eventually("a sees the new name") { await a.e.connections().first { $0.key == b.pub }?.name == "Bobby Tables" }
        seen = await a.e.connections().first { $0.key == b.pub }
        XCTAssertEqual(seen?.alias, "Bobby Tables", "an alias that followed their name follows the change")
        // the chat still resolves by the new alias
        await hello(a)
        _ = try await a.e.create(alias: "bobby tables", title: "T", text: "hi", session: "s1")
    }

    func testLocalRenameWinsAndResetBringsTheirNameBack() async throws {
        let (a, b) = try await paired()
        try await a.e.renameConnection(key: b.pub, to: "my friend")
        var c = await a.e.connections().first { $0.key == b.pub }
        XCTAssertEqual(c?.alias, "my friend"); XCTAssertEqual(c?.name, "Bob")
        try await b.e.setMyName("Robert")
        await eventually("their name updated") { await a.e.connections().first { $0.key == b.pub }?.name == "Robert" }
        c = await a.e.connections().first { $0.key == b.pub }
        XCTAssertEqual(c?.alias, "my friend", "my rename wins")
    }

    func testResetNameAndSummaryShowsTheirName() async throws {
        let (a, b) = try await paired()
        await hello(a)
        try await a.e.renameConnection(key: b.pub, to: "pal")
        var l = try await a.e.list(session: "s1").connections
        XCTAssertEqual(l.map { [$0.name, $0.theirName] }, [["pal", "Bob"]]); XCTAssertEqual(l.map(\.state), [.active])
        try await a.e.resetConnectionName(key: b.pub)
        l = try await a.e.list(session: "s1").connections
        XCTAssertEqual(l.map { [$0.name, $0.theirName] }, [["Bob", nil]]); XCTAssertEqual(l.map(\.state), [.active])
    }

    func testRenameRefusesATakenAliasAndAForeignNameChangeCannotTakeOne() async throws {
        let a = try await peer("Alice"), b = try await peer("Bob"), c = try await peer("Cy")
        try await pair(a, b)  // a: "bob"
        let (pa, pc) = try await openAndReveal(a, c, nameHint: "x")
        try await a.e.confirmPairing(id: pa.id, code: pa.code, alias: "cy")
        try await c.e.confirmPairing(id: pc.id, code: pc.code, alias: "alice")
        await eventually("c active") { await a.e.connections().first { $0.key == c.pub }?.state == .active }
        do { try await a.e.renameConnection(key: c.pub, to: "BOB"); XCTFail("clash") } catch { XCTAssertTrue("\(error)".contains("already have"), "\(error)") }
        try await a.e.renameConnection(key: c.pub, to: "CY")  // own alias, other case: fine
        // c announces itself as "bob": the alias "bob" belongs to b, the change must not take it (and never moves b)
        try await c.e.setMyName("bob")
        await eventually("name moved") { await a.e.connections().first { $0.key == c.pub }?.name == "bob" }
        let cc = await a.e.connections().first { $0.key == c.pub }, bb = await a.e.connections().first { $0.key == b.pub }
        XCTAssertEqual(cc?.alias, "CY"); XCTAssertEqual(bb?.alias, "bob"); XCTAssertEqual(bb?.name, "Bob")
    }

    func testNameMessageSealedByAnotherKeyIsIgnored() async throws {
        let (a, b) = try await paired()
        // a name message sealed by a key that is not the connection's is dropped like any other message
        var p = Payload(ts: Int64(clock.ms), kind: .name); p.name = "Hacked"
        _ = await raw(b, a, p, as: Curve25519.KeyAgreement.PrivateKey())
        await pause(0.3)
        let still = await a.e.connections().first { $0.key == b.pub }
        XCTAssertEqual(still?.name, "Bob")
        XCTAssertEqual(still?.alias, "bob")
    }
}
