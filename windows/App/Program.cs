using Avalonia;
using Avalonia.Controls.ApplicationLifetimes;
using Avalonia.Styling;
using Avalonia.Themes.Fluent;
using CZCommander.Core;

namespace CZCommander.App;

public static class Program
{
    [STAThread]
    public static void Main(string[] args) => BuildAvaloniaApp().StartWithClassicDesktopLifetime(args);

    public static AppBuilder BuildAvaloniaApp() => AppBuilder.Configure<CommanderApp>().UsePlatformDetect().WithInterFont();
}

public sealed class CommanderApp : Application
{
    public override void Initialize()
    {
        Styles.Add(new FluentTheme { DensityStyle = DensityStyle.Compact });
        RequestedThemeVariant = ThemeVariant.Light;
    }

    public override void OnFrameworkInitializationCompleted()
    {
        if (ApplicationLifetime is IClassicDesktopStyleApplicationLifetime desktop)
        {
            var settings = Settings.Load();
            var window = new MainWindow(settings);
            window.Closing += (_, _) => { try { window.Remember().Save(); } catch (IOException) { } };
            desktop.MainWindow = window;
        }
        base.OnFrameworkInitializationCompleted();
    }
}
