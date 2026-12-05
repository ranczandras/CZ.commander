import Foundation

// Copying between the Mac and Dropbox with the normal progress dialog.
// Downloads walk folders themselves, write to "<name>.czpart" and resume it with an HTTP Range
// request, and skip files that are already complete (same size), so a cancelled or broken
// download of a huge shared folder continues where it stopped. Uploads go in 8 MB chunks.

/// Which top-level items of a transfer were not transferred completely (a file skipped at a
/// "File exists" question, or something that cannot be uploaded such as a symlink). A move
/// deletes only the originals of complete items.
public final class DropboxTransferOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var incomplete = Set<String>()

    public init() {}

    func markIncomplete(_ key: String) {
        lock.lock(); incomplete.insert(key); lock.unlock()
    }

    /// `key` is the item name for downloads and the local path for uploads.
    public func isComplete(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !incomplete.contains(key)
    }
}

public enum DropboxTransfer {
    static let chunkSize = 8 * 1024 * 1024
    /// Files transferred at the same time (well within Dropbox's limits).
    static let parallelTransfers = 4

    struct RemoteFile {
        let location: DropboxLocation
        let relativePath: String
        let size: Int64
        let modified: Date?
        var contentHash: String? = nil

        /// Identifies this version of the remote file: a part file of another version must not be
        /// continued (the result would mix two versions).
        var versionKey: String {
            contentHash ?? "\(size)-\(Int64((modified ?? .distantPast).timeIntervalSince1970))"
        }
    }

    // MARK: Download

    /// Downloads `items` (files or folders) into `localDir`. Returns the top-level local paths.
    @discardableResult
    public static func download(
        _ items: [DropboxEntry],
        to localDir: String,
        options: FileOperationOptions = FileOperationOptions(overwritePolicy: .ask),
        client: DropboxClient = .shared,
        control: TransferControl? = nil,
        outcome: DropboxTransferOutcome? = nil,
        progress: ((FileOperationProgress) -> Void)? = nil
    ) async throws -> [String] {
        let fm = FileManager.default
        try fm.createDirectory(atPath: localDir, withIntermediateDirectories: true)
        let reporter = TransferReporter(handler: progress)
        reporter.progress.isScanning = true

        // 1. Walk the folders (one listing per folder, works for shared folders and links).
        var files: [RemoteFile] = []
        var folders: [String] = []
        for item in items {
            if item.isFolder {
                folders.append(item.name)
                var queue: [(DropboxLocation, String)] = [(item.location, item.name)]
                while !queue.isEmpty {
                    let (loc, rel) = queue.removeFirst()
                    if control?.isCancelled == true { throw TransferCancelledError() }
                    reporter.progress.currentFileName = rel
                    reporter.progress.currentSourcePath = loc.displayPath
                    reporter.emit()
                    for e in try await client.list(loc) {
                        let childRel = rel + "/" + e.name
                        if e.isFolder {
                            folders.append(childRel)
                            queue.append((e.location, childRel))
                        } else {
                            files.append(RemoteFile(location: e.location, relativePath: childRel, size: e.size, modified: e.modified,
                                                    contentHash: e.contentHash))
                            reporter.progress.totalFiles += 1
                            reporter.progress.totalBytes += e.size
                        }
                    }
                }
            } else {
                files.append(RemoteFile(location: item.location, relativePath: item.name, size: item.size, modified: item.modified,
                                    contentHash: item.contentHash))
                reporter.progress.totalFiles += 1
                reporter.progress.totalBytes += item.size
            }
        }
        reporter.progress.isScanning = false
        reporter.emit(force: true)

        // 2. Folders first (empty ones too), then the files.
        for rel in folders {
            try fm.createDirectory(atPath: (localDir as NSString).appendingPathComponent(rel), withIntermediateDirectories: true)
        }
        // 3. Files, up to `parallelTransfers` at once. Questions ("File exists") come one by one
        // before a file starts; the downloads themselves overlap.
        let parallel = ParallelProgress(reporter: reporter, control: control)
        try await withThrowingTaskGroup(of: Void.self) { group in
            var running = 0
            for (index, file) in files.enumerated() {
                try await parallel.checkpoint()
                var target = (localDir as NSString).appendingPathComponent(file.relativePath)

                // The file exists already: ask (or follow the chosen "… All" answer / policy).
                if let attrs = try? fm.attributesOfItem(atPath: target) {
                    let conflict = TransferConflict(
                        sourceName: (file.relativePath as NSString).lastPathComponent, sourcePath: file.location.displayPath,
                        sourceSize: file.size, sourceDate: file.modified, targetPath: target,
                        targetSize: (attrs[.size] as? NSNumber)?.int64Value, targetDate: attrs[.modificationDate] as? Date)
                    switch (control ?? TransferControl()).decide(conflict, policy: options.overwritePolicy) {
                    case .cancel:
                        throw TransferCancelledError()
                    case .skip:
                        parallel.skip(size: file.size)
                        let top = file.relativePath.split(separator: "/", maxSplits: 1).first.map(String.init) ?? file.relativePath
                        outcome?.markIncomplete(top)
                        continue
                    case .renameCopy:
                        target = FileSystemEngine.uniqueFilePath(for: target)
                    case .renameExisting:
                        try fm.moveItem(atPath: target, toPath: FileSystemEngine.uniqueFilePath(for: target))
                    case .overwrite:
                        // A leftover part file belongs to the old target: start fresh.
                        try? fm.removeItem(atPath: target + ".czpart")
                    }
                }
                try fm.createDirectory(atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)

                if running >= parallelTransfers {
                    try await group.next()
                    running -= 1
                }
                let finalTarget = target
                parallel.begin(index, name: (file.relativePath as NSString).lastPathComponent,
                               source: file.location.displayPath, target: finalTarget, total: file.size)
                group.addTask {
                    do {
                        try await downloadFile(file, to: finalTarget, client: client, control: control) { written in
                            parallel.written(index, written)
                        }
                    } catch {
                        parallel.abandon(index)
                        throw error
                    }
                    parallel.finish(index, size: file.size)
                }
                running += 1
            }
            try await group.waitForAll()
        }
        reporter.progress.currentFileName = ""
        reporter.progress.lanes = []
        reporter.emit(force: true)
        return items.map { (localDir as NSString).appendingPathComponent($0.name) }
    }

