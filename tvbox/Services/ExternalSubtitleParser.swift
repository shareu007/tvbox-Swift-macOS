import Foundation
import UniformTypeIdentifiers

/// 单条外挂字幕时间片。
struct ExternalSubtitleCue: Equatable, Sendable {
    let start: Double
    let end: Double
    let text: String
}

/// 跨平台外挂字幕解析与检索工具（支持 SRT / WebVTT / ASS / SSA 及中文常见编码）。
enum ExternalSubtitleParser {
    /// 文件选择器支持导入的字幕类型（含自定义扩展名回退）。
    static var supportedContentTypes: [UTType] {
        var types: [UTType] = [.plainText]
        for ext in ["srt", "ass", "ssa", "vtt", "sub"] {
            if let type = UTType(filenameExtension: ext), !types.contains(type) {
                types.append(type)
            }
        }
        return types
    }

    static func parse(data: Data, fileExtension: String? = nil) -> [ExternalSubtitleCue] {
        guard let text = decodeText(from: data) else { return [] }
        return parse(text: text, fileExtension: fileExtension)
    }

    static func parse(text: String, fileExtension: String? = nil) -> [ExternalSubtitleCue] {
        let normalized = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let ext = (fileExtension ?? "").lowercased()
        let cues: [ExternalSubtitleCue]
        if ext == "ass" || ext == "ssa" || normalized.contains("[Events]") {
            cues = parseASS(normalized)
        } else {
            cues = parseSRTOrVTT(normalized)
        }
        return cues.sorted { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            return lhs.end < rhs.end
        }
    }

    /// 根据当前播放秒数检索所有命中的字幕文本（支持同时出现双语/重叠字幕）。
    static func activeText(in cues: [ExternalSubtitleCue], at seconds: Double) -> String? {
        guard !cues.isEmpty, seconds.isFinite, seconds >= 0 else { return nil }
        // 二分找到第一个 start > seconds 的位置，再向左回看可能覆盖当前时间的条目。
        var low = 0
        var high = cues.count
        while low < high {
            let mid = (low + high) / 2
            if cues[mid].start <= seconds {
                low = mid + 1
            } else {
                high = mid
            }
        }
        guard low > 0 else { return nil }
        var matched: [String] = []
        let lowerBound = max(0, low - 16)
        for index in lowerBound..<low {
            let cue = cues[index]
            if cue.start <= seconds && seconds <= cue.end && !cue.text.isEmpty {
                matched.append(cue.text)
            }
        }
        guard !matched.isEmpty else { return nil }
        return matched.joined(separator: "\n")
    }

    static func inferredLanguage(from title: String) -> String? {
        let lower = title.lowercased()
        if lower.contains("chs") || lower.contains("zh-hans") || lower.contains("简") || lower.contains("双语") {
            return "zh-Hans"
        }
        if lower.contains("cht") || lower.contains("zh-hant") || lower.contains("繁") {
            return "zh-Hant"
        }
        if lower.contains("zh") || lower.contains("chi") || lower.contains("中文") {
            return "zh"
        }
        if lower.contains(".en") || lower.contains("_en") || lower.contains("eng") {
            return "en"
        }
        return nil
    }

    // MARK: - Text Decoding

    static func decodeText(from data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        if data.starts(with: [0xFF, 0xFE]), let s = String(data: data, encoding: .utf16LittleEndian) { return s }
        if data.starts(with: [0xFE, 0xFF]), let s = String(data: data, encoding: .utf16BigEndian) { return s }
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        for name in ["gb18030", "gbk", "gb2312", "big5"] {
            let cf = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if cf != kCFStringEncodingInvalidId {
                let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
                if let decoded = String(data: data, encoding: encoding) { return decoded }
            }
        }
        return String(data: data, encoding: .utf16) ?? String(data: data, encoding: .isoLatin1)
    }

    // MARK: - SRT / WebVTT

