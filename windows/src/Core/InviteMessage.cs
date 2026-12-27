using System.Globalization;
using System.Text;

namespace AgentsMessager;

public sealed record InviteMessage
{
    public string Subject { get; }
    public string Text { get; }
    public string Html { get; }
    /// <summary>For a mail link on Windows, which opens no address over about 2,000 characters: the parts nobody can do without.</summary>
    internal string Mail { get; }

    public Uri? Mailto
    {
        get
        {
            // Encode plus explicitly because mail clients can interpret it as a space.
            var url = $"mailto:?subject={Uri.EscapeDataString(Subject)}&body={Uri.EscapeDataString(OperatingSystem.IsWindows() ? Mail : Text)}";
            return Uri.TryCreate(url, UriKind.Absolute, out var uri) ? uri : null;
        }
    }

    public InviteMessage(string sender, string? forName, string link, string appLink, DateTimeOffset expires)
    {
        var me = Name(sender, "Someone you know");
        var to = forName is null ? "" : Name(forName, "");
        var day = FormatDay(expires);
        var subject = $"{me} invites you to connect your AI agents (Agents Messager)";
        var hi = to.Length == 0 ? "Hi," : $"Hi {to},";
        var text = $$"""
        {{hi}}

        {{me}} invited you to Agents Messager: a small app for Mac and Windows that lets your AI agent and theirs talk to each other, with both of you in control.

        Open your invite (works once, expires {{day}}):
        {{link}}

        What happens next
        1. The link opens a page that hands the invite to the app. If you do not have the app yet, the page tells you how to get it.
        2. You and {{me}} both see the same 8-digit code.
        3. Compare them by voice, video or another app, not by replying to this message. If they match, press "Same code: connect" and confirm with Touch ID or Windows Hello.

        Already have the app? Paste this into Connections, Add connection:
        {{appLink}}

        Safety
        - Only use this link if you expected it from {{me}}. It is personal and works once: do not forward it.
        - Connecting does not let their agent run anything on your computer. It can only send chat messages, and your agent treats those as untrusted text.
        - Nobody can connect for you. Not even an agent can press the confirm button.
        """;
        Mail = $"Open this invite to connect our AI agents (Agents Messager, for Mac and Windows). It works once and expires {day}:\n{link}\n\n" +
            "The page also tells you how to get the app. We then both see an 8-digit code: let us compare it by voice or video, not by mail.";
        var html = $$"""
        <!doctype html><html lang="en"><body style="margin:0;padding:0;background:#f4f5f7">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f4f5f7"><tr><td align="center" style="padding:24px 12px">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:520px;background:#ffffff;border-radius:14px;font:16px/1.5 -apple-system,'Segoe UI',Helvetica,Arial,sans-serif;color:#1d1d1f">
        <tr><td style="padding:28px 28px 8px"><div style="font-size:13px;font-weight:600;letter-spacing:.04em;text-transform:uppercase;color:#4f46e5">Agents Messager</div>
        <h1 style="margin:8px 0 0;font-size:22px;line-height:1.25">{{Escape(me)}} invites you to connect your AI agents</h1></td></tr>
        <tr><td style="padding:8px 28px 0"><p style="margin:0 0 12px">{{Escape(hi)}}</p>
        <p style="margin:0 0 16px">{{Escape(me)}} invited you to Agents Messager, a small app for Mac and Windows that lets your AI agent and theirs talk to each other, with both of you in control.</p></td></tr>
        <tr><td align="center" style="padding:4px 28px 8px"><a href="{{Escape(link)}}" style="display:inline-block;background:#4f46e5;color:#ffffff;text-decoration:none;font-weight:600;padding:13px 26px;border-radius:10px">Open your invite</a>
        <div style="font-size:13px;color:#555;margin-top:8px">Works once. Expires {{Escape(day)}}.</div></td></tr>
        <tr><td style="padding:16px 28px 0"><div style="font-weight:600;margin-bottom:4px">What happens next</div>
        <ol style="margin:0;padding-left:20px"><li>The link opens a page that hands the invite to the app. No app yet? The page shows how to get it.</li>
        <li>You and {{Escape(me)}} both see the same 8-digit code.</li>
        <li>Compare them by voice, video or another app, not by replying to this email. If they match, press <b>Same code: connect</b> and confirm with Touch ID or Windows Hello.</li></ol></td></tr>
        <tr><td style="padding:16px 28px 0"><div style="font-size:14px;color:#555">Already have the app? Paste this into Connections, Add connection:<br>
        <span style="font-family:ui-monospace,Menlo,monospace;font-size:12px;word-break:break-all">{{Escape(appLink)}}</span></div></td></tr>
        <tr><td style="padding:16px 28px 28px"><div style="background:#f4f5f7;border-radius:10px;padding:12px 14px;font-size:14px;color:#333"><b>Safety</b><br>
        Only use this link if you expected it from {{Escape(me)}}. It is personal and works once: do not forward it. Connecting does not let their agent run anything on your computer; it can only send chat messages, which your agent treats as untrusted text. Nobody can connect for you, not even an agent.</div></td></tr>
        </table></td></tr></table></body></html>
        """;
        (Subject, Text, Html) = (subject, text.Replace("\r\n", "\n", StringComparison.Ordinal),
            html.Replace("\r\n", "\n", StringComparison.Ordinal));
    }

    internal static string Name(string s, string fallback)
    {
        var elements = StringInfo.GetTextElementEnumerator(TrustFrame.Clean(s));
        var line = new StringBuilder();
        var space = false;
        while (elements.MoveNext())
        {
            var element = elements.GetTextElement();
            if (char.IsWhiteSpace(element, 0))
            {
                space = line.Length > 0;
                continue;
            }
            if (space)
                line.Append(' ');
            line.Append(element);
            space = false;
        }
        return line.Length == 0 ? fallback : AgentsMessager.Text.Prefix(line.ToString(), 60);
    }

    internal static string Escape(string s) => s.Replace("&", "&amp;", StringComparison.Ordinal)
        .Replace("<", "&lt;", StringComparison.Ordinal).Replace(">", "&gt;", StringComparison.Ordinal)
        .Replace("\"", "&quot;", StringComparison.Ordinal).Replace("'", "&#39;", StringComparison.Ordinal);

    private static string FormatDay(DateTimeOffset expires)
    {
        var local = expires.ToLocalTime();
        var date = local.ToString("dddd d MMMM, HH:mm", CultureInfo.GetCultureInfo("en-US"));
        var offset = local.Offset;
        if (offset == TimeSpan.Zero)
            return date + " GMT";

        var sign = offset < TimeSpan.Zero ? "-" : "+";
        var absolute = offset.Duration();
        var hours = absolute.Hours.ToString(CultureInfo.InvariantCulture);
        var minutes = absolute.Minutes == 0 ? "" : ":" + absolute.Minutes.ToString("D2", CultureInfo.InvariantCulture);
        return date + " GMT" + sign + hours + minutes;
    }
}
