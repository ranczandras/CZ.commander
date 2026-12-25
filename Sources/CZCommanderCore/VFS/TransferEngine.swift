import Foundation
import Darwin

// Copy / move with live progress (Total Commander style): current file, bytes of the current
// file and of the whole job, speed, pause and cancel. Data is copied with copyfile(3), which
// clones on APFS when it can (instant) and reports progress while it copies; folders are
// merged into existing ones, moves on the same volume are renames. Small files are copied several
// at a time (SmallFilePool), big ones one by one.

/// Pause / cancel switch shared between the UI and a running transfer.
public final class TransferControl: @unchecked Sendable {
    private let condition = NSCondition()
    private var cancelled = false
    private var paused = false
    private var stickyPolicy: OverwritePolicy?

    /// Asks the user about an existing target (set by the app; called on the transfer thread and
    /// expected to block until answered). Without it `.ask` overwrites, as before.
    public var conflictResolver: (@Sendable (TransferConflict) -> TransferConflictDecision)?

    public init() {}

    /// Decides what to do with an existing target, asking when the policy is `.ask`. "… All"
    /// answers stick for the rest of the job.
    public func decide(_ conflict: TransferConflict, policy: OverwritePolicy) -> TransferConflictAction {
        condition.lock()
        let effective = stickyPolicy ?? policy
        condition.unlock()
        switch effective {
        case .overwriteAll: return .overwrite
        // "Skip all" keeps what is already there: same size. A different size means a broken or
        // changed file, which is overwritten.
        case .skipAll: return Self.identicalAction(conflict)
        case .autoRenameSource: return .renameCopy
        case .autoRenameTarget: return .renameExisting
        case .overwriteOlder: return Self.olderAction(conflict)
        case .ask:
            guard let resolver = conflictResolver else { return .overwrite }
            let answer = resolver(conflict)
            func stick(_ p: OverwritePolicy) { condition.lock(); stickyPolicy = p; condition.unlock() }
            switch answer {
            case .overwrite: return .overwrite
            case .overwriteAll: stick(.overwriteAll); return .overwrite
            case .overwriteAllOlder: stick(.overwriteOlder); return Self.olderAction(conflict)
            case .skip: return .skip
            case .skipAll: stick(.skipAll); return Self.identicalAction(conflict)
            case .rename: return .renameCopy
            case .renameAll: stick(.autoRenameSource); return .renameCopy
            case .cancel: cancel(); return .cancel
            }
        }
    }

    /// The policy in force, after a possible "… All" answer.
    func effectivePolicy(_ policy: OverwritePolicy) -> OverwritePolicy {
        condition.lock(); defer { condition.unlock() }
        return stickyPolicy ?? policy
    }

    /// Skip when both sizes match, overwrite otherwise (a broken or changed copy).
    static func identicalAction(_ c: TransferConflict) -> TransferConflictAction {
        guard let s = c.sourceSize, let t = c.targetSize else { return .overwrite }
        return s == t ? .skip : .overwrite
    }

    /// Overwrite only when the source is newer than the target.
    static func olderAction(_ c: TransferConflict) -> TransferConflictAction {
        guard let s = c.sourceDate, let t = c.targetDate else { return .overwrite }
        return s > t.addingTimeInterval(1) ? .overwrite : .skip
    }

    public var isCancelled: Bool {
        condition.lock(); defer { condition.unlock() }
        return cancelled
    }

    public var isPaused: Bool {
        condition.lock(); defer { condition.unlock() }
        return paused
    }

    public func cancel() {
        condition.lock()
        cancelled = true
        paused = false
        condition.broadcast()
        condition.unlock()
    }

    public func pause() {
        condition.lock(); paused = true; condition.unlock()
    }

    public func resume() {
        condition.lock()
        paused = false
        condition.broadcast()
        condition.unlock()
    }

