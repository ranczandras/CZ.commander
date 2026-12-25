using System.Diagnostics;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Controls.Primitives;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Styling;
using Avalonia.Threading;
using CZCommander.Core;

namespace CZCommander.App;

/// <summary>Drives, tabs, path, list and status of one side.</summary>
public sealed class PanelView : DockPanel
{
    public FilePanel Panel { get; }
    public FileList List { get; }
    readonly StackPanel drives = new() { Orientation = Orientation.Horizontal, Spacing = 3 }, tabs = new() { Orientation = Orientation.Horizontal, Spacing = 3 };
    readonly TextBlock space = new() { FontSize = 12, Opacity = 0.75 }, status = new() { FontSize = 12 }, search = new() { FontWeight = FontWeight.SemiBold };
    readonly ScrollBar scroll = new() { Orientation = Orientation.Vertical, AllowAutoHide = false };
    readonly FolderWatcher watcher;
    public readonly TextBox PathBox = new() { FontWeight = FontWeight.SemiBold };
    List<Drive> known = [];
    bool syncing;

    public event Action? Activated;
    public event Action<string>? Message;

    public PanelView(FilePanel panel)
    {
        Panel = panel;
        List = new(panel);
        watcher = new(() => Dispatcher.UIThread.Post(() => Panel.Reload()));
        Margin = new Thickness(4);

        void Top(Control control) { SetDock(control, Dock.Top); control.Margin = new Thickness(0, 0, 0, 4); Children.Add(control); }
        Top(new ScrollViewer { Content = drives, HorizontalScrollBarVisibility = ScrollBarVisibility.Hidden, VerticalScrollBarVisibility = ScrollBarVisibility.Disabled });
        Top(space);
        Top(new ScrollViewer { Content = tabs, HorizontalScrollBarVisibility = ScrollBarVisibility.Hidden, VerticalScrollBarVisibility = ScrollBarVisibility.Disabled });
        Top(PathBox);
        var bottom = new DockPanel { Margin = new Thickness(2, 4, 2, 0) };
        SetDock(search, Dock.Right);
        bottom.Children.Add(search);
        bottom.Children.Add(status);
        SetDock(bottom, Dock.Bottom);
        Children.Add(bottom);
        SetDock(scroll, Dock.Right);
        Children.Add(scroll);
        Children.Add(List);

        PathBox.KeyDown += (_, e) =>
        {
            if (e.Key == Key.Enter)
            {
                string path = Environment.ExpandEnvironmentVariables(PathBox.Text?.Trim() ?? "");
                if (path.Length == 0 || !Panel.GoTo(path)) Message?.Invoke($"\"{path}\" was not found");
            }
            else if (e.Key != Key.Escape) return;
            PathBox.Text = Panel.Path;
            List.Focus();
            e.Handled = true;
        };
        PathBox.GotFocus += (_, _) => Activated?.Invoke();
        List.Activated += () => { Activated?.Invoke(); List.Focus(); };
        List.Scrolled += () =>
        {
            syncing = true;
            scroll.Maximum = Math.Max(0, Panel.Items.Count - List.VisibleRows);
            scroll.ViewportSize = List.VisibleRows;
            scroll.Value = List.Top;
            syncing = false;
        };
        scroll.ValueChanged += (_, e) => { if (!syncing) List.Top = (int)Math.Round(e.NewValue); };
        panel.Changed += Refresh;
        panel.Went += path => { watcher.Watch(path); ShowTabs(); ShowDrives(); };
    }

    void Refresh()
    {
        if (!PathBox.IsFocused) PathBox.Text = Panel.Path;
        status.Text = Panel.Status;
        search.Text = Panel.Filter.Length > 0 ? "Search: " + Panel.Filter : "";
    }

    public void SetDrives(List<Drive> all) { known = all; ShowDrives(); }

