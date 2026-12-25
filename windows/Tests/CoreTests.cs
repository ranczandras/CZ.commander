using CZCommander.Core;

namespace CZCommander.Tests;

/// <summary>The rules of the macOS tests, on a real Windows file system.</summary>
public sealed class CoreTests : IDisposable
{
    readonly string root = Path.Combine(Path.GetTempPath(), "czc-" + Guid.NewGuid().ToString("N"));

    public CoreTests() { Directory.CreateDirectory(P("src")); Directory.CreateDirectory(P("dst")); }
    public void Dispose()
    {
        foreach (var file in Directory.EnumerateFiles(root, "*", SearchOption.AllDirectories)) File.SetAttributes(file, FileAttributes.Normal);
        Directory.Delete(root, true);
    }

    string P(string relative) => Path.Combine(root, relative.Replace('/', '\\'));
    void Write(string relative, string text) { Directory.CreateDirectory(Path.GetDirectoryName(P(relative))!); File.WriteAllText(P(relative), text); }
    string? Read(string relative) => File.Exists(P(relative)) ? File.ReadAllText(P(relative)) : null;
    string[] Backups => Directory.GetFileSystemEntries(root, ".czbackup-*", SearchOption.AllDirectories);

    // ---- list

    [Fact]
    public void Sorts_like_the_mac_version()
    {
        FileItem File(string name, long size) => new() { Name = name, FullPath = name, Size = size };
        FileItem Dir(string name, long? size) => new() { Name = name, FullPath = name, IsDirectory = true, FolderSize = size };
        var items = new[] { File("f10.txt", 5), Dir("b", 9000), FileItem.Parent("x"), File("f2.txt", 100), Dir("a", null) };
        Assert.Equal(["..", "a", "b", "f2.txt", "f10.txt"], Folder.Sort(items, SortColumn.Name, true).Select(i => i.Name));
        Assert.Equal(["..", "a", "b", "f2.txt", "f10.txt"], Folder.Sort(items, SortColumn.Size, false).Select(i => i.Name));
        Assert.Equal(["..", "a", "b", "f10.txt", "f2.txt"], Folder.Sort(items, SortColumn.Size, true).Select(i => i.Name));
    }

    [Theory]
    [InlineData("CON", false)] [InlineData("nul.txt", false)] [InlineData("a:b", false)] [InlineData("dot.", false)]
    [InlineData(" ", false)] [InlineData("Képek 2026", true)] [InlineData("console", true)] [InlineData(".gitignore", true)]
    public void Knows_names_windows_refuses(string name, bool ok) => Assert.Equal(ok, Folder.NameProblem(name) == null);

    [Fact]
    public void Panel_keeps_cursor_and_selection_when_the_folder_changes()
    {
        foreach (var n in new[] { "b", "d", "f" }) Write($"src/{n}.txt", n);
        var panel = new FilePanel(P("src"));
        panel.Reload("d.txt");
        panel.Selected.UnionWith(["b.txt", "f.txt"]);
        Write("src/a.txt", "a");
        File.Delete(P("src/b.txt"));
        panel.Reload();
        Assert.Equal("d.txt", panel.Focused?.Name);
        Assert.Equal(["f.txt"], panel.Selected);
        panel.Up();
        Assert.Equal("src", panel.Focused?.Name);
        panel.Back();
        Assert.Equal(P("src"), panel.Path);
        Assert.False(panel.SetFilter("zzz"));
        Assert.True(panel.SetFilter("f"));
        Assert.Equal("f.txt", panel.Focused?.Name);
    }

    // ---- copy and move

