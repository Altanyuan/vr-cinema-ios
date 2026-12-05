import Foundation

/// SRT 字幕解析与查询。
struct SubtitleTrack {
    struct Cue {
        var start: Double
        var end: Double
        var text: String
    }

    var cues: [Cue] = []

    func text(at time: Double) -> String? {
        // 字幕条数通常不大，线性查找足够；可优化为二分。
        for cue in cues {
            if time >= cue.start && time <= cue.end {
                return cue.text
            }
            if cue.start > time { break }
        }
        return nil
    }

    static func load(from url: URL) -> SubtitleTrack? {
        guard let data = try? Data(contentsOf: url),
              let content = decode(data) else { return nil }
        return parse(content)
    }

    static func decode(_ data: Data) -> String? {
        if let s = String(data: data, encoding: .utf8) { return s }
        if let s = String(data: data, encoding: .utf16) { return s }
        let gbEncoding = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let s = String(data: data, encoding: gbEncoding) { return s }
        return String(data: data, encoding: .isoLatin1)
    }

    static func parse(_ content: String) -> SubtitleTrack {
        var cues: [Cue] = []
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")
        for block in blocks {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard lines.count >= 2 else { continue }
            // 找到含 --> 的时间行（前面可能有序号行）
            guard let timeIndex = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[timeIndex].components(separatedBy: "-->")
            guard parts.count == 2,
                  let start = parseTime(parts[0]),
                  let end = parseTime(parts[1]) else { continue }
            let textLines = Array(lines[(timeIndex + 1)...])
            let text = textLines.joined(separator: "\n")
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            if !text.isEmpty {
                cues.append(Cue(start: start, end: end, text: text))
            }
        }
        cues.sort { $0.start < $1.start }
        return SubtitleTrack(cues: cues)
    }

    private static func parseTime(_ raw: String) -> Double? {
        let cleaned = raw.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
        let parts = cleaned.split(separator: ":")
        guard parts.count == 3,
              let h = Double(parts[0]),
              let m = Double(parts[1]),
              let s = Double(parts[2]) else { return nil }
        return h * 3600 + m * 60 + s
    }
}
