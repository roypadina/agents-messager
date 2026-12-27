using System.Runtime.CompilerServices;

namespace AgentsMessager.Tests;

/// <summary>On Windows the engine makes no key without a protector, and the real one belongs to the programs. The engine tests need any.</summary>
public sealed class TestSecrets : ISecretProtector
{
    /// <summary>What a program has that sets no protector.</summary>
    public static ISecretProtector None { get; private set; } = null!;

#pragma warning disable CA2255 // it must be there before the first test of whichever class runs first
    [ModuleInitializer]
    internal static void Use()
#pragma warning restore CA2255
    {
        None = Identity.Protector;
        if (OperatingSystem.IsWindows()) Identity.Protector = new TestSecrets();
    }

    public string Protect(string plain) => Convert.ToBase64String(System.Text.Encoding.UTF8.GetBytes(plain));
    public string Unprotect(string stored) => System.Text.Encoding.UTF8.GetString(Convert.FromBase64String(stored));
}
