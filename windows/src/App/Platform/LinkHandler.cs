using System.IO;
using System.Text;
using Microsoft.Win32;

namespace AgentsMessager.App;

/// <summary>
/// `agents-messager://` links for this Windows user. Any web page can open such a link, so what arrives is untrusted: it can
/// start a pairing request, never confirm one, and no other option of the app is read from it.
/// </summary>
internal static class LinkHandler
{
    internal const int MaxLinkBytes = 4096;
    private const string Key = @"Software\Classes\agents-messager";
    private const string CommandKey = Key + @"\shell\open\command";

    /// <summary>Points the links to this exe. <paramref name="root"/> is another place than the user's registry in tests.</summary>
    internal static void Register(string exe, RegistryKey? root = null)
    {
        root ??= Registry.CurrentUser;
        using (var key = root.CreateSubKey(Key))
        {
            key.SetValue("", "URL:Agents Messager");
            key.SetValue("URL Protocol", "");
        }
        using var command = root.CreateSubKey(CommandKey);
        command.SetValue("", $"\"{exe}\" \"%1\"");
    }

    /// <summary>Removes the entry only when it starts an exe in our folder: another copy may have taken the links since.</summary>
    internal static void Unregister(string exe, RegistryKey? root = null)
    {
        root ??= Registry.CurrentUser;
        using (var command = root.OpenSubKey(CommandKey))
        {
            if (command?.GetValue("") is not string line || line.Split('"') is not ["", var registered, ..] ||
                !string.Equals(Path.GetDirectoryName(registered), Path.GetDirectoryName(exe), StringComparison.OrdinalIgnoreCase))
                return;
        }
        root.DeleteSubKeyTree(Key, throwOnMissingSubKey: false);
    }

    /// <summary>The invite link the app was started with, or null. A quote inside a link splits it into more arguments: ignored too.</summary>
    internal static string? Parse(IReadOnlyList<string> args) =>
        args is [var link] && link.StartsWith(InviteV2.LinkPrefix, StringComparison.Ordinal) &&
        Encoding.UTF8.GetByteCount(link) <= MaxLinkBytes && !link.Any(char.IsControl) ? link : null;
}