    static func downloadFile(_ file: RemoteFile, to target: String, client: DropboxClient,
                             control: TransferControl?, onBytes: @escaping @Sendable (Int64) -> Void) async throws {
        let fm = FileManager.default
        let part = target + ".czpart"
        // Which remote version the part file holds; written before the first byte arrives.
        let versionFile = target + ".czpart-version"
        let savedVersion = try? String(contentsOfFile: versionFile, encoding: .utf8)
        if savedVersion != file.versionKey {
            try? fm.removeItem(atPath: part)
            try? file.versionKey.write(toFile: versionFile, atomically: true, encoding: .utf8)
        }
        var attempt = 0
        while true {
            var offset = (try? fm.attributesOfItem(atPath: part)[.size] as? NSNumber)?.int64Value ?? 0
            if offset > file.size { try? fm.removeItem(atPath: part); offset = 0 }
            if !fm.fileExists(atPath: part) { fm.createFile(atPath: part, contents: nil) }
            // Cancelled right before the rename last time: the part file is already complete
            // (asking for "bytes=size-" would get a 416 error on every run).
            if offset == file.size && file.size > 0 { break }

            var request: URLRequest
            switch file.location {
            case .link(let url, let path):
                request = URLRequest(url: URL(string: "https://content.dropboxapi.com/2/sharing/get_shared_link_file")!)
                // A link to a single file takes no path.
                request.setValue(asciiJSON(path.isEmpty ? ["url": url] : ["url": url, "path": path]), forHTTPHeaderField: "Dropbox-API-Arg")
            default:
                guard let path = file.location.apiPath else { throw DropboxError("Cannot download \(file.relativePath).") }
                request = URLRequest(url: URL(string: "https://content.dropboxapi.com/2/files/download")!)
                request.setValue(asciiJSON(["path": path]), forHTTPHeaderField: "Dropbox-API-Arg")
            }
            request.httpMethod = "POST"
            request.setValue("Bearer " + (try await client.validAccessToken()), forHTTPHeaderField: "Authorization")
            if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }

            do {
                try await StreamingDownload.run(request: request, appendingTo: part, startOffset: offset,
                                                session: client.session, control: control, onProgress: onBytes)
                break
            } catch let e as TransferCancelledError {
                throw e  // the .czpart stays for the next run
            } catch let e as DropboxError where e.status != 0 && e.status != 429 && e.status < 500 {
                throw e
            } catch {
                attempt += 1
                if attempt >= 5 { throw error }
                try await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000)
            }
        }
        // The old target (overwrite was chosen) is replaced in one step, never removed first.
        if fm.fileExists(atPath: target) {
            _ = try fm.replaceItemAt(URL(fileURLWithPath: target), withItemAt: URL(fileURLWithPath: part))
        } else {
            try fm.moveItem(atPath: part, toPath: target)
        }
        try? fm.removeItem(atPath: versionFile)
        if let modified = file.modified {
            try? fm.setAttributes([.modificationDate: modified], ofItemAtPath: target)
        }
        onBytes(file.size)
    }

    // MARK: Upload

    /// Uploads local files / folders into the Dropbox folder `destination`.
    public static func upload(
        _ localPaths: [String],
        to destination: DropboxLocation,
        options: FileOperationOptions = FileOperationOptions(),
        client: DropboxClient = .shared,
        control: TransferControl? = nil,
        outcome: DropboxTransferOutcome? = nil,
        progress: ((FileOperationProgress) -> Void)? = nil
    ) async throws {
        guard destination.supportsWrite else { throw DropboxError("This Dropbox place is read-only.") }
        let fm = FileManager.default
        let reporter = TransferReporter(handler: progress)
        reporter.progress.isScanning = true

        var folders: [DropboxLocation] = []
        var files: [(local: String, remote: DropboxLocation, size: Int64, top: String)] = []
        for top in localPaths {
            let name = (top as NSString).lastPathComponent
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: top, isDirectory: &isDir) else { outcome?.markIncomplete(top); continue }
            let remoteTop = destination.appending(name)
            if isDir.boolValue {
                folders.append(remoteTop)
                guard let e = fm.enumerator(atPath: top) else { outcome?.markIncomplete(top); continue }
                while let rel = e.nextObject() as? String {
                    let local = (top as NSString).appendingPathComponent(rel)
                    var remote = remoteTop
                    for part in rel.split(separator: "/") { remote = remote.appending(String(part)) }
                    var st = stat()
                    guard lstat(local, &st) == 0 else { outcome?.markIncomplete(top); continue }
                    if (st.st_mode & S_IFMT) == S_IFDIR {
                        folders.append(remote)
                    } else if (st.st_mode & S_IFMT) == S_IFREG {
                        if (local as NSString).lastPathComponent == ".DS_Store" { continue }
                        files.append((local, remote, Int64(st.st_size), top))
                        reporter.progress.totalFiles += 1
                        reporter.progress.totalBytes += Int64(st.st_size)
                    } else {
                        // Symlinks and special files are not uploaded: the folder is not complete.
                        outcome?.markIncomplete(top)
                    }
                }
            } else {
                let size = ((try? fm.attributesOfItem(atPath: top)[.size]) as? NSNumber)?.int64Value ?? 0
                files.append((top, remoteTop, size, top))
                reporter.progress.totalFiles += 1
                reporter.progress.totalBytes += size
            }
        }
        reporter.progress.isScanning = false
        reporter.emit(force: true)

        var createdFolders = Set<String>()
        for folder in folders {
            try await checkpoint(control, reporter)
            do {
                try await client.createFolder(folder)
                createdFolders.insert(folder.token)
            } catch let e as DropboxError where e.message.contains("exists") || e.message.contains("conflict") {
                // Already there: merge into it.
            }
        }
        // What already exists in each target folder: one listing per folder instead of a request
        // per file (folders created just now are known to be empty).
        var existing: [String: [String: DropboxEntry]] = [:]
        func existingEntry(_ remote: DropboxLocation) async -> DropboxEntry? {
            let parent = remote.parent
            if createdFolders.contains(parent.token) { return nil }
            if existing[parent.token] == nil {
                let entries = (try? await client.list(parent)) ?? []
                existing[parent.token] = Dictionary(entries.map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
            }
            return existing[parent.token]?[remote.lastName.lowercased()]
        }

        let parallel = ParallelProgress(reporter: reporter, control: control)
        try await withThrowingTaskGroup(of: Void.self) { group in
            var running = 0
            for (index, file) in files.enumerated() {
                try await parallel.checkpoint()
                var mode = "add"
                var autorename = false
                if let found = await existingEntry(file.remote), !found.isFolder {
                    let localDate = (try? fm.attributesOfItem(atPath: file.local)[.modificationDate]) as? Date
                    let conflict = TransferConflict(
                        sourceName: (file.local as NSString).lastPathComponent, sourcePath: file.local,
                        sourceSize: file.size, sourceDate: localDate, targetPath: file.remote.displayPath,
                        targetSize: found.size, targetDate: found.modified)
                    switch (control ?? TransferControl()).decide(conflict, policy: options.overwritePolicy) {
                    case .cancel:
                        throw TransferCancelledError()
                    case .skip:
                        parallel.skip(size: file.size)
                        outcome?.markIncomplete(file.top)
                        continue
                    case .renameCopy, .renameExisting:
                        autorename = true
                    case .overwrite:
                        mode = "overwrite"
                    }
                }
                if running >= parallelTransfers {
                    try await group.next()
                    running -= 1
                }
                parallel.begin(index, name: (file.local as NSString).lastPathComponent,
                               source: file.local, target: file.remote.displayPath, total: file.size)
                let (m, auto) = (mode, autorename)
                group.addTask {
                    do {
                        try await uploadFile(local: file.local, remote: file.remote, size: file.size, mode: m,
                                             autorename: auto, client: client, control: control) { sent in
                            parallel.written(index, sent)
                        }
                    } catch {
                        parallel.abandon(index)
                        throw error
                    }
                    parallel.finish(index, size: file.size)
                }
                running += 1
            }
            try await group.waitForAll()
        }
        reporter.progress.lanes = []
        reporter.emit(force: true)
    }

    static func uploadFile(local: String, remote: DropboxLocation, size: Int64, mode: String, autorename: Bool,
                           client: DropboxClient, control: TransferControl?,
                           onBytes: @escaping @Sendable (Int64) -> Void) async throws {
        guard let path = remote.apiPath else { throw DropboxError("Read-only place.") }
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: local))
        defer { try? handle.close() }
        let modified = (try? FileManager.default.attributesOfItem(atPath: local)[.modificationDate] as? Date) ?? Date()
        let commit: [String: Any] = [
            "path": path, "mode": mode, "autorename": autorename, "mute": true,
            "client_modified": DropboxEntry.dateParser.string(from: modified),
        ]

        if size <= Int64(chunkSize) {
            let data = try handle.readToEnd() ?? Data()
            _ = try await content("files/upload", arg: commit, body: data, client: client)
            onBytes(size)
            return
        }

        var offset: Int64 = 0
        var sessionID: String?
        while offset < size {
            if let control {
                guard await control.waitWhilePaused() else { throw TransferCancelledError() }
            }
            if Task.isCancelled { throw TransferCancelledError() }
            guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
            if let id = sessionID {
                _ = try await content("files/upload_session/append_v2",
                                      arg: ["cursor": ["session_id": id, "offset": offset], "close": false],
                                      body: chunk, client: client)
            } else {
                let json = try await content("files/upload_session/start", arg: ["close": false], body: chunk, client: client)
                sessionID = json["session_id"] as? String
                guard sessionID != nil else { throw DropboxError("Dropbox did not start the upload.") }
            }
            offset += Int64(chunk.count)
            onBytes(offset)
        }
        guard let id = sessionID else { throw DropboxError("Upload of \(local) failed.") }
        _ = try await content("files/upload_session/finish",
                              arg: ["cursor": ["session_id": id, "offset": offset], "commit": commit],
                              body: Data(), client: client)
    }

    /// POST to content.dropboxapi.com with the argument in the Dropbox-API-Arg header.
    static func content(_ endpoint: String, arg: [String: Any], body: Data, client: DropboxClient) async throws -> [String: Any] {
        for attempt in 0..<5 {
            var req = URLRequest(url: URL(string: "https://content.dropboxapi.com/2/" + endpoint)!)
            req.httpMethod = "POST"
            req.setValue("Bearer " + (try await client.validAccessToken()), forHTTPHeaderField: "Authorization")
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            req.setValue(asciiJSON(arg), forHTTPHeaderField: "Dropbox-API-Arg")
            let result: (Data, URLResponse)
            do {
                result = try await client.session.upload(for: req, from: body)
            } catch let e as URLError where e.code != .cancelled && attempt < 4 {
                // A dropped connection (Wi-Fi change, timeout) is retried like a 5xx answer
                // instead of failing the whole upload.
                try await Task.sleep(nanoseconds: UInt64(1 << attempt) * 1_000_000_000)
                continue
            }
            let (data, resp) = result
            let http = resp as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            if status == 200 {
                return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            }
            if (status == 429 || status >= 500), attempt < 4 {
                // Dropbox says how long to wait on rate limits (too_many_write_operations).
                let wait = Double(http?.value(forHTTPHeaderField: "Retry-After") ?? "") ?? Double(1 << attempt)
                try await Task.sleep(nanoseconds: UInt64(min(max(wait, 1), 30) * 1_000_000_000))
                continue
            }
            throw DropboxClient.error(from: data, status: status)
        }
        throw DropboxError("Dropbox is busy, try again later.", status: 429)
    }

    // MARK: Inside Dropbox

    /// Server-side copy / move between two writable Dropbox folders (no download).
    public static func copyWithinDropbox(_ items: [DropboxEntry], to destination: DropboxLocation, isMove: Bool,
                                         client: DropboxClient = .shared, control: TransferControl? = nil,
                                         progress: ((FileOperationProgress) -> Void)? = nil) async throws {
        let reporter = TransferReporter(handler: progress)
        reporter.progress.totalFiles = items.count
        for item in items {
            try await checkpoint(control, reporter)
            let target = destination.appending(item.name)
            reporter.progress.currentFileName = item.name
            reporter.progress.currentSourcePath = item.location.displayPath
            reporter.progress.currentDestinationPath = target.displayPath
            reporter.emit(force: true)
            if isMove { try await client.move(item.location, to: target) } else { try await client.copy(item.location, to: target) }
            reporter.progress.processedFiles += 1
        }
        reporter.emit(force: true)
    }

    // MARK: Helpers

    static func checkpoint(_ control: TransferControl?, _ reporter: TransferReporter) async throws {
        guard let control else { return }
        if control.isPaused { reporter.notePaused(true); reporter.emit(force: true) }
        let ok = await control.waitWhilePaused()
        reporter.notePaused(false)
        if !ok { throw TransferCancelledError() }
    }

    /// JSON for the Dropbox-API-Arg header: non-ASCII characters must be \u-escaped.
    public static func asciiJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return "{}" }
        var out = ""
        for unit in json.utf16 {
            if unit < 0x7F {
                out.append(Character(UnicodeScalar(unit)!))
            } else {
                out += String(format: "\\u%04x", unit)
            }
        }
        return out
    }
}

