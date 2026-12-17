import Foundation

// Live playback of codecs macOS cannot decode (DXV, Hap, NotchLC), the way Resolume plays them:
// ffmpeg decodes the clip in real time into raw BGRA frames on a pipe and the app shows each
// frame as it arrives. Nothing is converted or written to disk.

/// What ffmpeg reports about the first video stream of a clip.
public struct LiveVideoInfo: Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var fps: Double
    public var duration: Double?
    public var codec: String
    public var hasAudio: Bool

    public init(width: Int, height: Int, fps: Double, duration: Double?, codec: String, hasAudio: Bool) {
        self.width = width
        self.height = height
        self.fps = fps
        self.duration = duration
        self.codec = codec
        self.hasAudio = hasAudio
    }
}

extension VideoPreviewEngine {
    /// Parses the stream summary `ffmpeg -i <clip>` prints on stderr, e.g.
    /// `Stream #0:0[0x1](eng): Video: dxv (DXD3 / 0x33445844), rgba, 3840x810, 63456 kb/s, 25 fps, 25 tbr, …`
    public static func parseStreamInfo(_ text: String) -> LiveVideoInfo? {
        var duration: Double?
        var video: LiveVideoInfo?
        var hasAudio = false
        for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if duration == nil, let r = line.range(of: "Duration: ") {
                let value = line[r.upperBound...].prefix(while: { $0 != "," })
                duration = parseTimestamp(value)
            }
            guard line.hasPrefix("Stream #") else { continue }
            if line.contains(": Audio:") { hasAudio = true }
            guard video == nil, let v = line.range(of: ": Video: ") else { continue }
            let details = String(line[v.upperBound...])
            let codec = String(details.prefix(while: { $0 != " " && $0 != "," }))
            guard let size = firstFrameSize(in: details) else { continue }
            video = LiveVideoInfo(width: size.0, height: size.1, fps: frameRate(in: details) ?? 25,
                                  duration: nil, codec: codec, hasAudio: false)
        }
        guard var info = video else { return nil }
        info.duration = duration.flatMap { $0 > 0 ? $0 : nil }
        info.hasAudio = hasAudio
        return info
    }

    /// "3840x810" in the details, not the "0x33445844" of the codec tag.
    static func firstFrameSize(in details: String) -> (Int, Int)? {
        for field in details.split(separator: ",") {
            for token in field.split(separator: " ") {
                let parts = token.split(separator: "x", omittingEmptySubsequences: false)
                guard parts.count == 2, (2...5).contains(parts[0].count), (2...5).contains(parts[1].count),
                      let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 else { continue }
                return (w, h)
            }
        }
        return nil
    }

    /// "25 fps" (or "29.97 tbr" when fps is missing).
    static func frameRate(in details: String) -> Double? {
        let fields = details.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        for suffix in [" fps", " tbr"] {
            for field in fields where field.hasSuffix(suffix) {
                let number = field.dropLast(suffix.count)
                var value: Double?
                if number.hasSuffix("k") { value = Double(number.dropLast()).map { $0 * 1000 } } else { value = Double(number) }
                if let value, value > 0, value <= 240 { return value }
            }
        }
        return nil
    }

    /// The size frames are decoded to: the clip's own size, scaled down to fit `maxWidth` x
    /// `maxHeight` (keeps the pipe and memory small for 4K / 8K clips), even numbers.
    public static func liveOutputSize(width: Int, height: Int, maxWidth: Int = 1920, maxHeight: Int = 1080) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (2, 2) }
        let scale = min(1, min(Double(maxWidth) / Double(width), Double(maxHeight) / Double(height)))
        func even(_ v: Double) -> Int { max(2, Int((v / 2).rounded()) * 2) }
        return (even(Double(width) * scale), even(Double(height) * scale))
    }

    /// ffmpeg arguments that decode the first video stream from `start` seconds into raw BGRA
    /// frames of `width` x `height` on stdout.
    public static func liveDecodeArguments(source: String, start: Double, width: Int, height: Int) -> [String] {
        var args = ["-hide_banner", "-nostdin", "-loglevel", "error"]
        if start > 0.001 { args += ["-ss", String(format: "%.3f", start)] }
        args += ["-i", source, "-map", "0:v:0", "-an", "-sn", "-dn",
                 "-vf", "scale=\(width):\(height):flags=bilinear",
                 "-pix_fmt", "bgra", "-f", "rawvideo", "pipe:1"]
        return args
    }

    /// Runs `ffmpeg -i <clip>` (it only reads the headers) and parses the stream summary.
    public static func probeLive(source: String, ffmpeg: String, timeout: TimeInterval = 15) -> LiveVideoInfo? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-hide_banner", "-nostdin", "-i", source]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        let pipe = Pipe()
        p.standardError = pipe
        do { try p.run() } catch { return nil }
        let collected = LockedData()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let reader = pipe.fileHandleForReading
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                collected.append(chunk)
            }
            done.signal()
        }
        let started = Date()
        while p.isRunning {
            if Date().timeIntervalSince(started) > timeout { p.terminate(); break }
            usleep(20_000)
        }
        p.waitUntilExit()
        _ = done.wait(timeout: .now() + 2)
        return parseStreamInfo(String(decoding: collected.value, as: UTF8.self))
    }
}

final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ chunk: Data) { lock.lock(); data.append(chunk); lock.unlock() }
    var value: Data { lock.lock(); defer { lock.unlock() }; return data }
}

/// Decodes a clip with ffmpeg on a background thread and hands out frames at the clip's own
/// frame rate. Pausing simply stops reading (ffmpeg then waits on the full pipe); seeking
/// restarts ffmpeg at the new time; at the end the clip loops.
public final class LiveVideoDecoder: @unchecked Sendable {
    public let source: String
    public let ffmpeg: String
    public let info: LiveVideoInfo
    public let outputWidth: Int
    public let outputHeight: Int

