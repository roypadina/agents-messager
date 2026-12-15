import XCTest
@testable import AgentsMessagerCore

final class WireTests: XCTestCase {
    let ka = Data(repeating: 1, count: 32), kb = Data(repeating: 2, count: 32)
    var chat: ChatInfo { ChatInfo.make(keyA: ka, keyB: kb, title: "Plan") }

    func msg() -> Payload {
        var p = Payload(kind: .msg); p.chat = chat; p.agent = "claude-1"; p.text = "hello"; return p
    }

    func pairRequest() -> Payload {
        var p = Payload(kind: .pairRequest)
        p.invite = String(repeating: "a", count: 64); p.name = "Bob"; p.box = String(repeating: "B", count: 16)
        p.relay = "https://r.example"; p.token = String(repeating: "t", count: 20); p.nonce = Enc.b64u(Enc.random(16))
        return p
    }

    func testValidOnes() throws {
        try msg().validate()
        try pairRequest().validate()
        var left = Payload(kind: .left); left.chat = chat; left.reason = "terminated"
        try left.validate()
        var acc = Payload(kind: .pairAccept); acc.token = String(repeating: "t", count: 20); acc.name = "Al"
        try acc.validate()
        let back = try JSONDecoder().decode(Payload.self, from: JSONEncoder().encode(msg()))
        XCTAssertEqual(back.kind, .msg)
    }

    func bad(_ p: Payload, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try p.validate(), label, file: file, line: line)
    }

    func testMsgRejects() {
        var p = msg(); p.id = "short"; bad(p, "id")
        p = msg(); p.agent = "Bad Label"; bad(p, "agent upper/space")
        p = msg(); p.agent = String(repeating: "a", count: 25); bad(p, "agent long")
        p = msg(); p.agent = nil; bad(p, "agent nil")
        p = msg(); p.text = String(repeating: "x", count: 40001); bad(p, "text long")
        p = msg(); p.text = nil; bad(p, "text nil")
        p = msg(); p.chat = nil; bad(p, "chat nil")
        p = msg(); p.chat!.title = "Other"; bad(p, "title changed vs id")
        p = ChatInfo.make(keyA: ka, keyB: kb, title: "").asMsg(); bad(p, "empty title")
        p = ChatInfo.make(keyA: ka, keyB: kb, title: String(repeating: "t", count: 201)).asMsg(); bad(p, "long title")
        p = msg(); p.chat!.members = [Enc.b64u(ka)]; bad(p, "1 member")
        p = msg(); p.chat!.members = [Enc.b64u(ka), Enc.b64u(kb), Enc.b64u(ka)]; bad(p, "3 members")
        let k = Enc.b64u(ka)  // alias: same bytes, other spelling of the last char
        let b64 = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        let alias = String(k.dropLast()) + String(b64[b64.firstIndex(of: k.last!)! + 1])
        XCTAssertNil(Enc.fromB64u(alias))
        p = msg(); p.chat!.members = [k, alias]; bad(p, "same key twice")
        p = msg(); p.chat!.salt = Enc.b64u(Enc.random(8)); bad(p, "salt size")
        var left = Payload(kind: .left); left.chat = chat; left.reason = "nope"; bad(left, "reason")
    }

    func testPairRejects() {
        var p = pairRequest(); p.invite = "zz"; bad(p, "invite")
        p = pairRequest(); p.box = "short"; bad(p, "box")
        p = pairRequest(); p.relay = "http://evil.example"; bad(p, "relay")
        for r in ["http://127.0.0.1:8080/admin?x=", "https://a@evil.example", "https://r.example/x#y", "https://r.example/x"] {
            p = pairRequest(); p.relay = r; bad(p, r)
        }
        p = pairRequest(); p.token = "short"; bad(p, "token")
        p = pairRequest(); p.token = "aaaaaaaaaaaaaaaa\r\nX: 1"; bad(p, "token charset")
        p = pairRequest(); p.nonce = Enc.b64u(Enc.random(15)); bad(p, "nonce")
        p = pairRequest(); p.name = nil; bad(p, "name")
        var acc = Payload(kind: .pairAccept); acc.name = "x"; bad(acc, "accept no token")
    }

    func testChatInfoVerify() {
        XCTAssertTrue(chat.verifyId())
        var c = chat; c.members = [c.members[1], c.members[0]]
        XCTAssertTrue(c.verifyId(), "member order independent")
        c.title = "x"
        XCTAssertFalse(c.verifyId())
        for variant in [chat.id.lowercased(), chat.id.replacingOccurrences(of: "-", with: ""), " " + chat.id] {
            var v = chat; v.id = variant
            XCTAssertFalse(v.verifyId(), variant)
        }
    }
}

extension ChatInfo {
    func asMsg() -> Payload { var p = Payload(kind: .msg); p.chat = self; p.agent = "a"; p.text = "t"; return p }
}