/// Progress of several files moving at once (thread-safe). Every file in flight gets its own
/// lane (name, bytes, speed); the totals cover all of them.
final class ParallelProgress: @unchecked Sendable {
    private struct Active {
        let name: String
        let source: String
        let target: String
        let total: Int64
        var written: Int64 = 0
        var speed: Double = 0
        var sampleTime: TimeInterval
        var sampleBytes: Int64 = 0

        /// Smoothed bytes/second, resampled at most twice a second.
        mutating func sample(at t: TimeInterval) {
            let dt = t - sampleTime
            guard dt >= 0.5 else { return }
            let instant = Double(written - sampleBytes) / dt
            speed = speed == 0 ? instant : speed * 0.5 + instant * 0.5
            sampleTime = t
            sampleBytes = written
        }
    }

    private let lock = NSLock()
    private let reporter: TransferReporter
    private let control: TransferControl?
    private var completedBytes: Int64
    private var active: [Int: Active] = [:]

    init(reporter: TransferReporter, control: TransferControl?) {
        self.reporter = reporter
        self.control = control
        completedBytes = reporter.progress.processedBytes
    }

    func begin(_ id: Int, name: String, source: String, target: String, total: Int64) {
        lock.withLock {
            active[id] = Active(name: name, source: source, target: target, total: total,
                                sampleTime: reporter.now)
            publish(force: true)
        }
    }

