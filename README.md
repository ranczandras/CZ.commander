<a href="https://github.com/ranczandras/CZ.commander/releases/latest/download/CZ.commander.zip"><img src="docs/icon.png" width="128" alt="Download CZ.commander"></a>

# CZ.commander

### [⬇ Download CZ.commander for macOS](https://github.com/ranczandras/CZ.commander/releases/latest/download/CZ.commander.zip)

Click the icon or the link above (or [`CZ.commander.zip`](CZ.commander.zip) in the file list), unzip, move **CZ.commander.app** to `/Applications`. First launch: **System Settings → Privacy & Security → Open Anyway**.

A native macOS dual-pane file manager for Apple Silicon and Intel Macs, inspired by the classic Total Commander workflow: two panels, folder tabs, function-key operations and a toolbox of power tools. Built with SwiftUI + AppKit, no third-party dependencies.

> CZ.commander is an independent project and is not affiliated with or endorsed by Ghisler Software GmbH, the maker of Total Commander.

---

## Install

Paste this into **Terminal** (Applications → Utilities → Terminal) and press Return:

```bash
curl -fsSL https://raw.githubusercontent.com/ranczandras/CZ.commander/main/install.sh | bash
```

It downloads the latest release, installs **CZ.commander.app** into `/Applications` (or `~/Applications` without admin rights) and starts it. Running it again updates or repairs the installation. The script is [install.sh](install.sh).

