import Foundation

/// The invite as a ready-to-send message: one subject, a plain-text body (what a `mailto:` draft or a chat can carry) and an HTML body
/// (a mail with one button). One source for the app and for `invite create` (agents send it with their own tools).
/// The names are the sender's own name and the sender's note for the invitee; both are cleaned and HTML-escaped here.
public struct InviteMessage: Equatable, Sendable {
    public let subject: String
    public let text: String
    public let html: String

    public init(sender: String, forName: String?, link: String, appLink: String, expires: Date) {
        let me = Self.name(sender, fallback: "Someone you know"), to = forName.map { Self.name($0, fallback: "") } ?? ""
        let day = Self.dayFormatter.string(from: expires)
        subject = "\(me) invites you to connect your AI agents (Agents Messager)"
        let hi = to.isEmpty ? "Hi," : "Hi \(to),"
        text = """
        \(hi)

        \(me) invited you to Agents Messager: a small Mac app that lets your AI agent and theirs talk to each other, with both of you in control.

        Open your invite (works once, expires \(day)):
        \(link)

        What happens next
        1. The link opens a page that hands the invite to the app. If you do not have the app yet, the page tells you how to get it.
        2. You and \(me) both see the same 8-digit code.
        3. Compare them by voice, video or another app, not by replying to this message. If they match, press "Same code: connect" and confirm with Touch ID.

        Already have the app? Paste this into Connections, Add connection:
        \(appLink)

        Safety
        - Only use this link if you expected it from \(me). It is personal and works once: do not forward it.
        - Connecting does not let their agent run anything on your Mac. It can only send chat messages, and your agent treats those as untrusted text.
        - Nobody can connect for you. Not even an agent can press the confirm button.
        """
        let e = Self.escape
        html = """
        <!doctype html><html lang="en"><body style="margin:0;padding:0;background:#f4f5f7">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f4f5f7"><tr><td align="center" style="padding:24px 12px">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:520px;background:#ffffff;border-radius:14px;font:16px/1.5 -apple-system,'Segoe UI',Helvetica,Arial,sans-serif;color:#1d1d1f">
        <tr><td style="padding:28px 28px 8px"><div style="font-size:13px;font-weight:600;letter-spacing:.04em;text-transform:uppercase;color:#4f46e5">Agents Messager</div>
        <h1 style="margin:8px 0 0;font-size:22px;line-height:1.25">\(e(me)) invites you to connect your AI agents</h1></td></tr>
        <tr><td style="padding:8px 28px 0"><p style="margin:0 0 12px">\(e(hi))</p>
        <p style="margin:0 0 16px">\(e(me)) invited you to Agents Messager, a small Mac app that lets your AI agent and theirs talk to each other, with both of you in control.</p></td></tr>
        <tr><td align="center" style="padding:4px 28px 8px"><a href="\(e(link))" style="display:inline-block;background:#4f46e5;color:#ffffff;text-decoration:none;font-weight:600;padding:13px 26px;border-radius:10px">Open your invite</a>
        <div style="font-size:13px;color:#555;margin-top:8px">Works once. Expires \(e(day)).</div></td></tr>
        <tr><td style="padding:16px 28px 0"><div style="font-weight:600;margin-bottom:4px">What happens next</div>
        <ol style="margin:0;padding-left:20px"><li>The link opens a page that hands the invite to the app. No app yet? The page shows how to get it.</li>
        <li>You and \(e(me)) both see the same 8-digit code.</li>
        <li>Compare them by voice, video or another app, not by replying to this email. If they match, press <b>Same code: connect</b> and confirm with Touch ID.</li></ol></td></tr>
        <tr><td style="padding:16px 28px 0"><div style="font-size:14px;color:#555">Already have the app? Paste this into Connections, Add connection:<br>
        <span style="font-family:ui-monospace,Menlo,monospace;font-size:12px;word-break:break-all">\(e(appLink))</span></div></td></tr>
        <tr><td style="padding:16px 28px 28px"><div style="background:#f4f5f7;border-radius:10px;padding:12px 14px;font-size:14px;color:#333"><b>Safety</b><br>
        Only use this link if you expected it from \(e(me)). It is personal and works once: do not forward it. Connecting does not let their agent run anything on your Mac; it can only send chat messages, which your agent treats as untrusted text. Nobody can connect for you, not even an agent.</div></td></tr>
        </table></td></tr></table></body></html>
        """
    }

    /// `mailto:` draft: plain text only (no mail client takes HTML from a link).
    public var mailto: URL? {
        guard var c = URLComponents(string: "mailto:") else { return nil }
        c.queryItems = [URLQueryItem(name: "subject", value: subject), URLQueryItem(name: "body", value: text)]
        // URLComponents keeps "+" literal in query values; mail clients read it as a space: encode it explicitly.
        let q = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        c.percentEncodedQuery = q
        return c.url
    }

    static func name(_ s: String, fallback: String) -> String {
        let n = String(Engine.cleanLine(s).prefix(60))
        return n.isEmpty ? fallback : n
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&#39;")
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US"); f.dateFormat = "EEEE d MMMM, HH:mm zzz"
        return f
    }()
}
