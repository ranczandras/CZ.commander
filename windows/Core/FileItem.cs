namespace CZCommander.Core;

/// <summary>One row of a panel.</summary>
public sealed record FileItem
{
    public required string Name { get; init; }
    public required string FullPath { get; init; }
    public bool IsDirectory { get; init; }
    public bool IsParent { get; init; }
    public bool IsLink { get; init; }
    public bool IsHidden { get; init; }
    public long Size { get; init; }
    public DateTime Modified { get; init; }
    /// <summary>Measured with Space; null until then.</summary>
    public long? FolderSize { get; init; }

    /// <summary>Shown in the Ext column; folders and names like ".git" have none.</summary>
    public string Extension => IsDirectory || Name.LastIndexOf('.') <= 0 ? "" : Name[(Name.LastIndexOf('.') + 1)..];
    public string Stem => Extension.Length == 0 ? Name : Name[..^(Extension.Length + 1)];

    public static FileItem Parent(string folder) => new() { Name = "..", FullPath = folder, IsDirectory = true, IsParent = true };

    /// <summary>512 B, 3.4 KB, 12.7 MB, 1.25 GB, as in the macOS version.</summary>
    public static string FormatSize(long bytes)
    {
        var c = System.Globalization.CultureInfo.InvariantCulture;
        double v = Math.Max(0, bytes);
        return v switch
        {
            >= 1L << 40 => (v / (1L << 40)).ToString("0.00", c) + " TB",
            >= 1 << 30 => (v / (1 << 30)).ToString("0.00", c) + " GB",
            >= 1 << 20 => (v / (1 << 20)).ToString("0.0", c) + " MB",
            >= 1024 => (v / 1024).ToString("0.0", c) + " KB",
            _ => $"{Math.Max(0, bytes)} B",
        };
    }
}

public enum SortColumn { Name, Extension, Size, Modified }

public static class Folder
{
    /// <summary>Everything in a folder, ".." first (not at the root of a drive).</summary>
    public static List<FileItem> List(string path, bool showHidden)
    {
        var items = new List<FileItem>();
        if (ParentOf(path) is { } parent) items.Add(FileItem.Parent(parent));
        var options = new EnumerationOptions { AttributesToSkip = 0, IgnoreInaccessible = false, ReturnSpecialDirectories = false };
        foreach (var info in new DirectoryInfo(path).EnumerateFileSystemInfos("*", options))
        {
            var attributes = info.Attributes;
            bool hidden = (attributes & (FileAttributes.Hidden | FileAttributes.System)) != 0;
            if (hidden && !showHidden) continue;
            bool folder = (attributes & FileAttributes.Directory) != 0;
            items.Add(new FileItem
            {
                Name = info.Name,
                FullPath = info.FullName,
                IsDirectory = folder,
                IsLink = (attributes & FileAttributes.ReparsePoint) != 0 && info.LinkTarget != null,
                IsHidden = hidden,
                Size = folder ? 0 : ((FileInfo)info).Length,
                Modified = info.LastWriteTime,
            });
        }
        return items;
    }

    public static string? ParentOf(string path) => Path.GetDirectoryName(Path.TrimEndingDirectorySeparator(path));

    /// <summary>Folders first and in name order; only files are sorted by size (as on the Mac: measuring a folder must not move it).</summary>
    public static List<FileItem> Sort(IEnumerable<FileItem> items, SortColumn column, bool ascending)
    {
        static int Names(FileItem a, FileItem b) => CompareNames(a.Name, b.Name);
        var list = items.ToList();
        list.Sort((a, b) =>
        {
            if (a.IsParent != b.IsParent) return a.IsParent ? -1 : 1;
            if (a.IsDirectory != b.IsDirectory) return a.IsDirectory ? -1 : 1;
            if (a.IsDirectory && (column == SortColumn.Size || column == SortColumn.Extension)) return Names(a, b);
            int result = column switch
            {
                SortColumn.Extension => string.Compare(a.Extension, b.Extension, StringComparison.CurrentCultureIgnoreCase),
                SortColumn.Size => a.Size.CompareTo(b.Size),
                SortColumn.Modified => a.Modified.CompareTo(b.Modified),
                _ => 0,
            };
            if (result == 0) result = Names(a, b);
            return ascending ? result : -result;
        });
        return list;
    }

