using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using PadinaDesign;
using RenameTopicRules = AgentsMessager.App.RenameTopic;
using static PadinaDesign.PD;
using static AgentsMessager.App.MainParts;

namespace AgentsMessager.App;

internal static class MainSheets
{
    public static void Show(Window owner, Func<Action, FrameworkElement> make, double width, double height = 0)
    {
        PDWindow window = null!;
        window = new PDWindow(MainWindow.AppTitle, make(() => window.Close()), width, height, resizes: false)
        {
            Owner = owner, ShowInTaskbar = false, WindowStartupLocation = WindowStartupLocation.CenterOwner
        };
        if (height > 0) window.ResizeMode = ResizeMode.NoResize;
        window.Loaded += (_, _) => LiveFocus.Descendants(window).OfType<TextBox>().FirstOrDefault(b => !b.IsReadOnly)?.Focus();
        window.PreviewKeyDown += (_, e) =>
        {
            if (e.Key != Key.W || Keyboard.Modifiers != ModifierKeys.Control) return;
            e.Handled = true;
            window.Close();
        };
        window.ShowDialog();
    }

    public static void ShowError(AppModel model, Window fallback)
    {
        if (model.Error is not { } error) return;
        model.Error = null;
        var owner = Application.Current.Windows.OfType<Window>().FirstOrDefault(w => w.IsActive) ?? fallback;
        PDWindow.Tell(owner, "Something went wrong", error);
    }

    public static FrameworkElement SessionSettings(AppModel model, Chat chat, Action close, Action? error = null)
    {
        const string name = "Your private name for this topic";
        const string instructions = "Instructions for your agents";
        var topic = Field(name, chat.TopicName ?? "", "Optional, shown to you instead of the shared topic");
        var editor = Field(instructions, chat.Instructions ?? "", multiline: true);
        var count = Hint("");
        PDButton save = null!;
        save = Submit("Save", "Save and tell your agents (Enter)", async () =>
        {
            if (await model.SetSettings(chat.Info.Id, topic.Text, editor.Text.Replace("\r\n", "\n", StringComparison.Ordinal))) return true;
            error?.Invoke();
            return false;
        }, close, Update);
        void Update()
        {
            var n = AgentsMessager.Text.Count(editor.Text.Replace("\r\n", "\n", StringComparison.Ordinal));
            count.Text = $"{n} of {Engine.MaxInstructions}";
            count.SetResourceReference(TextBlock.ForegroundProperty, n > Engine.MaxInstructions
                ? PDColor.RoleInk(PDRole.Fix) : PDColor.SecondaryInk);
            save.IsEnabled = n <= Engine.MaxInstructions && AgentsMessager.Text.Count(topic.Text) <= Engine.MaxTopicName;
        }

        topic.TextChanged += (_, _) => Update();
        editor.TextChanged += (_, _) => Update();
        Update();
        return PanelParts.ReadingOrder(new PDSetupSheet("Session settings", "", V(12,
            Selectable("Shared topic: " + Shown.Plain(chat.Title), PDFont.Meta, "Shared topic", PDColor.SecondaryInk),
            new PDGroup(name, new PDBlock(V(5, topic,
                Hint("Private to you: the other person never sees it. To change the topic for both sides, use Rename Topic.")))),
            new PDGroup(instructions, new PDBlock(V(5, editor,
                Hint("For example: only handle pull request review requests for us, decline everything else. Every agent of yours in this session gets the text at once, and every agent that joins later.\nPrivate to you: the other person never sees the name or the instructions."),
                count)))),
            [Cancel(close, "Change nothing (Esc)"), save]));
    }

    public static FrameworkElement RenameTopic(AppModel model, Chat chat, Action close, Action? error = null)
    {
        var field = Field("Shared topic", Shown.Plain(chat.Title));
        var hint = Hint("");
        PDButton save = null!;
        save = Submit("Rename", "Rename it for both sides (Enter)", async () =>
        {
            if (await model.RenameShared(chat.Info.Id, RenameTopicRules.Cleaned(field.Text))) return true;
            error?.Invoke();
            return false;
        }, close, Update);
        void Update()
        {
            var n = RenameTopicRules.Count(field.Text);
            hint.Text = $"{n} of {Engine.MaxSharedTitle}. If the other person's app is older, it keeps showing the old topic.";
            hint.SetResourceReference(TextBlock.ForegroundProperty, n > Engine.MaxSharedTitle
                ? PDColor.RoleInk(PDRole.Fix) : PDColor.SecondaryInk);
            save.IsEnabled = RenameTopicRules.Valid(chat, field.Text);
        }

        field.TextChanged += (_, _) => Update();
        Update();
        return QuestionSheet("Rename topic",
            "The shared topic is shown on both sides of the session, and every agent in it is told. If you gave the topic a private name (Edit…), renaming removes that name, so you see the new one.",
            PDGlyph.Edit, V(6, field, hint), Cancel(close, "Keep the topic (Esc)"), save);
    }

