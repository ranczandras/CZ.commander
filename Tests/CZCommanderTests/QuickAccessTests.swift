import XCTest
@testable import CZCommanderCore

final class QuickAccessTests: XCTestCase {
    private var root = ""
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("czc-qa-\(UUID().uuidString)").path
        try fm.createDirectory(atPath: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? fm.removeItem(atPath: root) }

    // MARK: Palette, history, shelf

    func testPaletteRanking() throws {
        let start = try XCTUnwrap(PaletteMatcher.score("arch", "Archive files"))
        let word = try XCTUnwrap(PaletteMatcher.score("arch", "Test Archive"))
        let inside = try XCTUnwrap(PaletteMatcher.score("arch", "Search"))
        let letters = try XCTUnwrap(PaletteMatcher.score("mrt", "Multi-Rename Tool"))
        XCTAssertGreaterThan(start, word)
        XCTAssertGreaterThan(word, inside)
        XCTAssertGreaterThan(inside, letters)
        XCTAssertNil(PaletteMatcher.score("xyz", "Multi-Rename Tool"))
        XCTAssertNotNil(PaletteMatcher.score("tool multi", "Multi-Rename Tool"), "words in any order")
        XCTAssertNotNil(PaletteMatcher.score("keptar", "Képtár"), "accents do not matter")
    }

    func testRecentFoldersNewestFirstWithoutDoubles() {
        var data = QuickAccessData()
        ["/a", "/b", "/a", "/"].forEach { data.visited($0) }
        XCTAssertEqual(data.recentFolders, ["/a", "/b"])
        for i in 0..<400 { data.visited("/f\(i)") }
        XCTAssertEqual(data.recentFolders.count, 300)
        XCTAssertEqual(data.recentFolders.first, "/f399")
    }

    func testShelfTakesEachItemOnce() {
        var data = QuickAccessData()
        XCTAssertEqual(data.addToShelf(["/a", "/b"]), 2)
        XCTAssertEqual(data.addToShelf(["/b", "/c"]), 1)
        XCTAssertEqual(data.shelf, ["/a", "/b", "/c"])
    }

    // MARK: Treemap

    func testTreemapFillsTheAreaInProportion() {
        let weights: [Double] = [600, 300, 200, 100, 50, 20, 5, 1, 0]
        let bounds = CGRect(x: 10, y: 20, width: 640, height: 360)
        let rects = Treemap.layout(weights, in: bounds)
        XCTAssertEqual(rects.count, weights.count)
        let unit = Double(bounds.width * bounds.height) / weights.reduce(0, +)
        for (weight, rect) in zip(weights, rects) {
            XCTAssertEqual(Double(rect.width * rect.height), weight * unit, accuracy: 0.01)
            if weight > 0 { XCTAssertTrue(bounds.insetBy(dx: -0.01, dy: -0.01).contains(rect), "\(rect)") }
        }
        for i in rects.indices { for j in rects.indices where j > i {
            let both = rects[i].intersection(rects[j])
            XCTAssertTrue(both.isNull || both.width * both.height < 0.01, "\(i) and \(j) overlap")
        } }
        XCTAssertEqual(Treemap.layout([], in: bounds), [])
        XCTAssertEqual(Treemap.layout([0, 0], in: bounds), [.zero, .zero])
    }

    func testDiskSpaceListsTheBiggestChildren() throws {
        try fm.createDirectory(atPath: root + "/A/deep/er", withIntermediateDirectories: true)
        try Data(count: 3000).write(to: URL(fileURLWithPath: root + "/A/deep/er/x.bin"))
        try Data(count: 1000).write(to: URL(fileURLWithPath: root + "/A/deep/y.bin"))
        try Data(count: 500).write(to: URL(fileURLWithPath: root + "/A/small.bin"))
        try Data(count: 200).write(to: URL(fileURLWithPath: root + "/top.bin"))
        let result = try DiskSpaceAnalyzerEngine.analyzeDirectory(at: root)
        XCTAssertEqual(result.totalBytes, 4700)
        XCTAssertEqual(result.entries.map(\.name), ["A", "top.bin"])
        XCTAssertEqual(result.entries[0].children, [DiskSpaceChild(name: "deep", sizeBytes: 4000), DiskSpaceChild(name: "small.bin", sizeBytes: 500)])
        XCTAssertThrowsError(try DiskSpaceAnalyzerEngine.analyzeDirectory(at: root, shouldStop: { true }))
    }

