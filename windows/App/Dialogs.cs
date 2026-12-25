using Avalonia;
using Avalonia.Controls;
using Avalonia.Input;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Threading;
using CZCommander.Core;

namespace CZCommander.App;

/// <summary>A small window with a message, an optional field and buttons. Esc is the last button.</summary>
public sealed class Dialog : Window
{
    readonly TextBox? field;
    readonly TextBlock problem = new() { Foreground = Brushes.IndianRed, TextWrapping = TextWrapping.Wrap, IsVisible = false };
    readonly Func<string, string?>? check;
    string? answer;

    Dialog(string title, string message, string? text, Func<string, string?>? check, string[] buttons)
    {
        Title = title;
        Width = 560;
        SizeToContent = SizeToContent.Height;
        CanResize = false;
        ShowInTaskbar = false;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;
        this.check = check;
        var content = new StackPanel { Margin = new Thickness(20), Spacing = 12 };
        content.Children.Add(new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap });
        if (text != null) content.Children.Add(field = new TextBox { Text = text });
        content.Children.Add(problem);
        var row = new WrapPanel { HorizontalAlignment = HorizontalAlignment.Right };
        for (int i = 0; i < buttons.Length; i++)
        {
            string name = buttons[i];
            var button = new Button { Content = name, Margin = new Thickness(6, 4, 0, 0), IsDefault = i == 0, IsCancel = i == buttons.Length - 1 };
            button.Click += (_, _) => Choose(name, name == buttons[^1]);
            row.Children.Add(button);
        }
        content.Children.Add(row);
        Content = content;
        Opened += (_, _) =>
        {
            if (field == null) { (row.Children[0] as Button)?.Focus(); return; }
            field.Focus();
            // The name without its extension, ready to be typed over.
            int dot = field.Text!.LastIndexOf('.');
            field.SelectionStart = 0;
            field.SelectionEnd = dot > 0 && !field.Text.Contains('\\') ? dot : field.Text.Length;
        };
    }

    void Choose(string name, bool isCancel)
    {
        if (!isCancel && field != null && check?.Invoke(field.Text ?? "") is { } reason)
        {
            problem.Text = reason;
            problem.IsVisible = true;
            return;
        }
        answer = isCancel ? null : name;
        Close();
    }

    /// <summary>The button pressed; null for the last one (Cancel) and for closing the window.</summary>
    public static async Task<string?> Ask(Window owner, string title, string message, params string[] buttons)
    {
        var dialog = new Dialog(title, message, null, null, buttons);
        await dialog.ShowDialog(owner);
        return dialog.answer;
    }

    /// <summary>The text typed, null when cancelled. <paramref name="check"/> says what is wrong with it.</summary>
    public static async Task<string?> Input(Window owner, string title, string message, string text, string ok, Func<string, string?> check)
    {
        var dialog = new Dialog(title, message, text, check, [ok, "Cancel"]);
        await dialog.ShowDialog(owner);
        return dialog.answer == null ? null : dialog.field!.Text!.Trim();
    }
}

/// <summary>File, total, speed, remaining time; Pause and Cancel.</summary>
public sealed class ProgressWindow : Window
{
    readonly TextBlock file = new() { TextTrimming = TextTrimming.CharacterEllipsis }, detail = new(), totals = new();
    readonly ProgressBar one = new() { Maximum = 1, Height = 8 }, all = new() { Maximum = 1, Height = 8 };
    bool finished;

    public ProgressWindow(string title, TransferControl control)
    {
        Title = title;
        Width = 560;
        SizeToContent = SizeToContent.Height;
        CanResize = false;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;
        var pause = new Button { Content = "Pause" };
        pause.Click += (_, _) =>
        {
            if (control.IsPaused) control.Resume(); else control.Pause();
            pause.Content = control.IsPaused ? "Resume" : "Pause";
        };
        var cancel = new Button { Content = "Cancel", IsCancel = true };
        cancel.Click += (_, _) => control.Cancel();
        // Closing the window cancels; it closes by itself when the job has stopped.
        Closing += (_, e) => { if (finished) return; e.Cancel = true; control.Cancel(); };
        Content = new StackPanel
        {
            Margin = new Thickness(20), Spacing = 9,
            Children =
            {
                file, one, detail, all, totals,
                new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, HorizontalAlignment = HorizontalAlignment.Right, Children = { pause, cancel } },
            },
        };
    }

    public void Show(TransferProgress p)
    {
        file.Text = p.Counting ? "Counting…" : p.File;
        one.Value = p.FileTotal > 0 ? (double)p.FileBytes / p.FileTotal : 0;
        detail.Text = $"{FileItem.FormatSize(p.FileBytes)} / {FileItem.FormatSize(p.FileTotal)}";
        all.Value = p.TotalBytes > 0 ? (double)p.Bytes / p.TotalBytes : p.TotalFiles > 0 ? (double)p.Files / p.TotalFiles : 0;
        string left = p.BytesPerSecond > 0 ? "   " + TimeSpan.FromSeconds((p.TotalBytes - p.Bytes) / p.BytesPerSecond).ToString(@"h\:mm\:ss") + " left" : "";
        totals.Text = $"{p.Files} / {p.TotalFiles} files   {FileItem.FormatSize(p.Bytes)} / {FileItem.FormatSize(p.TotalBytes)}   {FileItem.FormatSize((long)p.BytesPerSecond)}/s{left}";
    }

    public void Finish() { finished = true; Close(); }
}