    /// Called on the decoder thread with each frame (BGRA rows, `outputWidth * 4` bytes each)
    /// and its time in seconds.
    public var onFrame: (@Sendable (Data, Double) -> Void)?
    /// Called once when ffmpeg fails before giving a single frame.
    public var onError: (@Sendable (String) -> Void)?

    private let condition = NSCondition()
    private var paused = false
    private var stopped = false
    private var seekTarget: Double?
    private var process: Process?
    private var started = false

    public init(source: String, ffmpeg: String, info: LiveVideoInfo, maxWidth: Int = 1920, maxHeight: Int = 1080) {
        self.source = source
        self.ffmpeg = ffmpeg
        self.info = info
        let size = VideoPreviewEngine.liveOutputSize(width: info.width, height: info.height,
                                                     maxWidth: maxWidth, maxHeight: maxHeight)
        outputWidth = size.width
        outputHeight = size.height
    }

    public var isPaused: Bool { condition.lock(); defer { condition.unlock() }; return paused }

    public func start(at time: Double = 0) {
        condition.lock()
        guard !started else { condition.unlock(); return }
        started = true
        condition.unlock()
        let thread = Thread { [self] in run(from: time) }
        thread.name = "CZ live video"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    public func setPaused(_ value: Bool) {
        condition.lock()
        paused = value
        condition.broadcast()
        condition.unlock()
    }

    public func seek(to time: Double) {
        condition.lock()
        var target = max(0, time)
        if let d = info.duration { target = min(target, max(0, d - 0.05)) }
        seekTarget = target
        let running = process
        condition.broadcast()
        condition.unlock()
        // Ends the blocking read of the old ffmpeg at once.
        Self.kill(running)
    }

    public func stop() {
        condition.lock()
        stopped = true
        let running = process
        condition.broadcast()
        condition.unlock()
        Self.kill(running)
    }

    /// SIGKILL, not SIGTERM: on SIGTERM ffmpeg tries to finish writing, and blocks for good on
    /// a pipe nobody reads any more. It only reads the clip, so there is nothing to clean up.
    static func kill(_ process: Process?) {
        guard let process, process.isRunning else { return }
        _ = Darwin.kill(process.processIdentifier, SIGKILL)
    }

    private var isStopped: Bool { condition.lock(); defer { condition.unlock() }; return stopped }

    private func takeSeek() -> Double? {
        condition.lock(); defer { condition.unlock() }
        let t = seekTarget
        seekTarget = nil
        return t
    }

    private func run(from start: Double) {
        var position = start
        var everShown = false
        let frameBytes = outputWidth * outputHeight * 4
        let frameTime = 1 / max(1, info.fps)

        while !isStopped {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ffmpeg)
            p.arguments = VideoPreviewEngine.liveDecodeArguments(source: source, start: position,
                                                                 width: outputWidth, height: outputHeight)
            p.standardInput = FileHandle.nullDevice
            let out = Pipe()
            let err = Pipe()
            p.standardOutput = out
            p.standardError = err
            let errors = LockedData()
            DispatchQueue.global(qos: .utility).async {
                let reader = err.fileHandleForReading
                while true {
                    let chunk = reader.availableData
                    if chunk.isEmpty { break }
                    errors.append(chunk)
                }
            }
            do { try p.run() } catch {
                onError?("ffmpeg could not be started: \(error.localizedDescription)")
                return
            }
            condition.lock()
            process = p
            condition.unlock()

            let reader = out.fileHandleForReading
            var shownHere = 0
            var clockStart = Date()
            var clockBase = position
            var lastTime = position
            var interrupted = false

            reading: while true {
                // Pause: wait without reading (ffmpeg blocks on the full pipe meanwhile).
                condition.lock()
                var waitedInPause = false
                while paused && !stopped && seekTarget == nil {
                    waitedInPause = true
                    condition.wait()
                }
                let leave = stopped || seekTarget != nil
                condition.unlock()
                if leave { interrupted = true; break reading }
                if waitedInPause {
                    clockStart = Date()
                    clockBase = lastTime
                    shownHere = 0
                }

                guard let frame = Self.read(reader, count: frameBytes) else { break reading }

                // Show each frame at its own time (decoding faster than real time waits here).
                let due = clockStart.addingTimeInterval(Double(shownHere) * frameTime)
                condition.lock()
                while !stopped && seekTarget == nil && !paused, Date() < due {
                    _ = condition.wait(until: due)
                }
                let skip = stopped || seekTarget != nil
                condition.unlock()
                if skip { interrupted = true; break reading }

                lastTime = clockBase + Double(shownHere) * frameTime
                onFrame?(frame, lastTime)
                everShown = true
                shownHere += 1
            }

            Self.kill(p)
            p.waitUntilExit()
            condition.lock()
            process = nil
            condition.unlock()

            if isStopped { return }
            if let target = takeSeek() {
                position = target
                continue
            }
            if interrupted { continue }
            // End of the clip: loop from the start, as Resolume does.
            if everShown {
                position = 0
                continue
            }
            let message = String(decoding: errors.value, as: UTF8.self)
                .split(separator: "\n").suffix(2).joined(separator: "\n")
            onError?(message.isEmpty ? "ffmpeg could not decode the clip." : message)
            return
        }
    }

    /// Reads exactly `count` bytes, or nil at the end of the stream.
    static func read(_ handle: FileHandle, count: Int) -> Data? {
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            guard let chunk = try? handle.read(upToCount: count - data.count), !chunk.isEmpty else { return nil }
            data.append(chunk)
        }
        return data
    }
}