    private static func parseSRTOrVTT(_ text: String) -> [ExternalSubtitleCue] {
        let blocks = text.components(separatedBy: "\n\n")
        var cues: [ExternalSubtitleCue] = []
        cues.reserveCapacity(blocks.count)

        for block in blocks {
            let lines = block
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
            guard let arrowIndex = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timingLine = lines[arrowIndex]
            guard let (start, end) = parseTimingLine(timingLine), end > start else { continue }

            let bodyLines = lines[(arrowIndex + 1)...]
                .map { cleanMarkup($0) }
                .filter { !$0.isEmpty }
            guard !bodyLines.isEmpty else { continue }
            cues.append(ExternalSubtitleCue(start: start, end: end, text: bodyLines.joined(separator: "\n")))
        }
        return cues
    }

    private static func parseTimingLine(_ line: String) -> (Double, Double)? {
        let parts = line.components(separatedBy: "-->")
        guard parts.count >= 2 else { return nil }
        let startRaw = parts[0].trimmingCharacters(in: .whitespaces)
        // WebVTT 允许在结束时间戳后附带位置设置（例如 align:middle），取第一个空白前的 token。
        let endRaw = parts[1].trimmingCharacters(in: .whitespaces)
            .split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        guard let start = parseTimestamp(startRaw), let end = parseTimestamp(endRaw) else { return nil }
        return (start, end)
    }

    private static func parseTimestamp(_ raw: String) -> Double? {
        let normalized = raw.replacingOccurrences(of: ",", with: ".")
        let parts = normalized.split(separator: ":")
        if parts.count == 3 {
            guard let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) else { return nil }
            return h * 3600 + m * 60 + s
        } else if parts.count == 2 {
            guard let m = Double(parts[0]), let s = Double(parts[1]) else { return nil }
            return m * 60 + s
        }
        return nil
    }

    // MARK: - ASS / SSA

    private static func parseASS(_ text: String) -> [ExternalSubtitleCue] {
        var cues: [ExternalSubtitleCue] = []
        var inEvents = false
        var startIndex = 1
        var endIndex = 2
        var textIndex = 9

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inEvents = line.caseInsensitiveCompare("[Events]") == .orderedSame
                continue
            }
            guard inEvents else { continue }
            if line.lowercased().hasPrefix("format:") {
                let fields = line.dropFirst(7).split(separator: ",").map {
                    $0.trimmingCharacters(in: .whitespaces).lowercased()
                }
                if let s = fields.firstIndex(of: "start") { startIndex = s }
                if let e = fields.firstIndex(of: "end") { endIndex = e }
                if let t = fields.firstIndex(of: "text") { textIndex = t }
                continue
            }
            guard line.lowercased().hasPrefix("dialogue:") else { continue }
            let payload = String(line.dropFirst(9)).trimmingCharacters(in: .whitespaces)
            let fields = splitASSFields(payload, maximumFields: textIndex + 1)
            guard fields.count > textIndex,
                  let start = parseTimestamp(fields[startIndex]),
                  let end = parseTimestamp(fields[endIndex]),
                  end > start else { continue }
            let cleaned = cleanASSText(fields[textIndex])
            guard !cleaned.isEmpty else { continue }
            cues.append(ExternalSubtitleCue(start: start, end: end, text: cleaned))
        }
        return cues
    }

    private static func splitASSFields(_ payload: String, maximumFields: Int) -> [String] {
        guard maximumFields > 1 else { return [payload] }
        var result: [String] = []
        result.reserveCapacity(maximumFields)
        var currentStart = payload.startIndex
        var index = payload.startIndex
        while index < payload.endIndex && result.count < maximumFields - 1 {
            if payload[index] == "," {
                result.append(String(payload[currentStart..<index]).trimmingCharacters(in: .whitespaces))
                currentStart = payload.index(after: index)
            }
            index = payload.index(after: index)
        }
        result.append(String(payload[currentStart...]))
        return result
    }

    private static func cleanASSText(_ value: String) -> String {
        var stripped = value.replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
        stripped = stripped.replacingOccurrences(of: "\\N", with: "\n")
        stripped = stripped.replacingOccurrences(of: "\\n", with: "\n")
        stripped = stripped.replacingOccurrences(of: "\\h", with: " ")
        return stripped
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private static func cleanMarkup(_ value: String) -> String {
        let withoutHTML = value.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        let withoutASS = withoutHTML.replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
        return withoutASS.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
