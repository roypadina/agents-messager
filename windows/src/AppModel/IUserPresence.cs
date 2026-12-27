namespace AgentsMessager.App;

/// <summary>The pairing confirm gate: proof that the person at the PC, not a script, pressed the button.</summary>
public interface IUserPresence
{
    /// <summary>True only when the user passed Windows Hello or gave the Windows password. Every other outcome is false.</summary>
    Task<bool> Verify(string reason);
}
