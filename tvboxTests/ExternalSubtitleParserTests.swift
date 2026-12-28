import XCTest
@testable import TVBox

final class ExternalSubtitleParserTests: XCTestCase {
    func testParsesSRTAndResolvesActiveCueByTime() {
        let srt = """
        1
        00:00:01,500 --> 00:00:04,000
        <i>你好，世界</i>

        2
        00:00:05,000 --> 00:00:08,500
        第二行字幕
        双语显示
        """
        let cues = ExternalSubtitleParser.parse(text: srt, fileExtension: "srt")
        XCTAssertEqual(cues.count, 2)
        XCTAssertNil(ExternalSubtitleParser.activeText(in: cues, at: 1.0))
        XCTAssertEqual(ExternalSubtitleParser.activeText(in: cues, at: 2.0), "你好，世界")
        XCTAssertNil(ExternalSubtitleParser.activeText(in: cues, at: 4.5))
        XCTAssertEqual(ExternalSubtitleParser.activeText(in: cues, at: 6.0), "第二行字幕\n双语显示")
    }

    func testParsesASSStrippingOverrideTagsAndPreservingCommas() {
        let ass = """
        [Script Info]
        Title: Demo

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:02.00,0:00:05.50,Default,,0,0,0,,{\\an8\\fs24}第一句, 带逗号\\N第二行
        """
        let cues = ExternalSubtitleParser.parse(text: ass, fileExtension: "ass")
        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(ExternalSubtitleParser.activeText(in: cues, at: 3.0), "第一句, 带逗号\n第二行")
    }

    func testParsesWebVTTWithShortMinutesTimestamp() {
        let vtt = """
        WEBVTT

        00:10.500 --> 00:14.000 align:middle
        VTT 字幕测试
        """
        let cues = ExternalSubtitleParser.parse(text: vtt, fileExtension: "vtt")
        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(ExternalSubtitleParser.activeText(in: cues, at: 12.0), "VTT 字幕测试")
    }

    @MainActor
    func testSystemSubtitleControllerLoadsLocalAndRemoteExternalSubtitles() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let localSRT = tempDir.appendingPathComponent("demo.chs.srt")
        let srtBody = "1\n00:00:01,000 --> 00:00:05,000\n本地外挂中文字幕\n"
        try srtBody.write(to: localSRT, atomically: true, encoding: .utf8)

        let remoteBody = Data("1\n00:00:01,000 --> 00:00:05,000\n夸克网盘自动外挂字幕\n".utf8)
        let controller = SystemSubtitleController { _ in
            try SourceSubtitleFile(data: remoteBody, fileExtension: "srt")
        }

        let remote = SourceSubtitle(
            title: "movie.chs.srt",
            url: URL(string: "https://example.test/movie.chs.srt")!,
            language: "zh-Hans"
        )
        controller.setSourceSubtitles([remote])
        // 等待异步外挂字幕加载完成
        for _ in 0..<20 where controller.activeExternalCaption == nil {
            controller.updateTime(2.0)
            try await Task.sleep(for: .milliseconds(25))
        }
        controller.updateTime(2.0)
        XCTAssertEqual(controller.activeExternalCaption, "夸克网盘自动外挂字幕")

        XCTAssertTrue(controller.addLocalSubtitle(url: localSRT))
        controller.updateTime(2.0)
        XCTAssertEqual(controller.activeExternalCaption, "本地外挂中文字幕")

        controller.select(.off)
        XCTAssertNil(controller.activeExternalCaption)
    }
}
