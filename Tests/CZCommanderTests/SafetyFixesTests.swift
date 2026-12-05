import XCTest
@testable import CZCommanderCore

/// Guards for the data-safety fixes of the code review (Nov 2026).
final class SafetyFixesTests: XCTestCase {
    private var root = ""
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("czc-safety-\(UUID().uuidString)").path
        try fm.createDirectory(atPath: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? fm.removeItem(atPath: root) }

    private func write(_ rel: String, _ text: String = "x") {
        let path = root + "/" + rel
        try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        fm.createFile(atPath: path, contents: Data(text.utf8))
    }

    func testCopyIntoOwnSubfolderIsRefused() {
        write("a/b/file.txt")
        XCTAssertThrowsError(try TransferEngine.copyOrMove(sources: [root + "/a"], to: root + "/a/b", isMove: false))
        XCTAssertFalse(fm.fileExists(atPath: root + "/a/b/a"))
    }

    func testSameVolumeMoveMergesIntoExistingFolder() throws {
        write("src/Photos/new.jpg")
        write("dst/Photos/old.jpg")
        try TransferEngine.copyOrMove(sources: [root + "/src/Photos"], to: root + "/dst", isMove: true,
                                      options: FileOperationOptions(overwritePolicy: .overwriteAll))
        XCTAssertTrue(fm.fileExists(atPath: root + "/dst/Photos/old.jpg"), "files only in the target must stay")
        XCTAssertTrue(fm.fileExists(atPath: root + "/dst/Photos/new.jpg"))
        XCTAssertFalse(fm.fileExists(atPath: root + "/src/Photos"))
    }

    func testDeletingSymlinkLeavesTargetAlone() throws {
        write("target.txt")
        let target = root + "/target.txt"
        chmod(target, 0o444)
        try fm.createSymbolicLink(atPath: root + "/link", withDestinationPath: target)
        try FileSystemEngine.removeExistingUnlockingIfNeeded(atPath: root + "/link")
        let perms = try fm.attributesOfItem(atPath: target)[.posixPermissions] as? NSNumber
        XCTAssertEqual(perms?.intValue, 0o444)
    }

