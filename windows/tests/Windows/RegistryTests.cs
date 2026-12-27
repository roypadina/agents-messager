using AgentsMessager.App;
using Microsoft.Win32;
using WindowsKit;

namespace AgentsMessager.Tests;

/// <summary>The link handler and the start at sign-in, in a key of their own: never the user's real entries.</summary>
public sealed class RegistryTests : IDisposable
{
    private const string Exe = @"C:\Apps\Agents Messager\Agents Messager.exe";
    private const string Command = @"Software\Classes\agents-messager\shell\open\command";
    private const string Approved = @"Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run";
    private readonly string name = $@"Software\am-test-{Guid.NewGuid():N}";
    private readonly RegistryKey root;

    public RegistryTests() => root = Registry.CurrentUser.CreateSubKey(name);

    public void Dispose()
    {
        root.Dispose();
        Registry.CurrentUser.DeleteSubKeyTree(name, throwOnMissingSubKey: false);
    }

    private object? Value(string key, string value)
    {
        using var k = root.OpenSubKey(key);
        return k?.GetValue(value);
    }

    [Fact]
    public void LinkIsRegisteredAndRemoved()
    {
        LinkHandler.Register(Exe, root);
        Assert.Equal($"\"{Exe}\" \"%1\"", Value(Command, ""));
        Assert.Equal("", Value(@"Software\Classes\agents-messager", "URL Protocol"));
        LinkHandler.Unregister(Exe.ToUpperInvariant(), root);
        Assert.Null(root.OpenSubKey(@"Software\Classes\agents-messager"));
        LinkHandler.Unregister(Exe, root);  // nothing there: fine
    }

    [Theory]
    [InlineData("\"C:\\Apps\\Other\\Agents Messager.exe\" \"%1\"")]
    [InlineData("\"C:\\Apps\\Agents Messager\\sub\\x.exe\" \"%1\"")]
    [InlineData("C:\\Apps\\Agents Messager\\x.exe %1")]
    [InlineData("")]
    public void LinkOfAnotherProgramStays(string command)
    {
        LinkHandler.Register(Exe, root);
        using (var key = root.CreateSubKey(Command)) key.SetValue("", command);
        LinkHandler.Unregister(Exe, root);
        Assert.Equal(command, Value(Command, ""));
    }

    [Fact]
    public void OnlyOneCleanLinkIsRead()
    {
        const string link = "agents-messager://pair#abc_-123";
        Assert.Equal(link, LinkHandler.Parse([link]));
        Assert.Null(LinkHandler.Parse([]));
        Assert.Null(LinkHandler.Parse([link, link]));
        Assert.Null(LinkHandler.Parse([link, "--anything"]));
        Assert.Null(LinkHandler.Parse(["--anything"]));
        Assert.Null(LinkHandler.Parse([" " + link]));
        Assert.Null(LinkHandler.Parse(["agents-messager://other#abc"]));
        Assert.Null(LinkHandler.Parse(["AGENTS-MESSAGER://pair#abc"]));
        Assert.Null(LinkHandler.Parse([link + "\n"]));
        Assert.Null(LinkHandler.Parse([link + "\0"]));
        Assert.Null(LinkHandler.Parse([link + "\u0085"]));

        var longest = link + new string('a', LinkHandler.MaxLinkBytes - link.Length);
        Assert.Equal(longest, LinkHandler.Parse([longest]));
        Assert.Null(LinkHandler.Parse([longest + "a"]));
        Assert.Null(LinkHandler.Parse([longest[..^1] + "é"]));  // bytes count, not characters
    }

    [Fact]
    public void SignInStartOnAndOff()
    {
        var start = new SignInStart("Example", Exe, "--quiet", root);
        Assert.Equal(SignInState.Off, start.State);
        start.TurnOff();
        start.TurnOn();
        Assert.Equal(SignInState.On, start.State);
        Assert.Equal($"\"{Exe}\" --quiet", Value(@"Software\Microsoft\Windows\CurrentVersion\Run", "Example"));
        Assert.Equal(SignInState.Off, new SignInStart("Example", @"C:\Other\x.exe", "--quiet", root).State);
        start.TurnOff();
        Assert.Equal(SignInState.Off, start.State);
    }

    [Fact]
    public void SwitchedOffInTaskManagerStaysOff()
    {
        var start = new SignInStart("Example", Exe, root: root);
        byte[] off = [3, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8];
        using (var key = root.CreateSubKey(Approved)) key.SetValue("Example", off);
        Assert.Equal(SignInState.Off, start.State);  // no entry of ours at all
        start.TurnOn();
        Assert.Equal(SignInState.SwitchedOffInWindows, start.State);
        Assert.Equal(off, Value(Approved, "Example"));

        using (var key = root.CreateSubKey(Approved)) key.SetValue("Example", new byte[] { 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        Assert.Equal(SignInState.On, start.State);
    }
}