    void ShowDrives()
    {
        string root = System.IO.Path.GetPathRoot(Panel.Path) ?? "";
        drives.Children.Clear();
        foreach (var drive in known)
        {
            var button = new ToggleButton { Content = drive.Title, IsChecked = string.Equals(drive.Root, root, StringComparison.OrdinalIgnoreCase), Focusable = false };
            button.Click += (_, _) => { Activated?.Invoke(); if (!Panel.GoTo(drive.Root)) Message?.Invoke($"{drive.Title} is not ready"); ShowDrives(); List.Focus(); };
            drives.Children.Add(button);
        }
        space.Text = known.FirstOrDefault(d => string.Equals(d.Root, root, StringComparison.OrdinalIgnoreCase)) is { } here
            ? $"[{(here.Label.Length > 0 ? here.Label : here.Root.TrimEnd('\\'))}] {FileItem.FormatSize(here.Free)} free of {FileItem.FormatSize(here.Total)}" : " ";
    }

    public void ShowTabs()
    {
        tabs.Children.Clear();
        for (int i = 0; i < Panel.Tabs.Count; i++)
        {
            int index = i;
            string path = Panel.Tabs[i].Path, name = System.IO.Path.GetFileName(System.IO.Path.TrimEndingDirectorySeparator(path));
            var button = new ToggleButton { Content = name.Length > 0 ? name : path, IsChecked = i == Panel.TabIndex, Focusable = false };
            ToolTip.SetTip(button, path);
            button.Click += (_, _) => { Activated?.Invoke(); Panel.SelectTab(index); ShowTabs(); List.Focus(); };
            button.PointerReleased += (_, e) => { if (e.InitialPressMouseButton == MouseButton.Middle) { Panel.CloseTab(index); ShowTabs(); } };
            tabs.Children.Add(button);
        }
        var add = new Button { Content = "+", Focusable = false };
        add.Click += (_, _) => { Activated?.Invoke(); Panel.AddTab(); ShowTabs(); List.Focus(); };
        tabs.Children.Add(add);
    }
}

public sealed class MainWindow : Window
{
    readonly PanelView left, right;
    readonly TextBlock banner = new() { TextWrapping = TextWrapping.Wrap, VerticalAlignment = VerticalAlignment.Center };
    readonly Border bannerBox;
    readonly List<UndoRecord> undo = [];
    readonly DispatcherTimer freeSpace = new() { Interval = TimeSpan.FromSeconds(2) };
    PanelView active;
    bool busy;

    public PanelView Active => active;
    public PanelView Other => active == left ? right : left;

    public MainWindow(Settings settings)
    {
        Title = "CZ.commander";
        Width = 1280;
        Height = 780;
        MinWidth = 760;
        MinHeight = 420;
        SetDark(settings.Dark);

        left = Make(settings.Left, settings.LeftTab, settings.ShowHidden, Environment.GetFolderPath(Environment.SpecialFolder.UserProfile));
        right = Make(settings.Right, settings.RightTab, settings.ShowHidden, System.IO.Path.GetPathRoot(Environment.SystemDirectory) is { Length: > 0 } r ? r : "/");
        active = left;

        var panels = new Grid { ColumnDefinitions = new ColumnDefinitions("*,5,*") };
        var splitter = new GridSplitter { ResizeDirection = GridResizeDirection.Columns };
        Grid.SetColumn(splitter, 1);
        Grid.SetColumn(right, 2);
        panels.Children.AddRange([left, splitter, right]);

        var close = new Button { Content = "✕", Focusable = false };
        close.Click += (_, _) => Say(null);
        DockPanel.SetDock(close, Dock.Right);
        bannerBox = new Border { Background = new SolidColorBrush(Color.Parse("#2F6FDE")), Padding = new Thickness(10, 4), IsVisible = false, Child = new DockPanel { Children = { close, banner } } };
        banner.Foreground = Brushes.White;

        var keys = new UniformGrid { Rows = 1, Margin = new Thickness(4) };
        void KeyButton(string title, Action run)
        {
            var button = new Button { Content = title, HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Center, Margin = new Thickness(2, 0), Focusable = false };
            button.Click += (_, _) => run();
            keys.Children.Add(button);
        }
        KeyButton("F2 Reread", Reread);
        KeyButton("F4 Edit", Edit);
        KeyButton("F5 Copy", () => _ = CopyOrMove(false));
        KeyButton("F6 Move", () => _ = CopyOrMove(true));
        KeyButton("F7 New Folder", () => _ = NewFolder());
        KeyButton("F8 Delete", () => _ = Delete(false));
        KeyButton("Undo", () => _ = UndoLast());
        KeyButton("Light / Dark", () => SetDark(ActualThemeVariant != ThemeVariant.Dark));

        DockPanel.SetDock(bannerBox, Dock.Top);
        DockPanel.SetDock(keys, Dock.Bottom);
        Content = new DockPanel { Children = { bannerBox, keys, panels } };

        AddHandler(KeyDownEvent, OnKey, RoutingStrategies.Tunnel);
        AddHandler(TextInputEvent, OnText, RoutingStrategies.Tunnel);
        Opened += (_, _) => { Activate(left); active.List.Focus(); };
        freeSpace.Tick += (_, _) => RefreshDrives();
        freeSpace.Start();
        RefreshDrives();
    }

