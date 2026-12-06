# VR影院

iOS VR 视频播放器，自用项目。把 iPhone 放进手机 VR 眼镜盒子，当私人巨幕影院，看本地和局域网设备上的视频。

不上架、不收费、不收集任何数据。未签名 IPA 由 GitHub Actions 云端打包，用 SideStore 自签安装到自己的 iPhone。

## 当前进度：v0.6.1 注视准星仅菜单打开时显示（v0.6.0 普通影片转3D + 注视操控 + 虚拟巨幕场景 + M2 全格式 + M4 网页嗅探）

- 媒体库：相册视频列表（缩略图 + 时长）、文件 App 导入（全格式视频 + SRT/ASS 字幕可多选一起导入）、HTTP 直链打开与链接收藏、服务器页文件夹浏览盒子硬盘
- 播放：MP4 / MOV / m4v / HLS 系统硬解优先（含 4K）；MKV / AVI / WMV / FLV / RMVB / RM / TS / WebM 等走 FFmpeg 全格式引擎（H.264/HEVC 在这些容器里走 VideoToolbox 硬解，其余软解），系统解码失败自动切换全格式引擎兜底；播放/暂停、进度拖动、快进快退 10 秒（按钮或双击左右半屏）、倍速六档（0.5–2.0，不变调）、左边缘上下滑调亮度 / 右边缘调音量（面板滑杆同步，退出恢复原亮度）、单曲/列表循环、断点续播、播放历史一键续播；全格式同样进 Metal VR 管线（五模式 / 眼镜分屏 / 陀螺仪可用）
- 音轨：多音轨播放页可切换（显示语言 / 标题 / 编码）
- 转3D：显示模式新增「转3D」——普通 2D 影片实时单目深度估计（Depth Anything V2 Small Core ML，Apache-2.0，神经引擎推理限频约 12fps、发热自动降频、关闭零开销）生成双眼视差，选它自动开眼镜分屏，立体强度 0–2 可调并记住，可叠加虚拟巨幕场景（巨幕上播转3D）；算法伪 3D，边缘拉扯与深度误判会有，强度越大越明显
- VR 显示：普通 / 左右 3D / 上下 3D / 180° 全景 / 360° 全景 / 转3D 六种模式，播放中可切换；眼镜双眼分屏开关；陀螺仪转头看全景 + 一键回正；单眼模式手指拖动转视角、捏合缩放；瞳距滑杆 + 校准视图；画面缩放、上下偏移、左右眼交换；畸变校正开关
- 虚拟巨幕场景：普通模式可选纯黑（默认）/ 影院 / 客厅 / 户外，程序化 shader 场景（无外部素材），视频贴在轻微弧面巨幕上；巨幕宽度 2.4–8.0 米、距离 2.5–8.0 米可调并记住；陀螺仪/拖动环视、转头视差、眼镜双眼相机分离真视差、按视频平均色打银幕环境光；选场景自动切普通模式，切全景/3D 时保留选择、回普通自动恢复
- 字幕：SRT / ASS 同名自动匹配、手动选择字幕文件、内嵌字幕轨（ASS/SSA/SRT/mov_text/WebVTT）可切换、UTF-8 / UTF-16 / GBK 编码自动识别、字幕大小与位置可调（ASS 样式简化，只保留对白文字与时间；图形字幕 PGS/VobSub 不渲染）
- 浏览器：内置 WKWebView（地址栏、后退/前进/刷新、加载进度、网址收藏），自动探测页面 video 元素与网络媒体请求（HLS/MP4/MKV 等），候选清单一键用 VR 播放器接管；DRM/加密平台与纯 MSE 不暴露主清单的站点抓不了，不做破解
- 眼镜操控：注视选择（单击或低头停留唤出菜单，中央准星盯住按钮约 1 秒触发播放/暂停、快进快退、场景切换、退出；音量/亮度/倍速调节按钮盯住约 0.5 秒触发、停留连发步进）、点头确认 / 摇头关闭（可关）、快速横滑快进快退；设置页可开关注视选择与点头确认、调注视菜单大小（70%–110%，默认 88%）
- 设置：默认显示模式、瞳距、畸变校正、缓存清理
- 界面简体中文、深色主题、播放页横屏

M3 SMB / WebDAV 暂缓不做（服务器页 HTTP 文件夹浏览已覆盖连盒子看硬盘）。

## 安装（SideStore 自签）

1. 先在 iPhone 上装好 SideStore（首次安装需用电脑配对一次，按 SideStore 官网教程操作），并用自己的 Apple ID 登录。
2. 在本仓库的 Releases 里下载最新 `VRCinema.ipa` 到 iPhone（用 Safari 下载，存到「文件」App）。
3. 打开 SideStore，点右上角 +，选择刚下载的 IPA，等待签名安装完成。
4. 首次打开若提示未受信任的开发者：去 iPhone「设置 → 通用 → VPN 与设备管理」，信任自己的 Apple ID 开发者证书。
5. 把手机横屏放入 VR 眼镜盒子（顶部朝左或朝右均可自动适配），打开视频后点眼镜图标开启双眼分屏模式。

免费 Apple ID 签名限制（苹果规则，非本 App 限制）：

- 签名 7 天过期，SideStore 会在手机上自动续签；若过期打不开，打开 SideStore 手动刷新一次。
- 同时最多装 3 个自签 App（SideStore 本身占 1 个）。
- 无推送通知（本 App 不需要）。

## 隐私

- 零收集、零上报、无广告、无统计 SDK。
- 所有数据（历史、断点、收藏、设置、导入的视频）只存手机本机。
- 除你主动打开的在线链接外，App 不发起任何网络请求。
- 权限仅两项：相册（列出和播放你的视频）、本地网络（播放局域网设备上的视频）。拒绝授权不崩溃，对应功能不可用。
- Info.plist 中放宽了 ATS（允许 http 明文链接），因为局域网设备（如 NAS、盒子）通常只有 http 服务；这是自用取舍，请只打开你信任的链接。

## 开发

- Swift + SwiftUI，iOS 17+，Metal 渲染 VR 画面，AVFoundation 硬解 + FFmpeg 全格式解码，CoreMotion 陀螺仪。
- 工程由 XcodeGen 生成：仓库只放 `project.yml`，本地或 CI 执行 `xcodegen generate` 后打开 `VRCinema.xcodeproj`。
- 转3D 深度模型不入仓：CI 运行 `scripts/fetch-depth-model.sh`，按固定 revision 从 Hugging Face 下载 Apple 官方 Core ML 版 Depth Anything V2 Small（Apache-2.0，约 49.8MB）并校验 SHA-256 后打进 App，声明见 `THIRD_PARTY_NOTICES.md`。
- FFmpeg 不用预编译二进制：CI 运行 `scripts/build-ffmpeg.sh`，从官方 FFmpeg 7.1.1 源码（SHA-256 固定校验）交叉编译 iOS arm64 静态库（LGPL-2.1、仅解码白名单、无 GPL 组件），按脚本哈希缓存。第三方声明见 `THIRD_PARTY_NOTICES.md`。
- CI：push 到 main 后 GitHub Actions（macos-15）自动编译未签名 IPA，上传 artifact 并发布到 Release `v0.6.1`。

## 许可证

本项目代码 MIT，见 [LICENSE](LICENSE)。FFmpeg 为 LGPL-2.1-or-later，见
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)，LGPL 全文随 App 附带。