    /// Waits while paused. Returns false when the transfer was cancelled.
    /// Async variant for Swift-concurrency code: waits by sleeping, so a paused Dropbox job does
    /// not hold cooperative threads (several paused jobs would stall every other task).
    public func waitWhilePaused() async -> Bool {
        while isPaused && !isCancelled {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return !isCancelled
    }

    public func checkpoint() -> Bool {
        condition.lock()
        while paused && !cancelled { condition.wait() }
        let ok = !cancelled
        condition.unlock()
        return ok
    }
}

public struct TransferCancelledError: LocalizedError, Sendable {
    public init() {}
    public var errorDescription: String? { "Cancelled." }
}

/// Speed over the last few seconds (a plain average would hide stalls and bursts).
final class TransferSpeedMeter {
    private var samples: [(time: TimeInterval, bytes: Int64)] = []
    private let window: TimeInterval

    init(window: TimeInterval = 3) { self.window = window }

    func add(bytes: Int64, at time: TimeInterval) -> Double {
        samples.append((time, bytes))
        while let first = samples.first, time - first.time > window, samples.count > 2 { samples.removeFirst() }
        guard let first = samples.first, let last = samples.last, last.time - first.time > 0.05 else { return 0 }
        return Double(last.bytes - first.bytes) / (last.time - first.time)
    }
}

/// Collects progress from the copy loop and hands it out at most ~10 times a second.
final class TransferReporter {
    let handler: ((FileOperationProgress) -> Void)?
    var progress = FileOperationProgress()
    private let start = ProcessInfo.processInfo.systemUptime
    private var lastEmit: TimeInterval = 0
    private let meter = TransferSpeedMeter()
    private var pausedTotal: TimeInterval = 0
    private var pausedSince: TimeInterval?

    init(handler: ((FileOperationProgress) -> Void)?) { self.handler = handler }

    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func notePaused(_ isPaused: Bool) {
        if isPaused, pausedSince == nil { pausedSince = now }
        if !isPaused, let since = pausedSince { pausedTotal += now - since; pausedSince = nil }
    }

    func emit(force: Bool = false) {
        guard let handler else { return }
        let t = now
        guard force || t - lastEmit >= 0.1 else { return }
        lastEmit = t
        progress.elapsedSeconds = max(0, t - start - pausedTotal)
        progress.bytesPerSecond = meter.add(bytes: progress.processedBytes, at: t)
        handler(progress)
    }
}

public enum TransferEngine {

