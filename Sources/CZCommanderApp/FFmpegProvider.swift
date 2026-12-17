import AppKit
import CZCommanderCore

/// ffmpeg for the live DXV / Hap / NotchLC player: found on the Mac, or (with the user's OK)
/// downloaded once into the tools folder the YouTube downloader also uses.
@MainActor
enum FFmpegProvider {
    static func ffmpegOrInstall(for name: String) async -> String? {
        let viewModel = CommanderViewModel.shared
        if let found = await Task.detached(priority: .userInitiated, operation: { VideoPreviewEngine.locateFFmpeg() }).value {
            return found
        }
        let alert = NSAlert()
        alert.messageText = "Playing \(name) needs ffmpeg"
        alert.informativeText = "macOS has no DXV, Hap or NotchLC decoder. CZ.commander plays these clips live with ffmpeg, the way Resolume does (free, downloaded once from ffmpeg.martin-riedl.de and checked against its published SHA-256). The same copy is used by the YouTube downloader."
        alert.addButton(withTitle: "Download ffmpeg")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else {
            viewModel.statusBannerMessage = "Cannot play \(name): ffmpeg is not installed."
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
