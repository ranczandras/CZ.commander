import Foundation
import CryptoKit

// Preview of video codecs macOS cannot decode (Resolume DXV 2/3, Hap, NotchLC): Quick Look and
// AVFoundation show only an icon for them. ffmpeg decodes them, so F3 converts the clip once
// into an H.264 copy in the cache folder and Quick Look plays that copy. The original is only
// read, never changed.

public enum VideoPreviewEngine {
    /// Codec FourCCs that ffmpeg decodes but macOS does not.
    /// DXD3 = Resolume DXV 3, DXDI = DXV 2; Hap family; NotchLC.
    public static let ffmpegOnlyCodecs: Set<String> = [
        "DXD3", "DXDI",
        "Hap1", "Hap5", "HapY", "HapM", "HapA", "Hap7", "HapH",
        "nlc1",
    ]

    static let quickTimeExtensions: Set<String> = ["mov", "mp4", "m4v", "qt"]

    /// Whether the file is a video Quick Look cannot show but ffmpeg can convert.
    public static func needsConvertedPreview(path: String) -> Bool {
        guard let codec = videoCodec(path: path) else { return false }
        return ffmpegOnlyCodecs.contains(codec)
    }

    /// The first video / sample-description FourCC of a QuickTime / MP4 file that is in
    /// `ffmpegOnlyCodecs`, else the first one found. AVI: the stream handler FourCC from the
    /// header. Only the container headers are read (never the media data).
    public static func videoCodec(path: String) -> String? {
        let ext = (path as NSString).pathExtension.lowercased()
        if quickTimeExtensions.contains(ext) {
            let codecs = quickTimeSampleFormats(path: path)
            return codecs.first(where: { ffmpegOnlyCodecs.contains($0) }) ?? codecs.first
        }
        if ext == "avi" {
            return aviCodec(path: path)
        }
        return nil
    }

    // MARK: QuickTime / MP4 atoms

