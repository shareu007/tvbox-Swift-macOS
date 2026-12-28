import Foundation

extension Movie.Video {
    /// 接口 ID 只在单个来源内唯一，跨源列表必须同时使用 sourceKey。
    var resourceID: String { "\(sourceKey.utf8.count):\(sourceKey)\(id)" }
}

struct SearchResultGroup: Identifiable, Hashable {
    let id: String
    let title: String
    let year: String
    var resources: [Movie.Video]

    var poster: Movie.Video {
        var video = resources.first(where: { !$0.pic.isEmpty }) ?? resources[0]
        video.name = title
        video.note = "\(resources.count) 个资源"
        video.type = year.isEmpty ? video.type : year
        return video
    }

    /// 只移除明确的画质、集数等尾缀，保留季数、续集编号和作品名标点。
    /// 搜索每收到一个来源的结果都会重新聚合；正则预编译并按原始片名缓存结果。
    static func title(for name: String) -> String {
        let key = name as NSString
        if let cached = titleCache.object(forKey: key) { return cached as String }
        let value = computeTitle(for: name)
        titleCache.setObject(value as NSString, forKey: key)
        return value
    }

    private static let titleCache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 4096
        return cache
    }()

    private static let suffixExpression: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?i)[\s\[【(（·|_-]+(?:4k|8k|2160p|1080p|720p|蓝光|超清|高清|原盘|国语|粤语|中字|双语|无广告|全集|完结|全\s*\d+\s*集|更新至\s*第?\s*\d+\s*集)[\s\]】)）]*$"#
    )

    private static func computeTitle(for name: String) -> String {
        let original = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var title = original.precomposedStringWithCanonicalMapping
        title.removeAll { $0 == "《" || $0 == "》" }
        guard let suffixExpression else { return title.isEmpty ? original : title }
        while true {
            let range = NSRange(title.startIndex..., in: title)
            let cleaned = suffixExpression
                .stringByReplacingMatches(in: title, range: range, withTemplate: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned == title || cleaned.isEmpty { break }
            title = cleaned
        }
        return title.isEmpty ? original : title
    }

    /// 与标题一起缓存的分组键，忽略大小写和全/半角差异。
    private static func groupingKey(for title: String) -> String {
        let key = title as NSString
        if let cached = groupingKeyCache.object(forKey: key) { return cached as String }
        let value = title.folding(options: [.caseInsensitive, .widthInsensitive], locale: groupingLocale)
        groupingKeyCache.setObject(value as NSString, forKey: key)
        return value
    }

    private static let groupingKeyCache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 4096
        return cache
    }()

    private static let groupingLocale = Locale(identifier: "en_US_POSIX")

    static func aggregate(_ videos: [Movie.Video]) -> [SearchResultGroup] {
        var seen = Set<String>()
        let unique = videos.filter { seen.insert($0.resourceID).inserted }
        let titles = unique.map { title(for: $0.name) }
        let keys = titles.map(groupingKey(for:))
        var knownYears: [String: Set<String>] = [:]
        for (index, video) in unique.enumerated() where !video.year.isEmpty {
            knownYears[keys[index], default: []].insert(video.year)
        }
        var groups: [SearchResultGroup] = []
        var indices: [String: Int] = [:]
        for (index, video) in unique.enumerated() {
            let key = keys[index]
            let years = knownYears[key] ?? []
            // 年份缺失时，仅在不存在同名翻拍歧义的情况下合并。
            let year = video.year.isEmpty && years.count == 1 ? (years.first ?? "") : video.year
            let identity = key.isEmpty ? video.resourceID : "\(key.utf8.count):\(key)\(year)"
            if let existing = indices[identity] {
                groups[existing].resources.append(video)
            } else {
                indices[identity] = groups.count
                groups.append(SearchResultGroup(id: identity, title: titles[index], year: year, resources: [video]))
            }
        }
        return groups
    }
}
