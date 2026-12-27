using System.IO;
using System.Windows;
using System.Windows.Threading;
using AgentsMessager.App;
using PadinaDesign;

namespace AgentsMessager.Tests;

/// <summary>All picture fixtures, WPF controls, and renders share one application and one STA dispatcher.</summary>
internal static class WpfHost
{
    private static readonly Lazy<Task<Dispatcher>> Host = new(Start);
    private static readonly SemaphoreSlim Turn = new(1, 1);

    public static Task Run(Action action) => Run(() =>
    {
        action();
        return Task.CompletedTask;
    });

    public static async Task Run(Func<Task> action)
    {
        var dispatcher = await Host.Value;
        await Turn.WaitAsync();
        try { await dispatcher.InvokeAsync(action).Task.Unwrap(); }
        finally { Turn.Release(); }
    }

    public static void Save(string name, Func<FrameworkElement> page, double width, double height, bool explicitLightSuffix = false)
    {
        var output = Environment.GetEnvironmentVariable("SCREENS_DIR") ?? Path.Combine(Path.GetTempPath(), "agents-messager-screens");
        Directory.CreateDirectory(output);
        foreach (var dark in new[] { false, true })
        {
            PDLook.Use(dark);
            var suffix = dark ? "-dark" : explicitLightSuffix ? "-light" : "";
            PDPicture.Save(page(), Path.Combine(output, name + suffix + ".png"), width, height);
        }
    }

    private static Task<Dispatcher> Start()
    {
        var ready = new TaskCompletionSource<Dispatcher>(TaskCreationOptions.RunContinuationsAsynchronously);
        var thread = new Thread(() =>
        {
            try
            {
                var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
                PDLook.Start(app, "Agents Messager", icon: AppIcon.Picture(), dark: false);
                ready.SetResult(app.Dispatcher);
                Dispatcher.Run();
            }
            catch (Exception error) { ready.TrySetException(error); }
        }) { IsBackground = true, Name = "WPF pictures" };
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        return ready.Task;
    }
}