    /// A real folder (symlinks are not followed).
    static func isDirectory(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    // copyfile.h values (defined here: several are macros Swift does not import).
    static let cfACL: UInt32 = 1 << 0
    static let cfStat: UInt32 = 1 << 1
    static let cfXattr: UInt32 = 1 << 2
    static let cfData: UInt32 = 1 << 3
    static let cfMetadata: UInt32 = cfACL | cfStat | cfXattr
    static let cfExcl: UInt32 = 1 << 17
    static let cfNoFollowSrc: UInt32 = 1 << 18
    static let cfClone: UInt32 = 1 << 24
    static let stateStatusCB: UInt32 = 6
    static let stateStatusCtx: UInt32 = 7
    static let stateCopied: UInt32 = 8
    static let stateWasCloned: UInt32 = 10
    static let whatCopyData: Int32 = 4
    static let stageError: Int32 = 3
    static let stageProgress: Int32 = 4
    static let resultContinue: Int32 = 0
    static let resultQuit: Int32 = 2

    /// Copies or moves `sources` into `destDir`. Returns the top-level destination paths.
    @discardableResult
    public static func copyOrMove(
        sources: [String],
        to destDir: String,
        isMove: Bool,
        options: FileOperationOptions = FileOperationOptions(),
        control: TransferControl? = nil,
        journal: TransferJournal? = nil,
        progress: ((FileOperationProgress) -> Void)? = nil
    ) throws -> [String] {
        let fm = FileManager.default
        if !fm.fileExists(atPath: destDir) {
            try fm.createDirectory(atPath: destDir, withIntermediateDirectories: true)
        }
        let reporter = TransferReporter(handler: progress)
        let destDevice = device(of: destDir)

        // 1. Decide per top-level item: same-volume move = rename, everything else = copy.
        var tops: [Top] = []
        var created: [String] = []
        // A folder cannot go into itself or one of its own subfolders (it would copy forever).
        // Compared by file identity (device + inode), not by spelling: on a case-insensitive volume or
        // through a symlinked folder the same folder can be written in several ways.
        let destStd = (destDir as NSString).standardizingPath + "/"
        if let inside = sources.first(where: {
            destStd.hasPrefix(($0 as NSString).standardizingPath + "/") || (isDirectory($0) && isInside(destDir, folder: $0))
        }) {
            throw NSError(domain: "CZCommander", code: 22, userInfo: [NSLocalizedDescriptionKey:
                "\"\((inside as NSString).lastPathComponent)\" cannot be copied or moved into itself."])
        }
        for src in sources {
            let name = FileSystemEngine.transformFileName((src as NSString).lastPathComponent, withMask: options.targetMask)
            var dst = (destDir as NSString).appendingPathComponent(name)
            if (src as NSString).standardizingPath == (dst as NSString).standardizingPath
                || (isSameItem(src, dst) && src.precomposedStringWithCanonicalMapping == dst.precomposedStringWithCanonicalMapping) {
                if isMove { created.append(dst); continue }
                dst = FileSystemEngine.uniqueFilePath(for: dst)
            }
            // Same-volume move = rename, except a folder onto an existing folder: that is merged
            // (like a copy), never replaced, so files only in the target stay.
            var rename = isMove && device(of: src) == destDevice && destDevice != nil
            if rename && isDirectory(src) && isDirectory(dst) && !isSameItem(src, dst) { rename = false }
            tops.append(Top(src: src, dst: dst, rename: rename))
        }
        created += try run(tops, tuningPaths: [destDir] + sources.prefix(1), isMove: isMove, options: options,
                           control: control, journal: journal, reporter: reporter)
        return created
    }

    private struct Top { let src: String; var dst: String; let rename: Bool }

    /// Undo of a move between drives: every item goes back to exactly its old path. Nothing is
    /// overwritten; when it fails or is cancelled, what had arrived goes to the Trash and the
    /// items stay where they are.
    static func moveBack(_ pairs: [(current: String, original: String)], control: TransferControl?,
                         progress: ((FileOperationProgress) -> Void)?) throws {
        let journal = TransferJournal()
        do {
            _ = try run(pairs.map { Top(src: $0.current, dst: $0.original, rename: false) },
                        tuningPaths: pairs.first.map { [$0.current, ($0.original as NSString).deletingLastPathComponent] } ?? [],
                        isMove: true, options: FileOperationOptions(overwritePolicy: .autoRenameSource),
                        control: control, journal: journal, reporter: TransferReporter(handler: progress))
        } catch {
            if !journal.removalStarted {
                for item in journal.created where UndoEngine.exists(item.dst) {
                    try? FileSystemEngine.deleteItems(atPaths: [item.dst], moveToTrash: true)
                }
            }
            throw error
        }
    }

    private static func run(_ tops: [Top], tuningPaths: [String], isMove: Bool, options: FileOperationOptions,
                            control: TransferControl?, journal: TransferJournal?, reporter: TransferReporter) throws -> [String] {
        var created: [String] = []
        // 2. Count what has to be copied (TC shows totals before it starts).
        reporter.progress.isScanning = true
        reporter.progress.totalFiles = 0
        for top in tops {
            if top.rename {
                reporter.progress.totalFiles += 1
                continue
            }
            try scan(top.src, into: reporter, control: control)
        }
        reporter.progress.isScanning = false
        reporter.emit(force: true)

        // 3. Run. A move across volumes copies everything first; the originals are removed only
        // after the whole job went through (cancel or an error leaves every source in place).
        let ledger = MoveLedger()
        let tuning = SmallFilePool.tuning(paths: tuningPaths)
        let pool = SmallFilePool(workers: tuning.workers, sizeLimit: tuning.sizeLimit, options: options,
                                 control: control, reporter: reporter, ledger: isMove ? ledger : nil)
        defer { pool.close() }
        for top in tops {
            reporter.progress.currentFileName = (top.src as NSString).lastPathComponent
            reporter.progress.currentSourcePath = top.src
            reporter.progress.currentDestinationPath = top.dst
            try checkpoint(control, reporter)
            if top.rename {
                try pool.drain()
                if let final = try renameTop(src: top.src, dst: top.dst, options: options, reporter: reporter, reporterControl: control, journal: journal) {
                    created.append(final)
                }
                continue
            }
            if let final = try copyTree(src: top.src, dst: top.dst, isMove: isMove, options: options,
                                        control: control, reporter: reporter, ledger: ledger, pool: pool, journal: journal) {
                created.append(final)
            }
        }
        try pool.drain()
        if isMove && (!ledger.files.isEmpty || !ledger.directories.isEmpty) {
            journal?.removalStarted = true
            reporter.progress.currentFileName = "Removing the originals…"
            reporter.progress.currentSourcePath = ""
            reporter.progress.currentDestinationPath = ""
            reporter.emit(force: true)
            for file in ledger.files {
                try FileSystemEngine.removeExistingUnlockingIfNeeded(atPath: file)
            }
            // Deepest first; a folder that still holds skipped files stays.
            for dir in ledger.directories { rmdir(dir) }
            journal?.removalFinished = true
        }
        reporter.progress.currentFileName = ""
        reporter.progress.currentSourcePath = ""
        reporter.progress.currentDestinationPath = ""
        reporter.emit(force: true)
        return created
    }

    // MARK: Scan

    static func scan(_ path: String, into reporter: TransferReporter, control: TransferControl?) throws {
        var st = stat()
        guard lstat(path, &st) == 0 else { return }
        if (st.st_mode & S_IFMT) != S_IFDIR {
            reporter.progress.totalFiles += 1
            reporter.progress.totalBytes += Int64(st.st_size)
            return
        }
        guard let e = FileManager.default.enumerator(atPath: path) else { return }
        var n = 0
        while let rel = e.nextObject() as? String {
            n += 1
            if n % 2000 == 0 {
                if let control, control.isCancelled { throw TransferCancelledError() }
                reporter.progress.currentFileName = rel
                reporter.emit()
            }
            var cst = stat()
            guard lstat((path as NSString).appendingPathComponent(rel), &cst) == 0 else { continue }
            if (cst.st_mode & S_IFMT) == S_IFDIR { continue }
            reporter.progress.totalFiles += 1
            reporter.progress.totalBytes += Int64(cst.st_size)
        }
    }

    // MARK: Rename (same-volume move)

    static func renameTop(src: String, dst: String, options: FileOperationOptions, reporter: TransferReporter,
                          reporterControl: TransferControl? = nil, journal: TransferJournal? = nil) throws -> String? {
        reporter.progress.currentFileName = (src as NSString).lastPathComponent
        reporter.progress.currentSourcePath = src
        reporter.progress.currentDestinationPath = dst
        reporter.emit()
        func note(_ target: String) {
            journal?.created.append(.init(src: src, dst: target, isDirectory: isDirectory(target), size: 0, modified: nil, renamed: true))
        }
        // Only the spelling changes (letter case on a case-insensitive volume, Unicode form): the
        // "existing target" is the source itself. rename(2) handles that; the conflict logic would
        // delete the source.
        if isSameItem(src, dst) {
            if Darwin.rename(src, dst) != 0 { throw posixError(errno, "Renaming \((src as NSString).lastPathComponent) failed") }
            note(dst)
            reporter.progress.processedFiles += 1
            reporter.emit()
            return dst
        }
        guard let resolved = try resolveConflict(src: src, dst: dst, policy: options.overwritePolicy, mergeDirectories: false,
                                                 control: reporterControl) else {
            reporter.progress.processedFiles += 1
            reporter.progress.skippedFiles += 1
            return nil
        }
        do {
            try FileManager.default.moveItem(atPath: src, toPath: resolved.path)
        } catch {
            resolved.restore()
            throw error
        }
        resolved.commit()
        note(resolved.path)
        journal?.note(resolved)
        reporter.progress.processedFiles += 1
        reporter.emit()
        return resolved.path
    }

    // MARK: Copy

    /// Sources of a cross-volume move that were copied completely, removed at the very end.
    final class MoveLedger {
        var files: [String] = []
        /// In post-order (children before their folder).
        var directories: [String] = []
    }

    /// Copies one item (recursively). Returns its final destination path or nil when skipped.
    /// With a `pool`, small files may still be on their way when this returns: `pool.drain()` waits.
    static func copyTree(src: String, dst: String, isMove: Bool, options: FileOperationOptions,
                         control: TransferControl?, reporter: TransferReporter,
                         ledger: MoveLedger = MoveLedger(), pool: SmallFilePool? = nil,
                         folder: SmallFilePool.Folder? = nil, journal: TransferJournal? = nil) throws -> String? {
        // Show what comes next even while paused.
        reporter.progress.currentFileName = (src as NSString).lastPathComponent
        reporter.progress.currentSourcePath = src
        reporter.progress.currentDestinationPath = dst
        try checkpoint(control, reporter)
        var st = stat()
        guard lstat(src, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                          userInfo: [NSLocalizedDescriptionKey: "Cannot read \(src): \(String(cString: strerror(errno)))"])
        }
        let isDir = (st.st_mode & S_IFMT) == S_IFDIR
        if let pool { try settle(pool, src: src, dst: dst, isDir: isDir, policy: options.overwritePolicy, control: control) }

        // Copying onto the very same item (same folder reached through another spelling): make a copy
        // next to it instead of "overwriting" the source with itself.
        let wanted = isSameItem(src, dst) ? FileSystemEngine.uniqueFilePath(for: dst) : dst
        guard let resolved = try resolveConflict(src: src, dst: wanted, policy: options.overwritePolicy, mergeDirectories: isDir,
                                                 control: control) else {
            // Skipped: count its bytes as done so the total still reaches 100%.
            if isDir {
                let skipped = Int64(FileSystemEngine.calculateDirectorySize(at: src))
                reporter.progress.processedBytes += skipped
            } else {
                reporter.progress.processedBytes += Int64(st.st_size)
                reporter.progress.processedFiles += 1
                reporter.progress.skippedFiles += 1
            }
            return nil
        }

        let target = resolved.path
        journal?.note(resolved)
        if isDir {
            let fm = FileManager.default
            // What goes into a new folder is undone with that folder: no entries of its own.
            var inner = journal
            if !isDirectory(target) {
                try fm.createDirectory(atPath: target, withIntermediateDirectories: false)
                journal?.created.append(.init(src: src, dst: target, isDirectory: true, size: 0, modified: nil, renamed: false))
                inner = nil
            } else {
                journal?.mergedSources.append(src)
            }
            // An unreadable folder is an error, never an "empty" copy (a move would then delete it).
            let node = try pool?.folder(src: src, dst: target, parent: folder)
            let children = try fm.contentsOfDirectory(atPath: src).sorted()
            for child in children {
                _ = try copyTree(src: (src as NSString).appendingPathComponent(child),
                                 dst: (target as NSString).appendingPathComponent(child),
                                 isMove: isMove, options: options, control: control, reporter: reporter, ledger: ledger, pool: pool, folder: node, journal: inner)
            }
            // Folder metadata last, so the copied children do not change its dates again.
            if let pool, let node {
                pool.walked(node)
            } else {
                _ = copyfile(src, target, nil, copyfile_flags_t(cfMetadata))
            }
            if isMove { ledger.directories.append(src) }
            return target
        }

        // Overwritten files are not listed: their old content is gone, removing the new one helps nobody.
        if !resolved.replaced {
            journal?.created.append(.init(src: src, dst: target, isDirectory: false, size: Int64(st.st_size),
                                          modified: options.preserveTimestamps ? TimeInterval(st.st_mtimespec.tv_sec) : nil, renamed: false))
        }

        let kind = st.st_mode & S_IFMT
        if let pool, kind == S_IFLNK || (kind == S_IFREG && Int64(st.st_size) <= pool.sizeLimit) {
            // Counted, and noted for a move, when the pool has copied it.
            try pool.submit(src: src, target: resolved, size: Int64(st.st_size), folder: folder)
            return target
        }

        do {
            try copyFile(src: src, dst: target, size: Int64(st.st_size), options: options, control: control, reporter: reporter)
        } catch {
            resolved.restore()   // the replaced target comes back when the copy failed or was cancelled
            throw error
        }
        resolved.commit()
        if isMove { ledger.files.append(src) }
        return target
    }

