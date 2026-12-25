using System.Collections.Concurrent;

namespace CZCommander.Core;

public enum ConflictPolicy { Ask, Overwrite, Skip, OverwriteOlder, Rename }
public enum ConflictAnswer { Overwrite, OverwriteAll, Skip, SkipAll, OverwriteOlderAll, Rename, RenameAll, Cancel }
public sealed record Conflict(string Source, string Target, long SourceSize, long TargetSize, DateTime SourceDate, DateTime TargetDate);

/// <summary>A snapshot for the progress window.</summary>
public sealed record TransferProgress(string File, int Files, int TotalFiles, long Bytes, long TotalBytes, long FileBytes, long FileTotal,
                                      double BytesPerSecond, bool Counting);

/// <summary>Pause, cancel and the question about existing files, shared by the window and the copy.</summary>
public sealed class TransferControl
{
    readonly ManualResetEventSlim running = new(true);
    readonly CancellationTokenSource source = new();

    /// <summary>Called on the copy thread; blocks until the user answers.</summary>
    public Func<Conflict, ConflictAnswer>? Ask;
    public CancellationToken Token => source.Token;
    public bool IsPaused => !running.IsSet;
    public void Pause() => running.Reset();
    public void Resume() => running.Set();
    public void Cancel() { source.Cancel(); running.Set(); }

    /// <summary>Waits while paused, throws when cancelled.</summary>
    public void Checkpoint() { running.Wait(source.Token); source.Token.ThrowIfCancellationRequested(); }
}

/// <summary>What a copy or move did, for undo.</summary>
public sealed class Journal
{
    public sealed record Entry(string Source, string Target, bool IsDirectory, long Size, DateTime Modified, bool Renamed);
    /// <summary>Only the topmost new items: what lies in a new folder goes with it.</summary>
    public readonly List<Entry> Created = [];
    public readonly List<string> MergedSources = [];
    public int Replaced;
    public bool RemovalStarted, RemovalFinished;
}

/// <summary>
/// Copy and move with the rules of the macOS version: folders merge, an overwritten file stays until its
/// replacement is complete, a move removes the originals only after everything was copied, small files go
/// several at a time and big ones one by one.
/// </summary>
public sealed class Transfer
{
    const long SmallFile = 1 << 20;
    const int Workers = 4;

    readonly bool isMove;
    readonly TransferControl control;
    readonly Journal journal;
    readonly Action<TransferProgress>? report;
    ConflictPolicy policy;

    readonly object gate = new();
    int files, totalFiles;
    long bytes, totalBytes, fileBytes, fileTotal;
    string current = "";
    bool counting = true;
    readonly System.Diagnostics.Stopwatch clock = System.Diagnostics.Stopwatch.StartNew();
    TimeSpan lastReport;
    readonly Queue<(double Time, long Bytes)> samples = new();

    readonly List<string> copiedFiles = [], copiedFolders = [];
    /// <summary>Folders whose date is set after everything in them is done.</summary>
    readonly List<(string Source, string Target)> datedFolders = [];
    readonly BlockingCollection<(string Source, string Target, string? Backup, long Size)> queue = new(Workers * 4);
    readonly List<Thread> threads = [];
    readonly HashSet<string> pending = new(StringComparer.OrdinalIgnoreCase);
    Exception? failure;

    Transfer(bool isMove, ConflictPolicy policy, TransferControl control, Journal journal, Action<TransferProgress>? report)
    {
        this.isMove = isMove; this.policy = policy; this.control = control; this.journal = journal; this.report = report;
    }

    public static void Run(IReadOnlyList<string> sources, string targetFolder, bool isMove, ConflictPolicy policy = ConflictPolicy.Ask,
                           TransferControl? control = null, Journal? journal = null, Action<TransferProgress>? report = null)
    {
        string target = Path.GetFullPath(targetFolder);
        foreach (var source in sources)
            if (Directory.Exists(source) && IsInside(target, source))
                throw new IOException($"\"{Path.GetFileName(source)}\" cannot be copied or moved into itself.");
        Directory.CreateDirectory(target);
        RunPairs(sources.Select(s => (s, Path.Combine(target, Path.GetFileName(Path.TrimEndingDirectorySeparator(s))))).ToList(),
                 isMove, policy, control, journal, report);
    }

    /// <summary>Every source to exactly its target path.</summary>
    internal static void RunPairs(List<(string Source, string Target)> pairs, bool isMove, ConflictPolicy policy, TransferControl? control,
                                  Journal? journal, Action<TransferProgress>? report)
    {
        var job = new Transfer(isMove, policy, control ?? new(), journal ?? new(), report);
        try { job.Execute(pairs); }
        finally { job.Close(); }
        job.control.Token.ThrowIfCancellationRequested();
    }

