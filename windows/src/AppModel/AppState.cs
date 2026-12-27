using System.Collections.Immutable;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace AgentsMessager.App;

/// <summary>`app-state.json` in the data folder: what the windows remember between two starts (the Mac app keeps it in its defaults). Missing or broken = a first start.</summary>
public sealed record AppState
{
    /// <summary>Per chat: the newest message number the user has seen. Null until the first look.</summary>
    public ImmutableDictionary<string, long>? ViewedSeq { get; init; }

    private static string Path(Home home) => home.File("app-state.json");

    public static AppState Load(Home home)
    {
        try
        {
            return Files.ReadIfExists(Path(home)) is { } data
                ? CoreJson.TryDecode(data, AppStateJson.Default.AppState) ?? new AppState()
                : new AppState();
        }
        catch (Exception e) when (e is AMError or IOException or UnauthorizedAccessException)
        {
            return new AppState();
        }
    }

    /// <summary>Load, change, save: one value never wipes another.</summary>
    public static void Change(Home home, Func<AppState, AppState> change)
    {
        try
        {
            Files.WriteAtomic(CoreJson.Encode(change(Load(home)), AppStateJson.Default.AppState), Path(home));
        }
        catch (Exception e) when (e is AMError or IOException or UnauthorizedAccessException)
        {
            // Only read marks live here. Losing them shows messages as new once more, which is no reason to stop the user.
        }
    }
}

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase, DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull)]
[JsonSerializable(typeof(AppState))]
internal sealed partial class AppStateJson : JsonSerializerContext;
