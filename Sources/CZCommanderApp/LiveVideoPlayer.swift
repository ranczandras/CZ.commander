import AppKit
import QuartzCore
import CZCommanderCore

// F3 on a clip macOS cannot decode (Resolume DXV, Hap, NotchLC) plays it live in its own
// window: ffmpeg decodes the frames in real time (as Resolume does with its own ffmpeg), nothing
// is converted or written to disk. Space pauses, Left / Right jump 5 s, the bar seeks,
// Up / Down go to the next file of the panel, Esc / F3 close.

@MainActor
final class LiveVideoPlayer: NSObject, NSWindowDelegate {
    static let shared = LiveVideoPlayer()

    private var window: LiveVideoWindow?
    private var playerView: LiveVideoView?
    private var decoder: LiveVideoDecoder?
    private(set) var currentPath: String?
    private weak var panel: PanelController?
    private var openRequest = 0
    private var cleanedOldPreviews = false

    private var viewModel: CommanderViewModel { CommanderViewModel.shared }

    var isOpen: Bool { window?.isVisible ?? false }

    func isPlayerWindow(_ w: NSWindow?) -> Bool { w != nil && w === window }

    /// Whether F3 on `path` plays it here instead of in Quick Look.
    nonisolated static func plays(_ path: String) -> Bool {
        VideoPreviewEngine.needsConvertedPreview(path: path)
    }

    func open(path: String, panel: PanelController) {
        self.panel = panel
        if !cleanedOldPreviews {
            cleanedOldPreviews = true
            Task.detached(priority: .background) { VideoPreviewEngine.removeOldConvertedPreviews() }
        }
        openRequest += 1
        let request = openRequest
        let name = (path as NSString).lastPathComponent
        viewModel.statusBannerMessage = "Opening \(name)…"
        Task { @MainActor in
            guard let ffmpeg = await FFmpegProvider.ffmpegOrInstall(for: name) else { return }
            let info = await Task.detached(priority: .userInitiated) {
                VideoPreviewEngine.probeLive(source: path, ffmpeg: ffmpeg)
            }.value
            guard request == self.openRequest else { return }  // another file was opened meanwhile
            guard let info else {
                self.viewModel.statusBannerMessage = "ffmpeg cannot read \(name)."
                return
            }
            self.viewModel.statusBannerMessage = nil
            self.play(path: path, name: name, ffmpeg: ffmpeg, info: info)
        }
    }

    private func play(path: String, name: String, ffmpeg: String, info: LiveVideoInfo) {
        decoder?.stop()
        let window = self.window ?? makeWindow()
        let view = playerView!
        let wasVisible = window.isVisible

        let decoder = LiveVideoDecoder(source: path, ffmpeg: ffmpeg, info: info)
        let sink = FrameSink(view: view, width: decoder.outputWidth, height: decoder.outputHeight)
        decoder.onFrame = { data, time in sink.push(data, time: time) }
        decoder.onError = { message in
            Task { @MainActor in
                LiveVideoPlayer.shared.viewModel.statusBannerMessage = "Cannot play \(name): \(message)"
            }
        }
        self.decoder = decoder
        currentPath = path

        let codec = info.codec.uppercased()
        view.configure(title: "\(name)   ·   \(codec) \(info.width)×\(info.height) \(Self.fpsText(info.fps)) fps"
                       + (info.hasAudio ? "   ·   no sound in preview" : ""),
                       duration: info.duration)
        view.isPaused = false
        if !wasVisible {
            window.setFrame(Self.frame(for: info), display: false)
        }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        decoder.start()
    }

    func togglePause() {
        guard let decoder else { return }
        let paused = !decoder.isPaused
        decoder.setPaused(paused)
        playerView?.isPaused = paused
    }

    func seek(to time: Double) { decoder?.seek(to: time) }

    func jump(by seconds: Double) {
        guard let view = playerView else { return }
        decoder?.seek(to: view.currentTime + seconds)
    }

    func close() {
        openRequest += 1
        decoder?.stop()
        decoder = nil
        currentPath = nil
        guard let window, window.isVisible else { return }
        window.orderOut(nil)
        playerView?.clear()
        MainWindowController.window?.makeKeyAndOrderFront(nil)
        CommanderKeyboardRouter.shared.focusKeyCaptureView()
    }