    PanelView Make(List<Settings.SavedTab> saved, int index, bool hidden, string home)
    {
        var there = saved.Where(t => Directory.Exists(t.Path)).ToList();
        var panel = new FilePanel(there.Count > 0 ? there[0].Path : home) { ShowHidden = hidden };
        if (there.Count > 0)
        {
            panel.Tabs.Clear();
            panel.Tabs.AddRange(there.Select(t => new FilePanel.Tab(t.Path) { Sort = t.Sort, Ascending = t.Ascending }));
        }
        var view = new PanelView(panel);
        view.Activated += () => Activate(view);
        view.Message += Say;
        view.List.Opened += () => Enter(view);
        panel.SelectTab(index);
        view.ShowTabs();
        return view;
    }

    public Settings Remember()
    {
        static List<Settings.SavedTab> Tabs(FilePanel p) => p.Tabs.Select(t => new Settings.SavedTab { Path = t.Path, Sort = t.Sort, Ascending = t.Ascending }).ToList();
        return new()
        {
            Left = Tabs(left.Panel), Right = Tabs(right.Panel), LeftTab = left.Panel.TabIndex, RightTab = right.Panel.TabIndex,
            ShowHidden = left.Panel.ShowHidden, Dark = ActualThemeVariant == ThemeVariant.Dark,
        };
    }

    void SetDark(bool dark) => RequestedThemeVariant = dark ? ThemeVariant.Dark : ThemeVariant.Light;

    bool readingDrives;
    /// <summary>Off the window's thread: a sleeping disk or a lost server answers late.</summary>
    async void RefreshDrives()
    {
        if (readingDrives) return;
        readingDrives = true;
        var drives = await Task.Run(Drive.All);
        left.SetDrives(drives);
        right.SetDrives(drives);
        readingDrives = false;
    }

    void Activate(PanelView view)
    {
        active = view;
        left.List.IsActive = view == left;
        right.List.IsActive = view == right;
    }

    public void Say(string? text) { banner.Text = text; bannerBox.IsVisible = text != null; }

    void Reread() { left.Panel.Reload(); right.Panel.Reload(); RefreshDrives(); }

    // ---- keyboard

    void OnText(object? sender, TextInputEventArgs e)
    {
        if (FocusManager?.GetFocusedElement() is TextBox || string.IsNullOrEmpty(e.Text) || char.IsControl(e.Text[0]) || e.Text == " ") return;
        var panel = active.Panel;
        switch (e.Text)
        {
            case "+" when panel.Filter.Length == 0: panel.SelectAll(true); break;
            case "-" when panel.Filter.Length == 0: panel.SelectAll(false); break;
            case "*" when panel.Filter.Length == 0: panel.InvertSelection(); break;
            default: panel.SetFilter(panel.Filter + e.Text); break;
        }
        e.Handled = true;
    }

