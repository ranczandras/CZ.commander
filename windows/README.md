# CZ.commander for Windows

First version: two panels with tabs, drive bar with free space, quick search, copy / move with progress, pause and conflict questions, Recycle Bin, undo, light and dark look. The plan is in [docs/windows-plan.md](../docs/windows-plan.md).

| Keys | |
|---|---|
| `Tab`, arrows, `Enter`, `Backspace` | Other panel, move, open, parent folder |
| letters | Quick search (`*` and `?` work too), `Esc` ends it |
| `Space`, `Insert`, `Shift`+arrows | Select; `Space` on a folder measures it |
| `F2`, `F4`, `F5`, `F6`, `F7`, `F8` | Reread, edit, copy, move, new folder, delete |
| `Shift+F6`, `Shift+F8` | Rename, delete permanently |
| `Ctrl+Z` | Undo |
| `Ctrl+T`, `Ctrl+W`, `Ctrl+U`, `Ctrl+H`, `Ctrl+L` | New tab, close tab, swap panels, hidden files, path |

Build (needs the .NET 10 SDK):

```
dotnet test windows/Tests/CZCommander.Tests.csproj
dotnet run --project windows/App/CZCommander.csproj
```

`Core` has the file operations and no interface, `App` the window, `Tests` both; the window test also saves pictures.

The program contains [Avalonia](https://github.com/AvaloniaUI/Avalonia) (MIT, Copyright (c) AvaloniaUI OÜ), SkiaSharp and HarfBuzzSharp (MIT), the Inter font (SIL Open Font License 1.1) and the .NET runtime (MIT).
