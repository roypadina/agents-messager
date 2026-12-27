using System.Globalization;

namespace AgentsMessager.App;

/// <summary>The free functions at the top of Model.swift: how texts, errors and times are shown.</summary>
public static class Shown
{
    /// <summary>Remote text is shown as plain text: control and invisible characters gone (`TrustFrame.Clean`), one line unless `multiline`.</summary>
    public static string Plain(string s, bool multiline = false)
    {
        var t = TrustFrame.Clean(s);
        return Text.Trim(multiline ? t : t.Replace('\n', ' ').Replace('\t', ' '));
    }

    /// <summary>What the app shows for a session: my own topic name when I set one, else the shared topic.</summary>
    public static string TopicTitle(string? name, string shared) => Plain(name ?? shared);

    /// <summary>What the app shows for a person: my name for them, else their own.</summary>
    public static string PersonName(Connection c) => Plain(c.Alias.Length == 0 ? c.Name : c.Alias);

    public static string ErrorText(Exception error) => error.Message;

    public static string ShortTime(long ms) => ShortTime(Local(ms));
    public static string ShortTime(DateTimeOffset t)
    {
        var local = t.ToLocalTime();
        return local.ToString("d MMM yyyy", CultureInfo.InvariantCulture) + " at " + TimeOfDay(local);
    }

    /// <summary>"16:44" or "4:44 PM", as Windows is set. The names of days and months stay English, like every other text of the app.</summary>
    internal static string TimeOfDay(DateTimeOffset local) =>
        local.ToString(CultureInfo.CurrentCulture.DateTimeFormat.ShortTimePattern, CultureInfo.InvariantCulture);

    /// <summary>A sender's clock can say anything: a time .NET cannot hold is shown as the nearest one it can.</summary>
    internal static DateTimeOffset Local(long ms, TimeZoneInfo? zone = null) => TimeZoneInfo.ConvertTime(DateTimeOffset.FromUnixTimeMilliseconds(
        Math.Clamp(ms, DateTimeOffset.MinValue.ToUnixTimeMilliseconds(), DateTimeOffset.MaxValue.ToUnixTimeMilliseconds())), zone ?? TimeZoneInfo.Local);
}