    /// Sample-entry formats of every `stsd` atom in the `moov` atom.
    static func quickTimeSampleFormats(path: String) -> [String] {
        guard let handle = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? handle.close() }
        guard let fileSize = try? handle.seekToEnd() else { return [] }
        var offset: UInt64 = 0
        // Top level: walk atom headers until `moov` (it can sit after a huge `mdat`).
        for _ in 0..<64 {
            guard offset + 8 <= fileSize, (try? handle.seek(toOffset: offset)) != nil,
                  let header = try? handle.read(upToCount: 16), header.count >= 8 else { return [] }
            var size = UInt64(beUInt32(header, 0))
            let type = fourCC(header, 4)
            var headerLength: UInt64 = 8
            if size == 1 {
                guard header.count >= 16 else { return [] }
                size = beUInt64(header, 8)
                headerLength = 16
            } else if size == 0 {
                size = fileSize - offset
            }
            guard size >= headerLength else { return [] }
            if type == "moov" {
                // The movie header is small (KB to a few MB); a broken size must not load GBs.
                let length = min(size - headerLength, 64 << 20)
                guard (try? handle.seek(toOffset: offset + headerLength)) != nil,
                      let moov = try? handle.read(upToCount: Int(length)) else { return [] }
                return sampleFormats(inMoov: moov)
            }
            offset += size
        }
        return []
    }

    /// Finds `stsd` atoms by walking the container atoms of `moov` (trak / mdia / minf / stbl).
    static func sampleFormats(inMoov moov: Data) -> [String] {
        var formats: [String] = []
        let containers: Set<String> = ["trak", "mdia", "minf", "stbl", "edts", "dinf"]
        func walk(_ start: Int, _ end: Int, depth: Int) {
            guard depth < 8 else { return }
            var p = start
            while p + 8 <= end {
                var size = Int(beUInt32(moov, p))
                let type = fourCC(moov, p + 4)
                var headerLength = 8
                if size == 1 {
                    guard p + 16 <= end else { return }
                    let big = beUInt64(moov, p + 8)
                    guard big <= UInt64(Int.max) else { return }
                    size = Int(big)
                    headerLength = 16
                } else if size == 0 {
                    size = end - p
                }
                guard size >= headerLength, p + size <= end else { return }
                if type == "stsd" {
                    // version/flags (4), entry count (4), then entries: size (4) + format (4).
                    let body = p + headerLength
                    if body + 8 <= p + size {
                        let count = Int(beUInt32(moov, body + 4))
                        var entry = body + 8
                        for _ in 0..<min(count, 16) {
                            guard entry + 8 <= p + size else { break }
                            let entrySize = Int(beUInt32(moov, entry))
                            formats.append(fourCC(moov, entry + 4))
                            guard entrySize >= 8 else { break }
                            entry += entrySize
                        }
                    }
                } else if containers.contains(type) {
                    walk(p + headerLength, p + size, depth: depth + 1)
                }
                p += size
            }
        }
        walk(moov.startIndex, moov.endIndex, depth: 0)
        return formats
    }

    // MARK: AVI

    /// The video codec of an AVI: the `strh` handler of the `vids` stream, or the compression
    /// of its `strf` bitmap header. Only the first megabyte (the header list) is read.
    static func aviCodec(path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 1 << 20), head.count > 12,
              fourCC(head, head.startIndex) == "RIFF" else { return nil }
        // "strh" size(4) fccType(4) fccHandler(4) …, then "strf" size(4) BITMAPINFOHEADER.
        var searchFrom = head.startIndex
        while let r = head.range(of: Data("strh".utf8), in: searchFrom..<head.endIndex) {
            let p = r.lowerBound
            searchFrom = r.upperBound
            guard fourCC(head, p + 8) == "vids" else { continue }
            let handler = fourCC(head, p + 12)
            if ffmpegOnlyCodecs.contains(handler) { return handler }
            let strhSize = Int(UInt32(littleEndianAt: head, p + 4))
            let strf = p + 8 + strhSize + (strhSize & 1)
            if fourCC(head, strf) == "strf" {
                let compression = fourCC(head, strf + 8 + 16)
                if !compression.isEmpty { return compression }
            }
            return handler.isEmpty ? nil : handler
        }
        return nil
    }

    // MARK: Byte helpers

    static func beUInt32(_ d: Data, _ i: Int) -> UInt32 {
        guard i >= d.startIndex, i + 4 <= d.endIndex else { return 0 }
        return d[i..<(i + 4)].reduce(0) { $0 << 8 | UInt32($1) }
    }

    static func beUInt64(_ d: Data, _ i: Int) -> UInt64 {
        guard i >= d.startIndex, i + 8 <= d.endIndex else { return 0 }
        return d[i..<(i + 8)].reduce(0) { $0 << 8 | UInt64($1) }
    }

    static func fourCC(_ d: Data, _ i: Int) -> String {
        guard i >= d.startIndex, i + 4 <= d.endIndex else { return "" }
        return String(decoding: d[i..<(i + 4)], as: UTF8.self)
    }
}

extension UInt32 {
    /// Little-endian value at byte index `i` (0 when out of range).
    init(littleEndianAt d: Data, _ i: Int) {
        guard i >= d.startIndex, i + 4 <= d.endIndex else { self = 0; return }
        self = d[i..<(i + 4)].reversed().reduce(0) { $0 << 8 | UInt32($1) }
    }
}

// MARK: - Converted preview (ffmpeg)

public struct VideoPreviewError: LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
}

public struct VideoPreviewCancelled: Error, Sendable {}

