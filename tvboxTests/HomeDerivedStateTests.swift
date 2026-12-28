import XCTest
@testable import TVBox

/// 首页派生数据（筛选结果、筛选项）缓存后仍需随输入变化及时更新，且分页预取以实际展示列表为准。
@MainActor
final class HomeDerivedStateTests: XCTestCase {
    private let movie = MovieSort.SortData(id: "movie", name: "电影")

    private func videos(_ count: Int, matchingYearPrefix: Int = 0, page: Int = 1) -> [Movie.Video] {
        (0..<count).map { index in
            var video = Movie.Video(id: "p\(page)-\(index)")
            video.year = index < matchingYearPrefix ? "2024" : "2023"
            return video
        }
    }

    func testDisplayedVideosFollowInPlaceCategoryMutations() {
        let model = HomeViewModel()
        model.selectedSort = movie
        model.categoryVideos = [Movie.Video(id: "a")]
        XCTAssertEqual(model.displayedVideos.map(\.id), ["a"])
        model.categoryVideos.append(Movie.Video(id: "b"))
        XCTAssertEqual(model.displayedVideos.map(\.id), ["a", "b"])
        model.selectedSort = .home()
        model.homeVideos = [Movie.Video(id: "home")]
        XCTAssertEqual(model.displayedVideos.map(\.id), ["home"])
    }

    func testRecommendationFiltersRecomputeWhenSourceTypeChanges() async throws {
        var sort = movie
        sort.filters = [.init(key: "year", name: "年份", values: [.init(n: "2024", v: "y24")])]
        let jsonSource = SourceBean(key: "same", api: "https://example.com", type: 1)
        let xmlSource = SourceBean(key: "same", api: "https://example.com", type: 0)
        var current = jsonSource
        let model = HomeViewModel(currentSource: { current }, sortLoader: { _ in ([sort], []) }, listLoader: { _, _, _, _ in
            self.videos(2, matchingYearPrefix: 1)
        })
        await model.refresh()
        await model.selectFilter(key: "year", value: "2024")?.value
        // JSON 源由服务端按声明参数筛选，本地不再二次过滤。
        XCTAssertEqual(try XCTUnwrap(model.visibleRecommendationSections.first).videos.count, 2)

        current = xmlSource
        // XML 源忽略筛选参数，只能本地匹配；仅来源类型变化也必须让缓存失效。
        XCTAssertEqual(try XCTUnwrap(model.visibleRecommendationSections.first).videos.map(\.id), ["p1-0"])
    }

    func testScrollingPrefetchesWhenLocalFilterHidesTrailingVideos() async throws {
        let source = SourceBean(key: "test", api: "https://example.com", type: 1)
        var pages: [Int] = []
        let model = HomeViewModel(currentSource: { source }, listLoader: { _, _, page, _ in
            pages.append(page)
            return self.videos(10, matchingYearPrefix: 3, page: page)
        })
        await model.selectSort(movie)?.value
        // 分类未声明年份：筛选只在本地进行，不触发请求。
        XCTAssertNil(model.selectFilter(key: "year", value: "2024"))
        XCTAssertEqual(model.displayedVideos.map(\.id), ["p1-0", "p1-1", "p1-2"])

        await model.loadMoreIfNeeded(currentItem: try XCTUnwrap(model.displayedVideos.last))
        XCTAssertEqual(pages, [1, 2], "末尾影片被本地筛选隐藏时，最后一张可见卡片仍应触发翻页")
        XCTAssertEqual(model.displayedVideos.count, 6)
    }

    func testPrefetchStartsNearEndButNotAtTop() async {
        let source = SourceBean(key: "test", api: "https://example.com", type: 1)
        var pages: [Int] = []
        let model = HomeViewModel(currentSource: { source }, listLoader: { _, _, page, _ in
            pages.append(page)
            return self.videos(20, page: page)
        })
        await model.selectSort(movie)?.value
        await model.loadMoreIfNeeded(currentItem: model.displayedVideos[0])
        XCTAssertEqual(pages, [1])
        let threshold = model.displayedVideos.count - HomeViewModel.loadMorePrefetchDistance
        await model.loadMoreIfNeeded(currentItem: model.displayedVideos[threshold])
        XCTAssertEqual(pages, [1, 2])
    }

    func testManualLoadMoreWorksWhenLocalFilterHidesTrailingVideos() async {
        let source = SourceBean(key: "test", api: "https://example.com", type: 1)
        var pages: [Int] = []
        let model = HomeViewModel(currentSource: { source }, listLoader: { _, _, page, _ in
            pages.append(page)
            return self.videos(4, matchingYearPrefix: page == 1 ? 1 : 2, page: page)
        })
        await model.selectSort(movie)?.value
        XCTAssertNil(model.selectFilter(key: "year", value: "2024"))
        XCTAssertEqual(model.displayedVideos.map(\.id), ["p1-0"])
        await model.loadMore()
        XCTAssertEqual(pages, [1, 2])
        XCTAssertEqual(model.categoryVideos.count, 8)
        XCTAssertEqual(model.displayedVideos.map(\.id), ["p1-0", "p2-0", "p2-1"])
    }

    func testCanonicalGenreCacheReturnsStableResults() {
        for _ in 0..<3 {
            XCTAssertEqual(HomeBrowseFacet.canonicalGenre("驚悚片"), "惊悚")
            XCTAssertEqual(HomeBrowseFacet.canonicalGenre(" 动作片 "), "动作")
            XCTAssertEqual(HomeBrowseFacet.canonicalGenre(""), "")
        }
    }
}
