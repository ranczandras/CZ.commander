import XCTest
@testable import CZCommanderCore

/// Small files are copied several at a time; the result must be the same as one by one.
final class SmallFilePoolTests: XCTestCase {
    private var root = ""
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("czc-pool-\(UUID().uuidString)").path
        try fm.createDirectory(atPath: root + "/dst", withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(atPath: root) }

    private func write(_ rel: String, _ text: String) {
        let p = root + "/" + rel
        try? fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        XCTAssertTrue(fm.createFile(atPath: p, contents: Data(text.utf8)))
    }

    private func read(_ rel: String) -> String? { try? String(contentsOfFile: root + "/" + rel, encoding: .utf8) }

    private func makeTree(files: Int, prefix: String = "new") {
        for i in 0..<files { write("src/T/d\(i % 7)/e\(i % 3)/f\(i).txt", "\(prefix)-\(i)") }
    }

    private func rel(_ i: Int) -> String { "dst/T/d\(i % 7)/e\(i % 3)/f\(i).txt" }

    private func leftovers() -> [String] {
        (fm.enumerator(atPath: root + "/dst")?.allObjects as? [String] ?? []).filter { $0.contains(".czbackup-") }
    }

    private func date(_ path: String) throws -> Date {
        try XCTUnwrap(try fm.attributesOfItem(atPath: path)[.modificationDate] as? Date)
    }