    // MARK: Which program uses it?

    func testParsesLsofAndKeepsOnlyWantedPaths() {
        let output = "p10\ncAdobe\\x20App\nLme\nn/Volumes/USB/a.mov\nn/Volumes/USB2/b.mov\np11\ncother\nLme\nn/tmp/x\np12\ncsh\nLme\nn/Volumes/USB\n"
        let users = FileUsersEngine.parse(output, below: ["/Volumes/USB"])
        XCTAssertEqual(users.map(\.name), ["Adobe App", "sh"])
        XCTAssertEqual(users[0].files, ["/Volumes/USB/a.mov"])
    }

    func testFindsAFileThatIsReallyOpen() throws {
        let path = root + "/open.txt"
        fm.createFile(atPath: path, contents: Data("x".utf8))
        let handle = try XCTUnwrap(FileHandle(forReadingAtPath: path))
        defer { try? handle.close() }
        let users = try FileUsersEngine.users(of: [root])
        XCTAssertTrue(users.contains { $0.pid == ProcessInfo.processInfo.processIdentifier }, "\(users)")
    }

    // MARK: Folder changes

    func testWatcherReportsTheFolderButNotItsSubfolders() throws {
        try fm.createDirectory(atPath: root + "/sub", withIntermediateDirectories: true)
        let lock = NSLock()
        var count = 0
        let watcher = FolderWatcher { _ in lock.withLock { count += 1 } }
        func seen() -> Int { lock.withLock { count } }
        watcher.watch(root)
        Thread.sleep(forTimeInterval: 1.5)  // events of the setup itself
        let before = seen()
        fm.createFile(atPath: root + "/sub/inner.txt", contents: nil)
        Thread.sleep(forTimeInterval: 1.2)
        XCTAssertEqual(seen(), before, "a change inside a subfolder")
        fm.createFile(atPath: root + "/new.txt", contents: nil)
        for _ in 0..<50 where seen() == before { Thread.sleep(forTimeInterval: 0.1) }
        XCTAssertGreaterThan(seen(), before)
        watcher.watch(nil)
    }

    @MainActor
    func testFolderChangeKeepsCursorSelectionAndSizes() throws {
        for name in ["b", "d", "f"] { fm.createFile(atPath: root + "/\(name).txt", contents: Data("1".utf8)) }
        try fm.createDirectory(atPath: root + "/folder", withIntermediateDirectories: true)
        let panel = PanelController(side: .left, initialPath: root)
        func index(_ name: String) throws -> Int { try XCTUnwrap(panel.displayedItems.firstIndex { $0.name == name }) }
        panel.setCursor(to: try index("d.txt"))
        for name in ["b.txt", "f.txt"] { panel.setSelection(ofItemID: panel.displayedItems[try index(name)].id, selected: true) }
        panel.activeTab.calculatedDirSizes[panel.displayedItems[try index("folder")].fullPath] = 42
        let scrolls = panel.scrollRequestSerial

        fm.createFile(atPath: root + "/a.txt", contents: nil)
        try fm.removeItem(atPath: root + "/b.txt")
        panel.applyFolderChange(try FileSystemEngine.listDirectory(at: root), of: root, hidden: false)

        XCTAssertEqual(panel.displayedItems.filter { !$0.isParentDirectoryEntry }.map(\.name), ["folder", "a.txt", "d.txt", "f.txt"])
        XCTAssertEqual(panel.focusedItem?.name, "d.txt")
        XCTAssertEqual(panel.selectedItemsOnly.map(\.name), ["f.txt"])
        XCTAssertEqual(panel.displayedItems[try index("folder")].calculatedDirectorySize, 42)
        XCTAssertEqual(panel.scrollRequestSerial, scrolls, "the list does not scroll")

        // An answer for a folder the panel has left is dropped.
        panel.applyFolderChange([], of: "/elsewhere", hidden: false)
        XCTAssertEqual(panel.displayedItems.count, 5)
    }
}
