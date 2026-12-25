namespace CZCommander.Core;

/// <summary>One side of the window: folder, list, cursor, selection, history. No drawing here.</summary>
public sealed class FilePanel
{
    public sealed class Tab(string path)
    {
        public string Path = path;
        public SortColumn Sort = SortColumn.Name;
        public bool Ascending = true;
        public string? Cursor;
        public readonly List<string> Back = [], Forward = [];
    }

    readonly Dictionary<string, long> sizes = new(StringComparer.OrdinalIgnoreCase);
    List<FileItem> all = [];

    public List<Tab> Tabs { get; } = [];
    public int TabIndex { get; private set; }
    public Tab Current => Tabs[TabIndex];
    public string Path => Current.Path;
    public List<FileItem> Items { get; private set; } = [];
    public int Cursor { get; private set; }
    public HashSet<string> Selected { get; } = new(StringComparer.OrdinalIgnoreCase);
    public string Filter { get; private set; } = "";
    public string? Error { get; private set; }
    public bool ShowHidden { get; set; }

    /// <summary>Anything visible changed.</summary>
    public event Action? Changed;
    /// <summary>Another folder is shown.</summary>
    public event Action<string>? Went;

    public FilePanel(string path) { Tabs.Add(new(path)); }

    public FileItem? Focused => Cursor >= 0 && Cursor < Items.Count ? Items[Cursor] : null;

    /// <summary>The selected items, or the one under the cursor; nothing on "..".</summary>
    public List<FileItem> Targets
    {
        get
        {
            var chosen = Items.Where(i => !i.IsParent && Selected.Contains(i.Name)).ToList();
            return chosen.Count > 0 ? chosen : Focused is { IsParent: false } item ? [item] : [];
        }
    }

    public void MoveTo(int index)
    {
        Cursor = Math.Clamp(index, 0, Math.Max(0, Items.Count - 1));
        Current.Cursor = Focused?.Name;
        Changed?.Invoke();
    }

    /// <summary>Reads the folder again. Cursor and selection stay on their items.</summary>
    public void Reload(string? select = null)
    {
        try
        {
            all = Folder.List(Path, ShowHidden);
            Error = null;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            Error = e.Message;
            all = Folder.ParentOf(Path) is { } parent ? [FileItem.Parent(parent)] : [];
        }
        Selected.IntersectWith(all.Select(i => i.Name));
        Arrange(select);
    }

    void Arrange(string? select = null)
    {
        string? wanted = select ?? Current.Cursor;
        int old = Cursor;
        Items = Folder.Sort(all.Where(i => i.IsParent || Folder.Matches(i.Name, Filter))
            .Select(i => i.IsDirectory && sizes.TryGetValue(i.FullPath, out long size) ? i with { FolderSize = size } : i),
            Current.Sort, Current.Ascending);
        int found = wanted == null ? -1 : Items.FindIndex(i => string.Equals(i.Name, wanted, StringComparison.OrdinalIgnoreCase));
        // The item is gone: stay at the same place in the list.
        MoveTo(found >= 0 ? found : wanted == null ? 0 : old);
    }

    public bool GoTo(string path, string? select = null, bool remember = true)
    {
        path = System.IO.Path.GetFullPath(path);
        if (!Directory.Exists(path)) return false;
        if (remember && !string.Equals(path, Path, StringComparison.OrdinalIgnoreCase)) { Current.Back.Add(Path); Current.Forward.Clear(); }
        Current.Path = path;
        Current.Cursor = select;
        Filter = "";
        Selected.Clear();
        Cursor = 0;
        Reload(select);
        Went?.Invoke(path);
        return true;
    }

    public void Up()
    {
        if (Folder.ParentOf(Path) is { } parent) GoTo(parent, System.IO.Path.GetFileName(System.IO.Path.TrimEndingDirectorySeparator(Path)));
    }

    public void Back() => Step(Current.Back, Current.Forward);
    public void Forward() => Step(Current.Forward, Current.Back);
    void Step(List<string> from, List<string> to)
    {
        while (from.Count > 0)
        {
            string path = from[^1], here = Path;
            from.RemoveAt(from.Count - 1);
            if (!GoTo(path, remember: false)) continue;  // deleted meanwhile
            to.Add(here);
            return;
        }
    }

    public void SortBy(SortColumn column)
    {
        Current.Ascending = Current.Sort != column ? column is SortColumn.Name or SortColumn.Extension : !Current.Ascending;
        Current.Sort = column;
        Arrange();
    }

    /// <summary>A letter that leaves nothing to show is refused, as in Total Commander.</summary>
    public bool SetFilter(string text)
    {
        if (text.Length > Filter.Length && !all.Any(i => !i.IsParent && Folder.Matches(i.Name, text.Contains('*') ? text.TrimEnd('*') + "*" : text))) return false;
        Filter = text;
        var wasOn = Current.Cursor;
        Arrange(wasOn);
        if (text.Length > 0 && Focused is null or { IsParent: true } && Items.Count > 1) MoveTo(1);
        return true;
    }