    /// <summary>One sentence that says what it means, and for how long. Nothing is saved before "Allow every agent".</summary>
    public static FrameworkElement EveryAgent(AppModel model, ApprovalScope scope, Action close, Action? error = null)
    {
        var chat = scope.Chat is { } id ? model.Chat(id) : null;
        var with = model.Connections.FirstOrDefault(c => c.Key == (chat?.With ?? scope.Person)) is { } person ? Engine.Who(person) : "";
        double seconds = ApprovalText.Durations[0].Seconds;  // the shortest; 0 = always
        var time = new PDPicker<double>("How long", ApprovalText.Durations.Select(d => (d.Seconds, d.Label)).Append((0, "Always")), seconds, s => seconds = s);
        var allow = Submit("Allow every agent", "You can turn it off again at any time", async () =>
        {
            if (await model.AllowEveryAgent(scope, seconds == 0 ? null : seconds)) return true;
            error?.Invoke();
            return false;
        }, close, kind: PDButtonKind.Tinted);
        return QuestionSheet("Allow every agent on this PC?", ApprovalText.EveryAgent(scope, chat?.TopicName ?? chat?.Title ?? "", with),
            PDGlyph.Shield, time, Cancel(close, "Change nothing (Esc)"), allow);
    }

    /// <summary>
    /// The sheet with every file of a question, and the answer. It closes by itself when the question is gone or changes under it (another file, a key
    /// found meanwhile): a changed one comes back as a new sheet, so nobody says yes to what was not shown.
    /// </summary>
    public static async Task Files(AppModel model, FileQuestion q, Window owner)
    {
        bool? answer = null;
        var changed = false;
        Action close = () => { };
        void Changed(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
        {
            if (changed || model.FileQuestions.Find(x => x.Id == q.Id) is { } now && FileCard.Signature(now) == FileCard.Signature(q)) return;
            changed = true;
            close();
        }
        model.PropertyChanged += Changed;
        try
        {
            Show(owner, shut =>
            {
                close = shut;
                return FileViews.Sheet(q, yes => { answer = yes; shut(); }, shut);
            }, 460);
        }
        finally { model.PropertyChanged -= Changed; }
        if (answer is { } said) await model.Answer(q, said);
        else if (changed) return;
        else if (q.Name is null && q.Use == FileUse.Send) await model.Answer(q, false);  // the user's own: there is nothing to come back to
        else
        {
            model.HideFiles(q.Id);
            model.ReviewingFiles = null;
        }
    }

    public static FrameworkElement RenameConnection(AppModel model, Connection person, Action close)
    {
        var field = Field("Name", person.Alias);
        var save = Submit("Rename", "Save your private name (Enter)", async () =>
        {
            await model.Rename(person.Key, field.Text);
            return true;
        }, close);
        return new PDSetupSheet("Rename connection", "Only you see this name. Their own name stays shown next to it.",
            field, [Cancel(close, "Keep the name (Esc)"), save]);
    }

    private static PDButton Cancel(Action close, string tip) => new PDButton("Cancel", close, tip).Cancel();

    private static PDButton Submit(string label, string tip, Func<Task<bool>> save, Action close, Action? update = null, PDButtonKind kind = PDButtonKind.Filled)
    {
        PDButton button = null!;
        var saving = false;
        button = new PDButton(label, async () =>
        {
            if (saving) return;
            saving = true;
            button.IsEnabled = false;
            try { if (await save() && button.IsLoaded) close(); }
            finally
            {
                saving = false;
                button.IsEnabled = true;
                update?.Invoke();
            }
        }, tip, kind);
        return kind == PDButtonKind.Filled ? button.Default() : button;  // Enter answers only a filled one
    }
}

internal static class AboutWindow
{
    public static void Show(Window owner)
    {
        void Open(string url) => System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(url) { UseShellExecute = true });
        var w = new PDWindow("About Agents Messager", V(12,
            PDLook.AppIcon is null ? null : new Image { Source = PDLook.AppIcon, Width = 96, Height = 96 },
            Text(MainWindow.AppTitle, PDFont.Sentence).Heading(1),
            Hint("Version " + AppInfo.Version),
            new PDButton("GitHub", () => Open("https://github.com/roypadina/agents-messager"), "The source, releases and issues"),
            new PDButton("Report a Bug…", () => Open(MainWindow.IssuesPage), "Tell the author what went wrong"),
            Hint("MIT")).Margin(24, 18, 24, 24), 404)
        {
            Owner = owner, WindowStartupLocation = WindowStartupLocation.CenterOwner, ShowInTaskbar = false
        };
        w.PreviewKeyDown += (_, e) =>
        {
            if (e.Key == Key.Escape) w.Close();
        };
        w.ShowDialog();
    }
}
