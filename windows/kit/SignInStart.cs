using Microsoft.Win32;

namespace WindowsKit;

internal enum SignInState
{
    Off,
    On,
    /// <summary>Our entry is there, but the user switched it off in Task Manager or Windows Settings. Only they switch it back on there.</summary>
    SwitchedOffInWindows
}

/// <summary>Starts a program when this user signs in. <paramref name="root"/> is another place than the user's registry in tests.</summary>
internal sealed class SignInStart(string name, string exe, string arguments = "", RegistryKey? root = null)
{
    private const string Run = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string Approved = @"Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run";

    private readonly RegistryKey user = root ?? Registry.CurrentUser;
    private readonly string command = $"\"{exe}\" {arguments}".TrimEnd();

    internal SignInState State
    {
        get
        {
            using var run = user.OpenSubKey(Run);
            // An entry for a copy in another folder does not start this one.
            if (!string.Equals(run?.GetValue(name) as string, command, StringComparison.OrdinalIgnoreCase))
                return SignInState.Off;
            using var approved = user.OpenSubKey(Approved);
            // Windows keeps the user's choice here and documents it nowhere: an odd first byte means switched off.
            return approved?.GetValue(name) is byte[] { Length: > 0 } choice && (choice[0] & 1) == 1
                ? SignInState.SwitchedOffInWindows
                : SignInState.On;
        }
    }

    /// <summary>Writes our entry. It never touches the user's choice in Windows, so look at <see cref="State"/> after it.</summary>
    internal void TurnOn()
    {
        using var run = user.CreateSubKey(Run);
        run.SetValue(name, command);
    }

    internal void TurnOff()
    {
        using var run = user.OpenSubKey(Run, writable: true);
        run?.DeleteValue(name, throwOnMissingValue: false);
    }
}
