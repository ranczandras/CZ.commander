import Foundation
import Darwin

// Undo (Cmd+Z) for rename, multi-rename, new folder, copy, move and delete to the Trash.
// Rule: undoing never deletes anything for good and never overwrites. Copies go to the Trash,
// moved items go back only when their old place is free, and what cannot be undone is said.

/// What a copy / move really did, filled in by `TransferEngine` on the transfer thread and read
/// after the job ended (also when it was cancelled or failed).
public final class TransferJournal: @unchecked Sendable {
    struct Created {
        let src: String
        let dst: String
        let isDirectory: Bool
        let size: Int64
        /// Expected date of the copy, nil when dates are not kept.
        let modified: TimeInterval?
        /// Renamed on the same drive: the source is gone already.
        let renamed: Bool
    }

    /// Only the topmost new items: what lies inside a new folder is not listed on its own.
    var created: [Created] = []
    /// Existing targets that made room under a new name.
    var movedAside: [(from: String, to: String)] = []
    /// Existing targets that were overwritten.
    var replaced = 0
    /// Source folders whose content went into a folder that was already there.
    var mergedSources: [String] = []
    var removalStarted = false
    var removalFinished = false

    public init() {}

    func note(_ target: TransferEngine.ResolvedTarget) {
        if target.replaced { replaced += 1 }
        if let aside = target.movedAside { movedAside.append((target.path, aside)) }
    }
}

public enum UndoStep: Sendable {
    case moveBack(current: String, original: String)
    /// A target that had made room for a new file gets its name back (after everything else).
    case giveNameBack(current: String, original: String)
    case trashCopy(path: String, isDirectory: Bool, size: Int64, modified: TimeInterval?)
    case restoreFromTrash(trashed: String, original: String)
    case removeEmptyFolder(String)
    /// A source folder the move removed.
    case recreateFolder(String)
    case renameBatch([(old: String, new: String)])

    var paths: [String] {
        switch self {
        case .moveBack(let a, let b), .giveNameBack(let a, let b), .restoreFromTrash(let a, let b): return [a, b]
        case .trashCopy(let p, _, _, _), .removeEmptyFolder(let p), .recreateFolder(let p): return [p]
        case .renameBatch(let pairs): return pairs.first.map { [$0.new] } ?? []
        }
    }
}

/// One operation that Cmd+Z takes back.
public struct UndoRecord: Identifiable, Sendable {
    public let id = UUID()
    /// "Copy 3 items to ~/Desktop"
    public let title: String
    /// In the order they happened.
    public var steps: [UndoStep]
    /// What of the operation cannot be taken back.
    public var note: String?

    public init(title: String, steps: [UndoStep], note: String? = nil) {
        self.title = title
        self.steps = steps
        self.note = note
    }

    /// For a finished, cancelled or failed copy / move. Nil when it changed nothing.
    public init?(title: String, journal: TransferJournal, isMove: Bool) {
        var steps: [UndoStep] = journal.movedAside.map { .giveNameBack(current: $0.to, original: $0.from) }
        var stuck = 0
        if isMove && journal.removalFinished { steps += journal.mergedSources.map { .recreateFolder($0) } }
        for item in journal.created {
            if item.renamed || (isMove && journal.removalFinished) {
                steps.append(.moveBack(current: item.dst, original: item.src))
            } else if isMove && journal.removalStarted {
                stuck += 1  // some originals are gone, some are not: leave both sides alone
            } else {
                steps.append(.trashCopy(path: item.dst, isDirectory: item.isDirectory, size: item.size, modified: item.modified))
            }
        }
        var notes: [String] = []
        if journal.replaced > 0 { notes.append("\(journal.replaced) overwritten file(s) cannot be brought back.") }
        if stuck > 0 { notes.append("\(stuck) item(s) were moved only partly and stay where they are.") }
        guard !steps.isEmpty || !notes.isEmpty else { return nil }
        self.init(title: title, steps: steps, note: notes.isEmpty ? nil : notes.joined(separator: " "))
    }

    /// Moving back to another drive copies data: worth showing the progress dialog.
    public var copiesBetweenDrives: Bool {
        for case .moveBack(let current, let original) in steps {
            return TransferEngine.device(of: current) != UndoEngine.deviceOfNearestFolder(original)
        }
        return false
    }
}

public struct UndoResult: Sendable {
    public var undone = 0
    /// One line per item that was left alone, with the reason.
    public var problems: [String] = []
}

/// A drive the undo needs is not there: nothing was touched, the record can be used later.
public struct UndoDriveMissingError: LocalizedError {
    public let drive: String
    public var errorDescription: String? { "Connect \"\(drive)\" first, then undo again." }
}

public enum UndoEngine {

