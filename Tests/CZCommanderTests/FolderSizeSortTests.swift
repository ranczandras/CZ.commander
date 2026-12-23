import XCTest
@testable import CZCommanderCore

@MainActor
final class FolderSizeSortTests: XCTestCase {
    private var dir = ""

    override func setUp() async throws {
        dir = NSTemporaryDirectory() + "cz-sort-" + UUID().uuidString
        let fm = FileManager.default
        for (folder, bytes) in [("a", 10), ("b", 5000), ("c", 300)] {
            try fm.createDirectory(atPath: "\(dir)/\(folder)", withIntermediateDirectories: true)
            try Data(count: bytes).write(to: URL(fileURLWithPath: "\(dir)/\(folder)/x.bin"))
        }
        try Data(count: 100).write(to: URL(fileURLWithPath: "\(dir)/small.txt"))
        try Data(count: 2000).write(to: URL(fileURLWithPath: "\(dir)/big.txt"))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(atPath: dir)
    }

    private func names(_ panel: PanelController) -> [String] {
        panel.displayedItems.filter { !$0.isParentDirectoryEntry }.map(\.name)
    }

    private func panelSortedBySize(ascending: Bool) -> PanelController {
        let panel = PanelController(side: .left, initialPath: dir)
        panel.activeTab.sortColumn = .size
        panel.activeTab.sortAscending = ascending
        // Sizes measured with Space, as the panel remembers them.
        for item in panel.displayedItems where item.isDirectory && !item.isParentDirectoryEntry {
            panel.activeTab.calculatedDirSizes[item.fullPath] = ["a": 10, "b": 5000, "c": 300][item.name]
        }
        panel.reload()
        return panel
    }

    func testMeasuredFoldersStayInNameOrder() {
        let down = panelSortedBySize(ascending: false)
        XCTAssertEqual(down.displayedItems.first { $0.name == "b" }?.calculatedDirectorySize, 5000)
        XCTAssertEqual(names(down), ["a", "b", "c", "big.txt", "small.txt"])
        XCTAssertEqual(names(panelSortedBySize(ascending: true)), ["a", "b", "c", "small.txt", "big.txt"])
    }

    func testFoldersStayTogetherWhenNotKeptFirst() {
        let down = panelSortedBySize(ascending: false)
        down.directoriesAlwaysFirst = false
        XCTAssertEqual(names(down), ["big.txt", "small.txt", "a", "b", "c"])
        let up = panelSortedBySize(ascending: true)
        up.directoriesAlwaysFirst = false
        XCTAssertEqual(names(up), ["a", "b", "c", "small.txt", "big.txt"])
    }
}