extension VideoPreviewEngine {
    /// ~/Library/Caches/CZ.commander/VideoPreviews
    public static var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches")
        return base.appendingPathComponent("CZ.commander/VideoPreviews", isDirectory: true)
    }

    /// Where the preview of this version of the file (path, size, modification date) is kept:
    /// `<cache>/<hash>/<original name>.mp4`, so Quick Look shows the clip's own name.
    public static func previewPath(for source: String, cacheDirectory: URL = cacheDirectory) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: source) else { return nil }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = "\((source as NSString).standardizingPath)|\(size)|\(modified)"
        let hash = SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        let base = ((source as NSString).lastPathComponent as NSString).deletingPathExtension
        return cacheDirectory.appendingPathComponent(hash, isDirectory: true)
            .appendingPathComponent((base.isEmpty ? "preview" : base) + ".mp4").path
    }

    /// The finished preview, if it was made before.
    public static func cachedPreview(for source: String, cacheDirectory: URL = cacheDirectory) -> String? {
        guard let path = previewPath(for: source, cacheDirectory: cacheDirectory),
              FileManager.default.fileExists(atPath: path) else { return nil }
        return path
    }

    /// Video encoders tried in order: hardware H.264, then x264, then MPEG-4 (always built in).
    static let encoderArguments: [[String]] = [
        ["-c:v", "h264_videotoolbox", "-b:v", "12M", "-allow_sw", "1"],
        ["-c:v", "libx264", "-preset", "veryfast", "-crf", "20"],
        ["-c:v", "mpeg4", "-q:v", "3"],
    ]

    /// ffmpeg arguments for one attempt: the first video and (if any) first audio stream, at
    /// most 1920 px wide, 4:2:0 (what Quick Look plays), AAC audio, index at the front.
    static func conversionArguments(source: String, output: String, encoder: [String]) -> [String] {
        ["-hide_banner", "-nostdin", "-y", "-i", source,
         "-map", "0:v:0", "-map", "0:a:0?",
         "-vf", "scale='trunc(min(1920,iw)/2)*2':-2,format=yuv420p"]
            + encoder
            + ["-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart", output]
    }

    /// Converts `source` into the cached preview (or returns the one made before). `progress`
    /// gets 0…1 when the duration is known. Throws `VideoPreviewCancelled` when `isCancelled`
    /// turns true; a half-written preview is never left in the cache.
    public static func makePreview(
        source: String,
        ffmpeg: String,
        cacheDirectory: URL = cacheDirectory,
        isCancelled: @escaping @Sendable () -> Bool = { false },
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) throws -> String {
        guard let final = previewPath(for: source, cacheDirectory: cacheDirectory) else {
            throw VideoPreviewError(message: "\((source as NSString).lastPathComponent) cannot be read.")
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: final) { return final }
        removeStalePreviews(in: cacheDirectory)

        let folder = (final as NSString).deletingLastPathComponent
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let temp = (folder as NSString).appendingPathComponent(".part-\(UUID().uuidString).mp4")
        defer {
            try? fm.removeItem(atPath: temp)
            // Cancelled or failed: no empty folder left in the cache.
            if (try? fm.contentsOfDirectory(atPath: folder))?.isEmpty == true { try? fm.removeItem(atPath: folder) }
        }

        var lastError = ""
        for encoder in encoderArguments {
            let result = try runFFmpeg(ffmpeg, conversionArguments(source: source, output: temp, encoder: encoder),
                                       isCancelled: isCancelled, progress: progress)
            if result.status == 0, let size = (try? fm.attributesOfItem(atPath: temp))?[.size] as? NSNumber,
               size.int64Value > 0 {
                try? fm.removeItem(atPath: final)
                try fm.moveItem(atPath: temp, toPath: final)
                return final
            }
            lastError = result.errorTail
            try? fm.removeItem(atPath: temp)
        }
        throw VideoPreviewError(message: "ffmpeg could not convert \((source as NSString).lastPathComponent)."
            + (lastError.isEmpty ? "" : "\n" + lastError))
    }

    /// One video frame as a JPEG (for thumbnails), at most `maxPixelSize` wide.
    public static func extractFrame(source: String, ffmpeg: String, maxPixelSize: Int, output: String) -> Bool {
        let size = max(16, maxPixelSize)
        let args = ["-hide_banner", "-nostdin", "-y", "-i", source, "-frames:v", "1",
                    "-vf", "scale='trunc(min(\(size),iw)/2)*2':-2", "-q:v", "3", output]
        guard let result = try? runFFmpeg(ffmpeg, args, timeout: 30, isCancelled: { false }, progress: { _ in }) else { return false }
        return result.status == 0 && FileManager.default.fileExists(atPath: output)
    }

    /// Previews not opened for a week are removed (the folder is a cache, a clip is converted
    /// again when needed).
    static func removeStalePreviews(in directory: URL, maxAge: TimeInterval = 7 * 24 * 3600) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        let cutoff = Date().addingTimeInterval(-maxAge)
        for name in names {
            let path = directory.appendingPathComponent(name).path
            if let date = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date, date < cutoff {
                try? fm.removeItem(atPath: path)
            }
        }
    }

    // MARK: Running ffmpeg

    struct FFmpegResult {
        let status: Int32
        let errorTail: String
    }

    /// Runs ffmpeg with stderr read as it comes (progress lines), polling `isCancelled`.
    static func runFFmpeg(_ ffmpeg: String, _ args: [String], timeout: TimeInterval? = nil,
                          isCancelled: @escaping @Sendable () -> Bool,
                          progress: @escaping @Sendable (Double) -> Void) throws -> FFmpegResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = args
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        let pipe = Pipe()
        p.standardError = pipe
        do { try p.run() } catch {
            throw VideoPreviewError(message: "ffmpeg could not be started: \(error.localizedDescription)")
        }

        let state = FFmpegProgressState()
        let reader = pipe.fileHandleForReading
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                if let fraction = state.consume(chunk) { progress(fraction) }
            }
            done.signal()
        }

        let started = Date()
        while p.isRunning {
            if isCancelled() || (timeout.map { Date().timeIntervalSince(started) > $0 } ?? false) {
                p.terminate()
                p.waitUntilExit()
                _ = done.wait(timeout: .now() + 2)
                if isCancelled() { throw VideoPreviewCancelled() }
                return FFmpegResult(status: -1, errorTail: "ffmpeg took too long.")
            }
            usleep(100_000)
        }
        p.waitUntilExit()
        _ = done.wait(timeout: .now() + 2)
        return FFmpegResult(status: p.terminationStatus, errorTail: state.tail)
    }

    /// "00:01:02.50" → 62.5
    public static func parseTimestamp(_ text: Substring) -> Double? {
        let parts = text.split(separator: ":")
        guard parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) else { return nil }
        return h * 3600 + m * 60 + s
    }
}

