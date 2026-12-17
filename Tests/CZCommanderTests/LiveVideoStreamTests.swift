import XCTest
@testable import CZCommanderCore

final class LiveVideoStreamTests: XCTestCase {
    func testParsesDXVStreamSummary() throws {
        let text = """
        Input #0, mov,mp4,m4a,3gp,3g2,mj2, from 'loop.mov':
          Duration: 00:00:12.48, start: 0.000000, bitrate: 230000 kb/s
          Stream #0:0[0x1](eng): Video: dxv (DXD3 / 0x33445844), rgba(pc), 3840x810, 229000 kb/s, 25 fps, 25 tbr, 12800 tbn (default)
        At least one output file must be specified
        """
        let info = try XCTUnwrap(VideoPreviewEngine.parseStreamInfo(text))
        XCTAssertEqual(info.width, 3840)
        XCTAssertEqual(info.height, 810)
        XCTAssertEqual(info.fps, 25)
        XCTAssertEqual(info.duration ?? 0, 12.48, accuracy: 0.001)
        XCTAssertEqual(info.codec, "dxv")
        XCTAssertFalse(info.hasAudio)
    }

    func testHapWithAudioAndFractionalRate() throws {
        let text = """
          Duration: 00:01:00.06, start: 0.000000, bitrate: 1 kb/s
          Stream #0:0[0x1](und): Video: hap (Hap1 / 0x31706148), rgb0, 1920x1080 [SAR 1:1 DAR 16:9], 1 kb/s, 29.97 fps, 29.97 tbr, 30k tbn
          Stream #0:1[0x2](und): Audio: pcm_s16le (sowt / 0x74776F73), 48000 Hz, stereo, s16, 1536 kb/s
        """
        let info = try XCTUnwrap(VideoPreviewEngine.parseStreamInfo(text))
        XCTAssertEqual(info.width, 1920)
        XCTAssertEqual(info.height, 1080)
        XCTAssertEqual(info.fps, 29.97, accuracy: 0.001)
        XCTAssertTrue(info.hasAudio)
    }

    func testMissingRateFallsBackAndNoVideoIsNil() {
        let noFps = "  Stream #0:0: Video: notchlc (nlc1 / 0x31636C6E), yuv444p12le, 1280x720, 50 tbr, 12800 tbn"
        XCTAssertEqual(VideoPreviewEngine.parseStreamInfo(noFps)?.fps, 50)
        XCTAssertNil(VideoPreviewEngine.parseStreamInfo("  Stream #0:0: Audio: aac, 48000 Hz, stereo"))
        XCTAssertNil(VideoPreviewEngine.parseStreamInfo("loop.mov: Invalid data found when processing input"))
    }

    func testOutputSizeFitsAndStaysEven() {
        XCTAssertTrue(VideoPreviewEngine.liveOutputSize(width: 3840, height: 810) == (1920, 406))
        XCTAssertTrue(VideoPreviewEngine.liveOutputSize(width: 1280, height: 720) == (1280, 720))
        XCTAssertTrue(VideoPreviewEngine.liveOutputSize(width: 1080, height: 1920) == (608, 1080))
        let odd = VideoPreviewEngine.liveOutputSize(width: 721, height: 405)
        XCTAssertEqual(odd.width % 2, 0)
        XCTAssertEqual(odd.height % 2, 0)
    }

    func testDecodeArgumentsWriteRawFramesToThePipe() {
        let args = VideoPreviewEngine.liveDecodeArguments(source: "/v/a b.mov", start: 0, width: 1920, height: 406)
        XCTAssertFalse(args.contains("-ss"))
        XCTAssertEqual(args.suffix(5), ["-pix_fmt", "bgra", "-f", "rawvideo", "pipe:1"])
        XCTAssertTrue(args.contains("scale=1920:406:flags=bilinear"))
        XCTAssertTrue(args.contains("-an"))
        let later = VideoPreviewEngine.liveDecodeArguments(source: "/v/a.mov", start: 7.5, width: 2, height: 2)
        XCTAssertEqual(later[later.firstIndex(of: "-ss")! + 1], "7.500")
        XCTAssertLessThan(later.firstIndex(of: "-ss")!, later.firstIndex(of: "-i")!, "input seek is fast and exact for intra-only codecs")
    }
}