    /// Waits for the files in flight when the decision about `dst` depends on them: the same target
    /// is being written, the user is asked, or a free name ("a (2).txt") has to be found.
    private static func settle(_ pool: SmallFilePool, src: String, dst: String, isDir: Bool,
                               policy: OverwritePolicy, control: TransferControl?) throws {
        if pool.isPending(dst) { return try pool.drain() }
        var st = stat()
        guard lstat(dst, &st) == 0 else { return }
        let dstIsDir = (st.st_mode & S_IFMT) == S_IFDIR
        if isDir != dstIsDir || isSameItem(src, dst) { return try pool.drain() }
        if isDir { return }
        switch control?.effectivePolicy(policy) ?? policy {
        case .overwriteAll, .skipAll, .overwriteOlder: return
        case .ask, .autoRenameSource, .autoRenameTarget: try pool.drain()
        }
    }

    /// Where an item goes. When an existing file is overwritten it is first moved aside to `backup`
    /// and deleted only after the new copy is complete (`commit`); a failed or cancelled copy puts it
    /// back (`restore`), so "Overwrite" never loses both versions.
    struct ResolvedTarget {
        let path: String
        var backup: String? = nil
        /// BSD flags (locked, hidden) of the replaced file, put back when it is restored.
        var flags: UInt32 = 0
        /// An existing file was here and is overwritten.
        var replaced = false
        /// The existing file kept its content under this new name.
        var movedAside: String? = nil

