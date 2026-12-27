using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;
using Windows.Security.Credentials.UI;

namespace AgentsMessager.App;

/// <summary>
/// Windows Hello, else the Windows password. Every call asks again: an earlier yes never counts. Nothing switches it off, and
/// everything that is not a clear yes is false. <paramref name="refused"/> shows the user why, when there is something to do.
/// </summary>
internal sealed partial class SystemUserPresence(Func<nint> window, Action<string> refused) : IUserPresence
{
    internal const string NothingSetUp = "Set up a PIN or a password in Windows first.";
    // A prompt left open is not answered by the person who pressed the button.
    private static readonly TimeSpan Limit = TimeSpan.FromMinutes(5);
    private const int PasswordTries = 2;  // each can count twice (two forms of the name), and Windows locks an account after 10

    internal enum Answer { No, Yes, NoPassword }

    private int asking;

    /// <summary>Call it on the window's thread.</summary>
    public async Task<bool> Verify(string reason)
    {
        if (Interlocked.Exchange(ref asking, 1) != 0)
            return false;  // one prompt at a time; a second one could be answered for the first
        try
        {
            using var limit = new CancellationTokenSource(Limit);
            return await Ask(reason, limit.Token).WaitAsync(limit.Token);
        }
        catch (Exception)
        {
            return false;
        }
    }

    private async Task<bool> Ask(string reason, CancellationToken limit)
    {
        try
        {
            var owner = window();
            if (owner == 0)
                return false;

            var available = await UserConsentVerifier.CheckAvailabilityAsync().AsTask(limit);
            if (!NotSetUp(available))
            {
                // The call that ties the prompt to our window came with Windows 11 (build 22000).
                var request = OperatingSystem.IsWindowsVersionAtLeast(10, 0, 22000)
                    ? UserConsentVerifierInterop.RequestVerificationForWindowAsync(owner, reason)
                    : UserConsentVerifier.RequestVerificationAsync(reason);
                var result = await request.AsTask(limit);
                if (!NotSetUp(result))
                    return result == UserConsentVerificationResult.Verified;
            }

            var answer = await OnOwnThread(() => AskPassword(owner, reason));
            if (answer == Answer.NoPassword && !limit.IsCancellationRequested)
                refused(NothingSetUp);
            return answer == Answer.Yes;
        }
        finally
        {
            Volatile.Write(ref asking, 0);
        }
    }

    /// <summary>Only these open the password prompt. A busy device is a no.</summary>
    internal static bool NotSetUp(UserConsentVerifierAvailability a) => a is UserConsentVerifierAvailability.DeviceNotPresent or
        UserConsentVerifierAvailability.NotConfiguredForUser or UserConsentVerifierAvailability.DisabledByPolicy;

    internal static bool NotSetUp(UserConsentVerificationResult r) => r is UserConsentVerificationResult.DeviceNotPresent or
        UserConsentVerificationResult.NotConfiguredForUser or UserConsentVerificationResult.DisabledByPolicy;

    // The password prompt blocks its thread, and the window has to go on drawing.
    private static Task<Answer> OnOwnThread(Func<Answer> ask)
    {
        var done = new TaskCompletionSource<Answer>(TaskCreationOptions.RunContinuationsAsynchronously);
        var thread = new Thread(() =>
        {
            try { done.SetResult(ask()); }
            catch (Exception e) { done.SetException(e); }
        }) { IsBackground = true };
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        return done.Task;
    }

    private static unsafe Answer AskPassword(nint owner, string reason)
    {
        uint error = 0;
        for (var i = 0; i < PasswordTries; i++)
        {
            byte* packed = null;
            uint size = 0, package = 0;
            fixed (char* message = reason, caption = "Agents Messager")
            {
                var info = new PromptInfo { Size = (uint)sizeof(PromptInfo), Parent = owner, Message = message, Caption = caption };
                // Windows shows the signed-in user and asks only for the password. The user can still pick another account there:
                // Check compares the account that signed in with ours.
                if (CredUIPromptForWindowsCredentials(&info, error, &package, null, 0, &packed, &size, null, EnumerateCurrentUser) != 0)
                    return Answer.No;
            }
            try
            {
                var answer = Check(packed, size, out error);
                if (answer != Answer.No)
                    return answer;
            }
            finally
            {
                CryptographicOperations.ZeroMemory(new Span<byte>(packed, (int)size));
                Marshal.FreeCoTaskMem((nint)packed);
            }
        }
        return Answer.No;
    }

