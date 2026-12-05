import Foundation

/// VR 显示模式，rawValue 与 Metal 着色器中的 mode 一致。
enum DisplayMode: Int, Codable, CaseIterable, Identifiable {
    case normal = 0
    case sbs3D = 1
    case tb3D = 2
    case pano180 = 3
    case pano360 = 4

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .normal: return "普通"
        case .sbs3D: return "左右3D"
        case .tb3D: return "上下3D"
        case .pano180: return "180°全景"
        case .pano360: return "360°全景"
        }
    }

    var isPano: Bool { self == .pano180 || self == .pano360 }

    /// 按宽高比猜测默认模式（无保存偏好、设置选「自动」时用）。
    static func suggested(forAspect aspect: Double) -> DisplayMode {
        if aspect >= 1.9 { return .pano360 }
        if aspect >= 0.9 && aspect <= 1.1 { return .pano180 }
        return .normal
    }
}

/// 一个可播放的视频条目，来源分相册 / 沙盒导入 / 在线直链。
struct MediaItem: Identifiable, Codable, Hashable {
    enum Source: Codable, Hashable {
        case photo(localIdentifier: String)
        case sandbox(filename: String)
        case remote(url: String)
    }

    var source: Source
    var title: String

    var id: String {
        switch source {
        case .photo(let identifier): return "photo:\(identifier)"
        case .sandbox(let filename): return "sandbox:\(filename)"
        case .remote(let url): return "remote:\(url)"
        }
    }

    var sourceLabel: String {
        switch source {
        case .photo: return "相册"
        case .sandbox: return "已导入"
        case .remote: return "在线链接"
        }
    }
}

/// 播放历史 / 断点记录。
struct HistoryRecord: Identifiable, Codable {
    var item: MediaItem
    var position: Double
    var duration: Double
    var updatedAt: Date
    var modeRaw: Int?

    var id: String { item.id }

    var progress: Double {
        guard duration > 0 else { return 0 }
        return min(max(position / duration, 0), 1)
    }
}

/// 收藏的在线链接。
struct LinkBookmark: Identifiable, Codable {
    var id: UUID
    var title: String
    var url: String
    var addedAt: Date

    var mediaItem: MediaItem {
        MediaItem(source: .remote(url: url), title: title)
    }
}

enum LoopMode: Int, CaseIterable {
    case off = 0
    case single = 1
    case list = 2

    var title: String {
        switch self {
        case .off: return "不循环"
        case .single: return "单曲循环"
        case .list: return "列表循环"
        }
    }

    var systemImage: String {
        switch self {
        case .off: return "repeat"
        case .single: return "repeat.1"
        case .list: return "repeat"
        }
    }

    mutating func next() {
        self = LoopMode(rawValue: (rawValue + 1) % 3) ?? .off
    }
}

func formatTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "00:00" }
    let total = Int(seconds)
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    if h > 0 {
        return String(format: "%d:%02d:%02d", h, m, s)
    }
    return String(format: "%02d:%02d", m, s)
}
