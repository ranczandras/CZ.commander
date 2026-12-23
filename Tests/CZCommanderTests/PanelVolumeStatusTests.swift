import XCTest
@testable import CZCommanderCore

@MainActor
final class PanelVolumeStatusTests: XCTestCase {
    /// Fake drives whose free space the test changes; `block` holds back one path's reading.
    private final class Drives: @unchecked Sendable {
        private let lock = NSLock()
        private var free: [String: Int64] = [:]
        let gate = DispatchSemaphore(value: 0)
        var blocked: String?
        func set(_ path: String, _ bytes: Int64) { lock.lock(); free[path] = bytes; lock.unlock() }
        func read(_ path: String) -> VolumeInfo? {
            if path == blocked { gate.wait() }
            lock.lock(); defer { lock.unlock() }
            return free[path].map { VolumeInfo(name: path, path: path, totalBytes: 100, freeBytes: $0) }
        }
    }

    private func wait(for what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), what)
    }

    func testLeavingTheStartupDiskShowsTheNewDrive() async throws {
        let drives = Drives()
        drives.set("/", 15); drives.set("/Volumes/USB", 70)
        let status = PanelVolumeStatus(read: { drives.read($0) })
        status.show(path: "/")
        try await wait(for: "startup disk") { status.info?.freeBytes == 15 }
        status.show(path: "/Volumes/USB")
        try await wait(for: "USB drive") { status.info?.path == "/Volumes/USB" && status.info?.freeBytes == 70 }
    }

    func testRefreshReadsTheSameDriveAgain() async throws {
        let drives = Drives()
        drives.set("/", 15)
        let status = PanelVolumeStatus(read: { drives.read($0) })
        status.show(path: "/")
        try await wait(for: "first value") { status.info?.freeBytes == 15 }
        drives.set("/", 9)
        status.refresh()
        try await wait(for: "new value") { status.info?.freeBytes == 9 }
    }

    func testLateAnswerOfTheOldDriveIsIgnored() async throws {
        let drives = Drives()
        drives.set("/slow", 1); drives.set("/fast", 2)
        drives.blocked = "/slow"
        let status = PanelVolumeStatus(read: { drives.read($0) })
        var shown: [String] = []
        let watch = status.$info.sink { if let p = $0?.path { shown.append(p) } }
        status.show(path: "/slow")
        status.show(path: "/fast")
        // The slow drive still hangs here: the fast one must not wait for it.
        try await wait(for: "fast drive") { status.info?.path == "/fast" }
        drives.gate.signal()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(shown, ["/fast"])
        watch.cancel()
    }

    func testPlacesWithoutAVolumeShowNothing() async throws {
        let drives = Drives()
        drives.set("/", 15)
        let status = PanelVolumeStatus(read: { drives.read($0) })
        status.show(path: "/")
        try await wait(for: "startup disk") { status.info != nil }
        status.show(path: nil)
        XCTAssertNil(status.info)
    }

    func testVolumeOfAFolderIsItsMountPoint() {
        let info = VolumeScanner.volumeInfo(containing: "/Applications")
        XCTAssertEqual(info?.path, "/")
        XCTAssertGreaterThan(info?.totalBytes ?? 0, 0)
        XCTAssertNil(VolumeScanner.volumeInfo(containing: "/no/such/folder"))
    }

    func testFormatIsNamedOnlyForDrivesThatCannotBeWritten() {
        let gb: Int64 = 1_073_741_824
        func line(_ type: String, _ readOnly: Bool) -> String {
            VolumeInfo(name: "USB", path: "/Volumes/USB", fileSystemType: type, totalBytes: 2 * gb, freeBytes: gb, isReadOnly: readOnly).tcHeaderDescription()
        }
        XCTAssertEqual(line("APFS", false), "[USB] 1.00 GB free of 2.00 GB")
        XCTAssertEqual(line("Windows NT File System (NTFS)", true), "[USB] (NTFS, read only) 1.00 GB free of 2.00 GB")
        XCTAssertEqual(line("NTFS", false), "[USB] 1.00 GB free of 2.00 GB")
        XCTAssertEqual(VolumeScanner.volumeInfo(containing: "/")?.isReadOnly, false)
        XCTAssertEqual(VolumeScanner.volumeInfo(containing: NSTemporaryDirectory())?.isReadOnly, false)
    }
}