    static bool IsInside(string path, string folder)
    {
        string f = Path.TrimEndingDirectorySeparator(Path.GetFullPath(folder)) + Path.DirectorySeparatorChar;
        return (Path.TrimEndingDirectorySeparator(path) + Path.DirectorySeparatorChar).StartsWith(f, StringComparison.OrdinalIgnoreCase);
    }

    void Execute(List<(string Source, string Target)> pairs)
    {
        var jobs = new List<(string Source, string Target, bool Rename)>();
        foreach (var (source, given) in pairs)
        {
            string target = given;
            if (string.Equals(Path.GetFullPath(source), Path.GetFullPath(target), StringComparison.OrdinalIgnoreCase))
            {
                if (isMove) continue;
                target = Folder.FreeName(target);  // a copy next to the original
            }
            // A folder onto an existing folder is merged, never replaced.
            bool rename = isMove && SameDrive(source, target) && !(Directory.Exists(source) && Directory.Exists(target));
            jobs.Add((source, target, rename));
        }
        foreach (var job in jobs) { if (job.Rename) totalFiles++; else Count(job.Source); }
        counting = false;
        Report(true);

        foreach (var (source, target, rename) in jobs)
        {
            control.Checkpoint();
            if (rename) { Drain(); Rename(source, target); } else Copy(source, target, true);
        }
        Drain();
        // Deepest first: a child's date must not touch its parent again.
        for (int i = datedFolders.Count - 1; i >= 0; i--) CopyFolderDetails(datedFolders[i].Source, datedFolders[i].Target);

        if (isMove && copiedFiles.Count + copiedFolders.Count > 0)
        {
            journal.RemovalStarted = true;
            foreach (var file in copiedFiles) DeleteFile(file);
            for (int i = copiedFolders.Count - 1; i >= 0; i--)
                try { Directory.Delete(copiedFolders[i]); } catch (IOException) { /* still holds skipped files */ }
            journal.RemovalFinished = true;
        }
        Report(true);
    }

    internal static bool SameDrive(string a, string b) =>
        string.Equals(Path.GetPathRoot(Path.GetFullPath(a)), Path.GetPathRoot(Path.GetFullPath(b)), StringComparison.OrdinalIgnoreCase);

    void Count(string path)
    {
        control.Checkpoint();
        var info = Info(path);
        if (info is FileInfo file) { totalFiles++; totalBytes += file.Length; return; }
        if (IsLink(info)) { totalFiles++; return; }
        foreach (var child in ((DirectoryInfo)info).EnumerateFileSystemInfos())
        {
            if (child is FileInfo f) { totalFiles++; totalBytes += f.Length; } else Count(child.FullName);
        }
        Report(false);
    }

    static FileSystemInfo Info(string path)
    {
        var attributes = File.GetAttributes(path);  // throws when it is gone
        return (attributes & FileAttributes.Directory) != 0 ? new DirectoryInfo(path) : new FileInfo(path);
    }

    static bool IsLink(FileSystemInfo info) => (info.Attributes & FileAttributes.ReparsePoint) != 0 && info.LinkTarget != null;

    void Rename(string source, string target)
    {
        Show(source, 0);
        var info = Info(source);
        // Only the spelling changes: the "existing target" is the item itself.
        bool same = string.Equals(source, target, StringComparison.OrdinalIgnoreCase);
        string? backup = null;
        if (!same)
        {
            if (Decide(info, target) is not { } decided) { Finished(0); return; }
            (target, backup) = decided;
        }
        if (!Native.MoveFileEx(Native.Long(source), Native.Long(target), 0))
        {
            var error = Native.Error($"Moving \"{info.Name}\" failed");
            Restore(backup, target);
            throw error;
        }
        Commit(backup);
        journal.Created.Add(new(source, target, info is DirectoryInfo, 0, default, true));
        Finished(0);
    }

