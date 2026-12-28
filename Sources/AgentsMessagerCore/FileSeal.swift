import CryptoKit
import Foundation

/// The sealed pieces of a file (PROTOCOL.md section 11). A key belongs to one frozen copy: the number of the piece is the nonce, so sealing other
/// bytes with the same key would break the seal.
public enum FileSeal {
    public static let piece = 1 << 20
    public static let maxPieces = 25
    public static let maxBytes = maxPieces * piece
    public static let maxMB = 25
    static let pad = 1 << 16  // the relay sees the size only in steps of 64 KB
    static let tag = 16

    /// 0 for a size that is not allowed.
    public static func pieces(_ size: Int) -> Int { (1...maxBytes).contains(size) ? (size + piece - 1) / piece : 0 }

    /// All sealed pieces together: what the relay is told and keeps.
    public static func sealedBytes(_ size: Int) -> Int { size > 0 ? (size + pad - 1) / pad * pad + pieces(size) * tag : 0 }

    static func aad(box: String, from: String, id: String, n: Int, of pieces: Int) -> Data { Data("am-file1|\(box)|\(from)|\(id)|\(n)|\(pieces)".utf8) }

    static func nonce(_ n: Int) throws -> ChaChaPoly.Nonce {
        try ChaChaPoly.Nonce(data: Data(count: 4) + withUnsafeBytes(of: UInt64(n).bigEndian) { Data($0) })
    }

    /// `plain`: 1 MB, less only for the last piece, which gets zeros up to a step of 64 KB.
    public static func seal(_ plain: Data, key: Data, box: String, from: String, id: String, n: Int, of pieces: Int) throws -> Data {
        guard key.count == 32, (0..<pieces).contains(n), pieces <= maxPieces, plain.count == piece || n == pieces - 1 && (1...piece).contains(plain.count) else { throw AMError("bad file piece") }
        let full = plain + Data(count: (pad - plain.count % pad) % pad)
        let b = try ChaChaPoly.seal(full, using: SymmetricKey(data: key), nonce: nonce(n), authenticating: aad(box: box, from: from, id: id, n: n, of: pieces))
        return Data(b.ciphertext + b.tag)  // counted from 0 again, not a slice
    }

    /// The bytes of piece `n` of a file of `size` bytes, without the zeros. Throws when anything was changed, or belongs to another place or file.
    public static func open(_ sealed: Data, key: Data, box: String, from: String, id: String, n: Int, size: Int) throws -> Data {
        let count = pieces(size)
        guard key.count == 32, (0..<count).contains(n), sealed.count > tag else { throw AMError("bad file piece") }
        let b = try ChaChaPoly.SealedBox(nonce: nonce(n), ciphertext: sealed.dropLast(tag), tag: sealed.suffix(tag))
        let plain = try ChaChaPoly.open(b, using: SymmetricKey(data: key), authenticating: aad(box: box, from: from, id: id, n: n, of: count))
        let want = n < count - 1 ? piece : size - (count - 1) * piece
        guard plain.count >= want, plain.count == (want + pad - 1) / pad * pad else { throw AMError("bad file piece") }
        return Data(plain.prefix(want))
    }
}