    void OnKey(object? sender, KeyEventArgs e)
    {
        if (FocusManager?.GetFocusedElement() is TextBox) return;
        var panel = active.Panel;
        bool ctrl = e.KeyModifiers.HasFlag(KeyModifiers.Control), shift = e.KeyModifiers.HasFlag(KeyModifiers.Shift), alt = e.KeyModifiers.HasFlag(KeyModifiers.Alt);
        Action? run = e.Key switch
        {
            Key.Tab => () => { Activate(Other); active.List.Focus(); },
            Key.Up => () => Step(-1, shift),
            Key.Down => () => Step(1, shift),
            Key.PageUp => () => panel.MoveTo(panel.Cursor - active.List.VisibleRows),
            Key.PageDown => () => panel.MoveTo(panel.Cursor + active.List.VisibleRows),
            Key.Home => () => panel.MoveTo(0),
            Key.End => () => panel.MoveTo(panel.Items.Count - 1),
            Key.Left when alt => panel.Back,
            Key.Right when alt => panel.Forward,
            Key.Enter => () => Enter(active),
            Key.Back when panel.Filter.Length > 0 => () => panel.SetFilter(panel.Filter[..^1]),
            Key.Back => panel.Up,
            Key.Escape => () => { if (panel.Filter.Length > 0) panel.SetFilter(""); else Say(null); },
            Key.Insert => () => panel.Toggle(true),
            Key.Space => SelectAndMeasure,
            Key.F2 => Reread,
            Key.F4 => Edit,
            Key.F5 => () => _ = CopyOrMove(false),
            Key.F6 when shift => () => _ = Rename(),
            Key.F6 => () => _ = CopyOrMove(true),
            Key.F7 => () => _ = NewFolder(),
            Key.F8 or Key.Delete => () => _ = Delete(shift),
            Key.A when ctrl => () => panel.SelectAll(true),
            Key.D when ctrl => () => panel.SelectAll(false),
            Key.H when ctrl => ToggleHidden,
            Key.L when ctrl => () => { active.PathBox.Focus(); active.PathBox.SelectAll(); },
            Key.R when ctrl => Reread,
            Key.T when ctrl => () => { panel.AddTab(); active.ShowTabs(); },
            Key.W when ctrl => () => { panel.CloseTab(panel.TabIndex); active.ShowTabs(); },
            Key.U when ctrl => () => { string here = panel.Path; panel.GoTo(Other.Panel.Path); Other.Panel.GoTo(here); },
            Key.Z when ctrl => () => _ = UndoLast(),
            _ => null,
        };
        if (run == null) return;
        e.Handled = true;
        run();
    }

    void Step(int by, bool select)
    {
        var panel = active.Panel;
        if (select) panel.Toggle(false);
        panel.MoveTo(panel.Cursor + by);
    }

    void ToggleHidden()
    {
        left.Panel.ShowHidden = right.Panel.ShowHidden = !active.Panel.ShowHidden;
        Reread();
    }

    async void SelectAndMeasure()
    {
        var panel = active.Panel;
        var item = panel.Focused;
        panel.Toggle(false);
        if (item is not { IsDirectory: true, IsParent: false }) return;
        try { panel.SetFolderSize(item.FullPath, await Task.Run(() => Folder.Measure(item.FullPath))); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Say(e.Message); }
    }

    void Enter(PanelView view)
    {
        if (view.Panel.Focused is not { } item) return;
        if (item.IsParent) view.Panel.Up();
        else if (item.IsDirectory) view.Panel.GoTo(item.FullPath);
        else Start(item.FullPath, null);
    }

    void Edit()
    {
        if (active.Panel.Focused is { IsDirectory: false } item) Start("notepad.exe", item.FullPath);
    }

    void Start(string file, string? argument)
    {
        try
        {
            var info = new ProcessStartInfo(file) { UseShellExecute = true, WorkingDirectory = active.Panel.Path };
            if (argument != null) info.ArgumentList.Add(argument);
            Process.Start(info)?.Dispose();
        }
        catch (Exception e) when (e is System.ComponentModel.Win32Exception or IOException) { Say(e.Message); }
    }

    // ---- file operations

    static string Names(IReadOnlyList<FileItem> items) => items.Count == 1 ? $"\"{items[0].Name}\"" : $"{items.Count} items";

