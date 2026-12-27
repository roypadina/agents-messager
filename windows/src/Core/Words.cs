namespace AgentsMessager;

/// <summary>The words that differ between the two apps. Everything else in a text is the same as in the Swift engine.</summary>
internal static class Words
{
    /// <summary>Swift says "Mac".</summary>
    public const string Device = "PC";
    /// <summary>Swift says "this Mac".</summary>
    public const string ThisDevice = "this PC";
    /// <summary>Swift says "Mac app".</summary>
    public const string App = "Windows app";
    /// <summary>Swift says "Touch ID or your Mac password".</summary>
    public const string Confirmation = "Windows Hello or your Windows password";
    /// <summary>Swift says "menu bar icon > Check for Updates, or brew upgrade ...".</summary>
    public const string HowToUpdate = "install the newest version from https://github.com/roypadina/agents-messager/releases";
}
