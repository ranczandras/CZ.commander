import Foundation
import Darwin

/// Copies the small files of one transfer several at a time: most of a small file's time is spent
/// waiting for the drive or the server, not moving data.
///
/// The transfer thread still walks the folders in order, decides about existing targets, creates
/// folders and copies big files itself. It hands small files over here and collects the finished
/// ones, so progress, the list of copied sources and every question to the user stay on that one
/// thread. Only the copying itself runs on the workers.
///
/// `submit`, `folder`, `walked`, `drain`, `isPending` and `close` are for the transfer thread only.
final class SmallFilePool: @unchecked Sendable {

    /// A folder being copied. Its dates and permissions are set after everything inside is done.
    final class Folder {
        let src: String, dst: String
        let parent: Folder?
        /// Unfinished files and subfolders, plus one while the folder is still being read.
        fileprivate var open = 1
        fileprivate var failed = false

        fileprivate init(src: String, dst: String, parent: Folder?) {
            self.src = src; self.dst = dst; self.parent = parent
        }
    }

    private struct FileJob {
        let src: String
        let target: TransferEngine.ResolvedTarget
        let size: Int64
        let folder: Folder?
    }

    private enum Job { case file(FileJob), finish(Folder) }

    let sizeLimit: Int64
    private let workers: Int
    private let options: FileOperationOptions
    private let control: TransferControl?
    private let reporter: TransferReporter
    private let ledger: TransferEngine.MoveLedger?

    private let condition = NSCondition()
    // Guarded by `condition`:
    private var queue: [Job] = []
    private var running = 0
    private var threads = 0
    private var done: [FileJob] = []
    private var failure: Error?
    private var aborted = false
    private var closed = false

    /// Transfer thread only: targets handed over and not collected yet.
    private var pending: Set<String> = []

    /// `ledger` collects the copied sources of a move.
    init(workers: Int, sizeLimit: Int64, options: FileOperationOptions, control: TransferControl?,
         reporter: TransferReporter, ledger: TransferEngine.MoveLedger?) {
        self.workers = max(1, workers)
        self.sizeLimit = sizeLimit
        self.options = options
        self.control = control
        self.reporter = reporter
        self.ledger = ledger
    }

    /// Measured: 4 at a time is best on local drives (8 is slower than one by one on the startup
    /// disk); a network share answers slowly, so more files in flight pay off, also bigger ones.
    static func tuning(paths: [String]) -> (workers: Int, sizeLimit: Int64) {
        let remote = paths.contains { path in
            var fs = statfs()
            return statfs(path, &fs) == 0 && fs.f_flags & UInt32(MNT_LOCAL) == 0
        }
        return remote ? (8, 8 << 20) : (4, 1 << 20)
    }

    // MARK: Transfer thread