    void Remember(UndoRecord? record)
    {
        if (record == null) return;
        undo.Add(record);
        if (undo.Count > 50) undo.RemoveAt(0);
    }

    /// <summary>One operation at a time.</summary>
    bool Begin()
    {
        if (busy) { Say("Another operation is still running"); return false; }
        busy = true;
        return true;
    }

    void End() { busy = false; Reread(); active.List.Focus(); }

    async Task CopyOrMove(bool move)
    {
        var items = active.Panel.Targets;
        if (items.Count == 0) { Say("Nothing is selected"); return; }
        if (!Begin()) return;
        try
        {
            string verb = move ? "Move" : "Copy";
            string? target = await Dialog.Input(this, verb, $"{verb} {Names(items)} to:", Other.Panel.Path, verb,
                text => System.IO.Path.IsPathFullyQualified(text.Trim()) ? null : "Enter a full path, for example D:\\Videos");
            if (target == null) return;
            string title = $"{verb} {Names(items)} to {target}";
            var journal = new Journal();
            var control = new TransferControl();
            await Watched(title, control, report =>
                Transfer.Run(items.Select(i => i.FullPath).ToList(), target, move, ConflictPolicy.Ask, control, journal, report));
            Remember(UndoRecord.From(title, journal, move));
            active.Panel.SelectAll(false);
        }
        finally { End(); }
    }

    /// <summary>Runs a job in the background with the progress window. True when it finished.</summary>
    async Task<bool> Watched(string title, TransferControl control, Action<Action<TransferProgress>> job)
    {
        var window = new ProgressWindow(title, control);
        control.Ask = conflict => Dispatcher.UIThread.InvokeAsync(() => AskConflict(window, conflict)).GetAwaiter().GetResult();
        window.Show(this);
        string? problem = null;
        bool ok = false;
        try
        {
            await Task.Run(() => job(p => Dispatcher.UIThread.Post(() => window.Show(p))));
            Say(title + ": done");
            ok = true;
        }
        catch (OperationCanceledException) { Say(title + ": cancelled"); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException) { problem = e.Message; }
        window.Finish();
        if (problem != null) await Dialog.Ask(this, "Stopped", problem, "OK");
        return ok;
    }

    static async Task<ConflictAnswer> AskConflict(Window owner, Conflict c)
    {
        string Line(string name, long size, DateTime date) => $"{name}\n{FileItem.FormatSize(size)}   {date:yyyy-MM-dd HH:mm:ss}";
        return await Dialog.Ask(owner, "File exists", $"Existing file:\n{Line(c.Target, c.TargetSize, c.TargetDate)}\n\nNew file:\n{Line(c.Source, c.SourceSize, c.SourceDate)}",
            "Overwrite", "Overwrite All", "Overwrite Older", "Skip", "Skip All", "Keep Both", "Keep Both for All", "Cancel") switch
        {
            "Overwrite" => ConflictAnswer.Overwrite,
            "Overwrite All" => ConflictAnswer.OverwriteAll,
            "Overwrite Older" => ConflictAnswer.OverwriteOlderAll,
            "Skip" => ConflictAnswer.Skip,
            "Skip All" => ConflictAnswer.SkipAll,
            "Keep Both" => ConflictAnswer.Rename,
            "Keep Both for All" => ConflictAnswer.RenameAll,
            _ => ConflictAnswer.Cancel,
        };
    }

    async Task Rename()
    {
        if (active.Panel.Focused is not { IsParent: false } item || !Begin()) return;
        try
        {
            string folder = System.IO.Path.GetDirectoryName(item.FullPath)!;
            string? name = await Dialog.Input(this, "Rename", $"New name for \"{item.Name}\":", item.Name, "Rename", text =>
                Folder.NameProblem(text.Trim()) ?? (Folder.Exists(System.IO.Path.Combine(folder, text.Trim())) && !string.Equals(text.Trim(), item.Name, StringComparison.OrdinalIgnoreCase)
                    ? "There is already an item with this name." : null));
            if (name == null || name == item.Name) return;
            string target = System.IO.Path.Combine(folder, name);
            if (item.IsDirectory) Directory.Move(item.FullPath, target); else File.Move(item.FullPath, target);
            Remember(new UndoRecord($"Rename \"{item.Name}\" to \"{name}\"", [new UndoStep.MoveBack(target, item.FullPath)]));
            active.Panel.Reload(name);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Say(e.Message); }
        finally { End(); }
    }

