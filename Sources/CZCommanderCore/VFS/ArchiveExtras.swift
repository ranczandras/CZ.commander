import Foundation
import Compression

// Unpacking beyond plain archives: encrypted archives (password) and single compressed files
// (.gz / .bz2 / .xz).

/// The archive is encrypted. `wrongPassword` when a password was given but did not fit;
/// `unsupported` when the system's libarchive cannot decrypt this kind (7z / RAR encryption).
public struct ArchivePasswordError: LocalizedError, Sendable {
    public let archivePath: String
    public let wrongPassword: Bool
    public let unsupported: Bool

    public var errorDescription: String? {
        let name = (archivePath as NSString).lastPathComponent
        if unsupported {
            return "\(name) is encrypted in a way macOS cannot decrypt (7z / RAR encryption). Unpack it with The Unarchiver or 7-Zip."
        }
        return wrongPassword ? "Wrong password for \(name)." : "\(name) is protected by a password."
    }

    /// Recognises libarchive's messages for encrypted entries ("Too many incorrect passphrases"
    /// without a password, "Incorrect passphrase" with a wrong one).
    public static func from(tarErrors: [String], archivePath: String, passwordGiven: Bool = false) -> ArchivePasswordError? {
        let text = tarErrors.joined(separator: "\n").lowercased()
        if text.contains("passphrase") {
            return ArchivePasswordError(archivePath: archivePath, wrongPassword: passwordGiven, unsupported: false)
        }
        if text.contains("encryption support unavailable") || text.contains("encrypted, but currently not supported")
            || text.contains("rar encryption") || (text.contains("encrypted") && text.contains("not supported")) {
            return ArchivePasswordError(archivePath: archivePath, wrongPassword: false, unsupported: true)
        }
        return nil
    }
}

extension ArchiveEngine {
    public enum SingleFileCompression: String, Sendable {
        case gzip, bzip2, xz
    }

    /// "log.txt.gz" -> .gzip. Tarballs (.tar.gz, .tgz…) are archives, not single files.
    public static func singleFileCompression(_ name: String) -> SingleFileCompression? {
        let lower = name.lowercased()
        if lower.hasSuffix(".tar.gz") || lower.hasSuffix(".tar.bz2") || lower.hasSuffix(".tar.xz") { return nil }
        if lower.hasSuffix(".gz") { return .gzip }
        if lower.hasSuffix(".bz2") { return .bzip2 }
        if lower.hasSuffix(".xz") { return .xz }
        return nil
    }

    /// Decompresses one .gz / .bz2 / .xz file into `folder` (name without the extension) with
    /// progress, pause and cancel; an existing target goes through the "File exists" question.
    /// Returns the folder.
    @discardableResult
    public static func decompressSingleFile(_ path: String, kind: SingleFileCompression, into folder: String,
                                            control: TransferControl? = nil,
                                            progress: ((FileOperationProgress) -> Void)? = nil) throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        var target = (folder as NSString).appendingPathComponent(name.isEmpty ? "unpacked" : name)
        let inputSize = ((try? fm.attributesOfItem(atPath: path)[.size]) as? NSNumber)?.int64Value ?? 0

        var replaceExisting = false
        if let attrs = try? fm.attributesOfItem(atPath: target) {
            let conflict = TransferConflict(
                sourceName: (target as NSString).lastPathComponent, sourcePath: path, sourceSize: nil,
                sourceDate: (try? fm.attributesOfItem(atPath: path)[.modificationDate]) as? Date, targetPath: target,
                targetSize: (attrs[.size] as? NSNumber)?.int64Value, targetDate: attrs[.modificationDate] as? Date)
            switch (control ?? TransferControl()).decide(conflict, policy: .ask) {
            case .cancel: throw TransferCancelledError()
            case .skip: return folder
            case .renameCopy: target = FileSystemEngine.uniqueFilePath(for: target)
            case .renameExisting: try fm.moveItem(atPath: target, toPath: FileSystemEngine.uniqueFilePath(for: target))
            case .overwrite:
                // The old file is replaced only once the new one is complete; a folder of the same
                // name is never deleted for a file (the file gets a new name instead).
                if (attrs[.type] as? FileAttributeType) == .typeDirectory {
                    target = FileSystemEngine.uniqueFilePath(for: target)
                } else {
                    replaceExisting = true
                }
            }
        }

        let reporter = TransferReporter(handler: progress)
        reporter.progress.totalFiles = 1
        reporter.progress.currentFileName = (target as NSString).lastPathComponent
        reporter.progress.currentSourcePath = path
        reporter.progress.currentDestinationPath = target
        let part = target + ".czpart"
        try? fm.removeItem(atPath: part)
        fm.createFile(atPath: part, contents: nil)

