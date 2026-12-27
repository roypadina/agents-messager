using AgentsMessager.App;
using Windows.Security.Credentials.UI;

namespace AgentsMessager.Tests;

/// <summary>What can be checked without a person. The prompts themselves need one, at the screen.</summary>
public sealed class UserPresenceTests
{
    [Fact]
    public async Task WithoutAWindowItIsNo()
    {
        var told = 0;
        var presence = new SystemUserPresence(() => 0, _ => told++);
        Assert.False(await presence.Verify("test"));
        Assert.False(await presence.Verify("test"));  // and the gate is free again
        Assert.Equal(0, told);
    }

    [Fact]
    public async Task AnErrorIsNo() =>
        Assert.False(await new SystemUserPresence(() => throw new InvalidOperationException("no window"), _ => { }).Verify("test"));

    [Fact]
    public void OnlyHelloThatIsNotSetUpOpensThePasswordPrompt()
    {
        Assert.Equal(
            [UserConsentVerificationResult.DeviceNotPresent, UserConsentVerificationResult.NotConfiguredForUser, UserConsentVerificationResult.DisabledByPolicy],
            Enum.GetValues<UserConsentVerificationResult>().Where(SystemUserPresence.NotSetUp).Order());
        Assert.Equal(
            [UserConsentVerifierAvailability.DeviceNotPresent, UserConsentVerifierAvailability.NotConfiguredForUser, UserConsentVerifierAvailability.DisabledByPolicy],
            Enum.GetValues<UserConsentVerifierAvailability>().Where(SystemUserPresence.NotSetUp).Order());
    }

    [Fact]
    public void NamesToCheckThePasswordWith()
    {
        // Local account, however Windows spells it.
        Assert.Equal([("dana", "PC1")], SystemUserPresence.LogonNames(@"PC1\dana", "", @"PC1\Dana"));
        Assert.Equal([("dana", "PC1")], SystemUserPresence.LogonNames("dana", "PC1", @"PC1\dana"));
        // Domain account.
        Assert.Equal([("dana", "CORP")], SystemUserPresence.LogonNames(@"CORP\dana", "", @"CORP\dana"));
        // Microsoft account: its mail name first, then the local name it has on this PC.
        Assert.Equal([("dana@example.com", "MicrosoftAccount"), ("dana", "PC1")],
            SystemUserPresence.LogonNames(@"MicrosoftAccount\dana@example.com", "", @"PC1\dana"));
        // A mail name alone must go without a domain; a bare name is an account of this PC.
        Assert.Equal([("dana@example.com", null), ("dana", "CORP")], SystemUserPresence.LogonNames("dana@example.com", "", @"CORP\dana"));
        Assert.Equal([("dana", "."), ("dana", "PC1")], SystemUserPresence.LogonNames("dana", "", @"PC1\dana"));
    }

    [Fact]
    public unsafe void AnUnknownAccountDoesNotSignIn()
    {
        // An invented name, so no real account collects a failed sign-in.
        fixed (char* password = "wrong")
            Assert.NotEqual(0u, SystemUserPresence.Logon(($"nobody-{Guid.NewGuid():N}"[..20], "."), password));
    }
}