/// Reads ffmpeg's stderr: "Duration: 00:00:12.00," once, then "time=00:00:03.20" per update.
final class FFmpegProgressState: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = ""
    private var duration: Double?
    private var lines: [String] = []

    /// Feeds a chunk; returns the new fraction done when a progress line arrived.
    func consume(_ data: Data) -> Double? {
        lock.lock(); defer { lock.unlock() }
        pending += String(decoding: data, as: UTF8.self)
        var fraction: Double?
        // ffmpeg ends progress lines with "\r", other lines with "\n".
        while let cut = pending.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
            let line = String(pending[..<cut]).trimmingCharacters(in: .whitespaces)
            pending.removeSubrange(...cut)
            guard !line.isEmpty else { continue }
            if let f = handle(line) { fraction = f }
        }
        return fraction
    }

    private func handle(_ line: String) -> Double? {
        if duration == nil, let r = line.range(of: "Duration: ") {
            let value = line[r.upperBound...].prefix(while: { $0 != "," })
            duration = VideoPreviewEngine.parseTimestamp(value)
        }
        if let r = line.range(of: "time=") {
            let value = line[r.upperBound...].prefix(while: { $0 != " " })
            if let t = VideoPreviewEngine.parseTimestamp(value), let d = duration, d > 0 {
                return min(1, max(0, t / d))
            }
            return nil
        }
        lines.append(line)
        if lines.count > 6 { lines.removeFirst(lines.count - 6) }
        return nil
    }

    var tail: String {
        lock.lock(); defer { lock.unlock() }
        return lines.suffix(3).joined(separator: "\n")
    }
}

// MARK: - Finding ffmpeg

extension VideoPreviewEngine {
    private static let locateLock = NSLock()
    nonisolated(unsafe) private static var foundFFmpeg: String?
    nonisolated(unsafe) private static var lastMiss: Date?

    /// ffmpeg from our tools folder or Homebrew (the same search as the YouTube downloader).
    /// A found path is kept; a miss is checked again after a minute (it may have been installed).
    /// Runs `ffmpeg -version` on first use: call it off the main thread.
    public static func locateFFmpeg(force: Bool = false) -> String? {
        locateLock.lock()
        if !force, let found = foundFFmpeg, FileManager.default.isExecutableFile(atPath: found) {
            locateLock.unlock()
            return found
        }
        if !force, let miss = lastMiss, Date().timeIntervalSince(miss) < 60 {
            locateLock.unlock()
            return nil
        }
        locateLock.unlock()
        let path = YouTubeToolchain.locate().ffmpeg
        locateLock.lock()
        foundFFmpeg = path
        lastMiss = path == nil ? Date() : nil
        locateLock.unlock()
        return path
    }
}