        func commit() {
            if let backup { try? FileSystemEngine.removeExistingUnlockingIfNeeded(atPath: backup) }
        }

        func restore() {
            guard let backup else { return }
            var st = stat()
            if lstat(path, &st) == 0 { return }  // something is there: leave both alone
            if Darwin.rename(backup, path) == 0, flags != 0 { _ = lchflags(path, flags) }
        }
    }

    /// Applies the overwrite policy (asking the user for `.ask`) when `dst` exists. Returns where
    /// to write, or nil to skip. Folders onto folders merge (their files are checked one by one).
    static func resolveConflict(src: String, dst: String, policy: OverwritePolicy, mergeDirectories: Bool,
                                control: TransferControl? = nil) throws -> ResolvedTarget? {
        var dstStat = stat()
        guard lstat(dst, &dstStat) == 0 else { return ResolvedTarget(path: dst) }
        let dstIsDir = (dstStat.st_mode & S_IFMT) == S_IFDIR
        if mergeDirectories && dstIsDir { return ResolvedTarget(path: dst) }
        var srcStat = stat()
        let hasSrc = lstat(src, &srcStat) == 0
        let srcIsDir = hasSrc && (srcStat.st_mode & S_IFMT) == S_IFDIR
        // A file and a folder of the same name (either way round) are never "overwritten": that
        // would delete a whole folder tree, or a file, through a size / date rule. The item is
        // stored under a new name instead.
        if dstIsDir != srcIsDir {
            return ResolvedTarget(path: FileSystemEngine.uniqueFilePath(for: dst))
        }
        let conflict = TransferConflict(
            sourceName: (src as NSString).lastPathComponent, sourcePath: src,
            sourceSize: hasSrc ? Int64(srcStat.st_size) : nil,
            sourceDate: hasSrc ? Date(timeIntervalSince1970: TimeInterval(srcStat.st_mtimespec.tv_sec)) : nil,
            targetPath: dst, targetSize: Int64(dstStat.st_size),
            targetDate: Date(timeIntervalSince1970: TimeInterval(dstStat.st_mtimespec.tv_sec)))
        let action = (control ?? TransferControl()).decide(conflict, policy: policy)
        switch action {
        case .skip:
            return nil
        case .cancel:
            throw TransferCancelledError()
        case .renameCopy:
            return ResolvedTarget(path: FileSystemEngine.uniqueFilePath(for: dst))
        case .renameExisting:
            let aside = FileSystemEngine.uniqueFilePath(for: dst)
            try FileManager.default.moveItem(atPath: dst, toPath: aside)
            return ResolvedTarget(path: dst, movedAside: aside)
        case .overwrite:
            // Keep the old file until the new one is complete.
            let dir = (dst as NSString).deletingLastPathComponent
            let backup = (dir as NSString).appendingPathComponent(".czbackup-\(UUID().uuidString)-" + (dst as NSString).lastPathComponent)
            lchflags(dst, 0)
            if Darwin.rename(dst, backup) == 0 {
                return ResolvedTarget(path: dst, backup: backup, flags: UInt32(dstStat.st_flags), replaced: true)
            }
            try FileSystemEngine.removeExistingUnlockingIfNeeded(atPath: dst)
            return ResolvedTarget(path: dst, replaced: true)
        }
    }

