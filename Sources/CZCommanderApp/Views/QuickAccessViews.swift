import SwiftUI
import AppKit
import CZCommanderCore

// Command palette (Cmd+K), "Which program uses it?" and the shelf window.

// MARK: - Command palette

/// One line of the palette: a menu command, a visited folder or a typed path.
private struct PaletteRow: Identifiable {
    let id: String
    let title: String
    let detail: String
    let symbol: String
    let run: @MainActor () -> Void
}

struct CommandPaletteView: View {
    @ObservedObject var viewModel: CommanderViewModel
    @State private var query = ""
    @State private var selected = 0
    @State private var commands: [PaletteRow] = []
    @State private var monitor: Any?

    /// Every command of the menu bar, so nothing has to be listed twice.
    private static func menuCommands() -> [PaletteRow] {
        var rows: [PaletteRow] = []
        func collect(_ menu: NSMenu, _ path: [String]) {
            menu.update()
            for (index, item) in menu.items.enumerated() where !item.isSeparatorItem && !item.isHidden && !item.title.isEmpty {
                if let submenu = item.submenu {
                    collect(submenu, path + [item.title])
                } else if item.isEnabled, item.action != nil, !item.title.hasPrefix("Command Palette") {
                    rows.append(PaletteRow(id: (path + [item.title, String(index)]).joined(separator: "/"), title: item.title,
                                           detail: path.joined(separator: " › "), symbol: "command") { [weak menu] in
                        menu?.performActionForItem(at: index)
                    })
                }
            }
        }
        // The app's own menus; Apple's (application, Edit, Window, Help) stay out.
        for item in NSApp.mainMenu?.items ?? [] where ["Files", "Mark", "Commands", "Net", "Show", "Configuration"].contains(item.title) {
            if let menu = item.submenu { collect(menu, [item.title]) }
        }
        return rows
    }

