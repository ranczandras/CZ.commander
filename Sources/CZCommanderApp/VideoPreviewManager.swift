import AppKit
import CZCommanderCore

/// F3 on a video macOS cannot decode (Resolume DXV, Hap, NotchLC): the clip is converted once
/// with ffmpeg into an H.264 preview in the cache, then Quick Look plays that preview. Progress
/// shows in the status bar; F3 again on the same clip while it converts stops the conversion.
@MainActor
final class VideoPreviewManager {
    static let shared = VideoPreviewManager()

    /// Thread-safe "stop" flag for the running conversion.
    private final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set() { lock.lock(); value = true; lock.unlock() }
    }

    private var convertingPath: String?
    private var cancelFlag: CancelFlag?
    private var lastBannerPercent = -1

    private var viewModel: CommanderViewModel { CommanderViewModel.shared }

    /// The file Quick Look should show for `path`: its finished preview when it needs one.
    nonisolated static func displayPath(for path: String) -> String {
        guard VideoPreviewEngine.needsConvertedPreview(path: path) else { return path }
        return VideoPreviewEngine.cachedPreview(for: path) ?? path
    }

    /// True when the clip needs a preview that is not made yet.
    nonisolated static func needsConversion(_ path: String) -> Bool {
        VideoPreviewEngine.needsConvertedPreview(path: path) && VideoPreviewEngine.cachedPreview(for: path) == nil
    }

    func isConverting(_ path: String) -> Bool { convertingPath == path }

    func cancel() {
        guard let name = convertingPath.map({ ($0 as NSString).lastPathComponent }) else { return }
        cancelFlag?.set()
        convertingPath = nil
        cancelFlag = nil
        viewModel.statusBannerMessage = "Preview of \(name) stopped."
    }

    /// Makes the preview of `path` and shows it in Quick Look when done (if the cursor is still
    /// on that file). A conversion of another clip is stopped first.
    func prepare(path: String, panel: PanelController) {
        if convertingPath == path { return }
        cancelFlag?.set()
        let flag = CancelFlag()
        cancelFlag = flag
        convertingPath = path
        lastBannerPercent = -1
        let name = (path as NSString).lastPathComponent
        viewModel.statusBannerMessage = "Preparing a preview of \(name)…"

        Task { @MainActor in
            guard let ffmpeg = await self.ffmpegOrInstall(for: name) else {
                if self.convertingPath == path { self.convertingPath = nil; self.cancelFlag = nil }
                return
            }
            if flag.isSet { return }
            let result = await Task.detached(priority: .userInitiated) { () -> Result<String, Error> in
                do {
                    let preview = try VideoPreviewEngine.makePreview(
                        source: path, ffmpeg: ffmpeg,
                        isCancelled: { flag.isSet },
                        progress: { fraction in
                            Task { @MainActor in VideoPreviewManager.shared.report(fraction, name: name, flag: flag) }
                        })
                    return .success(preview)
                } catch {
                    return .failure(error)
                }
            }.value
            self.finish(path: path, name: name, flag: flag, result: result, panel: panel)
        }
    }

    private func report(_ fraction: Double, name: String, flag: CancelFlag) {
        guard flag === cancelFlag else { return }
        let percent = Int((fraction * 100).rounded(.down))
        guard percent != lastBannerPercent else { return }
        lastBannerPercent = percent
        viewModel.statusBannerMessage = "Converting \(name) for preview… \(percent)% (F3 again stops it)"
    }

    private func finish(path: String, name: String, flag: CancelFlag, result: Result<String, Error>, panel: PanelController) {
        guard flag === cancelFlag else { return }  // stopped, or another clip took over
        convertingPath = nil
        cancelFlag = nil
        switch result {
        case .success(let preview):
            // Open it only if the user is still on that clip (not somewhere else by now).
            if panel.focusedItem?.fullPath == path, NSApp.isActive {
                viewModel.statusBannerMessage = nil
                QuickLookController.shared.show(paths: [preview])
            } else {
                viewModel.statusBannerMessage = "Preview of \(name) is ready: press F3 on it."
            }
        case .failure(let error):
            if error is VideoPreviewCancelled { return }
            viewModel.statusBannerMessage = "No preview for \(name): \(error.localizedDescription)"
        }
    }

    /// ffmpeg, or (with the user's OK) a one-time download of it into the tools folder.
    private func ffmpegOrInstall(for name: String) async -> String? {
        if let found = await Task.detached(priority: .userInitiated, operation: { VideoPreviewEngine.locateFFmpeg() }).value {
            return found
        }
        let alert = NSAlert()
        alert.messageText = "Preview of \(name) needs ffmpeg"
        alert.informativeText = "macOS cannot play DXV, Hap or NotchLC videos. CZ.commander can convert them for the preview with ffmpeg (free, downloaded once from ffmpeg.martin-riedl.de and checked against its published SHA-256). The same copy is used by the YouTube downloader."
        alert.addButton(withTitle: "Download ffmpeg")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else {
            viewModel.statusBannerMessage = "No preview for \(name): ffmpeg is not installed."
            return nil
        }
        do {
            try await YouTubeToolInstaller.install(YouTubeToolInstaller.ffmpegSources) { text in
                Task { @MainActor in CommanderViewModel.shared.statusBannerMessage = "ffmpeg: " + text }
            }
        } catch {
            viewModel.statusBannerMessage = "ffmpeg could not be installed: \(error.localizedDescription)"
            return nil
        }
        let found = await Task.detached(priority: .userInitiated, operation: { VideoPreviewEngine.locateFFmpeg(force: true) }).value
        if found == nil { viewModel.statusBannerMessage = "ffmpeg was downloaded but cannot be started." }
        return found
    }
}