    /// The same directory entry written two ways (letter case, Unicode form, symlinked parent):
    /// same file system object (device + inode) in the same folder. A hard link elsewhere (same
    /// inode, other folder) is a different entry and goes through the normal conflict handling.
    static func isSameItem(_ a: String, _ b: String) -> Bool {
        func sameObject(_ x: String, _ y: String, follow: Bool) -> Bool {
            var sx = stat(), sy = stat()
            let ok = follow ? (stat(x, &sx) == 0 && stat(y, &sy) == 0) : (lstat(x, &sx) == 0 && lstat(y, &sy) == 0)
            return ok && sx.st_dev == sy.st_dev && sx.st_ino == sy.st_ino
        }
        guard sameObject(a, b, follow: false) else { return false }
        return sameObject((a as NSString).deletingLastPathComponent, (b as NSString).deletingLastPathComponent, follow: true)
    }

    /// True when `path` is `folder` or lies somewhere below it (checked by identity, walking up).
    static func isInside(_ path: String, folder: String) -> Bool {
        var fs = stat()
        guard stat(folder, &fs) == 0 else { return false }
        var current = (path as NSString).standardizingPath
        for _ in 0..<512 {
            var cs = stat()
            if stat(current, &cs) == 0, cs.st_dev == fs.st_dev, cs.st_ino == fs.st_ino { return true }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current || parent.isEmpty { return false }
            current = parent
        }
        return false
    }