    /// Up / Down: the next file of the panel, played here or shown by Quick Look.
    func step(_ delta: Int) {
        guard let panel = panel ?? Optional(viewModel.activePanel) else { return }
        panel.moveCursor(by: delta)
        guard let item = panel.focusedItem, !item.isParentDirectoryEntry, !item.isDirectory,
              item.archiveContainerPath == nil else { return }
        if Self.plays(item.fullPath) {
            open(path: item.fullPath, panel: panel)
        } else if PanelController.isQuickLookMedia(item) {
            close()
            QuickLookController.shared.show(paths: [item.fullPath])
        }
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated {
            decoder?.stop()
            decoder = nil
            currentPath = nil
        }
    }

    /// Snapshot hook (CZ_SNAPSHOT_LIVE): the window with its current frame as a PNG.
    func snapshot(to url: URL) -> String {
        guard let view = playerView, let layer = view.layer, let window, window.isVisible else { return "not open" }
        let scale = window.backingScaleFactor
        let size = view.bounds.size
        guard let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return "no context" }
        ctx.scaleBy(x: scale, y: scale)
        // The view is flipped: draw it the right way up.
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)
        layer.render(in: ctx)
        if let image = ctx.makeImage() {
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: url)
        }
        return String(format: "time=%.2f paused=%@ size=%.0fx%.0f", view.currentTime,
                      view.isPaused ? "yes" : "no", window.frame.width, window.frame.height)
    }

    // MARK: Window

    private func makeWindow() -> LiveVideoWindow {
        let window = LiveVideoWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 600),
                                     styleMask: [.borderless, .resizable, .miniaturizable, .closable],
                                     backing: .buffered, defer: false)
        let view = LiveVideoView(frame: NSRect(x: 0, y: 0, width: 960, height: 600))
        view.autoresizingMask = [.width, .height]
        window.contentView = view
        window.isReleasedWhenClosed = false
        window.hasShadow = true
        window.isOpaque = true
        window.backgroundColor = .black
        window.isMovableByWindowBackground = true
        window.minSize = NSSize(width: 360, height: 240)
        window.animationBehavior = .none
        window.collectionBehavior = [.managed, .participatesInCycle, .fullScreenPrimary]
        window.delegate = self
        self.window = window
        playerView = view
        return window
    }

    /// The clip fitted into 75 % of the screen, plus the title and control bars.
    private static func frame(for info: LiveVideoInfo) -> NSRect {
        let screen = (MainWindowController.window?.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let bars = LiveVideoView.topBarHeight + LiveVideoView.bottomBarHeight
        let maxW = screen.width * 0.75
        let maxH = screen.height * 0.75 - bars
        let aspect = Double(info.width) / Double(max(1, info.height))
        var w = min(maxW, Double(info.width))
        var h = w / aspect
        if h > maxH { h = maxH; w = h * aspect }
        w = max(480, w)
        let size = NSSize(width: w, height: h + bars)
        return NSRect(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    private static func fpsText(_ fps: Double) -> String {
        fps.rounded() == fps ? String(Int(fps)) : String(format: "%.2f", fps)
    }
}

/// Moves decoded frames to the main thread; a frame still waiting there is replaced by the
/// newer one, so a slow screen never builds up a backlog.
private final class FrameSink: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: (CGImage, Double)?
    private var scheduled = false
    private weak var view: LiveVideoView?
    private let width: Int
    private let height: Int
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    init(view: LiveVideoView, width: Int, height: Int) {
        self.view = view
        self.width = width
        self.height = height
    }

    func push(_ data: Data, time: Double) {
        guard let provider = CGDataProvider(data: data as CFData) else { return }
        // ffmpeg's bgra is straight (not premultiplied) alpha, little-endian ARGB words.
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.first.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: Self.colorSpace, bitmapInfo: info,
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return }
        lock.lock()
        pending = (image, time)
        let needsSchedule = !scheduled
        scheduled = true
        lock.unlock()
        guard needsSchedule else { return }
        DispatchQueue.main.async { [self] in
            lock.lock()
            let frame = pending
            pending = nil
            scheduled = false
            lock.unlock()
            guard let frame else { return }
            MainActor.assumeIsolated { view?.show(frame.0, time: frame.1) }
        }
    }
}

final class LiveVideoWindow: SquareCommanderWindow {
    override func cancelOperation(_ sender: Any?) { LiveVideoPlayer.shared.close() }
}