    void Copy(string source, string target, bool listed)
    {
        control.Checkpoint();
        var info = Info(source);
        if (pending.Contains(target)) Drain();
        bool isLink = IsLink(info);
        if (info is DirectoryInfo folder && !isLink)
        {
            if (File.Exists(target)) { Drain(); target = Folder.FreeName(target); }
            bool isNew = !Directory.Exists(target);
            if (isNew) { Directory.CreateDirectory(target); if (listed) journal.Created.Add(new(source, target, true, 0, default, false)); }
            else if (listed) journal.MergedSources.Add(source);
            datedFolders.Add((source, target));
            copiedFolders.Add(source);
            foreach (var child in folder.EnumerateFileSystemInfos().OrderBy(c => c.Name, StringComparer.OrdinalIgnoreCase))
                Copy(child.FullName, Path.Combine(target, child.Name), listed && !isNew);
            return;
        }
        if (Decide(info, target) is not { } decided)
        {
            lock (gate) bytes += (info as FileInfo)?.Length ?? 0;
            Finished(0);
            return;
        }
        long size = (info as FileInfo)?.Length ?? 0;
        if (listed && decided.Backup == null) journal.Created.Add(new(source, decided.Target, false, size, info.LastWriteTimeUtc, false));
        if (isLink) { CopyLink(info, decided.Target, decided.Backup); return; }
        if (size <= SmallFile) { Submit(source, decided.Target, decided.Backup, size); return; }
        CopyBig(source, decided.Target, decided.Backup, size);
    }

    void CopyLink(FileSystemInfo link, string target, string? backup)
    {
        try
        {
            if (link is DirectoryInfo) Directory.CreateSymbolicLink(target, link.LinkTarget!); else File.CreateSymbolicLink(target, link.LinkTarget!);
        }
        catch { Restore(backup, target); throw; }
        Commit(backup);
        lock (gate) { if (link is DirectoryInfo) copiedFolders.Add(link.FullName); else copiedFiles.Add(link.FullName); }
        Finished(0);
    }

    // ---- existing targets

    /// <summary>Where the item goes and the old file set aside; null to skip.</summary>
    (string Target, string? Backup)? Decide(FileSystemInfo source, string target)
    {
        if (!Folder.Exists(target)) return (target, null);
        var there = Info(target);
        // A file and a folder never replace each other.
        if (there is DirectoryInfo || source is DirectoryInfo) { Drain(); return (Folder.FreeName(target), null); }
        var conflict = new Conflict(source.FullName, target, ((FileInfo)source).Length, ((FileInfo)there).Length, source.LastWriteTime, there.LastWriteTime);
        var action = policy;
        if (action == ConflictPolicy.Ask)
        {
            Drain();
            switch (control.Ask?.Invoke(conflict) ?? ConflictAnswer.Skip)
            {
                case ConflictAnswer.Cancel: control.Cancel(); throw new OperationCanceledException();
                case ConflictAnswer.Overwrite: action = ConflictPolicy.Overwrite; break;
                case ConflictAnswer.OverwriteAll: action = policy = ConflictPolicy.Overwrite; break;
                case ConflictAnswer.OverwriteOlderAll: action = policy = ConflictPolicy.OverwriteOlder; break;
                case ConflictAnswer.Rename: action = ConflictPolicy.Rename; break;
                case ConflictAnswer.RenameAll: action = policy = ConflictPolicy.Rename; break;
                // "Skip all" keeps complete copies; a different size means a broken or changed one.
                case ConflictAnswer.SkipAll: action = policy = ConflictPolicy.Skip; break;
                default: return null;
            }
        }
        switch (action)
        {
            case ConflictPolicy.Skip when conflict.SourceSize == conflict.TargetSize: return null;
            case ConflictPolicy.OverwriteOlder when conflict.SourceDate <= conflict.TargetDate.AddSeconds(2): return null;
            case ConflictPolicy.Rename: Drain(); return (Folder.FreeName(target), null);
        }
        string backup = Path.Combine(Path.GetDirectoryName(target)!, $".czbackup-{Guid.NewGuid():N}");
        if (!Native.MoveFileEx(Native.Long(target), Native.Long(backup), 0)) throw Native.Error($"\"{there.Name}\" cannot be replaced");
        journal.Replaced++;
        return (target, backup);
    }

    static void Commit(string? backup) { if (backup != null) DeleteFile(backup); }

    static void Restore(string? backup, string target)
    {
        if (backup != null && !Folder.Exists(target)) Native.MoveFileEx(Native.Long(backup), Native.Long(target), 0);
    }

    static void DeleteFile(string path)
    {
        var attributes = File.GetAttributes(path);
        if ((attributes & FileAttributes.ReadOnly) != 0) File.SetAttributes(path, attributes & ~FileAttributes.ReadOnly);
        File.Delete(path);
    }

