import Foundation

public let agentsMessagerVersion = "0.3.3"

public struct AMError: Error, Equatable, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

public enum Enc {
    public static func b64u(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// nil for anything that is not unpadded base64url.
    public static func fromB64u(_ s: String) -> Data? {
        guard s.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 | 0x20 >= 0x61 && $0 | 0x20 <= 0x7a) || $0 == 0x2d || $0 == 0x5f })
        else { return nil }
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        t += String(repeating: "=", count: (4 - t.count % 4) % 4)
        // Canonical only: stray low bits in the last char would give one key several spellings.
        guard let d = Data(base64Encoded: t), b64u(d) == s else { return nil }
        return d
    }

    public static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    public static func random(_ count: Int) -> Data {
        var g = SystemRandomNumberGenerator()  // CSPRNG
        return Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &g) })
    }

    // MARK: Crockford base32

    public static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    /// Encodes the first `bits` bits of `data` (5 bits per char, the last char zero-padded).
    public static func base32(_ data: Data, bits: Int) -> String {
        var out = "", acc = 0, have = 0
        var remaining = bits
        for byte in data {
            if remaining <= 0 { break }
            let take = min(8, remaining)
            acc = (acc << take) | Int(byte >> UInt8(8 - take))
            have += take
            remaining -= take
            while have >= 5 { out.append(alphabet[(acc >> (have - 5)) & 31]); have -= 5 }
            acc &= (1 << have) - 1
        }
        if have > 0 { out.append(alphabet[(acc << (5 - have)) & 31]) }
        return out
    }

    /// Uppercase, drop spaces and dashes, O->0, I/L->1.
    public static func normalizeCode(_ s: String) -> String {
        String(s.uppercased().compactMap { c -> Character? in
            switch c {
            case " ", "-": return nil
            case "O": return "0"
            case "I", "L": return "1"
            default: return c
            }
        })
    }

    // MARK: Chat id display

    /// 16 chars -> `XXXX-XXXX-XXXX-XXXX`.
    public static func displayChatId(_ id: String) -> String {
        let chars = Array(id)
        return stride(from: 0, to: chars.count, by: 4).map { String(chars[$0..<min($0 + 4, chars.count)]) }.joined(separator: "-")
    }

    /// Accepts the id with or without dashes; returns the 16-char normalized form, nil if invalid.
    public static func parseChatId(_ s: String) -> String? {
        let n = normalizeCode(s)
        return n.count == 16 && n.allSatisfy(alphabet.contains) ? n : nil
    }
}
