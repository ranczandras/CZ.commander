import XCTest
import Compression
@testable import CZCommanderCore

final class ArchiveExtrasTests: XCTestCase {
    private var root: String!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("czc-arx-\(UUID().uuidString)").path
        try fm.createDirectory(atPath: root + "/out", withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(atPath: root) }

    private func run(_ tool: String, _ args: [String], in dir: String? = nil) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        if let dir { p.currentDirectoryURL = URL(fileURLWithPath: dir) }
        p.standardOutput = Pipe(); p.standardError = Pipe()
        try p.run(); p.waitUntilExit()
        return p.terminationStatus
    }

    private let payload = String(repeating: "CZ.commander unpack test line\n", count: 20000)

    func testRecognition() {
        for n in ["a.rar", "b.cab", "c.lzh", "d.pkg", "e.deb", "f.7z", "g.tgz"] {
            XCTAssertTrue(FileItem(name: n, fullPath: "/x/" + n, isDirectory: false).isArchive, n)
        }
        XCTAssertEqual(ArchiveEngine.singleFileCompression("log.txt.gz"), .gzip)
        XCTAssertEqual(ArchiveEngine.singleFileCompression("dump.sql.bz2"), .bzip2)
        XCTAssertEqual(ArchiveEngine.singleFileCompression("data.xz"), .xz)
        XCTAssertNil(ArchiveEngine.singleFileCompression("site.tar.gz"))
        XCTAssertTrue(FileItem(name: "log.txt.gz", fullPath: "/x/log.txt.gz", isDirectory: false).isUnpackable)
        XCTAssertFalse(FileItem(name: "log.txt.gz", fullPath: "/x/log.txt.gz", isDirectory: false).isArchive)
    }

    func testGzipAndBzip2() throws {
        for (tool, ext) in [("/usr/bin/gzip", "gz"), ("/usr/bin/bzip2", "bz2")] {
            let src = root + "/log-\(ext).txt"
            try payload.write(toFile: src, atomically: true, encoding: .utf8)
            XCTAssertEqual(try run(tool, ["-k", src]), 0)
            var last = FileOperationProgress()
            try ArchiveEngine.unpackArchive(archivePath: src + "." + ext, toDirectory: root + "/out",
                                            control: TransferControl()) { last = $0 }
            XCTAssertEqual(try String(contentsOfFile: root + "/out/log-\(ext).txt", encoding: .utf8), payload)
            XCTAssertEqual(last.processedFiles, 1)
            XCTAssertEqual(last.processedBytes, Int64(payload.utf8.count))
            XCTAssertFalse(fm.fileExists(atPath: root + "/out/log-\(ext).txt.czpart"))
        }
    }

    func testXZ() throws {
        let data = Data(payload.utf8)
        var compressed = Data()
        let filter = try OutputFilter(.compress, using: .lzma) { if let d = $0 { compressed.append(d) } }
        try filter.write(data); try filter.finalize()
        try compressed.write(to: URL(fileURLWithPath: root + "/data.txt.xz"))
        try ArchiveEngine.unpackArchive(archivePath: root + "/data.txt.xz", toDirectory: root + "/out", control: TransferControl())
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: root + "/out/data.txt")), data)
    }

    func testEncryptedZipAsksForPassword() throws {
        try fm.createDirectory(atPath: root + "/sec", withIntermediateDirectories: true)
        try "top secret".write(toFile: root + "/sec/secret.txt", atomically: true, encoding: .utf8)
        XCTAssertEqual(try run("/usr/bin/zip", ["-q", "-P", "letmein", root + "/locked.zip", "secret.txt"], in: root + "/sec"), 0)

        XCTAssertThrowsError(try ArchiveEngine.unpackArchive(archivePath: root + "/locked.zip", toDirectory: root + "/out",
                                                            control: TransferControl())) { error in
            let e = error as? ArchivePasswordError
            XCTAssertNotNil(e, "\(error)")
            XCTAssertEqual(e?.wrongPassword, false)
        }
        XCTAssertThrowsError(try ArchiveEngine.unpackArchive(archivePath: root + "/locked.zip", toDirectory: root + "/out",
                                                            password: "nope", control: TransferControl())) { error in
            XCTAssertEqual((error as? ArchivePasswordError)?.wrongPassword, true, "\(error)")
        }
        try ArchiveEngine.unpackArchive(archivePath: root + "/locked.zip", toDirectory: root + "/out",
                                        password: "letmein", control: TransferControl())
        XCTAssertEqual(try String(contentsOfFile: root + "/out/locked/secret.txt", encoding: .utf8), "top secret")
    }

    func testPkgListsAndUnpacks() throws {
        try fm.createDirectory(atPath: root + "/payload/usr/local/share", withIntermediateDirectories: true)
        try "hello".write(toFile: root + "/payload/usr/local/share/hello.txt", atomically: true, encoding: .utf8)
        XCTAssertEqual(try run("/usr/bin/pkgbuild", ["--quiet", "--root", root + "/payload", "--identifier", "com.example.czc",
                                                    "--version", "1", root + "/test.pkg"]), 0)
        let entries = try ArchiveEngine.listEntryNames(archivePath: root + "/test.pkg")
        XCTAssertTrue(entries.contains { $0.hasPrefix("Payload") }, "\(entries)")
        try ArchiveEngine.unpackArchive(archivePath: root + "/test.pkg", toDirectory: root + "/out", control: TransferControl())
        XCTAssertTrue(fm.fileExists(atPath: root + "/out/test/Payload"))
    }
}