        do {
            switch kind {
            case .gzip, .bzip2:
                // gzip keeps the original size (mod 4 GB) in its last 4 bytes: a good total.
                let total = kind == .gzip ? gzipOriginalSize(path, compressedSize: inputSize) : 0
                reporter.progress.totalBytes = total
                reporter.progress.currentFileTotal = total
                try runDecompressor(kind == .gzip ? "/usr/bin/gunzip" : "/usr/bin/bunzip2", input: path, output: part,
                                    control: control, reporter: reporter)
            case .xz:
                reporter.progress.totalBytes = inputSize  // progress by compressed bytes read
                reporter.progress.currentFileTotal = inputSize
                try decodeXZ(path, output: part, control: control, reporter: reporter)
            }
        } catch {
            try? fm.removeItem(atPath: part)
            throw error
        }
        if replaceExisting && fm.fileExists(atPath: target) {
            FileSystemEngine.unlockForReplace(atPath: target)
            do {
                _ = try fm.replaceItemAt(URL(fileURLWithPath: target), withItemAt: URL(fileURLWithPath: part))
            } catch {
                try? fm.removeItem(atPath: part)
                throw error
            }
        } else {
            try fm.moveItem(atPath: part, toPath: target)
        }
        let written = ((try? fm.attributesOfItem(atPath: target)[.size]) as? NSNumber)?.int64Value ?? 0
        reporter.progress.processedFiles = 1
        reporter.progress.processedBytes = max(reporter.progress.totalBytes, written)
        reporter.progress.totalBytes = reporter.progress.processedBytes
        reporter.emit(force: true)
        return folder
    }

    static func gzipOriginalSize(_ path: String, compressedSize: Int64) -> Int64 {
        guard compressedSize >= 18, let h = FileHandle(forReadingAtPath: path) else { return 0 }
        defer { try? h.close() }
        try? h.seek(toOffset: UInt64(compressedSize - 4))
        guard let d = try? h.read(upToCount: 4), d.count == 4 else { return 0 }
        let v = UInt32(d[0]) | UInt32(d[1]) << 8 | UInt32(d[2]) << 16 | UInt32(d[3]) << 24
        // Mod 4 GB: when the compressed file is bigger than that, the field cannot be right.
        return compressedSize > Int64(UInt32.max) ? 0 : Int64(v)
    }

    /// `gunzip -c` / `bunzip2 -c` into the part file; progress from the growing output, pause
    /// stops the process, cancel terminates it.
    static func runDecompressor(_ tool: String, input: String, output: String, control: TransferControl?,
                                reporter: TransferReporter) throws {
        guard let out = FileHandle(forWritingAtPath: output) else { throw DropboxError("Cannot write \(output).") }
        defer { try? out.close() }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = ["-c", input]
        p.standardOutput = out
        let err = Pipe()
        p.standardError = err
        try p.run()
        var stopped = false
        while p.isRunning {
            if let control {
                if control.isCancelled {
                    if stopped { kill(p.processIdentifier, SIGCONT) }
                    p.terminate(); p.waitUntilExit()
                    throw TransferCancelledError()
                }
                if control.isPaused && !stopped { kill(p.processIdentifier, SIGSTOP); stopped = true; reporter.notePaused(true) }
                if !control.isPaused && stopped { kill(p.processIdentifier, SIGCONT); stopped = false; reporter.notePaused(false) }
            }
            let size = ((try? FileManager.default.attributesOfItem(atPath: output)[.size]) as? NSNumber)?.int64Value ?? 0
            reporter.progress.processedBytes = size
            reporter.progress.currentFileBytes = size
            reporter.emit()
            usleep(100_000)
        }
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw NSError(domain: "CZCommander.Archive", code: Int(p.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: text.isEmpty ? "Could not decompress \((input as NSString).lastPathComponent)." : text])
        }
    }

    /// .xz with Apple's Compression framework (LZMA / xz container), in 1 MB steps.
    static func decodeXZ(_ input: String, output: String, control: TransferControl?, reporter: TransferReporter) throws {
        guard let inHandle = FileHandle(forReadingAtPath: input), let outHandle = FileHandle(forWritingAtPath: output) else {
            throw DropboxError("Cannot open \(input).")
        }
        defer { try? inHandle.close(); try? outHandle.close() }
        var readBytes: Int64 = 0
        let filter = try OutputFilter(.decompress, using: .lzma) { data in
            if let data { try outHandle.write(contentsOf: data) }
        }
        while true {
            if let control {
                if control.isPaused { reporter.notePaused(true); reporter.emit(force: true) }
                guard control.checkpoint() else { throw TransferCancelledError() }
                reporter.notePaused(false)
            }
            let chunk = try inHandle.read(upToCount: 1 << 20) ?? Data()
            try filter.write(chunk)
            if chunk.isEmpty { break }
            readBytes += Int64(chunk.count)
            reporter.progress.processedBytes = readBytes
            reporter.progress.currentFileBytes = readBytes
            reporter.emit()
        }
        try filter.finalize()
    }
}
