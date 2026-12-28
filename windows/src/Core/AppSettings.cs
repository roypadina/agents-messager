using System.Collections.Immutable;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace AgentsMessager;

/// <summary>Missing settings or keys use app defaults.</summary>
public sealed record AppSettings : IJsonOnDeserialized
{
    public ImmutableList<string>? ExcludedFolders { get; init; }
    public long? PopupSeconds { get; init; }
    // Files: true / null = ask, false = never. The standing yeses are in `file-rules.json`.
    public bool? SendFiles { get; init; }
    public bool? TakeFiles { get; init; }
    public string? FilesFolder { get; init; }  // where received files go; null = Downloads\Agents Messager

    public static AppSettings Load(Home home)
    {
        try
        {
            return Files.ReadIfExists(home.File("settings.json")) is { } data
                ? CoreJson.TryDecode(data, CoreJson.Wire.AppSettings) ?? new AppSettings()
                : new AppSettings();
        }
        catch (AMError)
        {
            return new AppSettings();
        }
    }

    public void Save(Home home) =>
        Files.WriteAtomic(CoreJson.Encode(this, CoreJson.Wire.AppSettings), home.File("settings.json"));

    [JsonIgnore] public ImmutableList<string> Folders => ExcludedFolders ?? [];
    public static (int Min, int Max) PopupRange => (3, 300);
    [JsonIgnore] public int Popup => (int)Math.Clamp(PopupSeconds ?? 15, PopupRange.Min, PopupRange.Max);

    void IJsonOnDeserialized.OnDeserialized()
    {
        if (ExcludedFolders?.Any(folder => folder is null) == true)
            throw new JsonException();
    }
}
