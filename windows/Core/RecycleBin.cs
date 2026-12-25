using System.Security.Principal;
using System.Text;

namespace CZCommander.Core;

/// <summary>
/// Deletes to the Recycle Bin and finds the item there again. Every deleted item has two entries in
/// X:\$Recycle.Bin\(user): $Rxxxxxx (the item) and $Ixxxxxx (where it came from).
/// </summary>
public static class RecycleBin
{
    public sealed record Entry(string Original, string Item, string Info);

    /// <summary>Network drives and USB sticks have no Recycle Bin: Windows would delete for good.</summary>
    public static bool IsAvailable(string path)
    {
        string? root = Path.GetPathRoot(Path.GetFullPath(path));
        if (string.IsNullOrEmpty(root) || root.StartsWith(@"\\")) return false;
        try { return new DriveInfo(root).DriveType == DriveType.Fixed; } catch (ArgumentException) { return false; }
    }

    /// <summary>Returns where the items are now. Throws when something could not be deleted.</summary>
    public static List<Entry> Delete(IReadOnlyList<string> paths)
    {
        foreach (var path in paths)
            if (!IsAvailable(path))
                throw new IOException($"There is no Recycle Bin on this drive. Use Shift+F8 to delete \"{Path.GetFileName(path)}\" permanently.");
        var full = paths.Select(p => Path.TrimEndingDirectorySeparator(Path.GetFullPath(p))).ToList();
        var before = full.Select(Path.GetPathRoot).Distinct().SelectMany(r => InfoFiles(r!)).ToHashSet(StringComparer.OrdinalIgnoreCase);

        int code = 0;
        bool aborted = false;
        // The old shell call needs a thread with its own message handling (STA).
        var thread = new Thread(() =>
        {
            var op = new Native.ShFileOp
            {
                Func = Native.FoDelete,
                From = string.Join('\0', full) + "\0\0",
                // Windows still asks when an item is too big for the bin, instead of deleting it for good.
                Flags = Native.FofAllowUndo | Native.FofNoConfirmation | Native.FofSilent | Native.FofWantNukeWarning,
            };
            code = Native.SHFileOperation(ref op);
            aborted = op.AnyAborted;
        });
        if (OperatingSystem.IsWindows()) thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();

        var wanted = full.ToHashSet(StringComparer.OrdinalIgnoreCase);
        var found = full.Select(Path.GetPathRoot).Distinct().SelectMany(r => InfoFiles(r!)).Where(f => !before.Contains(f))
            .Select(Read).Where(e => e != null && wanted.Contains(e.Original)).Select(e => e!).ToList();
        var left = full.Where(Folder.Exists).ToList();
        if (left.Count > 0) throw new RecycleException(aborted
            ? "Deleting was cancelled." : $"\"{Path.GetFileName(left[0])}\" could not be deleted (it may be in use; code {code}).", found);
        return found;
    }

    static IEnumerable<string> InfoFiles(string root)
    {
        string? user = OperatingSystem.IsWindows() ? WindowsIdentity.GetCurrent().User?.Value : null;
        if (user == null) return [];
        try { return Directory.GetFiles(Path.Combine(root, "$Recycle.Bin", user), "$I*"); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return []; }
    }

    /// <summary>$I file: version (8 bytes), size (8), time (8), then in version 2 the path's length (4) and the path.</summary>
    static Entry? Read(string info)
    {
        try
        {
            byte[] data = File.ReadAllBytes(info);
            if (Parse(data) is not { } original) return null;
            string name = Path.GetFileName(info);
            return new(original, Path.Combine(Path.GetDirectoryName(info)!, "$R" + name[2..]), info);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return null; }
    }

    internal static string? Parse(byte[] data)
    {
        if (data.Length < 28) return null;
        long version = BitConverter.ToInt64(data, 0);
        if (version == 1) return Encoding.Unicode.GetString(data, 24, Math.Min(520, data.Length - 24)).Split('\0')[0];
        if (version != 2) return null;
        int length = BitConverter.ToInt32(data, 24) * 2;
        return length < 0 || 28 + length > data.Length ? null : Encoding.Unicode.GetString(data, 28, length).TrimEnd('\0');
    }

    /// <summary>Puts an item back. The caller has checked that the old place is free.</summary>
    internal static void Restore(Entry entry)
    {
        if (!Native.MoveFileEx(Native.Long(entry.Item), Native.Long(entry.Original), 0))
            throw Native.Error($"\"{Path.GetFileName(entry.Original)}\" could not be put back");
        try { File.Delete(entry.Info); } catch (IOException) { }
    }
}

/// <summary>Part of the items may be in the bin already.</summary>
public sealed class RecycleException(string message, List<RecycleBin.Entry> deleted) : IOException(message)
{
    public List<RecycleBin.Entry> Deleted { get; } = deleted;
}
