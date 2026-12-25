import SwiftUI
import AppKit
import CZCommanderCore

// Total Commander style progress for copy (F5), move (F6) and unpack (Alt+F9): what is being
// copied from where to where, a bar for the current file and one for the whole job, speed,
// elapsed and remaining time, Pause / Background / Cancel. Jobs run one after the other on a
// background thread; "Background" hides the dialog and a toolbar indicator brings it back.

@MainActor
final class FileOperationManager: ObservableObject {
    static let shared = FileOperationManager()

    enum Kind {
        case copy(sources: [String], destination: String, options: FileOperationOptions)
        case move(sources: [String], destination: String, options: FileOperationOptions)
        case unpack(archives: [String], destination: String, alwaysFolder: Bool, password: String? = nil)
        case extract(archive: String, entries: [String], destination: String, password: String? = nil)
        /// Dropbox -> Mac. `deleteAfter`: F6 (moves Dropbox items to Dropbox's deleted files).
        case dropboxDownload(items: [DropboxEntry], destination: String, deleteAfter: Bool, openAfter: Bool)
        /// Mac -> Dropbox. `trashAfter`: F6 (local originals go to the Trash).
        case dropboxUpload(paths: [String], destination: DropboxLocation, options: FileOperationOptions, trashAfter: Bool)
        /// Inside Dropbox, done by the server.
        case dropboxServer(items: [DropboxEntry], destination: DropboxLocation, isMove: Bool)
        /// Cmd+Z.
        case undo(UndoRecord)
    }

    struct Job: Identifiable {
        let id = UUID()
        let kind: Kind
        let title: String
        /// Called on the main thread when the job ends (file promises wait for it).
        var onFinish: ((Outcome) -> Void)? = nil
    }

    enum Outcome: Equatable {
        case running
        case finished
        case cancelled
        case failed(String)
        /// An encrypted archive: the dialog asks for the password and runs the job again.
        case needsPassword(archive: String, wrong: Bool)
    }

    private var passwordJob: Job?

    /// Runs the job that stopped for a password again, with `password`.
    func retry(withPassword password: String) {
        guard let job = passwordJob else { return }
        passwordJob = nil
        let kind: Kind
        switch job.kind {
        case .unpack(let a, let d, let f, _): kind = .unpack(archives: a, destination: d, alwaysFolder: f, password: password)
        case .extract(let a, let e, let d, _): kind = .extract(archive: a, entries: e, destination: d, password: password)
        default: return
        }
        run(Job(kind: kind, title: job.title, onFinish: job.onFinish), showDialog: true)
    }

    func cancelPasswordRequest() {
        passwordJob = nil
        outcome = .running
        hideDialog()
        if let next = queued.first {
            queued.removeFirst()
            run(next, showDialog: false)
        }
    }

    @Published private(set) var current: Job? = nil
    @Published private(set) var progress = FileOperationProgress()
    @Published private(set) var outcome: Outcome = .running
    @Published private(set) var isPaused = false
    @Published private(set) var queued: [Job] = []
    /// Transfers waiting for OK in the confirmation dialog (first one shown).
    @Published var pendingTransfers: [PendingTransfer] = []
    var pendingTransfer: PendingTransfer? { pendingTransfers.first }
    /// A target that exists; the job waits until `answer(_:)` is called.
    @Published private(set) var pendingConflict: TransferConflict? = nil
    /// Hand-over between the UI (writes) and the waiting transfer thread (reads).
    final class AnswerBox: @unchecked Sendable {
        let lock = NSLock()
        var value: TransferConflictDecision = .skip
        let signal = DispatchSemaphore(value: 0)
    }
    nonisolated let answerBox = AnswerBox()

    private var control = TransferControl()
    weak var viewModel: CommanderViewModel?

    var isBusy: Bool { current != nil }

    // MARK: Start

    func copy(_ sources: [String], to destination: String, options: FileOperationOptions = FileOperationOptions(overwritePolicy: .ask),
              background: Bool = false) {
        enqueue(Job(kind: .copy(sources: sources, destination: destination, options: options),
                    title: "Copy " + Self.countText(sources) + " to " + Self.short(destination)), background: background)
    }

