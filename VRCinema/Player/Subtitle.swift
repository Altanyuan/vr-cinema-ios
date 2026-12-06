import Foundation

/// 外部字幕（SRT / ASS / SSA）解析与查询。
/// 编码自动识别：UTF-8（带/不带 BOM）、UTF-16（带 BOM 或按空字节分布猜）、
/// GB18030（覆盖 GBK/GB2312，中文老字幕常见）。ASS 样式简化：只保留对白文字
/// 与时间，剥掉 {\...} 覆盖标签，\N 换行、\h 空格。
struct SubtitleTrack {
    struct Cue: Equatable {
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
        return parseAuto(content, fileExtension: url.pathExtension.lowercased())
    }

    /// 按扩展名优先、内容嗅探兜底，选择 SRT 或 ASS 解析。
    static func parseAuto(_ content: String, fileExtension: String) -> SubtitleTrack {
        let looksASS = content.contains("[Script Info]")
            || content.contains("[Events]")
            || content.contains("\nDialogue:")
            || content.hasPrefix("Dialogue:")
        if fileExtension == "ass" || fileExtension == "ssa" || looksASS {
            let track = parseASS(content)
            if !track.cues.isEmpty { return track }
            return parse(content)
        }
        let track = parse(content)
        if track.cues.isEmpty && looksASS { return parseASS(content) }
        return track
    }

    static func decode(_ data: Data) -> String? {
        // BOM 明确指示编码时优先
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            return String(data: data.dropFirst(3), encoding: .utf8)
        }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        if let s = String(data: data, encoding: .utf8) { return s }
        // 无 BOM 的 UTF-16：ASCII 字符一侧大量空字节
        if data.count >= 4 {
            let sample = Array(data.prefix(200))
            let evenZeros = stride(from: 0, to: sample.count, by: 2).filter { sample[$0] == 0 }.count
            let oddZeros = stride(from: 1, to: sample.count, by: 2).filter { sample[$0] == 0 }.count
            if oddZeros > sample.count / 8, evenZeros == 0 {
                if let s = String(data: data, encoding: .utf16LittleEndian) { return s }
            }
            if evenZeros > sample.count / 8, oddZeros == 0 {
                if let s = String(data: data, encoding: .utf16BigEndian) { return s }
            }
        }
        // GB18030 是 GBK/GB2312 的超集，中文老字幕（GBK）走这里真实解码
        let gbEncoding = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let s = String(data: data, encoding: gbEncoding) { return s }
        return String(data: data, encoding: .isoLatin1)
    }

    // MARK: - SRT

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

    // MARK: - ASS / SSA

    /// 解析 ASS [Events] 段的 Dialogue 行。字段顺序以 Format: 行为准
    /// （默认 Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text），
    /// Text 是最后一个字段，可含逗号。Comment 行跳过，样式/位置/特效忽略。
    static func parseASS(_ content: String) -> SubtitleTrack {
        var cues: [Cue] = []
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var inEvents = false
        var formatFields: [String] = ["layer", "start", "end", "style", "name",
                                       "marginl", "marginr", "marginv", "effect", "text"]
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inEvents = line.lowercased().hasPrefix("[events]")
                continue
            }
            // 没有 [Events] 段头的残缺文件也尽量解析 Dialogue 行
            let lower = line.lowercased()
            if lower.hasPrefix("format:") && inEvents {
                let fields = line.dropFirst("format:".count)
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                if fields.contains("start"), fields.contains("end"), fields.contains("text") {
                    formatFields = fields
                }
                continue
            }
            guard lower.hasPrefix("dialogue:") else { continue }
            let body = String(line.dropFirst("dialogue:".count))
                .trimmingCharacters(in: .whitespaces)
            // 按 Format 字段数切分，Text 保留剩余全部（可含逗号）
            let parts = splitASSFields(body, count: formatFields.count)
            guard parts.count == formatFields.count else { continue }
            var start: Double?
            var end: Double?
            var text = ""
            for (field, value) in zip(formatFields, parts) {
                switch field {
                case "start": start = parseASSTime(value)
                case "end": end = parseASSTime(value)
                case "text": text = cleanASSText(value)
                default: break
                }
            }
            guard let start, let end, end > start, !text.isEmpty else { continue }
            cues.append(Cue(start: start, end: end, text: text))
        }
        cues.sort { $0.start < $1.start }
        return SubtitleTrack(cues: cues)
    }

    private static func splitASSFields(_ body: String, count: Int) -> [String] {
        guard count > 1 else { return [body] }
        var parts: [String] = []
        var rest = Substring(body)
        for _ in 0..<(count - 1) {
            guard let comma = rest.firstIndex(of: ",") else { return parts + [String(rest)] }
            parts.append(String(rest[..<comma]).trimmingCharacters(in: .whitespaces))
            rest = rest[rest.index(after: comma)...]
        }
        parts.append(String(rest).trimmingCharacters(in: .whitespaces))
        return parts
    }

    /// ASS 时间格式 H:MM:SS.cc（百分秒）。
    static func parseASSTime(_ raw: String) -> Double? {
        let parts = raw.trimmingCharacters(in: .whitespaces).split(separator: ":")
        guard parts.count == 3,
              let h = Double(parts[0]),
              let m = Double(parts[1]),
              let s = Double(parts[2]) else { return nil }
        return h * 3600 + m * 60 + s
    }

    /// 清理 ASS 对白文字：剥 {\...} 覆盖标签，\N/\n 换行，\h 空格。
    static func cleanASSText(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "\\{[^}]*\\}", with: "",
                                            options: .regularExpression)
        text = text.replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\h", with: " ")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