    private static unsafe Answer Check(byte* packed, uint size, out uint error)
    {
        const int max = 1024;
        char* user = stackalloc char[max], domain = stackalloc char[max], password = stackalloc char[max];
        try
        {
            uint userSize = max, domainSize = max, passwordSize = max;
            if (!CredUnPackAuthenticationBuffer(UnpackProtected, packed, size, user, &userSize, domain, &domainSize, password, &passwordSize))
            {
                error = LastError();
                return Answer.No;
            }

            string own;
            using (var me = WindowsIdentity.GetCurrent())
                own = me.Name;
            error = LogonFailure;
            foreach (var name in LogonNames(new string(user), new string(domain), own))
            {
                error = Logon(name, password);
                if (error == 0)
                    break;
            }

            // An empty password never counts, also where Windows takes it. "Wrong password" means the account has a real one.
            if (password[0] == '\0' && error != LogonFailure)
                return Answer.NoPassword;
            return error == 0 ? Answer.Yes : Answer.No;
        }
        finally
        {
            CryptographicOperations.ZeroMemory(new Span<byte>(password, max * sizeof(char)));
        }
    }

    /// <summary>
    /// The names to check the password with: first the one Windows gave us ("PC\name", "DOMAIN\name", "MicrosoftAccount\mail",
    /// "AzureAD\mail" or a plain mail name), then our own local name, which a Microsoft account has too.
    /// </summary>
    internal static List<(string User, string? Domain)> LogonNames(string user, string domain, string own)
    {
        var names = new List<(string User, string? Domain)> { Split(domain.Length == 0 ? user : $@"{domain}\{user}") };
        var ours = Split(own);
        if (!string.Equals($@"{names[0].Domain}\{names[0].User}", $@"{ours.Domain}\{ours.User}", StringComparison.OrdinalIgnoreCase))
            names.Add(ours);
        return names;

        // Without a domain: a mail name goes alone, any other name is an account of this PC (".").
        static (string User, string? Domain) Split(string name) => name.IndexOf('\\') is var i and >= 0
            ? (name[(i + 1)..], name[..i])
            : (name, name.Contains('@') ? null : ".");
    }

    /// <summary>0 only when Windows accepts the password and the account is the one this program runs as.</summary>
    internal static unsafe uint Logon((string User, string? Domain) name, char* password)
    {
        SafeAccessTokenHandle token;
        // Interactive: works for a domain or Microsoft account without a network too, from what Windows remembers.
        if (!LogonUser(name.User, name.Domain, password, LogonInteractive, 0, out token))
        {
            var error = LastError();
            token.Dispose();
            return error;
        }
        using (token)
        using (var signedIn = new WindowsIdentity(token.DangerousGetHandle()))
        using (var me = WindowsIdentity.GetCurrent())
            return me.User is { } own && signedIn.User is { } other && own.Equals(other) ? 0 : LogonFailure;
    }

    // A failed call must never read as "no error".
    private static uint LastError() => Marshal.GetLastPInvokeError() is var e and not 0 ? (uint)e : LogonFailure;

    private const uint EnumerateCurrentUser = 0x200;  // CREDUIWIN_ENUMERATE_CURRENT_USER
    private const uint UnpackProtected = 1;           // CRED_PACK_PROTECTED_CREDENTIALS
    private const uint LogonInteractive = 2;          // LOGON32_LOGON_INTERACTIVE
    internal const uint LogonFailure = 1326;          // ERROR_LOGON_FAILURE

    [StructLayout(LayoutKind.Sequential)]
    private unsafe struct PromptInfo  // CREDUI_INFOW
    {
        internal uint Size;
        internal nint Parent;
        internal char* Message;
        internal char* Caption;
        internal nint Banner;
    }

    [LibraryImport("credui.dll", EntryPoint = "CredUIPromptForWindowsCredentialsW")]
    private static unsafe partial uint CredUIPromptForWindowsCredentials(PromptInfo* info, uint authError, uint* package,
        void* input, uint inputSize, byte** output, uint* outputSize, int* save, uint flags);

    [LibraryImport("credui.dll", EntryPoint = "CredUnPackAuthenticationBufferW", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static unsafe partial bool CredUnPackAuthenticationBuffer(uint flags, byte* packed, uint size, char* user, uint* userSize,
        char* domain, uint* domainSize, char* password, uint* passwordSize);

    [LibraryImport("advapi32.dll", EntryPoint = "LogonUserW", SetLastError = true, StringMarshalling = StringMarshalling.Utf16)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static unsafe partial bool LogonUser(string user, string? domain, char* password, uint type, uint provider,
        out SafeAccessTokenHandle token);
}