    async Task NewFolder()
    {
        if (!Begin()) return;
        try
        {
            string folder = active.Panel.Path;
            string? name = await Dialog.Input(this, "New folder", $"New folder in {folder}:", "", "Create", text =>
                Folder.NameProblem(text.Trim()) ?? (Folder.Exists(System.IO.Path.Combine(folder, text.Trim())) ? "There is already an item with this name." : null));
            if (name == null) return;
            string path = System.IO.Path.Combine(folder, name);
            Directory.CreateDirectory(path);
            Remember(new UndoRecord($"New folder \"{name}\"", [new UndoStep.RemoveEmptyFolder(path)]));
            active.Panel.Reload(name);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Say(e.Message); }
        finally { End(); }
    }

    async Task Delete(bool permanent)
    {
        var items = active.Panel.Targets;
        if (items.Count == 0) { Say("Nothing is selected"); return; }
        if (!Begin()) return;
        try
        {
            string question = permanent ? $"Delete {Names(items)} permanently? This cannot be undone." : $"Move {Names(items)} to the Recycle Bin?";
            if (await Dialog.Ask(this, "Delete", question, "Delete", "Cancel") == null) return;
            var paths = items.Select(i => i.FullPath).ToList();
            if (permanent)
            {
                await Task.Run(() => { foreach (var item in items) DeleteForGood(item); });
                // Otherwise Ctrl+Z would silently take back something older instead.
                Remember(new UndoRecord($"Permanent delete of {Names(items)}", []));
            }
            else
            {
                List<RecycleBin.Entry> done;
                string? problem = null;
                try { done = await Task.Run(() => RecycleBin.Delete(paths)); }
                catch (RecycleException e) { done = e.Deleted; problem = e.Message; }
                if (done.Count > 0) Remember(new UndoRecord($"Delete {Names(items)}", done.Select(d => (UndoStep)new UndoStep.Restore(d)).ToList()));
                if (problem != null) { Say(problem); return; }
            }
            Say($"Deleted {Names(items)}");
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Say(e.Message); }
        finally { End(); }
    }

    static void DeleteForGood(FileItem item)
    {
        if (item.IsLink) { if (item.IsDirectory) Directory.Delete(item.FullPath); else File.Delete(item.FullPath); return; }
        if (item.IsDirectory)
        {
            var options = new EnumerationOptions { AttributesToSkip = FileAttributes.ReparsePoint, RecurseSubdirectories = true };
            foreach (var file in Directory.EnumerateFiles(item.FullPath, "*", options)) Unlock(file);
            Directory.Delete(item.FullPath, true);
        }
        else { Unlock(item.FullPath); File.Delete(item.FullPath); }

        static void Unlock(string file)
        {
            var attributes = File.GetAttributes(file);
            if (attributes.HasFlag(FileAttributes.ReadOnly)) File.SetAttributes(file, attributes & ~FileAttributes.ReadOnly);
        }
    }

    async Task UndoLast()
    {
        if (undo.Count == 0) { Say("Nothing to undo"); return; }
        if (!Begin()) return;
        try
        {
            var record = undo[^1];
            undo.RemoveAt(undo.Count - 1);
            if (record.Steps.Count == 0) { Say($"{record.Title}: {record.Note ?? "cannot be undone"}"); return; }
            var control = new TransferControl();
            UndoResult? result = null;
            if (!await Watched("Undo " + record.Title, control, report => result = Undo.Run(record, control, report))) { undo.Add(record); return; }
            var lines = result!.Problems.ToList();
            if (record.Note != null) lines.Add(record.Note);
            if (lines.Count > 0) await Dialog.Ask(this, "Undo", $"{result.Undone} item(s) undone. Left as they are:\n" + string.Join("\n", lines.Take(8)), "OK");
        }
        finally { End(); }
    }
}
