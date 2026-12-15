import CryptoKit
import Foundation

public enum AMCrypto {
    static let infoString = Data("agents-messager v1".utf8)
    public static let padBlock = 1024

    /// HKDF over the X25519 secret; the salt is both raw public keys in bytewise order, so both sides derive the same key.
    public static func pairKey(myPrivate: Curve25519.KeyAgreement.PrivateKey, theirPublic: Data) throws -> SymmetricKey {
        let theirs = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirPublic)
        let secret = try myPrivate.sharedSecretFromKeyAgreement(with: theirs)
        let mine = myPrivate.publicKey.rawRepresentation
        let (lo, hi) = mine.lexicographicallyPrecedes(theirPublic) ? (mine, theirPublic) : (theirPublic, mine)
        return secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: lo + hi, sharedInfo: infoString, outputByteCount: 32)
    }

    static func aad(box: String, from: String) -> Data { Data("am1|\(box)|\(from)".utf8) }

    public static func seal(plaintext: Data, key: SymmetricKey, recipientBox: String, fromKeyB64u: String) throws -> Envelope {
        var padded = plaintext
        let size = max(1, (plaintext.count + padBlock - 1) / padBlock) * padBlock
        padded.append(Data(repeating: 0x20, count: size - plaintext.count))
        let nonce = ChaChaPoly.Nonce()
        let box = try ChaChaPoly.seal(padded, using: key, nonce: nonce, authenticating: aad(box: recipientBox, from: fromKeyB64u))
        return Envelope(v: 1, from: fromKeyB64u, n: Enc.b64u(Data(nonce)), ct: Enc.b64u(box.ciphertext + box.tag))
    }

    /// Returns the plaintext with the padding spaces stripped. Throws on any tamper (ct, nonce, from, box).
    public static func open(_ env: Envelope, key: SymmetricKey, recipientBox: String) throws -> Data {
        guard env.v == 1, let n = Enc.fromB64u(env.n), let ct = Enc.fromB64u(env.ct), ct.count >= 16 else { throw AMError("bad envelope") }
        let box = try ChaChaPoly.SealedBox(nonce: ChaChaPoly.Nonce(data: n), ciphertext: ct.dropLast(16), tag: ct.suffix(16))
        var plain = try ChaChaPoly.open(box, using: key, authenticating: aad(box: recipientBox, from: env.from))
        while plain.last == 0x20 { plain.removeLast() }
        return plain
    }

    /// Pairing v2 transcript hash `t` (the full 32 bytes) and the 8-digit pairing code derived from it (`PairingCode.derive`).
    public static func sas(inviteString: String, inviterKeyRaw: Data, acceptorKeyRaw: Data, nI: Data, nA: Data, k: Data,
                           acceptorBox: String, acceptorRelay: String) -> (t: Data, code: [Int]) {
        func lp(_ s: String) -> Data { let b = Data(s.utf8); return Data([UInt8(b.count >> 8 & 0xff), UInt8(b.count & 0xff)]) + b }
        let t = Data(SHA256.hash(data: Data("agents-messager sas v2".utf8) + Data(SHA256.hash(data: Data(inviteString.utf8)))
                                 + inviterKeyRaw + acceptorKeyRaw + nI + nA + k + lp(acceptorBox) + lp(acceptorRelay)))
        return (t, PairingCode.derive(t: t))
    }

    /// 16 raw chars (see `Enc.displayChatId`). Member order does not matter.
    public static func chatId(salt: Data, keyA: Data, keyB: Data, title: String) -> String {
        let (lo, hi) = keyA.lexicographicallyPrecedes(keyB) ? (keyA, keyB) : (keyB, keyA)
        let h = SHA256.hash(data: Data("agents-messager chat v1".utf8) + salt + lo + hi + Data(title.utf8))
        return Enc.base32(Data(h), bits: 80)
    }
}