/// Black stage with the frame, a title bar on top and play / seek controls at the bottom.
final class LiveVideoView: NSView {
    static let topBarHeight: CGFloat = 26
    static let bottomBarHeight: CGFloat = 34

    private let videoLayer = CALayer()
    private let titleLabel = NSTextField(labelWithString: "")
    private let closeButton = NSButton()
    private let playButton = NSButton()
    private let slider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let timeLabel = NSTextField(labelWithString: "")
    private var duration: Double?
    private(set) var currentTime: Double = 0
    private var dragging = false

    var isPaused = false {
        didSet {
            playButton.image = NSImage(systemSymbolName: isPaused ? "play.fill" : "pause.fill",
                                       accessibilityDescription: isPaused ? "Play" : "Pause")
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        videoLayer.contentsGravity = .resizeAspect
        videoLayer.backgroundColor = NSColor.black.cgColor
        videoLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(videoLayer)

        titleLabel.textColor = NSColor(white: 0.85, alpha: 1)
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingMiddle
        addSubview(titleLabel)

        closeButton.isBordered = false
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")
        closeButton.contentTintColor = NSColor(white: 0.8, alpha: 1)
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        closeButton.toolTip = "Close (Esc)"
        addSubview(closeButton)

        playButton.isBordered = false
        playButton.contentTintColor = .white
        playButton.target = self
        playButton.action = #selector(playClicked)
        playButton.toolTip = "Play / pause (Space)"
        addSubview(playButton)

        slider.target = self
        slider.action = #selector(sliderMoved)
        slider.isContinuous = true
        slider.controlSize = .small
        addSubview(slider)

        timeLabel.textColor = NSColor(white: 0.85, alpha: 1)
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        timeLabel.alignment = .right
        addSubview(timeLabel)

        isPaused = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }

    func configure(title: String, duration: Double?) {
        titleLabel.stringValue = title
        self.duration = duration
        slider.isEnabled = duration != nil
        slider.doubleValue = 0
        currentTime = 0
        updateTimeLabel()
    }

    func clear() {
        videoLayer.contents = nil
    }

    func show(_ image: CGImage, time: Double) {
        videoLayer.contents = image
        currentTime = time
        if !dragging, let d = duration, d > 0 { slider.doubleValue = min(1, time / d) }
        updateTimeLabel()
    }

    private func updateTimeLabel() {
        let total = duration.map(Self.clock) ?? "--:--"
        timeLabel.stringValue = "\(Self.clock(currentTime)) / \(total)"
    }

    private static func clock(_ t: Double) -> String {
        let s = max(0, Int(t))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        let top = Self.topBarHeight, bottom = Self.bottomBarHeight
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = CGRect(x: 0, y: top, width: w, height: max(0, h - top - bottom))
        CATransaction.commit()
        closeButton.frame = NSRect(x: 6, y: 3, width: 20, height: 20)
        titleLabel.frame = NSRect(x: 32, y: 5, width: max(0, w - 64), height: 16)
        let y = h - bottom
        playButton.frame = NSRect(x: 8, y: y + 5, width: 24, height: 24)
        timeLabel.frame = NSRect(x: w - 118, y: y + 9, width: 110, height: 16)
        slider.frame = NSRect(x: 40, y: y + 7, width: max(40, w - 40 - 126), height: 20)
    }

    @objc private func closeClicked() { LiveVideoPlayer.shared.close() }
    @objc private func playClicked() { LiveVideoPlayer.shared.togglePause() }

    @objc private func sliderMoved() {
        guard let d = duration, d > 0 else { return }
        let target = slider.doubleValue * d
        currentTime = target
        updateTimeLabel()
        let ended = NSApp.currentEvent?.type == .leftMouseUp
        dragging = !ended
        LiveVideoPlayer.shared.seek(to: target)
    }

    override func keyDown(with event: NSEvent) {
        let player = LiveVideoPlayer.shared
        switch event.keyCode {
        case 53, 99: player.close()                 // Esc, F3
        case 49: player.togglePause()               // Space
        case 123: player.jump(by: -5)               // Left
        case 124: player.jump(by: 5)                // Right
        case 125: player.step(1)                    // Down
        case 126: player.step(-1)                   // Up
        default: super.keyDown(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.toggleFullScreen(nil)
            return
        }
        super.mouseDown(with: event)
    }
}