    private func go(_ path: String) -> @MainActor () -> Void {
        { [viewModel] in
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) else {
                viewModel.statusBannerMessage = "\(path) is not there"
                return
            }
            if isFolder.boolValue {
                viewModel.activePanel.navigateTo(path: path)
            } else {
                viewModel.activePanel.navigateTo(path: (path as NSString).deletingLastPathComponent,
                                                 selectingChildNamed: (path as NSString).lastPathComponent)
            }
        }
    }

    private var rows: [PaletteRow] {
        let text = query.trimmingCharacters(in: .whitespaces)
        var result: [PaletteRow] = []
        if text.hasPrefix("/") || text.hasPrefix("~") {
            let path = (text as NSString).expandingTildeInPath
            result.append(PaletteRow(id: "path", title: path, detail: "Go to", symbol: "arrow.right.square", run: go(path)))
        }
        let folders = viewModel.quickAccess.recentFolders.map { path in
            PaletteRow(id: "folder:" + path, title: (path as NSString).lastPathComponent,
                       detail: (path as NSString).abbreviatingWithTildeInPath, symbol: "folder.fill", run: go(path))
        }
        if text.isEmpty { return Array(folders.prefix(12)) + commands }
        // A name match counts more than one somewhere in the path.
        let scored = (folders + commands).compactMap { row -> (PaletteRow, Int)? in
            if let score = PaletteMatcher.score(text, row.title) { return (row, score + 5000) }
            return PaletteMatcher.score(text, row.detail + " " + row.title).map { (row, $0) }
        }
        // Stable: visited folders keep their order, newest first.
        return result + scored.enumerated().sorted { ($0.element.1, -$0.offset) > ($1.element.1, -$1.offset) }.prefix(60).map(\.element.0)
    }

    private func run(_ row: PaletteRow) {
        CommanderDialog.close(viewModel)
        // After the palette is gone: the command may open a dialog of its own.
        DispatchQueue.main.async { row.run() }
    }

    var body: some View {
        let rows = self.rows
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                TextField("Command, visited folder or path", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16))
            }
            .padding(12)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                            HStack(spacing: 8) {
                                Image(systemName: row.symbol).frame(width: 18).foregroundColor(.secondary)
                                Text(row.title).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 12)
                                Text(row.detail).font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            .font(.system(size: 13))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(index == selected ? Color.accentColor.opacity(0.28) : .clear)
                            .contentShape(Rectangle())
                            .onTapGesture { run(row) }
                        }
                    }
                }
                .onChange(of: selected) { _, new in
                    if rows.indices.contains(new) { proxy.scrollTo(rows[new].id) }
                }
            }
            .frame(height: 340)
            .overlay { if rows.isEmpty { Text("Nothing found").foregroundColor(.secondary) } }
        }
        .frame(width: 620)
        .onChange(of: query) { selected = 0 }
        .onAppear {
            commands = Self.menuCommands()
            // The text field keeps the keyboard; the arrows and Return work on the list.
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                let count = self.rows.count
                switch event.keyCode {
                case 125: selected = min(selected + 1, max(0, count - 1))
                case 126: selected = max(0, selected - 1)
                case 36, 76: if self.rows.indices.contains(selected) { run(self.rows[selected]) }
                default: return event
                }
                return nil
            }
        }
        .onDisappear {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

// MARK: - Which program uses it?

struct FileUsersSheetView: View {
    @ObservedObject var viewModel: CommanderViewModel
    let paths: [String]
    @State private var users: [FileUser]?
    @State private var problem: String?

    private var subject: String {
        paths.count == 1 ? "\"" + (paths[0] as NSString).lastPathComponent + "\"" : "\(paths.count) items"
    }

    private func load() {
        let paths = self.paths
        users = nil
        Task.detached(priority: .userInitiated) {
            let result = Result { try FileUsersEngine.users(of: paths) }
            await MainActor.run {
                switch result {
                case .success(let found): users = found; problem = nil
                case .failure(let error): users = []; problem = error.localizedDescription
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Programs using \(subject)").font(.headline).lineLimit(1).truncationMode(.middle)
            Group {
                if let users {
                    if users.isEmpty {
                        Text(problem ?? "None of your programs has it open.").foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ScrollView {
                            VStack(spacing: 6) { ForEach(users) { row($0) } }
                        }
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(height: 240)
            Text("Programs of macOS itself and of other users are not shown.")
                .font(.system(size: 11)).foregroundColor(.secondary)
            HStack {
                Button("Look Again") { load() }
                Spacer()
                Button("Close") { CommanderDialog.close(viewModel) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 560)
        .onAppear(perform: load)
    }

    private func row(_ user: FileUser) -> some View {
        let app = NSRunningApplication(processIdentifier: user.pid)
        return HStack(spacing: 10) {
            if let icon = app?.icon {
                Image(nsImage: icon).resizable().frame(width: 26, height: 26)
            } else {
                Image(systemName: "terminal").frame(width: 26)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text((app?.localizedName ?? user.name) + "  (\(user.pid))").font(.system(size: 13, weight: .semibold))
                Text(user.files.count == 1 ? user.files[0] : "\(user.files[0])  and \(user.files.count - 1) more")
                    .font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                    .help(user.files.prefix(30).joined(separator: "\n"))
            }
            Spacer()
            // Asks the program to quit, so it can still offer to save. Never forced.
            if let app, app.activationPolicy == .regular, user.pid != ProcessInfo.processInfo.processIdentifier {
                Button("Quit") {
                    app.terminate()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { load() }
                }
            }
        }
        .padding(8)
        .background(Color.primary.opacity(0.05))
    }
}

// MARK: - Shelf

@MainActor
enum ShelfWindowController {
    static let id = "shelf"
    private static var monitors: [Any] = []
    private static var pressedAt: NSPoint?

    /// Esc: true when the shelf was open and is closed now.
    static func closeIfOpen() -> Bool {
        guard AuxWindow.isVisible(id) else { return false }
        AuxWindow.hide(id)
        CommanderKeyboardRouter.shared.focusKeyCaptureView()
        return true
    }

    /// A click anywhere else closes the shelf too. Dragging does not: that is how files get on it.
    private static func watchClicks() {
        guard monitors.isEmpty else { return }
        func clicked(_ event: NSEvent) {
            guard AuxWindow.isVisible(id), let window = AuxWindow.window(id) else { return }
            let point = NSEvent.mouseLocation
            if event.type == .leftMouseDown || event.type == .rightMouseDown {
                pressedAt = window.frame.contains(point) ? nil : point
            } else if let start = pressedAt {
                pressedAt = nil
                if hypot(point.x - start.x, point.y - start.y) < 5 { AuxWindow.hide(id) }
            }
        }
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp]
        // In this app and in other apps.
        if let m = NSEvent.addLocalMonitorForEvents(matching: clicks, handler: { clicked($0); return $0 }) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { clicked($0) }) { monitors.append(m) }
    }

    static func show(viewModel: CommanderViewModel) {
        watchClicks()
        viewModel.dropMissingShelfItems()
        AuxWindow.show(id: id, title: "Shelf", size: NSSize(width: 420, height: 380), minSize: NSSize(width: 340, height: 220), floating: true) {
            ShelfView(viewModel: viewModel)
        }
    }
}

struct ShelfView: View {
    @ObservedObject var viewModel: CommanderViewModel

    private func transfer(move: Bool) {
        guard case .localDirectory(let folder) = viewModel.activePanel.activeTab.vfsMode else {
            viewModel.statusBannerMessage = "Open a folder on this Mac or on a drive first"
            return
        }
        viewModel.dropMissingShelfItems()
        guard !viewModel.shelf.isEmpty else { return }
        if move { FileOperationManager.shared.move(viewModel.shelf, to: folder) } else { FileOperationManager.shared.copy(viewModel.shelf, to: folder) }
    }

    var body: some View {
        VStack(spacing: 0) {
            if viewModel.shelf.isEmpty {
                Text("Drop files here, or select them in a panel and press Cmd+Shift+D.\nThen copy or move them together.")
                    .multilineTextAlignment(.center).foregroundColor(.secondary).padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) { ForEach(viewModel.shelf, id: \.self) { row($0) } }
                }
            }
            Divider()
            HStack {
                Button("Copy Here") { transfer(move: false) }
                Button("Move Here") { transfer(move: true) }
                Spacer()
                Button("Clear") { viewModel.removeFromShelf(Set(viewModel.shelf)) }
            }
            .disabled(viewModel.shelf.isEmpty)
            .padding(10)
            .help("\"Here\" is the folder of the active panel. Clearing only empties the list, no file is touched.")
        }
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            let paths = urls.filter(\.isFileURL).map(\.path)
            if !paths.isEmpty { viewModel.addToShelf(paths) }
            return !paths.isEmpty
        }
        .squareControls()
    }

    private func row(_ path: String) -> some View {
        HStack(spacing: 8) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 0) {
                Text((path as NSString).lastPathComponent).font(.system(size: 13)).lineLimit(1).truncationMode(.middle)
                Text(((path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath)
                    .font(.system(size: 10.5)).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 4)
            Button { viewModel.removeFromShelf([path]) } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)) }
                .buttonStyle(.plain)
                .help("Take off the shelf (the file stays)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .onDrag { NSItemProvider(contentsOf: URL(fileURLWithPath: path)) ?? NSItemProvider() }
    }
}
