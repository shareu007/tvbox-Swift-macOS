import XCTest
@testable import TVBox

final class SearchResultGroupTests: XCTestCase {
    func testGroupsOnlineAndCloudVariantsButKeepsDistinctSeasons() {
        let videos = [
            Movie.Video(id: "1", name: "测试剧", sourceKey: "online"),
            Movie.Video(id: "1", name: "《测试剧》 [4K] 全24集", sourceKey: "cloud"),
            Movie.Video(id: "2", name: "测试剧 第二季", sourceKey: "cloud")
        ]
        let groups = SearchResultGroup.aggregate(videos)
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].resources.count, 2)
        XCTAssertNotEqual(videos[0].resourceID, videos[1].resourceID)
    }

    func testDeduplicatesOnlyWithinSameSource() {
        let video = Movie.Video(id: "1", name: "测试剧", sourceKey: "a")
        var anotherSource = video
        anotherSource.sourceKey = "b"
        XCTAssertEqual(SearchResultGroup.aggregate([video, video, anotherSource])[0].resources.count, 2)
    }

    func testDoesNotMergeRemakesOrAmbiguousMissingYears() {
        var first = Movie.Video(id: "1", name: "测试剧", sourceKey: "a")
        first.year = "2020"
        var remake = Movie.Video(id: "2", name: "测试剧", sourceKey: "b")
        remake.year = "2024"
        let unknown = Movie.Video(id: "3", name: "测试剧", sourceKey: "c")
        XCTAssertEqual(SearchResultGroup.aggregate([first, remake, unknown]).count, 3)
        XCTAssertEqual(SearchResultGroup.aggregate([first, unknown]).count, 1)
    }

    func testPreservesSequelNumbersAndMeaningfulTitleWords() {
        for title in ["测试剧2", "测试剧 第2季", "1984", "完结", "4K", "测试剧：归来"] {
            XCTAssertEqual(SearchResultGroup.title(for: title), title)
        }
    }

    func testStripsStackedQualitySuffixesConsistentlyAcrossRepeatedCalls() {
        let cases = [
            "《测试剧》 [4K] 全24集": "测试剧",
            "测试剧 1080P 国语 中字": "测试剧",
            "测试剧（更新至第 12 集）": "测试剧",
            "  测试剧【蓝光】【完结】  ": "测试剧",
            "《》": "《》"
        ]
        // 第二轮命中缓存，结果必须与首次计算一致。
        for _ in 0..<2 {
            for (name, expected) in cases {
                XCTAssertEqual(SearchResultGroup.title(for: name), expected, name)
            }
        }
    }

    func testGroupsCaseAndWidthVariantsTogether() {
        let videos = [
            Movie.Video(id: "1", name: "Test Show", sourceKey: "a"),
            Movie.Video(id: "2", name: "Ｔｅｓｔ ｓｈｏｗ", sourceKey: "b")
        ]
        XCTAssertEqual(SearchResultGroup.aggregate(videos).count, 1)
    }
}