    /// Spelling-independent: "A.txt" and "a.txt" are one file on most drives.
    private static func key(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// This target (or another spelling of it) is being written right now.
    func isPending(_ path: String) -> Bool { !pending.isEmpty && pending.contains(Self.key(path)) }

    func folder(src: String, dst: String, parent: Folder?) throws -> Folder {
        try waitUntil { self.queue.count < self.workers * 4 }
        condition.lock(); defer { condition.unlock() }
        parent?.open += 1
        return Folder(src: src, dst: dst, parent: parent)
    }

    /// Everything inside `folder` was read and handed over.
    func walked(_ folder: Folder) {
        condition.lock()
        release(folder, failed: false)
        startThreadIfUseful()
        condition.unlock()
    }

    func submit(src: String, target: TransferEngine.ResolvedTarget, size: Int64, folder: Folder?) throws {
        do {
            try waitUntil { self.queue.count < self.workers * 4 }
        } catch {
            target.restore()
            throw error
        }
        pending.insert(Self.key(target.path))
        condition.lock()
        folder?.open += 1
        queue.append(.file(FileJob(src: src, target: target, size: size, folder: folder)))
        startThreadIfUseful()
        condition.unlock()
    }

    /// Waits for everything handed over so far. Throws the first error.
    func drain() throws {
        try waitUntil { self.queue.isEmpty && self.running == 0 }
        try collect()
    }

    /// Must be called at the end, also after an error: files not started are dropped (replaced
    /// targets come back), running ones are waited for.
    func close() {
        condition.lock()
        aborted = true
        let dropped = queue.compactMap { job -> FileJob? in if case .file(let f) = job { return f } else { return nil } }
        queue.removeAll { if case .file = $0 { return true } else { return false } }
        for job in dropped { if let folder = job.folder { release(folder, failed: true) } }
        startThreadIfUseful()
        while !queue.isEmpty || running > 0 { condition.wait() }
        closed = true
        condition.broadcast()
        condition.unlock()
        for job in dropped { job.target.restore() }
    }

    /// Waits for `ready` (checked under the lock), collecting finished files meanwhile, so
    /// progress, pause and cancel keep working.
    private func waitUntil(_ ready: () -> Bool) throws {
        while true {
            try collect()
            condition.lock()
            if !ready() { _ = condition.wait(until: Date(timeIntervalSinceNow: 0.1)) }
            let ok = ready()
            condition.unlock()
            if ok { return }
            try TransferEngine.checkpoint(control, reporter)
        }
    }

    /// Counts the finished files; throws when one failed.
    private func collect() throws {
        condition.lock()
        let finished = done
        done.removeAll(keepingCapacity: true)
        let error = failure
        condition.unlock()
        for job in finished {
            pending.remove(Self.key(job.target.path))
            ledger?.files.append(job.src)
            reporter.progress.processedBytes += job.size
            reporter.progress.processedFiles += 1
        }
        if let last = finished.last {
            reporter.progress.currentFileName = (last.src as NSString).lastPathComponent
            reporter.progress.currentSourcePath = last.src
            reporter.progress.currentDestinationPath = last.target.path
            reporter.progress.currentFileBytes = last.size
            reporter.progress.currentFileTotal = last.size
            reporter.emit()
        }
        if let error { throw error }
    }

    // MARK: Workers

    /// Call with the lock held.
    private func startThreadIfUseful() {
        condition.broadcast()
        guard !queue.isEmpty, threads < workers, threads - running < queue.count else { return }
        threads += 1
        let thread = Thread { self.work() }
        thread.name = "CZ small file copy"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Call with the lock held. The last one out has the folder's dates and permissions set.
    private func release(_ folder: Folder, failed: Bool) {
        folder.open -= 1
        if failed { folder.failed = true }
        guard folder.open == 0 else { return }
        if folder.failed {
            if let parent = folder.parent { release(parent, failed: true) }
        } else {
            queue.append(.finish(folder))
        }
    }

    private func work() {
        condition.lock()
        while true {
            while queue.isEmpty && !closed { condition.wait() }
            if queue.isEmpty { break }
            let job = queue.removeFirst()
            running += 1
            condition.unlock()

            var error: Error?
            autoreleasepool {
                switch job {
                case .file(let file):
                    do { try copy(file) } catch let e { error = e }
                case .finish(let folder):
                    _ = copyfile(folder.src, folder.dst, nil, copyfile_flags_t(TransferEngine.cfMetadata))
                }
            }

            condition.lock()
            running -= 1
            switch job {
            case .file(let file):
                if let error {
                    if failure == nil { failure = error }
                } else {
                    done.append(file)
                }
                if let folder = file.folder { release(folder, failed: error != nil) }
            case .finish(let folder):
                if let parent = folder.parent { release(parent, failed: false) }
            }
            condition.broadcast()
        }
        threads -= 1
        condition.unlock()
    }

    private var shouldStop: Bool {
        condition.lock(); defer { condition.unlock() }
        return aborted || failure != nil
    }

    private func copy(_ job: FileJob) throws {
        do {
            while let control, control.isPaused, !shouldStop { Thread.sleep(forTimeInterval: 0.05) }
            if shouldStop || control?.isCancelled == true { throw TransferCancelledError() }
            // A reporter of its own: the real one belongs to the transfer thread.
            try TransferEngine.copyFile(src: job.src, dst: job.target.path, size: job.size, options: options,
                                        control: control, reporter: TransferReporter(handler: nil))
        } catch {
            job.target.restore()
            throw error
        }
        job.target.commit()
    }
}