    static func posixError(_ code: Int32, _ message: String) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: "\(message): \(String(cString: strerror(code)))"])
    }

    /// Box handed to the C callback of copyfile.
    final class CopyContext {
        let control: TransferControl?
        let reporter: TransferReporter
        let base: Int64
        var cancelled = false
        /// Why reading or writing the data failed (errno), 0 when it did not.
        var dataError: Int32 = 0

        init(control: TransferControl?, reporter: TransferReporter, base: Int64) {
            self.control = control
            self.reporter = reporter
            self.base = base
        }
    }

    static func copyFile(src: String, dst: String, size: Int64, options: FileOperationOptions,
                         control: TransferControl?, reporter: TransferReporter) throws {
        reporter.progress.currentFileName = (src as NSString).lastPathComponent
        reporter.progress.currentSourcePath = src
        reporter.progress.currentDestinationPath = dst
        reporter.progress.currentFileBytes = 0
        reporter.progress.currentFileTotal = size
        reporter.emit()

        let context = CopyContext(control: control, reporter: reporter, base: reporter.progress.processedBytes)
        let state = copyfile_state_alloc()
        defer { copyfile_state_free(state) }
        let callback: copyfile_callback_t = { what, stage, state, _, _, ctx in
            let code = errno
            guard let ctx else { return TransferEngine.resultContinue }
            let box = Unmanaged<CopyContext>.fromOpaque(ctx).takeUnretainedValue()
            // "Continue" would make copyfile repeat the failed write forever (a full drive, a
            // disconnected one). Only the data matters here: a target that cannot store some
            // metadata still gets the file.
            if what == TransferEngine.whatCopyData && stage == TransferEngine.stageError {
                box.dataError = code
                return TransferEngine.resultQuit
            }
            if what == TransferEngine.whatCopyData && stage == TransferEngine.stageProgress {
                var copied: off_t = 0
                copyfile_state_get(state, TransferEngine.stateCopied, &copied)
                box.reporter.progress.currentFileBytes = Int64(copied)
                box.reporter.progress.processedBytes = box.base + Int64(copied)
                box.reporter.emit()
            }
            if let control = box.control {
                if control.isPaused {
                    box.reporter.notePaused(true)
                    box.reporter.emit(force: true)
                }
                let ok = control.checkpoint()
                box.reporter.notePaused(false)
                if !ok {
                    box.cancelled = true
                    return TransferEngine.resultQuit
                }
            }
            return TransferEngine.resultContinue
        }
        _ = copyfile_state_set(state, stateStatusCB, unsafeBitCast(callback, to: UnsafeRawPointer.self))
        let ctxPtr = Unmanaged.passUnretained(context).toOpaque()
        _ = copyfile_state_set(state, stateStatusCtx, ctxPtr)

        let flags = copyfile_flags_t(cfClone | cfExcl | cfNoFollowSrc | cfMetadata | cfData)
        let rc = withExtendedLifetime(context) { copyfile(src, dst, state, flags) }
        if rc != 0 {
            let err = context.dataError != 0 ? context.dataError : errno
            // Never leave a half-written file behind; EEXIST means the file there is not ours.
            if err != EEXIST { unlink(dst) }
            if context.cancelled || (control?.isCancelled ?? false) { throw TransferCancelledError() }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err),
                          userInfo: [NSLocalizedDescriptionKey: "Copying \((src as NSString).lastPathComponent) failed: \(String(cString: strerror(err)))"])
        }

        if !options.preserveTimestamps {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dst)
        }
        if options.verifyAfterCopy {
            var checkSt = stat()
            if lstat(dst, &checkSt) == 0, (checkSt.st_mode & S_IFMT) == S_IFREG {
                reporter.progress.currentFileName = "Verifying " + (src as NSString).lastPathComponent
                reporter.emit(force: true)
                let goOn = { control.map { $0.checkpoint() } ?? true }
                let srcCRC: UInt32, dstCRC: UInt32
                do {
                    srcCRC = try ChecksumEngine.crc32Value(ofFileAt: src, shouldContinue: goOn)
                    dstCRC = try ChecksumEngine.crc32Value(ofFileAt: dst, shouldContinue: goOn)
                } catch {
                    unlink(dst)
                    throw error
                }
                if srcCRC != dstCRC {
                    unlink(dst)
                    throw NSError(domain: "CZCommander.Verify", code: 500,
                                  userInfo: [NSLocalizedDescriptionKey: "CRC32 verification failed for \((src as NSString).lastPathComponent)"])
                }
            }
        }
        reporter.progress.processedBytes = context.base + size
        reporter.progress.currentFileBytes = size
        reporter.progress.processedFiles += 1
        reporter.emit()
    }

    static func checkpoint(_ control: TransferControl?, _ reporter: TransferReporter) throws {
        guard let control else { return }
        if control.isPaused {
            reporter.notePaused(true)
            reporter.emit(force: true)
        }
        let ok = control.checkpoint()
        reporter.notePaused(false)
        if !ok { throw TransferCancelledError() }
    }

    static func device(of path: String) -> dev_t? {
        var st = stat()
        return lstat(path, &st) == 0 ? st.st_dev : nil
    }
}