    func move(_ sources: [String], to destination: String, options: FileOperationOptions = FileOperationOptions(overwritePolicy: .ask),
              background: Bool = false) {
        enqueue(Job(kind: .move(sources: sources, destination: destination, options: options),
                    title: "Move " + Self.countText(sources) + " to " + Self.short(destination)), background: background)
    }

    /// Takes `record` back. One operation at a time: undoing while something is being copied
    /// could pull files away from under it.
    func undo(_ record: UndoRecord) {
        let vm = viewModel ?? CommanderViewModel.shared
        guard current == nil, queued.isEmpty, outcome == .running else {
            vm.statusBannerMessage = "Undo is available when the running operation has finished"
            return
        }
        vm.forgetUndo(record.id)
        run(Job(kind: .undo(record), title: "Undo " + record.title), showDialog: record.copiesBetweenDrives)
    }

    func unpack(_ archives: [String], to destination: String, alwaysFolder: Bool) {
        enqueue(Job(kind: .unpack(archives: archives, destination: destination, alwaysFolder: alwaysFolder),
                    title: "Unpack " + Self.countText(archives) + " to " + Self.short(destination)), background: false)
    }

    func extract(from archive: String, entries: [String], to destination: String) {
        enqueue(Job(kind: .extract(archive: archive, entries: entries, destination: destination),
                    title: "Unpack \(entries.count) item(s) to " + Self.short(destination)), background: false)
    }

    func dropbox(_ kind: Kind, title: String, background: Bool = false, onFinish: ((Outcome) -> Void)? = nil) {
        enqueue(Job(kind: kind, title: title, onFinish: onFinish), background: background)
    }

    private func enqueue(_ job: Job, background: Bool) {
        // A failed job's error or a password question still on screen (outcome not .running) holds
        // the queue: starting now would wipe that panel and strand the job waiting for its password.
        if current == nil && outcome == .running {
            run(job, showDialog: !background)
        } else {
            queued.append(job)
            if !background { showDialog() }
        }
    }

    // MARK: Controls

    func togglePause() {
        guard current != nil, outcome == .running else { return }
        if isPaused { control.resume() } else { control.pause() }
        isPaused.toggle()
    }

    func cancel() {
        if pendingConflict != nil { answer(.cancel) }
        control.cancel()
        isPaused = false
    }

    /// The user's choice in the "File exists" panel.
    func answer(_ decision: TransferConflictDecision) {
        guard pendingConflict != nil else { return }
        answerBox.lock.withLock { answerBox.value = decision }
        pendingConflict = nil
        answerBox.signal.signal()
    }