    func testFailedPackKeepsOldArchive() throws {
        write("old.txt", "old content")
        let archive = root + "/out.zip"
        _ = try ArchiveEngine.packFiles(sourcePaths: [root + "/old.txt"], toArchivePath: archive, options: PackOptions(format: .zip))
        let before = try Data(contentsOf: URL(fileURLWithPath: archive))
        XCTAssertThrowsError(try ArchiveEngine.packFiles(sourcePaths: [root + "/missing.txt"], toArchivePath: archive,
                                                         options: PackOptions(format: .zip)))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: archive)), before)
        let leftovers = try fm.contentsOfDirectory(atPath: root).filter { $0.hasPrefix(".czpack-") }
        XCTAssertEqual(leftovers, [])
    }

    func testMultiRenameRollsBackOnFailure() throws {
        write("one.txt"); write("two.txt")
        write("taken/x")   // "B.txt" will be a folder that is not empty: the move onto it fails
        try fm.moveItem(atPath: root + "/taken", toPath: root + "/B.txt")
        let items = try FileSystemEngine.listDirectory(at: root, showHidden: true, includeParentEntry: false)
            .filter { $0.name.hasSuffix(".txt") && !$0.isDirectory }.sorted { $0.name < $1.name }
        func row(_ item: FileItem, _ name: String) -> MultiRenamePreviewRow {
            MultiRenamePreviewRow(id: item.id, item: item, originalName: item.name, proposedName: name,
                                  hasConflict: false, conflictReason: nil)
        }
        let rows = [row(items[0], "A.txt"), row(items[1], "B.txt")]
        XCTAssertThrowsError(try MultiRenameEngine.executeRename(previewRows: rows))
        XCTAssertTrue(fm.fileExists(atPath: root + "/one.txt"))
        XCTAssertTrue(fm.fileExists(atPath: root + "/two.txt"))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root).filter { $0.hasPrefix(".tc_mrename") }, [])
    }

    func testMaskTokensKeepQuotesAndBrokenRegexMatchesNothing() {
        let m = WildcardMaskMatcher(expression: "\"* copy.jpg\"")
        XCTAssertTrue(m.matches("Beach copy.jpg"))
        XCTAssertFalse(m.matches("Beach.jpg"))
        XCTAssertFalse(WildcardMaskMatcher(expression: "([", isRegex: true).matches("anything"))
    }

    func testDecodedNamesCannotEscapeTheFolder() throws {
        let path = try SafeOutput.path(in: root, name: "../../.zshrc")
        XCTAssertEqual(path, root + "/.zshrc")
        write("dup.bin")
        XCTAssertNotEqual(try SafeOutput.path(in: root, name: "dup.bin"), root + "/dup.bin")
    }

    func testUninstallerOwnIDNeedsWholeID() {
        XCTAssertTrue(AppUninstallEngine.containsWholeID("com.google.chrome.plist", "com.google.chrome"))
        XCTAssertTrue(AppUninstallEngine.containsWholeID("eqhxz8m8av.group.com.google.chrome", "com.google.chrome"))
        XCTAssertFalse(AppUninstallEngine.containsWholeID("com.google.chrome.canary", "com.google.chrome"))
        XCTAssertFalse(AppUninstallEngine.containsWholeID("com.foo.app2.plist", "com.foo.app"))
    }

    func testSyncReplaceByCopyKeepsTargetWhenSourceMissing() throws {
        write("target.txt", "keep me")
        XCTAssertThrowsError(try DirectorySyncEngine.replaceByCopy(from: root + "/nope.txt", to: root + "/target.txt"))
        XCTAssertEqual(try String(contentsOfFile: root + "/target.txt", encoding: .utf8), "keep me")
    }

    // MARK: Audit fixes (Dec 2026)

    func testFileNeverOverwritesFolderOfSameName() throws {
        write("src/data", "file")
        write("dst/data/inner.txt", "precious")
        try TransferEngine.copyOrMove(sources: [root + "/src/data"], to: root + "/dst", isMove: false,
                                      options: FileOperationOptions(overwritePolicy: .overwriteAll))
        XCTAssertEqual(try String(contentsOfFile: root + "/dst/data/inner.txt", encoding: .utf8), "precious")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root + "/dst").filter { $0.hasPrefix("data") }.count, 2)
    }

    func testOverwriteLeavesNoBackupBehind() throws {
        write("src/a.txt", "new")
        write("dst/a.txt", "old")
        try TransferEngine.copyOrMove(sources: [root + "/src/a.txt"], to: root + "/dst", isMove: false,
                                      options: FileOperationOptions(overwritePolicy: .overwriteAll))
        XCTAssertEqual(try String(contentsOfFile: root + "/dst/a.txt", encoding: .utf8), "new")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root + "/dst"), ["a.txt"])
    }

    func testPackNeverReplacesExistingArchive() throws {
        write("one.txt", "1")
        write("two.txt", "2")
        let archive = root + "/out.zip"
        _ = try ArchiveEngine.packFiles(sourcePaths: [root + "/one.txt"], toArchivePath: archive, options: PackOptions(format: .zip))
        let before = try Data(contentsOf: URL(fileURLWithPath: archive))
        let made = try ArchiveEngine.packFiles(sourcePaths: [root + "/two.txt"], toArchivePath: archive, options: PackOptions(format: .zip))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: archive)), before)
        XCTAssertEqual(made.count, 1)
        XCTAssertNotEqual(made.first, archive)
    }

    func testStreamingChecksumsMatchKnownValues() throws {
        write("abc.txt", "abc")
        let path = root + "/abc.txt"
        XCTAssertEqual(try ChecksumEngine.computeChecksum(ofFileAt: path, kind: .crc32), "352441c2")
        XCTAssertEqual(try ChecksumEngine.computeChecksum(ofFileAt: path, kind: .md5), "900150983cd24fb0d6963f7d28e17f72")
        XCTAssertEqual(try ChecksumEngine.computeChecksum(ofFileAt: path, kind: .sha256),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testSyncDoesNotDeleteWhenLeftIsUnreadable() {
        write("right/file.txt")
        var options = SyncOptions()
        options.asymmetric = true
        let entries = DirectorySyncEngine.compareDirectories(leftRoot: root + "/missing", rightRoot: root + "/right", options: options)
        XCTAssertFalse(entries.contains { $0.direction == .deleteRight })
    }

    func testSplitStreamsAndKeepsTCFormat() throws {
        let payload = Data((0..<2500).map { UInt8($0 & 0xFF) })
        fm.createFile(atPath: root + "/big.bin", contents: payload)
        let parts = try SplitCombineEngine.splitFile(atPath: root + "/big.bin", toDirectory: root + "/out", bytesPerPart: 1000)
        XCTAssertEqual(parts.map { ($0 as NSString).lastPathComponent },
                       ["big.bin.001", "big.bin.002", "big.bin.003", "big.bin.crc"])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: parts[2])).count, 500)
        let crc = String(format: "%08X", ChecksumEngine.crc32(ofData: payload))
        XCTAssertEqual(try String(contentsOfFile: parts[3], encoding: .utf8),
                       "filename=big.bin\nsize=2500\ncrc32=\(crc)\n")
        // Exact multiple: no empty trailing part.
        let exact = try SplitCombineEngine.splitFile(atPath: root + "/big.bin", toDirectory: root + "/exact", bytesPerPart: 500)
        XCTAssertEqual(exact.count, 6)
        let res = try SplitCombineEngine.combineFiles(startingFromPath: parts[0], toDirectory: root + "/joined")
        XCTAssertTrue(res.crcVerified)
        XCTAssertEqual(res.totalBytes, 2500)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: res.outputFilePath)), payload)
        let leftovers = try fm.contentsOfDirectory(atPath: root + "/out").filter { $0.hasPrefix(".czc-") }
        XCTAssertEqual(leftovers, [])
    }

    func testSplitNeverOverwritesExistingParts() throws {
        fm.createFile(atPath: root + "/f.bin", contents: Data(repeating: 7, count: 300))
        write("out/f.bin.003", "keep")
        XCTAssertThrowsError(try SplitCombineEngine.splitFile(atPath: root + "/f.bin", toDirectory: root + "/out", bytesPerPart: 100))
        XCTAssertEqual(try String(contentsOfFile: root + "/out/f.bin.003", encoding: .utf8), "keep")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root + "/out"), ["f.bin.003"])

        write("out2/f.bin.crc", "keep")
        XCTAssertThrowsError(try SplitCombineEngine.splitFile(atPath: root + "/f.bin", toDirectory: root + "/out2", bytesPerPart: 100))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root + "/out2"), ["f.bin.crc"])
    }

    func testEncodeNeverOverwritesAndDecodePicksFreeName() throws {
        write("doc.txt", "hello")
        write("enc/doc.txt.b64", "keep")
        XCTAssertThrowsError(try EncodeDecodeEngine.encodeFile(atPath: root + "/doc.txt", toDirectory: root + "/enc", format: .mimeBase64))
        XCTAssertEqual(try String(contentsOfFile: root + "/enc/doc.txt.b64", encoding: .utf8), "keep")

        let encoded = try EncodeDecodeEngine.encodeFile(atPath: root + "/doc.txt", toDirectory: root + "/enc2", format: .uuencode)
        write("dec/doc.txt", "keep")
        let decoded = try EncodeDecodeEngine.decodeFile(atPath: encoded, toDirectory: root + "/dec")
        XCTAssertNotEqual(decoded, root + "/dec/doc.txt")
        XCTAssertEqual(try String(contentsOfFile: root + "/dec/doc.txt", encoding: .utf8), "keep")
        XCTAssertEqual(try String(contentsOfFile: decoded, encoding: .utf8), "hello")
    }
}