    func written(_ id: Int, _ bytes: Int64) {
        lock.withLock {
            guard active[id] != nil else { return }
            active[id]?.written = bytes
            active[id]?.sample(at: reporter.now)
            publish(force: false)
        }
    }

    func finish(_ id: Int, size: Int64) {
        lock.withLock {
            active[id] = nil
            completedBytes += size
            reporter.progress.processedFiles += 1
            publish(force: true)
        }
    }

    /// A file that failed or was cancelled: its partial bytes leave the total.
    func abandon(_ id: Int) {
        lock.withLock {
            active[id] = nil
            publish(force: true)
        }
    }

    func skip(size: Int64) {
        lock.withLock {
            completedBytes += size
            reporter.progress.processedFiles += 1
            reporter.progress.skippedFiles += 1
            publish(force: false)
        }
    }

    /// Waits while paused; throws when cancelled.
    func checkpoint() async throws {
        guard let control else { return }
        if control.isPaused {
            lock.withLock { reporter.notePaused(true); reporter.emit(force: true) }
        }
        let ok = await control.waitWhilePaused()
        lock.withLock { reporter.notePaused(false) }
        if !ok { throw TransferCancelledError() }
    }

    /// Under the lock. One file shows like an ordinary copy; several get a lane each.
    private func publish(force: Bool) {
        let ids = active.keys.sorted()
        let files = ids.compactMap { active[$0] }
        var p = reporter.progress
        p.processedBytes = completedBytes + files.reduce(0) { $0 + $1.written }
        if let first = files.first {
            p.currentFileName = files.count == 1 ? first.name : "\(files.count) files at once"
            p.currentSourcePath = first.source
            p.currentDestinationPath = first.target
        }
        p.currentFileBytes = files.reduce(0) { $0 + $1.written }
        p.currentFileTotal = files.reduce(0) { $0 + $1.total }
        let paused = control?.isPaused == true
        p.lanes = files.count > 1
            ? zip(ids, files).map { id, f in
                TransferLane(id: id, name: f.name, bytes: f.written, total: f.total,
                             bytesPerSecond: paused ? 0 : f.speed)
            }
            : []
        reporter.progress = p
        reporter.notePaused(paused)
        reporter.emit(force: force)
    }
}