    /// Called on the transfer thread: shows the question and blocks until it is answered.
    nonisolated static func ask(_ conflict: TransferConflict, box: AnswerBox) -> TransferConflictDecision {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let m = FileOperationManager.shared
                m.pendingConflict = conflict
                m.showDialog()
            }
        }
        box.signal.wait()
        return box.lock.withLock { box.value }
    }

    func cancelQueued(_ id: UUID) {
        queued.removeAll { $0.id == id }
    }

    /// The progress dialog is its own movable window that floats above the main window.
    func showDialog() {
        let vm = viewModel ?? CommanderViewModel.shared
        AuxWindow.closeHandlers[Self.windowID] = { FileOperationManager.shared.closeRequested() }
        AuxWindow.show(id: Self.windowID, title: "File Operation", size: NSSize(width: 640, height: 330),
                       minSize: NSSize(width: 560, height: 260), floating: true) {
            FileOperationProgressView(viewModel: vm)
        }
    }

    /// Snapshot hook only: shows the window with four parallel Dropbox files in flight.
    func showLanePreview() {
        var p = FileOperationProgress(currentFileName: "4 files at once", processedFiles: 12, totalFiles: 40,
                                      processedBytes: 9_800_000_000, totalBytes: 31_000_000_000, bytesPerSecond: 96_000_000)
        p.currentSourcePath = "Dropbox/Footage/Day 2/A001_C004.mov"
        p.currentDestinationPath = "/Volumes/RAID/Footage/Day 2/A001_C004.mov"
        p.elapsedSeconds = 104
        p.lanes = [
            TransferLane(id: 0, name: "A001_C004.mov", bytes: 1_700_000_000, total: 2_100_000_000, bytesPerSecond: 26_000_000),
            TransferLane(id: 1, name: "A001_C005.mov", bytes: 640_000_000, total: 1_900_000_000, bytesPerSecond: 24_500_000),
            TransferLane(id: 2, name: "A001_C006.mov", bytes: 210_000_000, total: 2_400_000_000, bytesPerSecond: 23_100_000),
            TransferLane(id: 3, name: "Sound_Day2_Take14.wav", bytes: 40_000_000, total: 380_000_000, bytesPerSecond: 22_400_000),
        ]
        progress = p
        current = Job(kind: .copy(sources: [], destination: "", options: FileOperationOptions()), title: "Download 40 items from Dropbox")
        showDialog()
    }

    /// Grows the progress window so every parallel lane fits (never shrinks a window the user made bigger).
    static func fitDialog(lanes: Int) {
        guard let window = AuxWindow.window(windowID), lanes > 1 else { return }
        let needed = CGFloat(330 + (lanes - 1) * 34)
        var frame = window.frame
        guard frame.height < needed else { return }
        frame.origin.y -= needed - frame.height
        frame.size.height = needed
        window.setFrame(frame, display: true)
    }

    /// "Background": hides the window, the job keeps running (toolbar indicator brings it back).
    func hideDialog() {
        AuxWindow.hide(Self.windowID)
    }

    static let windowID = "fileop"

    /// Closes the dialog after a failed job was looked at, and goes on with the queue.
    func dismissResult() {
        guard current == nil else { hideDialog(); return }
        outcome = .running
        if let next = queued.first {
            queued.removeFirst()
            run(next, showDialog: true)
        } else {
            hideDialog()
        }
    }

    /// Esc or the title bar's close button: a running job goes to the background; a finished
    /// one (error shown, password asked) is dismissed so the queue does not get stuck.
    func closeRequested() {
        if case .needsPassword = outcome, current == nil {
            cancelPasswordRequest()
        } else if current == nil {
            dismissResult()
        } else {
            hideDialog()
        }
    }

    // MARK: Run

    private func run(_ job: Job, showDialog show: Bool) {
        current = job
        outcome = .running
        isPaused = false
        progress = FileOperationProgress()
        progress.isScanning = true
        control = TransferControl()
        let box = answerBox
        control.conflictResolver = { conflict in FileOperationManager.ask(conflict, box: box) }
        let control = self.control
        if show { showDialog() }

        let report: @Sendable (FileOperationProgress) -> Void = { p in
            DispatchQueue.main.async {
                let m = FileOperationManager.shared
                if m.current?.id == job.id { m.progress = p }
            }
        }
        let kind = job.kind
        Task.detached(priority: .userInitiated) {
            var result: Outcome = .finished
            let journal = TransferJournal()
            var undone: UndoResult?
            do {
                switch kind {
                case .copy(let sources, let destination, let options):
                    try TransferEngine.copyOrMove(sources: sources, to: destination, isMove: false, options: options,
                                                  control: control, journal: journal, progress: report)
                case .move(let sources, let destination, let options):
                    try TransferEngine.copyOrMove(sources: sources, to: destination, isMove: true, options: options,
                                                  control: control, journal: journal, progress: report)
                case .unpack(let archives, let destination, let alwaysFolder, let password):
                    for archive in archives {
                        try ArchiveEngine.unpackArchive(archivePath: archive, toDirectory: destination,
                                                        unpackEachToSeparateSubdir: alwaysFolder, password: password,
                                                        control: control, progress: report)
                    }
                case .extract(let archive, let entries, let destination, let password):
                    try ArchiveEngine.unpackArchive(archivePath: archive, toDirectory: destination, specificEntries: entries,
                                                    password: password, control: control, progress: report)
                case .dropboxDownload(let items, let destination, let deleteAfter, let openAfter):
                    let transferOutcome = DropboxTransferOutcome()
                    let paths = try await DropboxTransfer.download(items, to: destination,
                                                                   options: FileOperationOptions(overwritePolicy: openAfter ? .overwriteAll : .ask),
                                                                   control: control, outcome: transferOutcome, progress: report)
                    if deleteAfter {
                        // A move removes only what arrived completely: skipped files stay in Dropbox.
                        for item in items where transferOutcome.isComplete(item.name) {
                            try await DropboxClient.shared.delete(item.location)
                        }
                    }
                    if openAfter, let first = paths.first {
                        await MainActor.run { _ = NSWorkspace.shared.open(URL(fileURLWithPath: first)) }
                    }
                case .dropboxUpload(let paths, let destination, let options, let trashAfter):
                    let transferOutcome = DropboxTransferOutcome()
                    try await DropboxTransfer.upload(paths, to: destination, options: options, control: control,
                                                     outcome: transferOutcome, progress: report)
                    if trashAfter {
                        // Only originals that were uploaded completely go to the Trash.
                        for p in paths where transferOutcome.isComplete(p) {
                            try FileManager.default.trashItem(at: URL(fileURLWithPath: p), resultingItemURL: nil)
                        }
                    }
                case .dropboxServer(let items, let destination, let isMove):
                    try await DropboxTransfer.copyWithinDropbox(items, to: destination, isMove: isMove, control: control, progress: report)
                case .undo(let record):
                    undone = try UndoEngine.run(record, control: control, progress: report)
                }
            } catch is TransferCancelledError {
                result = .cancelled
            } catch let e as ArchivePasswordError where !e.unsupported {
                result = .needsPassword(archive: e.archivePath, wrong: e.wrongPassword)
            } catch {
                result = .failed(error.localizedDescription)
            }
            let final = result
            let undoOutcome = undone
            await MainActor.run {
                let m = FileOperationManager.shared
                m.updateUndo(after: job, journal: journal)
                m.finish(job, outcome: final, undone: undoOutcome)
            }
        }
    }

    /// Puts a finished (or stopped halfway) copy / move on the Cmd+Z list.
    private func updateUndo(after job: Job, journal: TransferJournal) {
        let vm = viewModel ?? CommanderViewModel.shared
        let isMove: Bool
        switch job.kind {
        case .copy: isMove = false
        case .move: isMove = true
        default: return
        }
        if let record = UndoRecord(title: job.title, journal: journal, isMove: isMove) { vm.recordUndo(record) }
    }

    /// Returns what the dialog has to show: items that were left alone, or nil.
    private func undoReport(_ record: UndoRecord, _ undone: UndoResult?) -> String? {
        let vm = viewModel ?? CommanderViewModel.shared
        guard let undone else {
            vm.recordUndo(record)  // cancelled or failed before anything changed: try again later
            return nil
        }
        var lines = undone.problems
        if let note = record.note { lines.append(note) }
        guard !lines.isEmpty else { return nil }
        let shown = lines.prefix(8).joined(separator: "\n") + (lines.count > 8 ? "\n… and \(lines.count - 8) more" : "")
        return "\(undone.undone) item(s) undone. Left as they are:\n" + shown
    }

    private func finish(_ job: Job, outcome jobResult: Outcome, undone: UndoResult? = nil) {
        guard current?.id == job.id else { return }
        var result = jobResult
        if case .undo(let record) = job.kind, let text = undoReport(record, undone) { result = .failed(text) }
        job.onFinish?(result)
        let vm = viewModel ?? CommanderViewModel.shared
        vm.activePanel.activeTab.selectedItemIDs.removeAll()
        DropboxPanelCache.shared.invalidateAll()
        // Moved off the shelf's old places.
        if case .move(let sources, _, _) = job.kind, !vm.shelf.isEmpty {
            vm.removeFromShelf(Set(sources.filter { !FileManager.default.fileExists(atPath: $0) }))
        }
        vm.leftPanel.reload()
        vm.rightPanel.reload()
        current = nil
        isPaused = false
        outcome = result
        switch result {
        case .failed:
            // Keep the dialog (or reopen it) so the error is seen.
            showDialog()
            return
        case .needsPassword:
            passwordJob = job
            showDialog()
            return
        case .cancelled:
            vm.statusBannerMessage = job.title + ": cancelled"
        case .finished, .running:
            if case .undo = job.kind {
                vm.statusBannerMessage = job.title + ": done"
                break
            }
            let p = progress
            let copied = max(0, p.processedFiles - p.skippedFiles)
            vm.statusBannerMessage = job.title + ": done – \(copied) file(s) copied"
                + (p.skippedFiles > 0 ? ", \(p.skippedFiles) skipped (already there)" : "")
        }
        if let next = queued.first {
            queued.removeFirst()
            run(next, showDialog: AuxWindow.isVisible(Self.windowID))
        } else {
            outcome = .running
            hideDialog()
        }
    }

    // MARK: Text helpers

    static func countText(_ paths: [String]) -> String {
        paths.count == 1 ? "\"" + (paths[0] as NSString).lastPathComponent + "\"" : "\(paths.count) items"
    }

    static func short(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    static func duration(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite else { return "--:--" }
        let s = Int(seconds.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
                         : String(format: "%02d:%02d", s / 60, s % 60)
    }

    static func speed(_ bytesPerSecond: Double) -> String {
        bytesPerSecond > 0 ? FileItem.formatByteCount(Int64(bytesPerSecond)) + "/s" : "–"
    }
}

// MARK: - Dialog

struct FileOperationProgressView: View {
    @ObservedObject var viewModel: CommanderViewModel
    @ObservedObject private var manager = FileOperationManager.shared

    private func size(_ b: Int64) -> String { FileItem.formatByteCount(b) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .bold))
                Text(manager.current?.title ?? lastTitle)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if manager.isPaused {
                    Text("PAUSED")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.orange)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .overlay(Rectangle().stroke(Color.orange, lineWidth: 1))
                }
            }

            if let conflict = manager.pendingConflict {
                conflictPanel(conflict)
            } else if case .needsPassword(let archive, let wrong) = manager.outcome, manager.current == nil {
                passwordPanel(archive: archive, wrong: wrong)
            } else if case .failed(let message) = manager.outcome, manager.current == nil {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.red)
                    Text(message)
                        .font(.system(size: 12))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Rectangle().fill(Color.red.opacity(0.08)))
                .overlay(Rectangle().stroke(Color.red.opacity(0.5), lineWidth: 1))
                HStack {
                    Spacer()
                    Button("Close") { manager.dismissResult() }
                        .keyboardShortcut(.defaultAction)
                }
            } else {
                details
                buttons
            }

            if !manager.queued.isEmpty {
                Divider()
                Text("Queued (\(manager.queued.count))")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundColor(.secondary)
                ForEach(manager.queued) { job in
                    HStack {
                        Text(job.title).font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button { manager.cancelQueued(job.id) } label: { Image(systemName: "xmark") }
                            .buttonStyle(.plain)
                            .help("Remove from the queue")
                    }
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onExitCommand { manager.closeRequested() }
    }

    @State private var lastTitle = ""

    // MARK: Password

    @State private var password = ""

    private func passwordPanel(archive: String, wrong: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "lock.fill").foregroundColor(.orange)
                Text(wrong ? "Wrong password, try again" : "Password required")
                    .font(.system(size: 13, weight: .bold))
            }
            Text((archive as NSString).lastPathComponent + " is encrypted.")
                .font(.system(size: 12))
            SecureField("Password", text: $password)
                .textFieldStyle(SquareTextFieldStyle())
                .onSubmit { submitPassword() }
            HStack {
                Spacer()
                Button("Cancel") {
                    password = ""
                    manager.cancelPasswordRequest()
                }
                .keyboardShortcut(.cancelAction)
                Button("Unpack") { submitPassword() }
                    .buttonStyle(SquareProminentButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(password.isEmpty)
            }
        }
        .padding(10)
        .background(Rectangle().fill(Color.orange.opacity(0.08)))
        .overlay(Rectangle().stroke(Color.orange.opacity(0.5), lineWidth: 1))
    }

    private func submitPassword() {
        guard !password.isEmpty else { return }
        let pw = password
        password = ""  // never kept after use
        manager.retry(withPassword: pw)
    }

    // MARK: File exists

    private func conflictPanel(_ c: TransferConflict) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                Text("File exists").font(.system(size: 13, weight: .bold))
            }
            Text(c.sourceName).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.middle)
            conflictRow("Overwrite:", c.targetPath, c.targetSize, c.targetDate,
                        newer: (c.targetDate ?? .distantPast) > (c.sourceDate ?? .distantPast))
            conflictRow("With:", c.sourcePath, c.sourceSize, c.sourceDate,
                        newer: (c.sourceDate ?? .distantPast) > (c.targetDate ?? .distantPast))
            HStack(spacing: 6) {
                Button("Overwrite") { manager.answer(.overwrite) }
                    .buttonStyle(SquareProminentButtonStyle())
                    .keyboardShortcut(.defaultAction)
                Button("Overwrite All") { manager.answer(.overwriteAll) }
                Button("Overwrite All Older") { manager.answer(.overwriteAllOlder) }
                    .help("Overwrite only where the target is older than the source, for all files")
                Spacer()
            }
            HStack(spacing: 6) {
                Button("Skip") { manager.answer(.skip) }
                Button("Skip All") { manager.answer(.skipAll) }
                    .help("Skip every file that already exists with the same size; overwrite the ones whose size differs (broken or changed); copy what is missing")
                Button("Rename") { manager.answer(.rename) }
                    .help("Keep both: the copy gets a new name")
                Button("Rename All") { manager.answer(.renameAll) }
                Spacer()
                Button("Cancel") { manager.cancel() }
            }
        }
        .padding(10)
        .background(Rectangle().fill(Color.orange.opacity(0.08)))
        .overlay(Rectangle().stroke(Color.orange.opacity(0.5), lineWidth: 1))
    }

    private static let conflictDate: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    private func conflictRow(_ label: String, _ path: String, _ size: Int64?, _ date: Date?, newer: Bool) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(label).font(.system(size: 11, weight: .semibold)).frame(width: 66, alignment: .leading)
                Text(path).font(.system(size: 10.5, design: .monospaced)).lineLimit(1).truncationMode(.head).help(path)
            }
            HStack(spacing: 10) {
                Spacer().frame(width: 66)
                Text(size.map { FileItem.formatByteCount($0) + " (\($0) bytes)" } ?? "size unknown")
                    .font(.system(size: 10.5, design: .monospaced))
                Text(date.map { Self.conflictDate.string(from: $0) } ?? "")
                    .font(.system(size: 10.5, design: .monospaced))
                if newer { Text("newer").font(.system(size: 9.5, weight: .bold)).foregroundColor(.green) }
            }
            .foregroundColor(.secondary)
        }
    }

    private var icon: String {
        switch manager.current?.kind {
        case .move: return "arrow.right.doc.on.clipboard"
        case .unpack, .extract: return "shippingbox.and.arrow.backward.fill"
        case .dropboxDownload: return "icloud.and.arrow.down"
        case .dropboxUpload: return "icloud.and.arrow.up"
        case .dropboxServer: return "icloud"
        default: return "doc.on.doc.fill"
        }
    }

    private var details: some View {
        let p = manager.progress
        return VStack(alignment: .leading, spacing: 8) {
            if p.isScanning {
                Text("Counting files… \(p.totalFiles) file(s), \(size(p.totalBytes))")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            }
            pathRow("From:", p.currentSourcePath.isEmpty ? p.currentFileName : p.currentSourcePath)
            pathRow("To:", p.currentDestinationPath)

            if !p.lanes.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(p.lanes) { lane in laneRow(lane) }
                }
                .onAppear { FileOperationManager.fitDialog(lanes: p.lanes.count) }
                .onChange(of: p.lanes.count) { _, n in FileOperationManager.fitDialog(lanes: n) }
            } else if p.currentFileTotal > 0 {
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(p.currentFileName).font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(String(format: "%.0f%%", p.currentFileFraction * 100) + "   " + size(p.currentFileBytes) + " / " + size(p.currentFileTotal))
                            .font(.system(size: 11, design: .monospaced))
                    }
                    SquareProgressBar(fraction: p.currentFileFraction)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("Total").font(.system(size: 11, weight: .semibold))
                    Text("file \(min(p.processedFiles + (p.processedFiles < p.totalFiles ? 1 : 0), max(p.totalFiles, 1))) of \(p.totalFiles)")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(String(format: "%.1f%%", p.fractionCompleted * 100) + "   " + size(p.processedBytes) + " / " + size(p.totalBytes))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                }
                SquareProgressBar(fraction: p.fractionCompleted)
                    .frame(height: 14)
            }

            HStack(spacing: 18) {
                stat("Speed", manager.isPaused ? "paused" : FileOperationManager.speed(p.bytesPerSecond))
                stat("Elapsed", FileOperationManager.duration(p.elapsedSeconds))
                stat("Remaining", manager.isPaused ? "--:--" : FileOperationManager.duration(p.remainingSeconds))
            }
        }
        .onAppear { lastTitle = manager.current?.title ?? lastTitle }
    }

    /// One of the files moving in parallel: its own bar, percent and speed.
    private func laneRow(_ lane: TransferLane) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(lane.name).font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(String(format: "%3.0f%%", lane.fraction * 100) + "   " + size(lane.bytes) + " / " + size(lane.total))
                    .font(.system(size: 10.5, design: .monospaced))
                Text(manager.isPaused ? "paused" : FileOperationManager.speed(lane.bytesPerSecond))
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .frame(width: 86, alignment: .trailing)
            }
            SquareProgressBar(fraction: lane.fraction)
        }
    }

    private func pathRow(_ label: String, _ path: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 42, alignment: .leading)
            Text(path.isEmpty ? "–" : path)
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.head)
                .help(path)
        }
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.system(size: 9.5)).foregroundColor(.secondary)
            Text(value).font(.system(size: 13, weight: .semibold, design: .monospaced))
        }
    }

    private var buttons: some View {
        HStack {
            Button("Background") { manager.hideDialog() }
                .help("Hide this window; the job keeps running (the toolbar shows its progress)")
            Spacer()
            Button(manager.isPaused ? "Resume" : "Pause") { manager.togglePause() }
                .disabled(manager.current == nil)
            Button("Cancel") { manager.cancel() }
                .keyboardShortcut(.cancelAction)
                .disabled(manager.current == nil)
        }
    }
}

