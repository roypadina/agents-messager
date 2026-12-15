import CryptoKit
import Foundation

/// The 8-digit pairing code both people read to each other: derived from the pairing transcript hash `t`, shown `1234 5678`.
/// Uniform over 0..<10^8 with no modulo bias: 32-bit words of `t` are taken in order and a word >= 42 * 10^8 (the largest
/// multiple of 10^8 below 2^32) is rejected; if all 8 words of `t` are rejected (p ~ 5e-14), more words come from
/// SHA-256("agents-messager code v1" || t || counter). log2(10^8) = 26.6 bits (the old 5 emoji gave 30 bits).
public enum PairingCode {
    static let limit: UInt64 = 42 * 100_000_000

    public static func derive(t: Data) -> [Int] {
        var block = [UInt8](t), counter: UInt8 = 0
        while true {
            var i = 0
            while i + 4 <= block.count {
                let w = block[i..<i + 4].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                if w < limit { return digits(Int(w % 100_000_000)) }
                i += 4
            }
            counter &+= 1
            block = [UInt8](SHA256.hash(data: Data("agents-messager code v1".utf8) + t + Data([counter])))
        }
    }

    static func digits(_ n: Int) -> [Int] { (0..<8).map { n / Int(pow(10, Double(7 - $0))) % 10 } }

    /// `1234 5678`
    public static func display(_ code: [Int]) -> String {
        let s = code.map(String.init).joined()
        return s.count == 8 ? String(s.prefix(4)) + " " + String(s.suffix(4)) : s
    }

    /// `1 2 3 4, 5 6 7 8`: for VoiceOver and the Touch ID prompt, read digit by digit.
    public static func spoken(_ code: [Int]) -> String {
        let s = code.map(String.init)
        return s.count == 8 ? s.prefix(4).joined(separator: " ") + ", " + s.suffix(4).joined(separator: " ") : s.joined(separator: " ")
    }
}