    /// Takes the operation back. Throws when nothing was changed and it can be tried again
    /// (drive missing, moving back between drives cancelled or failed).
    public static func run(_ record: UndoRecord, control: TransferControl? = nil,
                           progress: ((FileOperationProgress) -> Void)? = nil) throws -> UndoResult {
        if let drive = missingDrive(record.steps) { throw UndoDriveMissingError(drive: drive) }
        var result = UndoResult()

        for case .recreateFolder(let path) in record.steps.sorted(by: { ($0.paths.first ?? "").count < ($1.paths.first ?? "").count })
        where !exists(path) {
            mkdir(path, 0o755)
        }

        // Between drives: all in one job, first, so a cancel leaves everything as it was.
        var other: [UndoStep] = []
        var betweenDrives: [(current: String, original: String)] = []
        for step in record.steps.reversed() {
            if case .moveBack(let current, let original) = step, exists(current),
               let there = deviceOfNearestFolder(original), TransferEngine.device(of: current) != there {
                if let problem = blocked(original) {
                    result.problems.append(problem)
                } else {
                    betweenDrives.append((current, original))
                }
            } else {
                other.append(step)
            }
        }
        if !betweenDrives.isEmpty {
            try TransferEngine.moveBack(betweenDrives, control: control, progress: progress)
            result.undone += betweenDrives.count
        }

        var last: [UndoStep] = []
        for step in other {
            if case .giveNameBack = step { last.append(step) } else { apply(step, &result) }
        }
        for step in last { apply(step, &result) }
        return result
    }

    private static func apply(_ step: UndoStep, _ result: inout UndoResult) {
        let fm = FileManager.default
        func name(_ path: String) -> String { "\"" + (path as NSString).lastPathComponent + "\"" }
        func move(_ from: String, _ to: String, gone: String) {
            guard exists(from) else { result.problems.append("\(name(from)) \(gone)"); return }
            // Only the spelling changed (letter case): the old name "exists", it is the item itself.
            if TransferEngine.isSameItem(from, to) {
                if Darwin.rename(from, to) == 0 { result.undone += 1 } else {
                    result.problems.append("\(name(from)): \(String(cString: strerror(errno)))")
                }
                return
            }
            if let problem = blocked(to) { result.problems.append(problem); return }
            do {
                try fm.moveItem(atPath: from, toPath: to)  // refuses an existing target
                result.undone += 1
            } catch {
                result.problems.append("\(name(from)): \(error.localizedDescription)")
            }
        }
        switch step {
        case .moveBack(let current, let original), .giveNameBack(let current, let original):
            move(current, original, gone: "is no longer there.")
        case .restoreFromTrash(let trashed, let original):
            move(trashed, original, gone: "is no longer in the Trash.")
        case .trashCopy(let path, let isDirectory, let size, let modified):
            var st = stat()
            guard lstat(path, &st) == 0 else { return }  // removed meanwhile: nothing left to undo
            let dirNow = (st.st_mode & S_IFMT) == S_IFDIR
            // 2 s: FAT and some servers store dates that coarsely.
            let sameDate = modified.map { abs($0 - TimeInterval(st.st_mtimespec.tv_sec)) <= 2 } ?? true
            guard dirNow == isDirectory, isDirectory || (Int64(st.st_size) == size && sameDate) else {
                result.problems.append("\(name(path)) was changed since, so it stays.")
                return
            }
            do {
                try FileSystemEngine.deleteItems(atPaths: [path], moveToTrash: true)
                result.undone += 1
            } catch {
                result.problems.append(error.localizedDescription)
            }
        case .removeEmptyFolder(let path):
            guard exists(path) else { return }
            if rmdir(path) == 0 { result.undone += 1 } else {
                result.problems.append(errno == ENOTEMPTY ? "\(name(path)) is not empty, so it stays."
                                                         : "\(name(path)): \(String(cString: strerror(errno)))")
            }
        case .recreateFolder:
            break  // done at the start
        case .renameBatch(let pairs):
            let there = pairs.filter { exists($0.new) }
            if there.count < pairs.count { result.problems.append("\(pairs.count - there.count) renamed file(s) are no longer there.") }
            guard !there.isEmpty else { return }
            do {
                try MultiRenameEngine.undoRename(batch: MultiRenameBatchRecord(timestamp: Date(), operations: there.map { ($0.old, $0.new) }))
                result.undone += there.count
            } catch {
                result.problems.append(error.localizedDescription)
            }
        }
    }

    // MARK: Helpers

    static func exists(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }

    /// Why nothing can be put at `path`, nil when it is free.
    private static func blocked(_ path: String) -> String? {
        let name = (path as NSString).lastPathComponent
        if exists(path) { return "\"\(name)\": there is another item with this name in the old place." }
        let folder = (path as NSString).deletingLastPathComponent
        return exists(folder) ? nil : "\"\(name)\": the folder \"\(folder)\" no longer exists."
    }

    static func deviceOfNearestFolder(_ path: String) -> dev_t? {
        var folder = (path as NSString).deletingLastPathComponent
        while folder != "/" && !folder.isEmpty {
            var st = stat()
            if stat(folder, &st) == 0 { return st.st_dev }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return TransferEngine.device(of: "/")
    }

    private static func missingDrive(_ steps: [UndoStep]) -> String? {
        var seen: Set<String> = []
        for step in steps {
            for path in step.paths where path.hasPrefix("/Volumes/") {
                let drive = String(path.dropFirst("/Volumes/".count).prefix { $0 != "/" })
                if seen.insert(drive).inserted, !exists("/Volumes/" + drive) { return drive }
            }
        }
        return nil
    }
}