/// Small toolbar indicator while a job runs in the background; click to show the dialog.
/// Drawn in the theme's toolbar colours like the other toolbar buttons.
struct FileOperationIndicator: View {
    let palette: CommanderThemePalette
    @ObservedObject private var manager = FileOperationManager.shared

    var body: some View {
        if let job = manager.current {
            let fraction = manager.progress.fractionCompleted
            Button {
                manager.showDialog()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: manager.isPaused ? "pause.fill" : "doc.on.doc")
                        .font(.system(size: 10.5, weight: .bold))
                    Text(String(format: "%.0f%%", fraction * 100))
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    ZStack(alignment: .leading) {
                        Rectangle().fill(palette.dividerColor.swiftUIColor.opacity(0.35))
                        GeometryReader { geo in
                            Rectangle()
                                .fill(palette.activeHeaderBackground.swiftUIColor)
                                .frame(width: geo.size.width * min(1, max(0, fraction)))
                        }
                    }
                    .frame(width: 54, height: 7)
                    .overlay(Rectangle().stroke(palette.dividerColor.swiftUIColor, lineWidth: 0.8))
                }
                .fixedSize()
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Rectangle().fill(palette.toolbarBackground.swiftUIColor))
                .overlay(Rectangle().stroke(palette.dividerColor.swiftUIColor, lineWidth: 0.8))
                .foregroundColor(palette.regularFileText.swiftUIColor)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(job.title + (manager.queued.isEmpty ? "" : " (+\(manager.queued.count) queued)") + " – click to show")
        }
    }
}

/// Opens the separate progress window when `.fileOperationProgress` is requested.
struct FileOperationProgressLauncher: View {
    @ObservedObject var viewModel: CommanderViewModel

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .onAppear {
                viewModel.activeSheet = nil
                FileOperationManager.shared.showDialog()
            }
    }
}
