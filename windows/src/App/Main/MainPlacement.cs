using System.IO;
using System.Text.Json;
using System.Windows;

namespace AgentsMessager.App;

internal sealed record MainPlacement(double SidebarWidth, Rect Bounds, bool Maximized)
{
    public static MainPlacement Default { get; } = new(280, Rect.Empty, false);

    // The model owns app-state.json. Use a separate file until AppState exposes window placement.
    public static MainPlacement Load(Home home)
    {
        try
        {
            if (Files.ReadIfExists(home.File("main-window.json")) is not { } bytes) return Default;
            using var json = JsonDocument.Parse(bytes);
            var o = json.RootElement;
            var width = Read(o, "width", 860);
            var height = Read(o, "height", 560);
            var bounds = width >= 760 && height >= 480
                ? new Rect(Read(o, "left", 0), Read(o, "top", 0), width, height) : Rect.Empty;
            return new(Read(o, "sidebarWidth", 280), bounds, o.TryGetProperty("maximized", out var state) && state.ValueKind == JsonValueKind.True);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException or InvalidOperationException or AMError)
        {
            return Default;
        }
    }

    private static double Read(JsonElement json, string key, double fallback) =>
        json.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.Number && value.TryGetDouble(out var number) &&
        double.IsFinite(number) ? number : fallback;

    public void Restore(Window window)
    {
        if (Bounds.IsEmpty) return;
        window.WindowStartupLocation = WindowStartupLocation.Manual;
        (window.Left, window.Top, window.Width, window.Height) = (Bounds.Left, Bounds.Top, Bounds.Width, Bounds.Height);
        window.SourceInitialized += (_, _) =>
        {
            // The saved display may have been disconnected.
            var desk = new Rect(SystemParameters.VirtualScreenLeft, SystemParameters.VirtualScreenTop,
                SystemParameters.VirtualScreenWidth, SystemParameters.VirtualScreenHeight);
            var caption = new Rect(window.Left, window.Top, Math.Min(200, window.Width), 36);
            if (!desk.IntersectsWith(caption))
            {
                var primary = SystemParameters.WorkArea;
                window.Left = primary.Left + Math.Max(0, (primary.Width - window.Width) / 2);
                window.Top = primary.Top + Math.Max(0, (primary.Height - window.Height) / 2);
            }
            if (Maximized) window.WindowState = WindowState.Maximized;
        };
    }

    public static void Save(Home home, Window window, double sidebarWidth)
    {
        var bounds = window.RestoreBounds;
        if (bounds.IsEmpty || window.WindowState == WindowState.Minimized) return;
        try
        {
            using var buffer = new MemoryStream();
            using (var writer = new Utf8JsonWriter(buffer))
            {
                writer.WriteStartObject();
                writer.WriteNumber("sidebarWidth", sidebarWidth);
                writer.WriteNumber("left", bounds.Left);
                writer.WriteNumber("top", bounds.Top);
                writer.WriteNumber("width", bounds.Width);
                writer.WriteNumber("height", bounds.Height);
                writer.WriteBoolean("maximized", window.WindowState == WindowState.Maximized);
                writer.WriteEndObject();
            }
            Files.WriteAtomic(buffer.ToArray(), home.File("main-window.json"));
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or AMError) { }
    }
}
