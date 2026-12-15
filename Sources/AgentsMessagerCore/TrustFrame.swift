import Foundation

/// Remote text reaches an agent only through `frame`: invisible characters gone, frame markers defused.
public enum TrustFrame {
    static func isStripped(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x0A, 0x09: return false
        case 0x00...0x1F, 0x7F...0x9F: return true  // C0, DEL, C1
        case 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2069, 0xFEFF: return true  // zero-width, bidi
        case 0x2028, 0x2029: return true  // line / paragraph separator
        default: return s.properties.isDefaultIgnorableCodePoint  // tag chars, soft hyphen, variation selectors...
        }
    }

    public static func clean(_ text: String) -> String {
        var v = String.UnicodeScalarView()
        var marks = 0  // at most 3 combining marks in a row: a run of thousands is layout abuse, not a name
        for u in text.unicodeScalars where !isStripped(u) {
            switch u.properties.generalCategory {
            case .nonspacingMark, .spacingMark, .enclosingMark:
                marks += 1
                if marks > 3 { continue }
            default: marks = 0
            }
            v.append(u)
        }
        return String(v)
    }

    /// "chat-message" in any case becomes "chat_message", so neither `<<<chat-message N` nor `chat-message N>>>` can occur inside.
    public static func frame(_ text: String, nonce: String) -> String {
        let body = clean(text).replacingOccurrences(of: "chat-message", with: "chat_message", options: [.caseInsensitive, .literal])
        return "<<<chat-message \(nonce)\n\(body)\nchat-message \(nonce)>>>"
    }

    public static func randomNonce() -> String { Enc.hex(Enc.random(8)) }
}