    static void CopyFolderDetails(string source, string target)
    {
        try
        {
            var from = new DirectoryInfo(source);
            Directory.SetLastWriteTimeUtc(target, from.LastWriteTimeUtc);
            var kept = from.Attributes & (FileAttributes.Hidden | FileAttributes.System | FileAttributes.ReadOnly);
            if (kept != 0) File.SetAttributes(target, File.GetAttributes(target) | kept);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { /* the files are there; only a date is missing */ }
    }

    // ---- copying

    void CopyBig(string source, string target, string? backup, long size)
    {
        Show(source, size);
        long before = 0;
        try
        {
            CopyData(source, target, copied =>
            {
                lock (gate) { bytes += copied - before; before = copied; fileBytes = copied; }
                Report(false);
            });
        }
        catch { Restore(backup, target); throw; }
        Commit(backup);
        lock (gate) { bytes += size - before; copiedFiles.Add(source); }
        Finished(0);
    }

    /// <summary>Copies one file and never leaves a part of it behind.</summary>
    void CopyData(string source, string target, Action<long>? progress)
    {
        Native.CopyProgress callback = (_, copied, _, _, _, _, _, _, _) =>
        {
            progress?.Invoke(copied);
            try { control.Checkpoint(); } catch (OperationCanceledException) { return Native.ProgressCancel; }
            return Native.ProgressContinue;
        };
        bool ok = Native.CopyFileEx(Native.Long(source), Native.Long(target), callback, IntPtr.Zero, IntPtr.Zero, Native.CopyFailIfExists);
        if (ok) return;
        var error = Native.Error($"Copying \"{Path.GetFileName(source)}\" failed");
        GC.KeepAlive(callback);
        // 80: the target exists and is not ours.
        if ((error.HResult & 0xFFFF) != 80 && File.Exists(target)) try { DeleteFile(target); } catch (IOException) { } catch (UnauthorizedAccessException) { }
        control.Token.ThrowIfCancellationRequested();
        throw error;
    }

    void Submit(string source, string target, string? backup, long size)
    {
        pending.Add(target);
        if (threads.Count < Workers)
        {
            var thread = new Thread(Work) { IsBackground = true, Name = "small file copy" };
            threads.Add(thread);
            thread.Start();
        }
        lock (gate) inFlight++;
        while (!queue.TryAdd((source, target, backup, size), 100))
        {
            Exception? error;
            lock (gate) error = failure;
            if (error == null && !control.Token.IsCancellationRequested) { Report(false); continue; }
            lock (gate) inFlight--;
            Restore(backup, target);
            ThrowFailure();
            throw new OperationCanceledException();
        }
        Report(false);
    }

    int inFlight;

    void Work()
    {
        foreach (var (source, target, backup, size) in queue.GetConsumingEnumerable())
        {
            try
            {
                bool stop;
                lock (gate) stop = failure != null;
                if (stop) { Restore(backup, target); continue; }
                control.Checkpoint();
                CopyData(source, target, null);
                Commit(backup);
                lock (gate) { bytes += size; files++; current = source; fileBytes = fileTotal = size; copiedFiles.Add(source); }
            }
            catch (Exception e)
            {
                Restore(backup, target);
                lock (gate) failure ??= e;
            }
            finally { lock (gate) { inFlight--; Monitor.PulseAll(gate); } }
        }
    }

    void ThrowFailure()
    {
        Exception? error;
        lock (gate) error = failure;
        if (error is OperationCanceledException) throw new OperationCanceledException();
        if (error != null) throw new IOException(error.Message, error);
    }

    /// <summary>Waits for the small files on their way.</summary>
    void Drain()
    {
        while (true)
        {
            lock (gate)
            {
                if (inFlight <= 0) break;
                Monitor.Wait(gate, 100);
            }
            Report(false);
        }
        pending.Clear();
        ThrowFailure();
    }

    void Close()
    {
        queue.CompleteAdding();
        // After an error the files still waiting are given up; their old targets come back.
        if (inFlight > 0) lock (gate) failure ??= new OperationCanceledException();
        foreach (var thread in threads) thread.Join();
    }

    // ---- progress

    void Show(string path, long size) { lock (gate) { current = path; fileBytes = 0; fileTotal = size; } Report(false); }

    void Finished(long size) { lock (gate) { files++; bytes += size; } Report(false); }

    void Report(bool force)
    {
        if (report == null) return;
        TransferProgress snapshot;
        lock (gate)
        {
            var now = clock.Elapsed;
            if (!force && now - lastReport < TimeSpan.FromMilliseconds(100)) return;
            lastReport = now;
            samples.Enqueue((now.TotalSeconds, bytes));
            while (samples.Count > 2 && now.TotalSeconds - samples.Peek().Time > 3) samples.Dequeue();
            var first = samples.Peek();
            double speed = now.TotalSeconds - first.Time > 0.05 ? (bytes - first.Bytes) / (now.TotalSeconds - first.Time) : 0;
            snapshot = new(current, files, totalFiles, bytes, totalBytes, fileBytes, fileTotal, speed, counting);
        }
        report(snapshot);
    }
}
