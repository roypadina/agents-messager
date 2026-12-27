using System.Windows;
using PadinaDesign;
using static PadinaDesign.PD;

namespace AgentsMessager.App;

internal static class NamePrompt
{
    internal static FrameworkElement Build(SettingsModel model, Action done, bool showRunning = false, string? setupSummary = null, bool scrolls = false)
    {
        var saving = false;
        var name = PanelParts.Entry("Your name", model.Name, value => model.Name = value, "Your name");
        PDButton? go = null;
        async void Save()
        {
            if (saving || string.IsNullOrWhiteSpace(model.Name)) return;
            saving = true;
            go!.IsEnabled = false;
            try { if (await model.SaveName()) done(); }
            finally { saving = false; go.IsEnabled = !string.IsNullOrWhiteSpace(model.Name); }
        }
        go = new PDButton("Continue", Save, "Save the name (Enter)", PDButtonKind.Filled).Default();
        PairingSheet.Observe(name, model, () =>
        {
            go.IsEnabled = !saving && !string.IsNullOrWhiteSpace(model.Name);
            if (!name.IsKeyboardFocusWithin && name.Text != model.Name) name.Text = model.Name;
        });
        var feedback = new Live<(string? Message, bool Running, string? Setup)>(model,
            () => (model.Message, showRunning || model.SettingUp, setupSummary ?? model.FirstRunSetup),
            state => V(6, state.Message is { } error ? PanelParts.Hint(error, problem: true) : null,
                state.Running ? H(7, PairingSheet.Busy("Setting up your agents"), PanelParts.Hint("Setting up your agents…")) : null,
                state.Setup is { } summary ? Box(PanelParts.Selectable("Agent setup summary", summary, PDFont.Meta),
                    PDColor.Soft, PDRadius.Quote, 10, 10) : null));
        return PanelParts.ReadingOrder(new PDSetupSheet("What should other people call you?", "",
            V(8, Text("This is the name your connections see for you, on your invitations and in their list. You can change it later in Settings, and they get the new name.",
                PDFont.Body, PDColor.SecondaryInk, wrap: true), name, feedback), [go], scrolls: scrolls) { VerticalAlignment = VerticalAlignment.Top });
    }
}
