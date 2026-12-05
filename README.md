# VR影院

iOS VR 视频播放器，自用项目。把 iPhone 放进手机 VR 眼镜盒子，当私人巨幕影院，看本地和局域网设备上的视频。

不上架、不收费、不收集任何数据。未签名 IPA 由 GitHub Actions 云端打包，用 SideStore 自签安装到自己的 iPhone。

## 当前进度：M1（能戴眼镜看）

- 媒体库：相册视频列表（缩略图 + 时长）、文件 App 导入、HTTP 直链打开与链接收藏
- 播放：MP4 / MOV 系统硬解（含 4K）、播放/暂停、进度拖动、快进快退 10 秒（按钮或双击左右半屏）、倍速六档（0.5–2.0）、单曲/列表循环、断点续播、播放历史一键续播
- VR 显示：普通 / 左右 3D / 上下 3D / 180° 全景 / 360° 全景五种模式，播放中可切换；眼镜双眼分屏开关；陀螺仪转头看全景 + 一键回正；单眼模式手指拖动转视角、捏合缩放；瞳距滑杆 + 校准视图；画面缩放、上下偏移、左右眼交换；畸变校正开关
- 字幕：SRT 同名自动匹配（导入视频时把同名 .srt 一并放进文件 App 后手动选择一次，之后自动匹配）、手动选择字幕文件、字幕大小与位置可调
- 设置：默认显示模式、瞳距、畸变校正、缓存清理
- 界面简体中文、深色主题、播放页横屏

后续里程碑：M2 全格式（MKV / AVI / FLV / RMVB，FFmpeg）、M3 SMB / WebDAV 连 NAS、M4 网页视频嗅探。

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

- Swift + SwiftUI，iOS 17+，Metal 渲染 VR 画面，AVFoundation 硬解，CoreMotion 陀螺仪。
- 工程由 XcodeGen 生成：仓库只放 `project.yml`，本地或 CI 执行 `xcodegen generate` 后打开 `VRCinema.xcodeproj`。
- CI：push 到 main 后 GitHub Actions（macos-15）自动编译未签名 IPA，上传 artifact 并发布到 Release `m1`。

## 许可证

MIT，见 [LICENSE](LICENSE)。
