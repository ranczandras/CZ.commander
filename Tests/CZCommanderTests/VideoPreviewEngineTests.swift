import XCTest
@testable import CZCommanderCore

final class VideoPreviewEngineTests: XCTestCase {
    private var root = ""
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("czc-vp-\(UUID().uuidString)").path
        try fm.createDirectory(atPath: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? fm.removeItem(atPath: root) }

    private func u32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }
    private func atom(_ type: String, _ body: Data) -> Data { u32(UInt32(8 + body.count)) + Data(type.utf8) + body }

    /// ftyp + mdat (media first, as cameras / Resolume write it) + moov with one track of `codec`.
    private func movie(codec: String, mdat: Data = Data(count: 4096)) -> Data {
        let entry = u32(16) + Data(codec.utf8) + Data(count: 8)
        let stsd = atom("stsd", u32(0) + u32(1) + entry)
        let trak = atom("trak", atom("tkhd", Data(count: 84)) + atom("mdia", atom("minf", atom("stbl", stsd))))
        return atom("ftyp", Data("qt  ".utf8) + u32(0)) + atom("mdat", mdat) + atom("moov", atom("mvhd", Data(count: 100)) + trak)
    }

    private func write(_ name: String, _ data: Data) -> String {
        let path = root + "/" + name
        fm.createFile(atPath: path, contents: data)
        return path
    }

    func testDetectsDXV3InQuickTime() {
        let path = write("loop.mov", movie(codec: "DXD3"))
        XCTAssertEqual(VideoPreviewEngine.videoCodec(path: path), "DXD3")
        XCTAssertTrue(VideoPreviewEngine.needsConvertedPreview(path: path))
    }

    func testDetectsHapAndDXV2() {
        XCTAssertTrue(VideoPreviewEngine.needsConvertedPreview(path: write("a.mov", movie(codec: "Hap1"))))
        XCTAssertTrue(VideoPreviewEngine.needsConvertedPreview(path: write("b.mov", movie(codec: "DXDI"))))
    }

    func testPlayableCodecsAreLeftToQuickLook() {
        let path = write("clip.mp4", movie(codec: "avc1"))
        XCTAssertEqual(VideoPreviewEngine.videoCodec(path: path), "avc1")
        XCTAssertFalse(VideoPreviewEngine.needsConvertedPreview(path: path))
        XCTAssertFalse(VideoPreviewEngine.needsConvertedPreview(path: write("notes.txt", Data("DXD3".utf8))))
    }

    func testDamagedHeadersDoNotCrash() {
        XCTAssertFalse(VideoPreviewEngine.needsConvertedPreview(path: write("empty.mov", Data())))
        XCTAssertFalse(VideoPreviewEngine.needsConvertedPreview(path: write("junk.mov", Data(repeating: 0xFF, count: 64))))
        var truncated = movie(codec: "DXD3")
        truncated.removeLast(20)
        _ = VideoPreviewEngine.videoCodec(path: write("cut.mov", truncated))
    }

    func testPreviewPathFollowsFileVersion() throws {
        let path = write("loop.mov", movie(codec: "DXD3"))
        let cache = URL(fileURLWithPath: root + "/cache")
        let first = try XCTUnwrap(VideoPreviewEngine.previewPath(for: path, cacheDirectory: cache))
        XCTAssertTrue(first.hasSuffix("/loop.mp4"))
        XCTAssertNil(VideoPreviewEngine.cachedPreview(for: path, cacheDirectory: cache))
        fm.createFile(atPath: path, contents: movie(codec: "DXD3", mdat: Data(count: 9000)))
        XCTAssertNotEqual(VideoPreviewEngine.previewPath(for: path, cacheDirectory: cache), first, "a changed clip gets a new preview")
    }

    func testProgressParsing() {
        let state = FFmpegProgressState()
        XCTAssertNil(state.consume(Data("Input #0, mov\n  Duration: 00:00:10.00, start: 0.000000, bitrate: 1 kb/s\n".utf8)))
        let f = state.consume(Data("frame=  75 fps=0.0 q=-0.0 size=0kB time=00:00:02.50 bitrate=N/A speed=5x\r".utf8))
        XCTAssertEqual(f ?? -1, 0.25, accuracy: 0.0001)
        XCTAssertEqual(VideoPreviewEngine.parseTimestamp("01:02:03.5") ?? -1, 3723.5, accuracy: 0.0001)
        XCTAssertNil(VideoPreviewEngine.parseTimestamp("N/A"))
    }
}
