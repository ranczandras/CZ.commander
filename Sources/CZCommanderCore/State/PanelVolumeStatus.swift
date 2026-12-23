import Foundation
import Combine

/// Free space line of one panel. Separate from `PanelController`, so a changed number redraws
/// only that line and not the whole file list. Volumes are read off the main thread: a slow or
/// unreachable network share must not block the window.
@MainActor
public final class PanelVolumeStatus: ObservableObject {
    @Published public private(set) var info: VolumeInfo?

    /// Folder whose volume is shown; nil for places without a volume (FTP, Dropbox).
    private var path: String?
    /// Grows with every folder change, so answers for an earlier folder are dropped.
    private var generation = 0
    private var isReading = false
    private var readAgain = false
    private let read: @Sendable (String) -> VolumeInfo?

    public init(read: @escaping @Sendable (String) -> VolumeInfo? = { VolumeScanner.volumeInfo(containing: $0) }) {
        self.read = read
    }

    /// Shows the volume that holds `path`, measured again now.
    public func show(path newPath: String?) {
        if path != newPath {
            // Do not wait for the old drive's reading: it may hang on a dead network share.
            path = newPath
            generation += 1
            isReading = false
            readAgain = false
        }
        guard newPath != nil else {
            if info != nil { info = nil }
            return
        }
        refresh()
    }

    /// Measures the free space again. While a reading is running, at most one more is queued.
    public func refresh() {
        guard let target = path else { return }
        if isReading {
            readAgain = true
            return
        }
        isReading = true
        let read = self.read
        let current = generation
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) { read(target) }.value
            self?.finish(result, generation: current)
        }
    }

    private func finish(_ result: VolumeInfo?, generation answered: Int) {
        guard answered == generation else { return }
        isReading = false
        if info != result { info = result }
        if readAgain {
            readAgain = false
            refresh()
        }
    }
}