    /// <summary>File 2 before file 10, like Explorer.</summary>
    public static int CompareNames(string a, string b)
    {
        int result = OperatingSystem.IsWindows() ? Native.StrCmpLogicalW(a, b) : string.Compare(a, b, StringComparison.CurrentCultureIgnoreCase);
        return result != 0 ? result : string.CompareOrdinal(a, b);
    }

    /// <summary>Quick search: the text anywhere in the name, or a mask with * and ?.</summary>
    public static bool Matches(string name, string filter) =>
        filter.Length == 0 || (filter.AsSpan().IndexOfAny('*', '?') >= 0
            ? System.IO.Enumeration.FileSystemName.MatchesSimpleExpression(filter, name)
            : name.Contains(filter, StringComparison.CurrentCultureIgnoreCase));

    /// <summary>"a.txt" → "a (2).txt", the first name that is free.</summary>
    public static string FreeName(string path)
    {
        if (!Path.Exists(path) && !IsBrokenLink(path)) return path;
        string folder = Path.GetDirectoryName(path)!, name = Path.GetFileName(path);
        int dot = Directory.Exists(path) ? -1 : name.LastIndexOf('.');
        string stem = dot > 0 ? name[..dot] : name, extension = dot > 0 ? name[dot..] : "";
        for (int i = 2; ; i++)
        {
            string candidate = Path.Combine(folder, $"{stem} ({i}){extension}");
            if (!Path.Exists(candidate) && !IsBrokenLink(candidate)) return candidate;
        }
    }

    /// <summary>Path.Exists follows links and says "free" for one that points nowhere.</summary>
    public static bool IsBrokenLink(string path)
    {
        try { return File.GetAttributes(path) != (FileAttributes)(-1); } catch { return false; }
    }

    /// <summary>Is there any entry with this name?</summary>
    public static bool Exists(string path) => IsBrokenLink(path);

    static readonly HashSet<string> Reserved = new(StringComparer.OrdinalIgnoreCase)
    {
        "CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
    };

    /// <summary>Why Windows refuses a file name; null when it is fine.</summary>
    public static string? NameProblem(string name)
    {
        if (string.IsNullOrWhiteSpace(name)) return "Enter a name.";
        if (name.IndexOfAny(['<', '>', ':', '"', '/', '\\', '|', '?', '*']) >= 0 || name.Any(c => c < 32))
            return "A name cannot contain  < > : \" / \\ | ? *";
        if (name.EndsWith('.') || name.EndsWith(' ')) return "A name cannot end with a dot or a space.";
        if (Reserved.Contains(name.Split('.')[0].TrimEnd())) return $"\"{name}\" is reserved by Windows.";
        return null;
    }

    /// <summary>Links are not followed. Stops when <paramref name="cancel"/> is set.</summary>
    public static long Measure(string path, CancellationToken cancel = default)
    {
        long total = 0;
        var options = new EnumerationOptions { AttributesToSkip = FileAttributes.ReparsePoint, IgnoreInaccessible = true, RecurseSubdirectories = true };
        foreach (var file in new DirectoryInfo(path).EnumerateFiles("*", options))
        {
            cancel.ThrowIfCancellationRequested();
            total += file.Length;
        }
        return total;
    }
}

/// <summary>A drive on the drive bar.</summary>
public sealed record Drive(string Root, string Label, string Format, long Free, long Total)
{
    public static List<Drive> All()
    {
        var drives = new List<Drive>();
        foreach (var info in DriveInfo.GetDrives())
        {
            try { if (info.IsReady) drives.Add(new(info.Name, info.VolumeLabel, info.DriveFormat, info.AvailableFreeSpace, info.TotalSize)); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }
        return drives;
    }

    public string Title => Label.Length == 0 ? Root.TrimEnd('\\') : $"{Root.TrimEnd('\\')} {Label}";
}
