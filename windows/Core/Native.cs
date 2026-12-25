using System.ComponentModel;
using System.Runtime.InteropServices;

namespace CZCommander.Core;

/// <summary>The few Windows calls the core needs.</summary>
internal static class Native
{
    public delegate uint CopyProgress(long total, long copied, long streamSize, long streamCopied, uint stream, uint reason,
                                      IntPtr source, IntPtr target, IntPtr data);

    public const uint ProgressContinue = 0, ProgressCancel = 1;
    public const uint CopyFailIfExists = 1, CopySymlink = 0x800;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true, EntryPoint = "CopyFileExW")]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool CopyFileEx(string source, string target, CopyProgress? progress, IntPtr data, IntPtr cancel, uint flags);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true, EntryPoint = "MoveFileExW")]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool MoveFileEx(string source, string target, uint flags);

    [DllImport("shlwapi.dll", CharSet = CharSet.Unicode)]
    public static extern int StrCmpLogicalW(string a, string b);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct ShFileOp
    {
        public IntPtr Window;
        public uint Func;
        public string From;
        public string? To;
        public ushort Flags;
        [MarshalAs(UnmanagedType.Bool)] public bool AnyAborted;
        public IntPtr NameMappings;
        public string? ProgressTitle;
    }

    public const uint FoDelete = 3;
    public const ushort FofSilent = 0x4, FofNoConfirmation = 0x10, FofAllowUndo = 0x40, FofNoErrorUi = 0x400, FofWantNukeWarning = 0x4000;

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, EntryPoint = "SHFileOperationW")]
    public static extern int SHFileOperation(ref ShFileOp op);

    /// <summary>The form that has no 260 character limit.</summary>
    public static string Long(string path) =>
        path.StartsWith(@"\\?\") ? path : path.StartsWith(@"\\") ? @"\\?\UNC\" + path[2..] : @"\\?\" + path;

    public static IOException Error(string what)
    {
        var error = new Win32Exception(Marshal.GetLastWin32Error());
        return new IOException($"{what}: {error.Message}", unchecked((int)0x80070000) | error.NativeErrorCode);
    }
}
