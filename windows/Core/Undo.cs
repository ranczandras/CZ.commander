namespace CZCommander.Core;

public abstract record UndoStep
{
    public sealed record MoveBack(string Current, string Original) : UndoStep;
    public sealed record RecycleCopy(string Path, bool IsDirectory, long Size, DateTime Modified) : UndoStep;
    public sealed record Restore(RecycleBin.Entry Entry) : UndoStep;
    public sealed record RemoveEmptyFolder(string Path) : UndoStep;
    public sealed record RecreateFolder(string Path) : UndoStep;
}

public sealed record UndoRecord(string Title, IReadOnlyList<UndoStep> Steps, string? Note = null)
{
    /// <summary>For a finished, cancelled or failed copy / move; null when it changed nothing.</summary>
    public static UndoRecord? From(string title, Journal journal, bool isMove)
    {
        var steps = new List<UndoStep>();
        int stuck = 0;
        if (isMove && journal.RemovalFinished) steps.AddRange(journal.MergedSources.Select(p => new UndoStep.RecreateFolder(p)));
        foreach (var item in journal.Created)
        {
            if (item.Renamed || (isMove && journal.RemovalFinished)) steps.Add(new UndoStep.MoveBack(item.Target, item.Source));
            else if (isMove && journal.RemovalStarted) stuck++;
            else steps.Add(new UndoStep.RecycleCopy(item.Target, item.IsDirectory, item.Size, item.Modified));
        }
        var notes = new List<string>();
        if (journal.Replaced > 0) notes.Add($"{journal.Replaced} overwritten file(s) cannot be brought back.");
        if (stuck > 0) notes.Add($"{stuck} item(s) were moved only partly and stay where they are.");
        return steps.Count + notes.Count == 0 ? null : new(title, steps, notes.Count == 0 ? null : string.Join(" ", notes));
    }
}

public sealed record UndoResult(int Undone, List<string> Problems);

/// <summary>Undo never overwrites and never deletes for good: the rules of the macOS version.</summary>
public static class Undo
{
    public static UndoResult Run(UndoRecord record, TransferControl? control = null, Action<TransferProgress>? report = null)
    {
        var problems = new List<string>();
        int undone = 0;
        foreach (var path in record.Steps.OfType<UndoStep.RecreateFolder>().Select(s => s.Path).OrderBy(p => p.Length))
            if (!Folder.Exists(path)) Directory.CreateDirectory(path);

        // Between drives: one job, first, so a cancel leaves everything as it was.
        var betweenDrives = record.Steps.OfType<UndoStep.MoveBack>()
            .Where(s => !Transfer.SameDrive(s.Current, s.Original) && Folder.Exists(s.Current)).ToList();
        var free = betweenDrives.Where(s => { var p = Blocked(s.Original); if (p != null) problems.Add(p); return p == null; }).ToList();
        if (free.Count > 0)
        {
            var journal = new Journal();
            try
            {
                Transfer.RunPairs(free.Select(s => (s.Current, s.Original)).ToList(), true, ConflictPolicy.Rename, control, journal, report);
                undone += free.Count;
            }
            catch when (!journal.RemovalStarted)
            {
                var arrived = journal.Created.Select(c => c.Target).Where(Folder.Exists).ToList();
                try { if (arrived.Count > 0) RecycleBin.Delete(arrived); } catch (IOException) { }
                throw;
            }
        }

        foreach (var step in record.Steps.Reverse())
        {
            try
            {
                switch (step)
                {
                    case UndoStep.MoveBack move when !betweenDrives.Contains(move):
                        if (!Folder.Exists(move.Current)) { problems.Add($"\"{Path.GetFileName(move.Current)}\" is no longer there."); break; }
                        bool sameItem = string.Equals(move.Current, move.Original, StringComparison.OrdinalIgnoreCase);
                        if (!sameItem && Blocked(move.Original) is { } reason) { problems.Add(reason); break; }
                        if (!Native.MoveFileEx(Native.Long(move.Current), Native.Long(move.Original), 0))
                            throw Native.Error($"\"{Path.GetFileName(move.Current)}\"");
                        undone++;
                        break;
                    case UndoStep.Restore restore:
                        if (!Folder.Exists(restore.Entry.Item)) problems.Add($"\"{Path.GetFileName(restore.Entry.Original)}\" is no longer in the Recycle Bin.");
                        else if (Blocked(restore.Entry.Original) is { } taken) problems.Add(taken);
                        else { RecycleBin.Restore(restore.Entry); undone++; }
                        break;
                    case UndoStep.RecycleCopy copy:
                        if (!Folder.Exists(copy.Path)) break;  // removed meanwhile
                        bool changed = copy.IsDirectory != Directory.Exists(copy.Path)
                            || (!copy.IsDirectory && (new FileInfo(copy.Path).Length != copy.Size
                                || Math.Abs((File.GetLastWriteTimeUtc(copy.Path) - copy.Modified).TotalSeconds) > 2));
                        if (changed) problems.Add($"\"{Path.GetFileName(copy.Path)}\" was changed since, so it stays.");
                        else { RecycleBin.Delete([copy.Path]); undone++; }
                        break;
                    case UndoStep.RemoveEmptyFolder folder when Folder.Exists(folder.Path):
                        if (Directory.EnumerateFileSystemEntries(folder.Path).Any()) problems.Add($"\"{Path.GetFileName(folder.Path)}\" is not empty, so it stays.");
                        else { Directory.Delete(folder.Path); undone++; }
                        break;
                }
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { problems.Add(e.Message); }
        }
        return new(undone, problems);
    }

    static string? Blocked(string path)
    {
        if (Folder.Exists(path)) return $"\"{Path.GetFileName(path)}\": there is another item with this name in the old place.";
        string folder = Path.GetDirectoryName(path)!;
        return Directory.Exists(folder) ? null : $"\"{Path.GetFileName(path)}\": the folder \"{folder}\" no longer exists.";
    }
}