/// One HTTP download streamed into a file, with pause (task suspend) and cancel.
final class StreamingDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let handle: FileHandle
    private var written: Int64
    private let onProgress: (Int64) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var status = 0
    private var errorBody = Data()
    /// Writing to disk failed (disk full …): reported as that error, not as "cancelled".
    private var writeError: Error?
    private let lock = NSLock()

    private init(handle: FileHandle, startOffset: Int64, onProgress: @escaping (Int64) -> Void) {
        self.handle = handle
        self.written = startOffset
        self.onProgress = onProgress
    }

    static func run(request: URLRequest, appendingTo path: String, startOffset: Int64, session: URLSession,
                    control: TransferControl?, onProgress: @escaping (Int64) -> Void) async throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(startOffset))
        try handle.seek(toOffset: UInt64(startOffset))
        let delegate = StreamingDownload(handle: handle, startOffset: startOffset, onProgress: onProgress)
        let delegateSession = URLSession(configuration: session.configuration, delegate: delegate, delegateQueue: nil)
        defer { delegateSession.finishTasksAndInvalidate() }
        let task = delegateSession.dataTask(with: request)

        // Pause / cancel watcher.
        let watcher = Task.detached {
            var suspended = false
            while !Task.isCancelled {
                if let control {
                    if control.isCancelled { task.cancel(); return }
                    if control.isPaused && !suspended { task.suspend(); suspended = true }
                    if !control.isPaused && suspended { task.resume(); suspended = false }
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        defer { watcher.cancel() }

        // Cancelled task (another parallel download failed): stop this one too.
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                delegate.lock.lock(); delegate.continuation = cont; delegate.lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
        if control?.isCancelled == true { throw TransferCancelledError() }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        // Asked for a range but got the whole file: start the part file over.
        if status == 200 && written > 0 {
            try? handle.truncate(atOffset: 0)
            try? handle.seek(toOffset: 0)
            written = 0
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard status == 200 || status == 206 else {
            errorBody.append(data)
            return
        }
        do {
            try handle.write(contentsOf: data)
            written += Int64(data.count)
            onProgress(written)
        } catch {
            writeError = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        if let writeError {
            cont?.resume(throwing: writeError)
        } else if let error {
            if (error as NSError).code == NSURLErrorCancelled {
                cont?.resume(throwing: TransferCancelledError())
            } else {
                cont?.resume(throwing: error)
            }
        } else if status == 200 || status == 206 {
            cont?.resume()
        } else {
            cont?.resume(throwing: DropboxClient.error(from: errorBody, status: status))
        }
    }
}
