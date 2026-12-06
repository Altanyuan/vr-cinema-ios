import Foundation

/// VR 显示模式，rawValue 与 Metal 着色器中的 mode 一致。
enum DisplayMode: Int, Codable, CaseIterable, Identifiable {
    case normal = 0
    case sbs3D = 1
    case tb3D = 2
    case pano180 = 3
    case pano360 = 4
    /// 普通 2D 视频实时估深度、双眼反向偏移生成视差（伪 3D）。
    case convert3D = 5

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .normal: return "普通"
        case .sbs3D: return "左右3D"
        case .tb3D: return "上下3D"
        case .pano180: return "180°全景"
        case .pano360: return "360°全景"
        case .convert3D: return "转3D"
        }
    }

    var isPano: Bool { self == .pano180 || self == .pano360 }

    /// 图片幻灯可用的模式（普通巨幕 / 180° / 360° / 转3D）。
    static var photoModes: [DisplayMode] { [.normal, .pano180, .pano360, .convert3D] }

    /// 图片默认模式：宽高比约 2:1（1.85–2.2）视为等距柱状全景照片，
    /// 默认 360° 看；其余普通巨幕。用户手动切换后以手动为准。
    static func suggestedForPhoto(aspect: Double) -> DisplayMode {
        if aspect >= 1.85 && aspect <= 2.2 { return .pano360 }
        return .normal
    }

    /// 按宽高比猜测默认模式（无保存偏好、设置选「自动」时用）。
    static func suggested(forAspect aspect: Double) -> DisplayMode {
        if aspect >= 1.9 { return .pano360 }
        if aspect >= 0.9 && aspect <= 1.1 { return .pano180 }
        return .normal
    }
}

/// 虚拟巨幕场景，rawValue 与 Metal 着色器中的 scene 一致。
/// 仅在普通模式生效；纯黑为默认，保持原平面播放行为。
enum VirtualScene: Int, Codable, CaseIterable, Identifiable, Hashable {
    case black = 0
    case cinema = 1
    case livingRoom = 2
    case outdoor = 3

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .black: return "纯黑"
        case .cinema: return "影院"
        case .livingRoom: return "客厅"
        case .outdoor: return "户外"
        }
    }

    var systemImage: String {
        switch self {
        case .black: return "moon.fill"
        case .cinema: return "film.fill"
        case .livingRoom: return "sofa.fill"
        case .outdoor: return "tree.fill"
        }
    }

    /// 每场景巨幕构图默认值（米）：v0.9.0 按坐姿重新测算——
    /// 影院 4.4m/4.3m（水平视角约 54°，仍完整盖住照片原银幕）、
    /// 客厅 3.4m/3.5m（约 52°，对准壁炉上方投影位）、户外
    /// 5.3m/4.9m（约 57°，落在草原地平线上方）；屏幕中心只比
    /// 水平视线高约 3–5°（中心高度见 Shaders.metal）。用户滑杆
    /// 在此基础上微调并按场景持久化，「重置画面」回到当前场景
    /// 的构图默认值。旧版默认值的迁移见 LibraryStore。
    var defaultScreenSize: Double {
        switch self {
        case .black: return 4.8
        case .cinema: return 4.4
        case .livingRoom: return 3.4
        case .outdoor: return 5.3
        }
    }

    var defaultScreenDistance: Double {
        switch self {
        case .black: return 4.2
        case .cinema: return 4.3
        case .livingRoom: return 3.5
        case .outdoor: return 4.9
        }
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

/// 一个可查看的图片条目，来源分相册 / 沙盒导入（图片幻灯上巨幕）。
struct PhotoItem: Identifiable, Hashable {
    enum Source: Hashable {
        case photo(localIdentifier: String)
        case sandbox(filename: String)
    }

    var source: Source
    var title: String
    /// 原始像素尺寸（相册资产自带；沙盒导入未知时为 nil，加载后补）。
    var pixelSize: CGSize?

    var id: String {
        switch source {
        case .photo(let identifier): return "photo-img:\(identifier)"
        case .sandbox(let filename): return "sandbox-img:\(filename)"
        }
    }

    var aspect: Double? {
        guard let pixelSize, pixelSize.width > 0, pixelSize.height > 0 else { return nil }
        return Double(pixelSize.width / pixelSize.height)
    }

    /// 宽高比约 2:1 视为全景照片（网格角标用）。
    var isPanorama: Bool {
        guard let aspect else { return false }
        return aspect >= 1.85 && aspect <= 2.2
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

/// M2 全格式：扩展名集合与后端选择依据。
enum MediaFormats {
    /// 系统 AVFoundation 硬解优先的容器。
    static let avFoundation: Set<String> = ["mp4", "mov", "m4v", "m3u8"]
    /// FFmpeg 软解（H.264/HEVC 在 MKV 等容器里走 VideoToolbox 硬解）的容器。
    static let ffmpeg: Set<String> = [
        "mkv", "avi", "wmv", "flv", "rmvb", "rm", "ts", "mts", "m2ts",
        "webm", "mpg", "mpeg", "3gp", "3g2", "ogv", "ogg", "asf",
        "vob", "f4v", "divx", "xvid", "mp4v", "m4p", "qt", "amv",
        "mp3", "flac", "wav", "aac", "m4a", "opus", "ape", "wma"
    ]
    static var allVideo: Set<String> { avFoundation.union(ffmpeg) }
    static let subtitles: Set<String> = ["srt", "ass", "ssa", "vtt"]
    /// 图片幻灯支持的格式（ImageIO 解码，含 HEIC / WebP）。
    static let images: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "webp"]

    static func isSupportedVideo(extension ext: String) -> Bool {
        allVideo.contains(ext.lowercased())
    }

    static func isSupportedImage(extension ext: String) -> Bool {
        images.contains(ext.lowercased())
    }
}

extension MediaItem {
    /// 文件扩展名（小写）。服务器 stream URL 形如 /api/stream?path=DATA/.../x.mkv，
    /// 扩展名在 query 的 path 参数里，不能只看 URL.pathExtension。
    var fileExtension: String {
        switch source {
        case .sandbox(let filename):
            return (filename as NSString).pathExtension.lowercased()
        case .remote(let urlString):
            guard let url = URL(string: urlString) else { return "" }
            let pathExt = url.pathExtension.lowercased()
            if !pathExt.isEmpty { return pathExt }
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let pathParam = components.queryItems?.first(where: { $0.name == "path" })?.value {
                return (pathParam as NSString).pathExtension.lowercased()
            }
            return ""
        case .photo:
            return ""
        }
    }

    /// 是否应走 FFmpeg 后端（相册与系统格式走 AVFoundation 硬解优先）。
    var prefersFFmpeg: Bool {
        if case .photo = source { return false }
        let ext = fileExtension
        if ext.isEmpty { return false } // 无扩展名直链先试系统播放器，失败自动兜底 FFmpeg
        return !MediaFormats.avFoundation.contains(ext)
    }
}

/// 一条音轨或字幕轨（播放页切换菜单用）。
struct MediaTrackInfo: Identifiable, Equatable {
    /// FFmpeg 为 stream index；AVFoundation 为 media selection option 下标。
    var id: Int
    var title: String
    var language: String?
    var codec: String
    var isDefault: Bool

    var displayTitle: String {
        var parts: [String] = []
        if !title.isEmpty { parts.append(title) }
        if let language, !language.isEmpty { parts.append(language) }
        if !codec.isEmpty { parts.append(codec.uppercased()) }
        return parts.isEmpty ? "轨道 \(id)" : parts.joined(separator: " · ")
    }
}