    public void Toggle(bool advance)
    {
        if (Focused is { IsParent: false } item && !Selected.Remove(item.Name)) Selected.Add(item.Name);
        if (advance) MoveTo(Cursor + 1); else Changed?.Invoke();
    }

    public void SelectAll(bool on)
    {
        Selected.Clear();
        if (on) Selected.UnionWith(Items.Where(i => !i.IsParent).Select(i => i.Name));
        Changed?.Invoke();
    }

    public void InvertSelection()
    {
        foreach (var item in Items.Where(i => !i.IsParent && !i.IsDirectory)) if (!Selected.Remove(item.Name)) Selected.Add(item.Name);
        Changed?.Invoke();
    }

    public void SetFolderSize(string path, long size) { sizes[path] = size; Arrange(); }

    public void AddTab() { Tabs.Insert(TabIndex + 1, new(Path) { Sort = Current.Sort, Ascending = Current.Ascending }); SelectTab(TabIndex + 1); }

    public void CloseTab(int index)
    {
        if (Tabs.Count < 2) return;
        Tabs.RemoveAt(index);
        TabIndex = index < TabIndex ? TabIndex - 1 : Math.Min(TabIndex, Tabs.Count - 1);
        SelectTab(TabIndex);
    }

    public void SelectTab(int index)
    {
        TabIndex = Math.Clamp(index, 0, Tabs.Count - 1);
        Filter = "";
        Selected.Clear();
        Reload();
        Went?.Invoke(Path);
    }

    /// <summary>"3.4 KB / 1.25 GB in 1 / 12 file(s), 0 / 4 dir(s)"</summary>
    public string Status
    {
        get
        {
            var files = Items.Where(i => !i.IsDirectory).ToList();
            var folders = Items.Where(i => i.IsDirectory && !i.IsParent).ToList();
            var chosen = files.Where(i => Selected.Contains(i.Name)).ToList();
            var chosenFolders = folders.Where(i => Selected.Contains(i.Name)).ToList();
            long selected = chosen.Sum(i => i.Size) + chosenFolders.Sum(i => i.FolderSize ?? 0);
            return $"{FileItem.FormatSize(selected)} / {FileItem.FormatSize(files.Sum(i => i.Size))} in {chosen.Count} / {files.Count} file(s), {chosenFolders.Count} / {folders.Count} dir(s)";
        }
    }
}

/// <summary>Tells when the content of one folder changes. Changes that come together are reported once.</summary>
public sealed class FolderWatcher : IDisposable
{
    readonly Action changed;
    readonly Timer timer;
    FileSystemWatcher? watcher;

    /// <summary><paramref name="changed"/> is called on a background thread.</summary>
    public FolderWatcher(Action changed) { this.changed = changed; timer = new(_ => this.changed()); }

    public void Watch(string path)
    {
        watcher?.Dispose();
        watcher = null;
        try
        {
            watcher = new(path) { NotifyFilter = NotifyFilters.FileName | NotifyFilters.DirectoryName | NotifyFilters.Size | NotifyFilters.LastWrite | NotifyFilters.Attributes };
            FileSystemEventHandler any = (_, _) => timer.Change(300, Timeout.Infinite);
            watcher.Created += any; watcher.Deleted += any; watcher.Changed += any;
            watcher.Renamed += (_, _) => timer.Change(300, Timeout.Infinite);
            watcher.Error += (_, _) => timer.Change(300, Timeout.Infinite);
            watcher.EnableRaisingEvents = true;
        }
        catch (Exception e) when (e is IOException or ArgumentException) { watcher?.Dispose(); watcher = null; }
    }

    public void Dispose() { watcher?.Dispose(); timer.Dispose(); }
}

/// <summary>Kept between runs in %APPDATA%\CZ.commander\config.json.</summary>
public sealed class Settings
{
    public sealed class SavedTab { public string Path { get; set; } = ""; public SortColumn Sort { get; set; } public bool Ascending { get; set; } = true; }
    public List<SavedTab> Left { get; set; } = [];
    public List<SavedTab> Right { get; set; } = [];
    public int LeftTab { get; set; }
    public int RightTab { get; set; }
    public bool ShowHidden { get; set; }
    public bool Dark { get; set; }

    static string DefaultFile => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "CZ.commander", "config.json");

    public static Settings Load(string? file = null)
    {
        try { return System.Text.Json.JsonSerializer.Deserialize<Settings>(File.ReadAllText(file ?? DefaultFile)) ?? new(); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Text.Json.JsonException) { return new(); }
    }

    public void Save(string? file = null)
    {
        file ??= DefaultFile;
        Directory.CreateDirectory(Path.GetDirectoryName(file)!);
        string temporary = file + ".new";
        File.WriteAllText(temporary, System.Text.Json.JsonSerializer.Serialize(this));
        File.Move(temporary, file, true);
    }
}
