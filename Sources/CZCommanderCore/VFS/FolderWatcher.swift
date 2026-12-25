import Foundation
import CoreServices

/// Tells when the content of one folder changes, whichever program changed it.
/// Local drives report it themselves (FSEvents). A server does not report what other computers
/// do, so there the folder's date is looked at every few seconds.
public final class FolderWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "cz.folder-watcher", qos: .utility)
    private let onChange: @Sendable (String) -> Void
    // Used on `queue` only:
    private var path: String?
    private var realPath = ""
    private var stream: FSEventStreamRef?
    private var timer: DispatchSourceTimer?
    private var lastStamp: timespec?

    /// `onChange` gets the watched path and is called on a background queue.
    public init(onChange: @escaping @Sendable (String) -> Void) {
        self.onChange = onChange
    }

    deinit {
        if let stream { Self.close(stream) }
        timer?.cancel()
    }

    /// Watches `newPath` instead of the folder before it; nil stops.
    public func watch(_ newPath: String?) {
        queue.async { [weak self] in self?.start(newPath) }
    }

    private static func close(_ stream: FSEventStreamRef) {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    private func start(_ newPath: String?) {
        guard newPath != path else { return }
        if let stream { Self.close(stream) }
        stream = nil
        timer?.cancel()
        timer = nil
        lastStamp = nil
        path = newPath
        guard let newPath else { return }
        // Events carry the real path (/private/tmp for /tmp).
        if let resolved = realpath(newPath, nil) {
            realPath = String(cString: resolved)
            free(resolved)
        } else {
            realPath = newPath
        }
        var fs = statfs()
        if statfs(newPath, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) == 0 { poll(newPath) } else { listen(newPath) }
    }

    private func listen(_ folder: String) {
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            for i in 0..<count {
                // The stream also covers the subfolders; only the folder itself matters.
                var name = String(cString: names[i])
                while name.count > 1, name.hasSuffix("/") { name.removeLast() }
                if name == watcher.realPath || flags[i] & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 {
                    if let path = watcher.path { watcher.onChange(path) }
                    return
                }
            }
        }
        guard let new = FSEventStreamCreate(nil, callback, &context, [folder] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3,
                                            FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer)) else { return poll(folder) }
        FSEventStreamSetDispatchQueue(new, queue)
        FSEventStreamStart(new)
        stream = new
    }

    private func poll(_ folder: String) {
        let new = DispatchSource.makeTimerSource(queue: queue)
        new.schedule(deadline: .now(), repeating: 3)
        new.setEventHandler { [weak self] in
            guard let self, self.path == folder else { return }
            var st = stat()
            guard stat(folder, &st) == 0 else { return }
            let now = st.st_mtimespec
            if let last = self.lastStamp, last.tv_sec != now.tv_sec || last.tv_nsec != now.tv_nsec { self.onChange(folder) }
            self.lastStamp = now
        }
        new.resume()
        timer = new
    }
}
