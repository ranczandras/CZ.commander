# CZ.commander for Windows: plan

Status: steps 1 and 2 have a first version in [`windows/`](../windows). GitHub Actions builds it, runs its tests on Windows and keeps the program as a build artifact. There is no release yet, and it has not been used on an everyday PC.

Still missing from steps 1 and 2: SMB servers in the drive bar, drag and drop, a "verify after copy" option, copying in the background with a queue.

## What can be shared

The macOS app is about 28,000 lines of Swift: 15,000 in `CZCommanderCore` (file operations, archives, Dropbox, rename, compare) and 13,000 of SwiftUI / AppKit interface. The interface cannot run on Windows. The core could be compiled with Swift for Windows only after replacing its system layer (`copyfile`, `lstat`, Combine, CryptoKit, AppKit, `/usr/bin/tar`, `osascript`, `launchctl`), and it would still need a new interface on top.

What carries over is the behaviour: the keyboard layout, the dialogs, the rules for conflicts and undo, and the unit tests as a specification.

## Choice

**C# (.NET) with [Avalonia](https://avaloniaui.net) (MIT)**, in a `windows/` folder of this repository.

| Option | For | Against |
|---|---|---|
| **.NET + Avalonia** | Own drawing, so the square look can be the same; the interface also runs on a Mac, where it can be developed and photographed for tests; full access to the Windows API | The core is written again |
| .NET + WPF / WinUI | Microsoft's own | Runs and can be tried only on Windows |
| Swift for Windows + new interface | Part of the core is reused | Little interface support; the system layer is rewritten anyway |
| Rust + GPUI | Very fast (rustyfiles uses it) | Everything is new, the Windows layer needs a fork |

## Taken from other projects

Libraries are used as they are instead of being written again. Only licences that fit this repository's MIT licence are taken.

| Project | Licence | Used for |
|---|---|---|
| [Avalonia](https://github.com/AvaloniaUI/Avalonia) | MIT | Interface (in use) |
| [SharpCompress](https://github.com/adamhathcock/sharpcompress) | MIT | zip, 7z, rar, tar (step 4) |
| [FluentFTP](https://github.com/robinrodricks/FluentFTP), [SSH.NET](https://github.com/sshnet/SSH.NET) | MIT | FTP, SFTP (step 5) |
| [rustyfiles](https://github.com/gelenmedya/rustyfiles) | MIT | Ideas so far. Its Windows parts (name index, thumbnails, "which program uses it") are the first place to look; code taken from it keeps its copyright notice |
| [Files](https://github.com/files-community/Files) | MIT | C# code for Windows shell features, with its copyright notice |

Not usable: Arke (AGPL) and Double Commander (GPL); their code would put this project under their licence. Building on a copy of the whole of rustyfiles was considered too: it is 25 MB of Rust that changes daily and has its own way of working, so every change to it would have to be merged into ours.

## System layer

| macOS | Windows |
|---|---|
| `copyfile`, APFS clone | `CopyFile2` (progress, pause, cancel); block cloning on ReFS / Dev Drive |
| Trash | Recycle Bin through `IFileOperation`, which also reports where the item went (needed for undo) |
| `/Volumes` | Drive letters, mapped drives, `\\server\share` |
| Quick Look (F3) | Own viewer: pictures, text, video through ffmpeg (DXV, Hap and NotchLC work the same way as on the Mac) |
| `tar`, `zip` | A managed archive library (zip, 7z, rar reading) |
| Keychain-free Dropbox token file | The same file under `%APPDATA%\CZ.commander` |
| Login items, launchd | Registry `Run` keys, Startup folder, Task Scheduler |
| App uninstaller | Registry `Uninstall` entries |
| Cleanup catalog | A new list of Windows locations |

Windows-only rules that need their own tests: file names Windows refuses (`CON`, a trailing dot), paths over 260 characters, files locked by another program, read-only and system attributes, junctions, case-insensitive names.

## Steps

1. **Panels**: two panels, tabs, drive bar with free space, sorting, quick search, keyboard, themes, saved configuration.
2. **File operations**: F5 / F6 / F7 / F8 with progress, pause, conflicts, small files in parallel, undo. Every rule of the macOS tests is ported first.
3. **Viewing**: F3 pictures, text and video, thumbnails, F4 edit.
4. **Tools**: archives, multi-rename, find files, compare, sync, checksums.
5. **Network**: Dropbox, FTP / SFTP.
6. **System tools**: startup, uninstall, cleanup.
7. **Release**: installer and in-app updater.

A first usable version is steps 1 and 2.

## Building and testing

GitHub Actions builds on a Windows machine and runs the tests at every push, so no Windows PC is needed for building. A real PC is needed to judge speed, drive handling and the feel of the keyboard.

An unsigned program shows a SmartScreen warning at the first start. Removing it needs a code-signing certificate.

The Windows release needs its own version number and asset (`CZ.commander-windows.zip`). `release.sh` deletes every older release, and the macOS updater reads the latest one, so both have to be adapted before the first Windows release.