    [Fact]
    public void Copies_a_tree_with_dates_and_exact_progress()
    {
        for (int i = 0; i < 400; i++) Write($"src/T/d{i % 7}/f{i}.txt", $"content {i}");
        File.WriteAllBytes(P("src/T/big.bin"), new byte[5 << 20]);
        var old = new DateTime(2001, 2, 3, 4, 5, 6, DateTimeKind.Utc);
        Directory.SetLastWriteTimeUtc(P("src/T/d0"), old);
        File.SetAttributes(P("src/T/d1/f1.txt"), FileAttributes.ReadOnly);
        TransferProgress? last = null;
        Transfer.Run([P("src/T")], P("dst"), false, report: p => last = p);
        for (int i = 0; i < 400; i++) Assert.Equal($"content {i}", Read($"dst/T/d{i % 7}/f{i}.txt"));
        Assert.Equal(5 << 20, new FileInfo(P("dst/T/big.bin")).Length);
        Assert.Equal(old, Directory.GetLastWriteTimeUtc(P("dst/T/d0")));
        Assert.True(File.GetAttributes(P("dst/T/d1/f1.txt")).HasFlag(FileAttributes.ReadOnly));
        Assert.Equal((401, 401), (last!.Files, last.TotalFiles));
        Assert.Equal(last.TotalBytes, last.Bytes);
    }

    [Fact]
    public void Merges_folders_and_applies_the_policy()
    {
        Write("src/A/same.txt", "fresh"); Write("src/A/new.txt", "n");
        Write("dst/A/same.txt", "stale content"); Write("dst/A/keep.txt", "keep");
        Transfer.Run([P("src/A")], P("dst"), false, ConflictPolicy.Overwrite);
        Assert.Equal("fresh", Read("dst/A/same.txt"));
        Assert.Equal("keep", Read("dst/A/keep.txt"));
        Assert.Empty(Backups);
        Transfer.Run([P("src/A")], P("dst"), false, ConflictPolicy.Rename);
        Assert.Equal("fresh", Read("dst/A/same (2).txt"));
    }

    [Fact]
    public void Asks_once_for_an_all_answer()
    {
        foreach (var n in new[] { "a", "b", "c" }) { Write($"src/{n}.txt", "new"); Write($"dst/{n}.txt", "old"); }
        int asked = 0;
        var control = new TransferControl { Ask = _ => { asked++; return ConflictAnswer.SkipAll; } };
        Transfer.Run([P("src/a.txt"), P("src/b.txt"), P("src/c.txt")], P("dst"), false, control: control);
        Assert.Equal(1, asked);
        Assert.Equal("old", Read("dst/c.txt"));
    }

    [Fact]
    public void Failed_copy_keeps_the_old_targets()
    {
        for (int i = 0; i < 60; i++) { Write($"src/T/f{i:00}.txt", $"new{i}"); Write($"dst/T/f{i:00}.txt", "old"); }
        // Opened by another program without sharing: cannot be read.
        using (new FileStream(P("src/T/f20.txt"), FileMode.Open, FileAccess.Read, FileShare.None))
            Assert.Throws<IOException>(() => Transfer.Run([P("src/T")], P("dst"), false, ConflictPolicy.Overwrite));
        for (int i = 0; i < 60; i++) Assert.Contains(Read($"dst/T/f{i:00}.txt"), new[] { "old", $"new{i}" });
        Assert.Equal("old", Read("dst/T/f20.txt"));
        Assert.Empty(Backups);
    }

    [Fact]
    public void Cancel_leaves_whole_files_only()
    {
        for (int i = 0; i < 800; i++) Write($"src/T/f{i}.txt", $"new{i}");
        var control = new TransferControl();
        Assert.ThrowsAny<OperationCanceledException>(() => Transfer.Run([P("src/T")], P("dst"), false, control: control,
            report: p => { if (p.Files > 50) control.Cancel(); }));
        foreach (var file in Directory.GetFiles(P("dst"), "*", SearchOption.AllDirectories))
            Assert.StartsWith("new", File.ReadAllText(file));
        Assert.NotEqual(800, Directory.GetFiles(P("dst"), "*", SearchOption.AllDirectories).Length);
        Assert.Equal(800, Directory.GetFiles(P("src/T")).Length);
    }

    [Fact]
    public void Moves_on_the_same_drive_and_refuses_a_folder_into_itself()
    {
        Write("src/A/x.txt", "x");
        Assert.Throws<IOException>(() => Transfer.Run([P("src/A")], P("src/A/inner"), true));
        Transfer.Run([P("src/A")], P("dst"), true);
        Assert.Equal("x", Read("dst/A/x.txt"));
        Assert.False(Directory.Exists(P("src/A")));
    }