    func testManyFilesArriveWithContentCountsAndFolderDates() throws {
        makeTree(files: 600)
        write("src/T/big.bin", String(repeating: "x", count: 3 << 20))
        try fm.createSymbolicLink(atPath: root + "/src/T/link", withDestinationPath: "big.bin")
        let old = Date(timeIntervalSince1970: 1_000_000_000)
        for d in ["src/T/d0/e0", "src/T/d0", "src/T"] {
            try fm.setAttributes([.modificationDate: old], ofItemAtPath: root + "/" + d)
        }
        var last = FileOperationProgress()
        var bytes: [Int64] = []
        try TransferEngine.copyOrMove(sources: [root + "/src/T"], to: root + "/dst", isMove: false,
                                      control: TransferControl()) { last = $0; bytes.append($0.processedBytes) }
        for i in 0..<600 { XCTAssertEqual(read(rel(i)), "new-\(i)") }
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: root + "/dst/T/link"), "big.bin")
        XCTAssertEqual(last.processedFiles, 602)
        XCTAssertEqual(last.totalFiles, 602)
        XCTAssertEqual(last.processedBytes, last.totalBytes)
        XCTAssertEqual(bytes, bytes.sorted(), "progress never goes back")
        for d in ["dst/T/d0/e0", "dst/T/d0", "dst/T"] {
            XCTAssertEqual(try date(root + "/" + d).timeIntervalSince1970, old.timeIntervalSince1970, accuracy: 1, d)
        }
    }

    func testReadOnlyFolderIsFilledBeforeItIsLocked() throws {
        for i in 0..<50 { write("src/T/locked/f\(i).txt", "x") }
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root + "/src/T/locked")
        defer {
            for s in ["src", "dst"] { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root + "/\(s)/T/locked") }
        }
        try TransferEngine.copyOrMove(sources: [root + "/src/T"], to: root + "/dst", isMove: false)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root + "/dst/T/locked").count, 50)
        XCTAssertEqual(try fm.attributesOfItem(atPath: root + "/dst/T/locked")[.posixPermissions] as? Int, 0o555)
    }

    func testOverwriteAllReplacesEverythingAndLeavesNoBackups() throws {
        makeTree(files: 200)
        for i in 0..<200 { write(rel(i), "old") }
        try TransferEngine.copyOrMove(sources: [root + "/src/T"], to: root + "/dst", isMove: false,
                                      options: FileOperationOptions(overwritePolicy: .overwriteAll))
        for i in 0..<200 { XCTAssertEqual(read(rel(i)), "new-\(i)") }
        XCTAssertEqual(leftovers(), [])
    }

    func testRenamePolicyKeepsBothForEveryFile() throws {
        makeTree(files: 60)
        for i in 0..<60 { write(rel(i), "old") }
        try TransferEngine.copyOrMove(sources: [root + "/src/T"], to: root + "/dst", isMove: false,
                                      options: FileOperationOptions(overwritePolicy: .autoRenameSource))
        for i in 0..<60 { XCTAssertEqual(read(rel(i)), "old") }
        let all = fm.enumerator(atPath: root + "/dst")!.allObjects as! [String]
        XCTAssertEqual(all.filter { $0.hasSuffix(".txt") }.count, 120)
    }

    /// Several sources with one target name: the second one must see the first, not collide with it.
    func testSameTargetNameTwiceInOneJob() throws {
        var sources: [String] = []
        for i in 0..<20 { write("src/s\(i)/same.txt", "\(i)"); sources.append(root + "/src/s\(i)/same.txt") }
        try TransferEngine.copyOrMove(sources: sources, to: root + "/dst", isMove: false,
                                      options: FileOperationOptions(overwritePolicy: .autoRenameSource))
        let names = try fm.contentsOfDirectory(atPath: root + "/dst")
        XCTAssertEqual(Set(names.compactMap { read("dst/" + $0) }), Set((0..<20).map(String.init)))
    }

    func testFailedFileStopsTheJobAndKeepsOldTargets() throws {
        makeTree(files: 200)
        for i in 0..<200 { write(rel(i), "old") }
        let bad = root + "/src/T/d3/e1/f10.txt"
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: bad)
        XCTAssertThrowsError(try TransferEngine.copyOrMove(sources: [root + "/src/T"], to: root + "/dst", isMove: false,
                                                           options: FileOperationOptions(overwritePolicy: .overwriteAll))) {
            XCTAssertFalse($0 is TransferCancelledError, "the real reason is reported")
        }
        for i in 0..<200 {
            let text = read(rel(i))
            XCTAssertTrue(text == "old" || text == "new-\(i)", "\(i): \(text ?? "missing")")
        }
        XCTAssertEqual(read(rel(10)), "old")
        XCTAssertEqual(leftovers(), [])
    }

    func testCancelHalfwayLeavesWholeFilesOnly() throws {
        makeTree(files: 1500)
        for i in 0..<1500 { write(rel(i), "old") }
        let control = TransferControl()
        let seen = expectation(description: "cancelled")
        DispatchQueue.global().async {
            do {
                try TransferEngine.copyOrMove(sources: [self.root + "/src/T"], to: self.root + "/dst", isMove: false,
                                              options: FileOperationOptions(overwritePolicy: .overwriteAll), control: control)
                XCTFail("must be cancelled")
            } catch {
                XCTAssertTrue(error is TransferCancelledError)
            }
            seen.fulfill()
        }
        while read("dst/T/d0/e0/f0.txt") != "new-0" { usleep(200) }
        control.cancel()
        wait(for: [seen], timeout: 10)
        for i in 0..<1500 {
            let text = read(rel(i))
            XCTAssertTrue(text == "old" || text == "new-\(i)", "\(i): \(text ?? "missing")")
        }
        XCTAssertEqual(leftovers(), [])
    }

    func testPauseStopsTheWorkersAndResumeFinishes() throws {
        makeTree(files: 1500)
        let control = TransferControl()
        let finished = expectation(description: "finished")
        DispatchQueue.global().async {
            do {
                try TransferEngine.copyOrMove(sources: [self.root + "/src/T"], to: self.root + "/dst", isMove: false, control: control)
            } catch {
                XCTFail("\(error)")
            }
            finished.fulfill()
        }
        func count() -> Int { (fm.enumerator(atPath: root + "/dst")?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".txt") }.count }
        while !fm.fileExists(atPath: root + "/dst/T/d0/e0/f0.txt") { usleep(200) }
        control.pause()
        Thread.sleep(forTimeInterval: 0.3)
        let atPause = count()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(count(), atPause, "nothing is copied while paused")
        control.resume()
        wait(for: [finished], timeout: 10)
        XCTAssertEqual(count(), 1500)
    }

    /// What a move across drives removes at the end: exactly the copied files, folders in post-order.
    func testMoveLedgerHoldsEveryCopiedFile() throws {
        makeTree(files: 100)
        let reporter = TransferReporter(handler: nil)
        let ledger = TransferEngine.MoveLedger()
        let pool = SmallFilePool(workers: 4, sizeLimit: 1 << 20, options: FileOperationOptions(), control: nil,
                                 reporter: reporter, ledger: ledger)
        defer { pool.close() }
        _ = try TransferEngine.copyTree(src: root + "/src/T", dst: root + "/dst/T", isMove: true, options: FileOperationOptions(),
                                        control: nil, reporter: reporter, ledger: ledger, pool: pool)
        try pool.drain()
        XCTAssertEqual(Set(ledger.files).count, 100)
        XCTAssertEqual(ledger.files.count, 100)
        XCTAssertEqual(ledger.directories.last, root + "/src/T")
        for file in ledger.files { XCTAssertTrue(fm.fileExists(atPath: file.replacingOccurrences(of: "/src/", with: "/dst/"))) }
    }

    /// A full drive must end the job with the reason: it used to repeat the failed write forever.
    func testFullDriveEndsWithAnErrorAndKeepsTheSources() throws {
        func hdiutil(_ args: [String]) throws -> Int32 {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try p.run(); p.waitUntilExit()
            return p.terminationStatus
        }
        let volume = root + "/volume"
        try fm.createDirectory(atPath: volume, withIntermediateDirectories: true)
        guard try hdiutil(["create", "-size", "3m", "-fs", "APFS", "-volname", "CZTEST", root + "/v.dmg"]) == 0,
              try hdiutil(["attach", "-nobrowse", "-mountpoint", volume, root + "/v.dmg"]) == 0
        else { throw XCTSkip("no test volume") }
        defer { _ = try? hdiutil(["detach", "-force", volume]) }

        write("src/big.bin", String(repeating: "x", count: 5 << 20))
        for i in 0..<1500 { write("src/T/f\(i).txt", String(repeating: "\(i % 10)", count: 4096)) }
        for source in ["big.bin", "T"] {
            let ended = expectation(description: source)
            let path = root + "/src/" + source
            DispatchQueue.global().async {
                do {
                    try TransferEngine.copyOrMove(sources: [path], to: volume, isMove: true)
                    XCTFail("does not fit")
                } catch {
                    XCTAssertEqual((error as NSError).code, Int(ENOSPC), "\(error)")
                }
                ended.fulfill()
            }
            wait(for: [ended], timeout: 20)
        }
        XCTAssertFalse(fm.fileExists(atPath: volume + "/big.bin"), "no partial file stays")
        XCTAssertTrue(fm.fileExists(atPath: root + "/src/big.bin"))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root + "/src/T").count, 1500)
        for name in try fm.contentsOfDirectory(atPath: volume + "/T") {
            XCTAssertEqual(try fm.attributesOfItem(atPath: volume + "/T/" + name)[.size] as? Int, 4096, name)
        }
    }
}