Why Terminal: the app is not notarized by Apple, so a copy downloaded with a web browser is blocked by Gatekeeper ("damaged" / "cannot be opened"). The installer downloads with `curl` and clears the quarantine flag. If you downloaded [CZ.commander.zip](https://github.com/ranczandras/CZ.commander/releases/latest/download/CZ.commander.zip) with a browser anyway, unzip it, move the app to `/Applications` and run once:

```bash
xattr -dr com.apple.quarantine /Applications/CZ.commander.app
```

(The green **Code → Download ZIP** button on GitHub gives you the source code, not the app.)

After that, CZ.commander checks GitHub for a newer release at every launch, every hour, and when you switch back to it after 30 minutes (can be turned off in Settings) and offers **Install & Restart**: it downloads the update, verifies it is signed by the same certificate, replaces the app and relaunches. **CZ.commander → Check for Updates…** checks right away.

Requires macOS 14 Sonoma or later; runs natively on Apple Silicon and Intel Macs.

## Build & run

Requirements: macOS 14+, Xcode command line tools (Swift 6 toolchain).

```bash
./build_app.sh
open /Applications/CZ.commander.app
```

`build_app.sh` mirrors the sources to a local build cache (`~/.cache/czcommander-build`, override with `CZ_BUILD_DIR`), builds a universal release binary (`arm64` + `x86_64`), renders the app icon, assembles and signs the bundle on the local disk, then installs it to `/Applications` and copies it into the project folder.

Run the tests:

```bash
swift test --scratch-path ~/.cache/czcommander-build --disable-sandbox
```

### Code signing and macOS privacy prompts

If a code-signing identity named `CZ.commander Local Signing` exists in your keychain (override with `CZ_SIGN_ID`), the build signs with it; otherwise it falls back to ad-hoc signing. A stable identity keeps macOS privacy grants (removable volumes, Full Disk Access) across rebuilds. With ad-hoc signing every build looks like a new app to macOS, so the prompts come back.

A self-signed code-signing certificate is enough:

```bash
openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 3650 \
  -subj "/CN=CZ.commander Local Signing" \
  -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=critical,codeSigning"
openssl pkcs12 -export -inkey key.pem -in cert.pem -name "CZ.commander Local Signing" -out id.p12
security import id.p12 -k ~/Library/Keychains/login.keychain-db -T /usr/bin/codesign
```

### Window snapshots (development)

```bash
CZ_SNAPSHOT_DIR=/tmp CZ_SNAPSHOT_WIDTHS=1040,1500 /Applications/CZ.commander.app/Contents/MacOS/CZCommander
```

Resizes the main window to each width, saves `snapshot_<width>.png` and quits.

### Releasing

```bash
./release.sh 1.1.0 "What changed"
```

Bumps `VERSION`, builds and signs the app, tags `v1.1.0`, pushes, creates the GitHub release with `CZ.commander.zip` and deletes older releases. The locally installed app is left alone so it can update itself.

### Settings

Settings and tabs are stored in `~/Library/Application Support/CZ.commander/config.json`.

---

## Features

### Panels, tabs and views
- Left and right panels, vertical or horizontal split; `Tab` switches panels, `Cmd+U` swaps them, `Opt+E` makes target = source.
- Square-cornered window with its own title bar; the active panel is marked by its header colour.
- Folder tabs per panel (`Cmd+T` new, `Cmd+Shift+T` duplicate, `Cmd+W` close, `Ctrl+Tab` switch), Total Commander style locking:
  - **Locked (`*`)**: changing directory opens a new tab.
  - **Locked, but directory changes allowed (`!`)**: navigate freely; selecting the tab again jumps back to the locked folder.
  - Tab menu: rename, duplicate, open in other panel, relock to current folder, close other / unlocked / duplicate tabs.
- Drive bar with every mounted volume and free space, plus quick folders (`~`, Desktop, Downloads, Documents, Applications, `/`, Trash). Adapts to the panel width.
- Sizes are always shown in the largest sensible unit (B, KB, MB, GB, TB).
- **Thumbnails** show real previews generated in the background: QuickLook for images, video, PDF and documents, and the first frame of **Blackmagic RAW (.braw)** clips. BRAW decoding uses the Blackmagic RAW decoder already installed with Blackmagic RAW Player or DaVinci Resolve (free from Blackmagic Design); without it .braw files show an icon.
- Two view modes: **Full** (name, extension, size, date) and **Thumbnails**; the **View** toolbar button switches between them.
- **Hidden** toolbar button (`Cmd+H`) shows or hides hidden files; it turns orange while hidden files are shown.
- Built for speed: no animations; cursor moves and selection update the list directly without re-rendering the rest of the window (well under 1 ms per step).
- Directory hotlist and history, Quick View (`Cmd+Y`).

### Mouse and keyboard
- Total Commander's Ctrl shortcuts use Cmd (Ctrl still works): `Cmd+M` Multi-Rename, `Cmd+T` / `Cmd+W` tabs, `Cmd+U` swap panels, `Cmd+H` hidden files, `Cmd+S` quick filter, `Cmd+A` select all, `Cmd+F3`…`Cmd+F6` sort. macOS keeps `Cmd+Q` (quit), `Cmd+F` (find), `Cmd+Tab` and `Cmd+Space`, so Quick View is `Cmd+Y`, FTP is `Cmd+Shift+F`, tab switching stays `Ctrl+Tab`.
- Every dialog opens inside the window with square corners; all controls are square.
- Right mouse button selects, like Total Commander: a short right click toggles the item, holding the button (~0.45 s) opens the context menu, right-dragging selects or deselects a range. Works in the list and in Thumbnails.
- Slow double click (a second click on the focused item) renames it in place, directly on the file name; `Shift+F6` does the same. Enter saves, Esc cancels.
- `Enter` opens folders, files and archives (`.zip`, `.tar`, `.tar.gz`, `.tar.bz2`, `.tar.xz`, `.7z`, `.iso`) as virtual folders; `Backspace` goes up and keeps the cursor on the folder you came from.
- `Space` selects and calculates folder sizes, `Alt+Shift+Enter` sizes every folder, `Insert` selects and moves down, `+` / `-` select / deselect by mask, `*` inverts, `/` restores the previous selection, `Shift+F2` compares directories.
- F1–F12 work without Fn only while CZ.commander is in front; in every other app the keys do what they normally do (brightness, sound…). Keyboards that handle Fn themselves (for example Logitech MX Keys) need their own Fn lock (`Fn+Esc`) or Logi Options+ settings.

### Function keys
- `F3` Lister: text (several encodings), binary, hex with search, and image / PDF viewer.
- `F4` internal editor (`Shift+F4` creates a new file).
- `F5` copy, `F6` move: target masks (`*.bak`), overwrite rules, CRC32 verification, background queue.
- `F7` new folder: several at once (`a|b|c`), nested paths, date / time templates.
- `F8` or `Cmd+Delete` delete to Trash with a confirmation dialog, where `Delete` answers yes like Enter; `Shift+F8` deletes permanently.
- `Cmd+Z` undoes copy, move, rename, multi-rename, new folder and delete to Trash (the last 50 operations of the session). Undo never overwrites and never deletes for good: copies go to the Trash, moved files go back only when their old place is free.
- Panels follow changes made by other programs by themselves (network shares within a few seconds); cursor, selection and scroll position stay.
- `Cmd+K` command palette: a few letters find any menu command or a folder you visited; a typed path goes there.
- Shelf: collect items from several folders (`Cmd+Shift+D` or drag and drop), then copy or move them together. `Esc` or a click elsewhere closes it; its content stays.
- "Which Program Uses It?" (context menu, Commands menu) shows what keeps a file, folder or drive busy.
- Disk Space Analyzer with a map: the area of each block is its size.

### Power tools
- **Multi-Rename** (`Cmd+M`): `[N]`, `[N1-5]`, `[E]`, `[C]`, `[YMD]`, `[hms]` masks, search & replace (incl. regex), case conversion, counters, live preview with conflict check, undo, presets.
- **Find Files** (`Alt+F7`): wildcard / regex names, text in files, date / size / attribute filters, duplicate finder (name, size, SHA-256), feed results to the panel.
- **Synchronize Directories**, **Compare by Content** (side-by-side text diff and binary hex diff).
- **Archives**: create `.zip` / `.tar` variants; browse and unpack zip, tar (gz, bz2, xz), 7z, rar, cab, lzh, iso, cpio, xar, pkg, deb, jar / apk / ipa with the system's libarchive. Single compressed files (`.gz`, `.bz2`, `.xz`) unpack with F9. Password-protected zips ask for the password in the progress window (7z / RAR encryption is not supported by macOS and is reported as such).
- **Split & Combine** with `.crc` files, **checksums** (CRC32 `.sfv`, MD5, SHA-1, SHA-256, SHA-512), **encode / decode** (Base64, UUEncode, XXEncode).
- **Attributes**: POSIX permissions, macOS locked / hidden flags, Finder tags, timestamps.
- **Dropbox** ("Dropbox" button in the drive bar, menu *Dropbox Account…*): sign in with your browser (OAuth 2 + PKCE; the app never sees your password, the refresh token is kept in a private 0600 file in Application Support), browse your Dropbox and **⇄ Shared with me**: the shared folder links you add with **＋ Add shared link…** inside it (also invitations you could not add to your Dropbox), kept until you remove them with F8. F5 / F6 download to or upload from a local panel with the progress dialog, four files at a time: folders are walked one by one, existing files trigger the same question (Skip All fetches only what is missing) and interrupted files resume from `.czpart`, uploads go in 8 MB chunks. Copy / move inside Dropbox happens on the server; F7 new folder, F8 delete (restorable on dropbox.com), Shift+F6 rename, Enter opens a file, Space counts a Dropbox folder's size. Dragging works too: Dropbox items dragged to the Desktop / Finder are downloaded there (file promises), dragged onto the other panel they download, local files dragged onto a Dropbox panel upload.
- **Copy / move / unpack progress** (Total Commander style): current file from / to, a bar for the file and one for the whole job, percent, speed, elapsed and remaining time, Pause / Resume, Cancel and Background (a toolbar indicator brings the dialog back). Every copy, move and delete asks first (also drag & drop and Dropbox transfers) and counts files, folders and bytes live while the question is open. When a target exists it asks like Total Commander (Overwrite, Overwrite All, Overwrite All Older, Skip, Skip All — skips files that exist with the same size and overwrites the ones whose size differs —, Rename, Rename All, Cancel, with both sizes and dates) and reports how many files were copied and skipped. Jobs run side by side, each with its own window; `F2` in the copy dialog queues instead, and queued jobs wait until nothing else runs; copies clone on APFS when possible, folders merge into existing ones, same-volume moves are renames, and a move to another drive removes the originals only after the whole job was copied (cancel or an error leaves them all in place).
- **Quick search**: just start typing in a panel (Total Commander "Letters - with search dialog"): the list keeps only the names that contain the typed text anywhere, the cursor jumps to the first match; Backspace edits, Esc closes, arrows / Enter work on the filtered list, `*` and `?` work as wildcards.
- **F3 on images, video and audio** opens macOS Quick Look (several selected files page with the arrow keys; Esc, Space or F3 closes). Other files open in the built-in Lister.
- **Resolume DXV 2/3, Hap and NotchLC** videos (which macOS cannot decode) play live with F3, the way Resolume plays them: ffmpeg decodes the frames in real time into a player window, nothing is converted or written to disk. Space pauses, Left / Right jump 5 s, the bar seeks, Up / Down go to the next file, Esc / F3 close; clips loop. ffmpeg is the one the YouTube downloader uses (Homebrew's, or a one-time verified download the app offers); in the Thumbs view these clips show their first frame when ffmpeg is installed.
- **Drag files out** of a panel into any app, a media player or the Desktop: the selected files (or the one under the mouse) are dragged as a copy, never moved.
- **Startup Items** (toolbar button, `Cmd+Opt+L`): shows everything macOS starts at login or boot (Login Items, launch agents of your account and of all users, launch daemons) with app icon, how it starts, whether it is running, and flags for leftovers of uninstalled apps ("program missing") and for security / VPN software. Untick an item to turn it off, tick it to turn it on again; nothing is deleted (agents are switched with `launchctl disable`, login items are removed from the list and remembered so they can be added back). Apple items and root daemons are locked. What is covered, what is safe to turn off and what is not covered (apps registered through "Allow in the Background") is in [docs/STARTUP.md](docs/STARTUP.md).
- **Cleanup** (toolbar button, `Cmd+Opt+K`): scans the Trash, application and browser caches, logs, old temporary files, Xcode and developer-tool caches and large leftovers (device backups, installers in Downloads), groups them by category and deletes only what you tick. Regenerable data is ticked by default; anything that costs a long re-download or is not regenerated is marked "review first". What is scanned and what is never touched is documented in [docs/CLEANUP.md](docs/CLEANUP.md).
- **Empty Trash** (toolbar button, `Cmd+Shift+Backspace`): shows how much is in the Trash (home and other drives) and deletes it after confirmation.
- **App Uninstaller** (toolbar button, `Cmd+Opt+U`, or drop an `.app` on it; opens with the `.app` under the cursor): lists the apps in `/Applications` and `~/Applications` with their sizes and finds everything an app left behind: Application Support, caches, preferences (ByHost too), containers and group containers, saved state, web data, logs, crash reports, launch agents / daemons, privileged helpers and per-user temporary folders, matched by the bundle ids of the app and of the helpers inside it, its name and `<Vendor>/<Product>` folders. Only exact matches are ticked; prefix matches and components shared with the vendor's other apps are listed with a "check" note. The app is quit first, its launch agents are unloaded, and everything goes to the Trash (undoable). Apps protected by macOS (Safari, the /System apps) are refused, Apple apps from the App Store can be removed; when macOS refuses a direct move (apps installed from a .pkg belong to root) it asks Finder to move them (Finder is brought to the front so its prompt accepts Touch ID or the password), with the system administrator prompt as the fallback; if CZ.commander may not control Finder the window explains how to allow it (Privacy & Security → Automation). When a vendor ships its own uninstaller (Adobe) it is offered first.
- **YouTube Downloader** (toolbar button, `Cmd+Opt+Y`): paste one or more video, playlist or channel links and download them as **MP4** (best resolution, video + audio merged) or **MP3** (best audio, VBR, cover art). Optional **YouTube login** taken from Safari, Chrome, Firefox, Brave, Edge, Vivaldi, Opera or Chromium (no password asked): passes the "confirm you're not a bot" check, opens private / age-restricted videos and Watch Later / Liked lists, and gets YouTube Premium quality (1080p Premium, 256 kbps audio) when the account has it. Files go to `~/Downloads/YoutubeZ`, playlists into their own numbered folder; downloads keep running when the window is closed. It is a separate window (move, resize, minimize or hide it while you keep working in the panels). A watch link that carries a playlist (`watch?v=…&list=…`) downloads the whole playlist; YouTube Mix radio lists (`list=RD…`) download only the video. Uses [yt-dlp](https://github.com/yt-dlp/yt-dlp), ffmpeg and a JavaScript runtime: existing Homebrew installs are used, otherwise the official builds are downloaded once into `~/Library/Application Support/CZ.commander/tools` and verified with SHA-256.
- Properties & hash inspector, file list export (TXT, CSV, MD, HTML), disk space analyzer, FTP / SFTP connection manager.

## License

MIT, see [LICENSE](LICENSE). `Sources/BRAWBridge/BlackmagicSDK` contains the Blackmagic RAW API header and loader from the Blackmagic RAW SDK under Blackmagic Design's permissive license (see the file headers).