    [Fact]
    public void Handles_paths_over_260_characters()
    {
        string deep = string.Join('/', Enumerable.Repeat("a-rather-long-folder-name-for-testing", 8));
        Write($"src/T/{deep}/file.txt", "deep");
        Transfer.Run([P("src/T")], P("dst"), false);
        Assert.Equal("deep", Read($"dst/T/{deep}/file.txt"));
    }

    // ---- recycle bin and undo

    [Fact]
    public void Delete_can_be_undone()
    {
        Write("src/a.txt", "a"); Write("src/D/x.txt", "x");
        var entries = RecycleBin.Delete([P("src/a.txt"), P("src/D")]);
        Assert.Equal(2, entries.Count);
        Assert.False(Directory.Exists(P("src/D")));
        var result = Undo.Run(new("t", entries.Select(e => (UndoStep)new UndoStep.Restore(e)).ToList()));
        Assert.Empty(result.Problems);
        Assert.Equal("a", Read("src/a.txt"));
        Assert.Equal("x", Read("src/D/x.txt"));
    }

    [Fact]
    public void Undo_copy_removes_only_what_was_new()
    {
        Write("src/A/new.txt", "n"); Write("src/A/same.txt", "fresh"); Write("src/A/edited.txt", "e");
        Write("dst/A/same.txt", "stale"); Write("dst/A/keep.txt", "keep");
        var journal = new Journal();
        Transfer.Run([P("src/A")], P("dst"), false, ConflictPolicy.Overwrite, journal: journal);
        Write("dst/A/edited.txt", "my own edits");
        var record = UndoRecord.From("t", journal, false)!;
        Assert.NotNull(record.Note);
        var result = Undo.Run(record);
        Assert.Single(result.Problems);
        Assert.Null(Read("dst/A/new.txt"));
        Assert.Equal("my own edits", Read("dst/A/edited.txt"));
        Assert.Equal("keep", Read("dst/A/keep.txt"));
        Assert.Equal("n", Read("src/A/new.txt"));
    }

    [Fact]
    public void Undo_move_restores_a_merged_folder_and_never_overwrites()
    {
        Write("src/A/one.txt", "1"); Write("src/A/sub/two.txt", "2"); Write("src/b.txt", "moved"); Write("dst/A/keep.txt", "keep");
        var journal = new Journal();
        Transfer.Run([P("src/A"), P("src/b.txt")], P("dst"), true, journal: journal);
        Assert.False(Directory.Exists(P("src/A")));
        Write("src/b.txt", "newer file");
        var result = Undo.Run(UndoRecord.From("t", journal, true)!);
        Assert.Single(result.Problems);
        Assert.Equal("newer file", Read("src/b.txt"));
        Assert.Equal("moved", Read("dst/b.txt"));
        Assert.Equal("1", Read("src/A/one.txt"));
        Assert.Equal("2", Read("src/A/sub/two.txt"));
        Assert.Equal("keep", Read("dst/A/keep.txt"));
    }

    [Fact]
    public void Watcher_reports_a_new_file()
    {
        using var seen = new ManualResetEventSlim();
        using var watcher = new FolderWatcher(seen.Set);
        watcher.Watch(P("src"));
        Write("src/new.txt", "x");
        Assert.True(seen.Wait(5000));
    }

    [Fact]
    public void Settings_survive_a_round_trip_and_a_damaged_file()
    {
        var settings = new Settings { Dark = true, Left = [new() { Path = @"C:\", Sort = SortColumn.Size, Ascending = false }] };
        settings.Save(P("config.json"));
        var back = Settings.Load(P("config.json"));
        Assert.True(back.Dark);
        Assert.Equal(SortColumn.Size, back.Left[0].Sort);
        File.WriteAllText(P("config.json"), "{ broken");
        Assert.Empty(Settings.Load(P("config.json")).Left);
    }
}
