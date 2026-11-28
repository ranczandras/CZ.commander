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
}
