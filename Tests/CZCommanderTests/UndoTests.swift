import XCTest
@testable import CZCommanderCore

final class UndoTests: XCTestCase {
    private var root = ""
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.homeDirectoryForCurrentUser.path + "/.cache/czc-undo-\(UUID().uuidString)"
        for d in ["src", "dst"] { try fm.createDirectory(atPath: root + "/" + d, withIntermediateDirectories: true) }
    }

    override func tearDownWithError() throws { try? fm.removeItem(atPath: root) }

    private func write(_ rel: String, _ text: String) {
        let p = root + "/" + rel
        try? fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        XCTAssertTrue(fm.createFile(atPath: p, contents: Data(text.utf8)))
    }
    private func read(_ rel: String) -> String? { try? String(contentsOfFile: root + "/" + rel, encoding: .utf8) }
    private func has(_ rel: String) -> Bool { UndoEngine.exists(root + "/" + rel) }

    /// Runs a copy / move and returns its undo record.
    private func transfer(_ names: [String], move: Bool, policy: OverwritePolicy = .overwriteAll) throws -> UndoRecord {
        let journal = TransferJournal()
        try TransferEngine.copyOrMove(sources: names.map { root + "/src/" + $0 }, to: root + "/dst", isMove: move,
                                      options: FileOperationOptions(overwritePolicy: policy), journal: journal)
        return try XCTUnwrap(UndoRecord(title: "t", journal: journal, isMove: move))
    }

    func testUndoCopyRemovesOnlyWhatWasNew() throws {
        write("src/A/new.txt", "n"); write("src/A/deep/x.txt", "x"); write("src/A/same.txt", "fresh"); write("src/b.txt", "b")
        write("dst/A/keep.txt", "keep"); write("dst/A/same.txt", "stale")
        let record = try transfer(["A", "b.txt"], move: false)
        XCTAssertNotNil(record.note, "the overwritten file is mentioned")
        let result = try UndoEngine.run(record)
        XCTAssertEqual(result.problems, [])
        XCTAssertEqual(result.undone, 3, "new.txt, the folder deep and b.txt")
        XCTAssertEqual(read("dst/A/keep.txt"), "keep")
        XCTAssertEqual(read("dst/A/same.txt"), "fresh")
        for gone in ["dst/A/new.txt", "dst/A/deep", "dst/b.txt"] { XCTAssertFalse(has(gone), gone) }
        XCTAssertEqual(read("src/A/deep/x.txt"), "x")
    }

    func testUndoCopyKeepsAFileEditedSince() throws {
        write("src/a.txt", "a")
        let record = try transfer(["a.txt"], move: false)
        write("dst/a.txt", "my edits")
        let result = try UndoEngine.run(record)
        XCTAssertEqual(result.undone, 0)
        XCTAssertEqual(result.problems.count, 1)
        XCTAssertEqual(read("dst/a.txt"), "my edits")
    }

    func testUndoCopyGivesTheOldFileItsNameBack() throws {
        write("src/a.txt", "new"); write("dst/a.txt", "old")
        let record = try transfer(["a.txt"], move: false, policy: .autoRenameTarget)
        XCTAssertEqual(read("dst/a.txt"), "new")
        XCTAssertEqual(try UndoEngine.run(record).problems, [])
        XCTAssertEqual(read("dst/a.txt"), "old")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root + "/dst"), ["a.txt"])
    }

    func testUndoMoveIncludingAMergedFolder() throws {
        write("src/A/one.txt", "1"); write("src/A/sub/two.txt", "2"); write("src/b.txt", "b"); write("dst/A/keep.txt", "keep")
        let record = try transfer(["A", "b.txt"], move: true)
        XCTAssertFalse(has("src/A"))
        XCTAssertEqual(try UndoEngine.run(record).problems, [])
        XCTAssertEqual(read("src/A/one.txt"), "1")
        XCTAssertEqual(read("src/A/sub/two.txt"), "2")
        XCTAssertEqual(read("src/b.txt"), "b")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root + "/dst/A"), ["keep.txt"])
    }

    func testUndoMoveNeverOverwritesTheOldPlace() throws {
        write("src/a.txt", "moved")
        let record = try transfer(["a.txt"], move: true)
        write("src/a.txt", "newer file")
        let result = try UndoEngine.run(record)
        XCTAssertEqual(result.undone, 0)
        XCTAssertEqual(result.problems.count, 1)
        XCTAssertEqual(read("src/a.txt"), "newer file")
        XCTAssertEqual(read("dst/a.txt"), "moved")
    }

    func testUndoDeletePutsEverythingBack() throws {
        write("src/a.txt", "a"); write("src/D/x.txt", "x")
        var steps: [UndoStep] = []
        try FileSystemEngine.deleteItems(atPaths: [root + "/src/a.txt", root + "/src/D"], moveToTrash: true,
                                         didTrash: { steps.append(.restoreFromTrash(trashed: $1, original: $0)) })
        XCTAssertEqual(steps.count, 2)
        XCTAssertFalse(has("src/D"))
        let result = try UndoEngine.run(UndoRecord(title: "t", steps: steps))
        XCTAssertEqual(result.problems, [])
        XCTAssertEqual(read("src/a.txt"), "a")
        XCTAssertEqual(read("src/D/x.txt"), "x")
    }

    func testUndoNewFoldersKeepsOnesInUse() throws {
        var made: [String] = []
        try FileSystemEngine.createDirectories(expression: "one/two|three", in: root + "/src", didCreate: { made.append($0) })
        XCTAssertEqual(made.map { String($0.dropFirst(root.count + 5)) }, ["one", "one/two", "three"])
        write("src/three/file.txt", "x")
        let result = try UndoEngine.run(UndoRecord(title: "t", steps: made.map { .removeEmptyFolder($0) }))
        XCTAssertFalse(has("src/one"))
        XCTAssertEqual(read("src/three/file.txt"), "x")
        XCTAssertEqual(result.problems.count, 1)
    }

    func testUndoRenameAlsoWhenOnlyTheCaseChanged() throws {
        write("src/New.txt", "x")
        let step = UndoStep.moveBack(current: root + "/src/New.txt", original: root + "/src/new.txt")
        XCTAssertEqual(try UndoEngine.run(UndoRecord(title: "t", steps: [step])).problems, [])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root + "/src"), ["new.txt"])
    }

    func testUndoSwappedNamesOfOneBatch() throws {
        write("src/a.txt", "was b"); write("src/b.txt", "was a")
        let p = root + "/src/"
        let result = try UndoEngine.run(UndoRecord(title: "t", steps: [.renameBatch([(p + "a.txt", p + "b.txt"), (p + "b.txt", p + "a.txt")])]))
        XCTAssertEqual(result.problems, [])
        XCTAssertEqual(read("src/a.txt"), "was a")
        XCTAssertEqual(read("src/b.txt"), "was b")
    }

    func testMissingDriveLeavesTheRecordUsable() {
        let step = UndoStep.moveBack(current: root + "/src/x", original: "/Volumes/CZ-no-such-drive/x")
        XCTAssertThrowsError(try UndoEngine.run(UndoRecord(title: "t", steps: [step]))) { XCTAssertTrue($0 is UndoDriveMissingError) }
    }

    /// A stopped copy can be taken back too: what had arrived goes away, the sources stay.
    func testUndoAfterACancelledCopy() throws {
        for i in 0..<30 { write("src/f\(i).txt", "\(i)") }
        write("dst/f29.txt", "old")
        let control = TransferControl()
        control.conflictResolver = { _ in .cancel }
        let journal = TransferJournal()
        XCTAssertThrowsError(try TransferEngine.copyOrMove(sources: (0..<30).map { root + "/src/f\($0).txt" }, to: root + "/dst", isMove: true,
                                                           options: FileOperationOptions(overwritePolicy: .ask), control: control, journal: journal))
        let record = try XCTUnwrap(UndoRecord(title: "t", journal: journal, isMove: true))
        _ = try UndoEngine.run(record)
        for i in 0..<30 { XCTAssertEqual(read("src/f\(i).txt"), "\(i)") }
    }

    /// The real thing: to another drive and back, with a folder that is merged.
    func testUndoMoveBetweenDrives() throws {
        func hdiutil(_ args: [String]) throws -> Int32 {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil"); p.arguments = args
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try p.run(); p.waitUntilExit()
            return p.terminationStatus
        }
        let volume = root + "/volume"
        try fm.createDirectory(atPath: volume, withIntermediateDirectories: true)
        guard try hdiutil(["create", "-size", "20m", "-fs", "APFS", "-volname", "CZTEST", root + "/v.dmg"]) == 0,
              try hdiutil(["attach", "-nobrowse", "-mountpoint", volume, root + "/v.dmg"]) == 0
        else { throw XCTSkip("no test volume") }
        defer { _ = try? hdiutil(["detach", "-force", volume]) }
        for i in 0..<200 { write("src/A/d\(i % 5)/f\(i).txt", "\(i)") }
        write("src/A/top.txt", "top"); write("volume/A/keep.txt", "keep")
        let journal = TransferJournal()
        try TransferEngine.copyOrMove(sources: [root + "/src/A"], to: volume, isMove: true, journal: journal)
        XCTAssertFalse(has("src/A"))
        let record = try XCTUnwrap(UndoRecord(title: "t", journal: journal, isMove: true))
        XCTAssertTrue(record.copiesBetweenDrives)

        let cancelled = TransferControl(); cancelled.cancel()
        XCTAssertThrowsError(try UndoEngine.run(record, control: cancelled))
        XCTAssertEqual(read("volume/A/top.txt"), "top", "a cancelled undo changes nothing")

        XCTAssertEqual(try UndoEngine.run(record).problems, [])
        for i in 0..<200 { XCTAssertEqual(read("src/A/d\(i % 5)/f\(i).txt"), "\(i)") }
        XCTAssertEqual(read("src/A/top.txt"), "top")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: volume + "/A"), ["keep.txt"])
    }
}
