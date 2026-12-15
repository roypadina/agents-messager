import CryptoKit
import XCTest
@testable import AgentsMessagerCore

func hexData(_ s: String) -> Data {
    var d = Data(), i = s.startIndex
    while i < s.endIndex { let j = s.index(i, offsetBy: 2); d.append(UInt8(s[i..<j], radix: 16)!); i = j }
    return d
}

final class CryptoTests: XCTestCase {
    func testX25519RFC7748() throws {
        let a = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hexData("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a"))
        let b = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hexData("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb"))
        let s = try a.sharedSecretFromKeyAgreement(with: b.publicKey).withUnsafeBytes { Enc.hex(Data($0)) }
        XCTAssertEqual(s, "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742")
    }

    func testChaChaPolyRFC8439() throws {
        let key = SymmetricKey(data: hexData("808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f"))
        let pt = Data("Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.".utf8)
        let box = try ChaChaPoly.seal(pt, using: key, nonce: ChaChaPoly.Nonce(data: hexData("070000004041424344454647")),
                                      authenticating: hexData("50515253c0c1c2c3c4c5c6c7"))
        XCTAssertEqual(Enc.hex(box.tag), "1ae10b594f09e26a7e902ecbd0600691")
        XCTAssertTrue(Enc.hex(box.ciphertext).hasPrefix("d31a8d34648e60db7b86afbc53ef7ec2"))
    }

    let alice = Curve25519.KeyAgreement.PrivateKey(), bob = Curve25519.KeyAgreement.PrivateKey()
    func raw(_ k: Curve25519.KeyAgreement.PrivateKey) -> Data { k.publicKey.rawRepresentation }

    func keys() throws -> (SymmetricKey, SymmetricKey) {
        (try AMCrypto.pairKey(myPrivate: alice, theirPublic: raw(bob)), try AMCrypto.pairKey(myPrivate: bob, theirPublic: raw(alice)))
    }

    func testPairKeySymmetric() throws {
        let (k1, k2) = try keys()
        XCTAssertEqual(k1.withUnsafeBytes { Data($0) }, k2.withUnsafeBytes { Data($0) })
    }

    func testSealOpenRoundTripAndPadding() throws {
        let (ka, kb) = try keys()
        let from = Enc.b64u(raw(alice))
        for len in [0, 5, 1023, 1024, 1025] {
            let pt = Data(repeating: 0x61, count: len)
            let env = try AMCrypto.seal(plaintext: pt, key: ka, recipientBox: "boxboxboxboxboxbox", fromKeyB64u: from)
            XCTAssertEqual((Enc.fromB64u(env.ct)!.count - 16) % 1024, 0)
            XCTAssertEqual(try AMCrypto.open(env, key: kb, recipientBox: "boxboxboxboxboxbox"), pt)
        }
    }

    func testTamperFails() throws {
        let (ka, kb) = try keys()
        let from = Enc.b64u(raw(alice)), box = "boxboxboxboxboxbox"
        let env = try AMCrypto.seal(plaintext: Data("hi".utf8), key: ka, recipientBox: box, fromKeyB64u: from)
        var ct = Enc.fromB64u(env.ct)!
        ct[3] ^= 1
        var bad = env; bad.ct = Enc.b64u(ct)
        XCTAssertThrowsError(try AMCrypto.open(bad, key: kb, recipientBox: box))
        XCTAssertThrowsError(try AMCrypto.open(env, key: kb, recipientBox: "otherboxotherbox00"))
        var fromBad = env; fromBad.from = Enc.b64u(raw(bob))
        XCTAssertThrowsError(try AMCrypto.open(fromBad, key: kb, recipientBox: box))
        XCTAssertThrowsError(try AMCrypto.open(env, key: SymmetricKey(size: .bits256), recipientBox: box))
    }

    func testEnvelopeSizeLimit() throws {
        let big = Envelope(v: 1, from: "a", n: "b", ct: String(repeating: "A", count: 70000))
        XCTAssertThrowsError(try big.encoded())
    }

    /// Known answers from an independent Python implementation (cryptography + hashlib).
    func testKnownAnswers() throws {
        let a = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 7, count: 32))
        let b = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 9, count: 32))
        let ap = a.publicKey.rawRepresentation, bp = b.publicKey.rawRepresentation
        XCTAssertEqual(Enc.hex(ap), "13be4feaeaf204c7fd3358fc9c00721881d174278128227ec674f37f7fe97b6d")
        XCTAssertEqual(Enc.hex(bp), "57db4b359f23ae5e146e4e2512056704722506348c150c14753d0c933d04d421")
        let k = try AMCrypto.pairKey(myPrivate: a, theirPublic: bp).withUnsafeBytes { Enc.hex(Data($0)) }
        XCTAssertEqual(k, "c080d30918bfc291591d9f116a1de52003c056eabebae4a8abea6858d849bc28")
        XCTAssertEqual(AMCrypto.chatId(salt: Data(repeating: 3, count: 16), keyA: ap, keyB: bp, title: "Plan ✓"), "YRT0MPQYJYKBJR44")
    }

    func testChatId() {
        let a = Data(repeating: 1, count: 32), b = Data(repeating: 2, count: 32), c = Data(repeating: 3, count: 32)
        let s = Data(repeating: 9, count: 16)
        let id = AMCrypto.chatId(salt: s, keyA: a, keyB: b, title: "t")
        XCTAssertEqual(id.count, 16)
        XCTAssertEqual(id, AMCrypto.chatId(salt: s, keyA: a, keyB: b, title: "t"))
        XCTAssertEqual(id, AMCrypto.chatId(salt: s, keyA: b, keyB: a, title: "t"))
        XCTAssertNotEqual(id, AMCrypto.chatId(salt: s, keyA: a, keyB: b, title: "u"))
        XCTAssertNotEqual(id, AMCrypto.chatId(salt: Data(repeating: 8, count: 16), keyA: a, keyB: b, title: "t"))
        XCTAssertNotEqual(id, AMCrypto.chatId(salt: s, keyA: a, keyB: c, title: "t"))
        XCTAssertEqual(Enc.parseChatId(Enc.displayChatId(id)), id)
        XCTAssertEqual(Enc.parseChatId(id.lowercased()), id)
        XCTAssertEqual(Enc.displayChatId(id).count, 19)
        XCTAssertNil(Enc.parseChatId("short"))
    }
}
