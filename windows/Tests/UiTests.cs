using Avalonia;
using Avalonia.Controls;
using Avalonia.Headless;
using Avalonia.Input;
using Avalonia.Threading;
using CZCommander.App;
using CZCommander.Core;

namespace CZCommander.Tests;

/// <summary>The real window without a screen: keys go in, pictures come out (uploaded by CI).</summary>
public sealed class UiTests
{
    public static AppBuilder BuildAvaloniaApp() => AppBuilder.Configure<CommanderApp>().UseSkia().WithInterFont()
        .UseHeadless(new AvaloniaHeadlessPlatformOptions { UseHeadlessDrawing = false });

    static readonly string Pictures = Environment.GetEnvironmentVariable("CZ_PICTURES") ?? Path.Combine(Path.GetTempPath(), "cz-pictures");

    static async Task Settle(int milliseconds = 300)
    {
        for (int i = 0; i < milliseconds / 25; i++) { await Task.Delay(25); Dispatcher.UIThread.RunJobs(); }
    }

    static void Shoot(TopLevel window, string name)
    {
        AvaloniaHeadlessPlatform.ForceRenderTimerTick();
        Directory.CreateDirectory(Pictures);
        window.CaptureRenderedFrame()?.Save(Path.Combine(Pictures, name + ".png"));
    }

    [Fact]
    public async Task Copies_and_undoes_with_the_keyboard()
    {
        string root = Path.Combine(Path.GetTempPath(), "czc-ui-" + Guid.NewGuid().ToString("N"));
        string a = Directory.CreateDirectory(Path.Combine(root, "a")).FullName, b = Directory.CreateDirectory(Path.Combine(root, "b")).FullName;
        foreach (var folder in new[] { "Footage", "Projects", "Sound" }) Directory.CreateDirectory(Path.Combine(a, folder));
        for (int i = 1; i <= 40; i++) File.WriteAllBytes(Path.Combine(a, $"clip {i}.mov"), new byte[i * 3000]);
        File.WriteAllText(Path.Combine(a, "notes.txt"), "hello");

        using var session = HeadlessUnitTestSession.StartNew(typeof(UiTests));
        await session.Dispatch(async () =>
        {
            var window = new MainWindow(new Settings { Left = [new() { Path = a }], Right = [new() { Path = b }] });
            window.Show();
            await Settle(800);
            Assert.Equal(45, window.Active.Panel.Items.Count);
            Shoot(window, "1-panels");

            void Press(Window w, Key key, PhysicalKey physical, RawInputModifiers modifiers = RawInputModifiers.None)
            {
                w.KeyPress(key, modifiers, physical, null);
                if (w.IsVisible) w.KeyRelease(key, modifiers, physical, null);  // Enter may have closed it
            }

            window.KeyTextInput("notes");
            await Settle();
            Assert.Equal("notes.txt", window.Active.Panel.Focused?.Name);

            Press(window, Key.F5, PhysicalKey.F5);
            await Settle();
            var dialog = window.OwnedWindows.OfType<Dialog>().Single();
            Shoot(dialog, "2-copy");
            Press(dialog, Key.Enter, PhysicalKey.Enter);
            await Settle(1500);
            Assert.True(File.Exists(Path.Combine(b, "notes.txt")), "F5 copied the file");
            Assert.Contains(window.Other.Panel.Items, i => i.Name == "notes.txt");
            Shoot(window, "3-copied");

            Press(window, Key.Z, PhysicalKey.Z, RawInputModifiers.Control);
            await Settle(2500);
            Assert.False(File.Exists(Path.Combine(b, "notes.txt")), "Ctrl+Z took it back");
            Assert.True(File.Exists(Path.Combine(a, "notes.txt")));

            window.RequestedThemeVariant = Avalonia.Styling.ThemeVariant.Dark;
            Press(window, Key.Escape, PhysicalKey.Escape);
            await Settle();
            Shoot(window, "4-dark");
            window.Close();
            return true;
        }, CancellationToken.None);
        Directory.Delete(root, true);
    }
}
