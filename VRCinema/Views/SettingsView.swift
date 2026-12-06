import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var store: LibraryStore
    @State private var cacheBytes: Int64 = 0
    @State private var importedBytes: Int64 = 0
    @State private var showCalibration = false

    var body: some View {
        NavigationStack {
            Form {
                Section("播放") {
                    Picker("默认显示模式", selection: $store.defaultModeRaw) {
                        Text("自动（按宽高比）").tag(-1)
                        ForEach(DisplayMode.allCases) { mode in
                            Text(mode.title).tag(mode.rawValue)
                        }
                    }
                    Toggle("畸变校正（眼镜模式）", isOn: $store.distortionOn)
                }

                Section("眼镜") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("瞳距")
                            Spacer()
                            Text(String(format: "%.3f", store.ipd))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $store.ipd, in: -0.12...0.12)
                    }
                    Button("瞳距校准") {
                        showCalibration = true
                    }
                }

                Section("眼镜操控") {
                    Toggle("注视选择", isOn: $store.gazeSelectionOn)
                    Toggle("点头确认 / 摇头关闭", isOn: $store.nodConfirmOn)
                        .disabled(!store.gazeSelectionOn)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("注视菜单大小")
                            Spacer()
                            Text("\(Int((store.gazeMenuScale * 100).rounded()))%")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $store.gazeMenuScale, in: 0.7...1.1, step: 0.01)
                    }
                    .disabled(!store.gazeSelectionOn)
                    Text("眼镜模式下单击屏幕、点头、或低头约 27° 停留 0.5 秒唤出注视菜单，用屏幕中央准星盯住按钮约 1 秒触发（播放/暂停、快进快退、场景切换、退出）；音量/亮度/倍速按钮盯住约 0.5 秒触发、停留不动可连发步进。菜单打开时点头立即确认当前按钮，摇头关闭菜单；菜单关闭时点头唤出菜单。菜单大小默认 88%，下次打开菜单生效。眼镜模式下快速横滑快进/快退，右边缘上下滑调音量、左边缘调亮度。误触多时可关点头确认，只用注视停留。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("图片幻灯") {
                    Picker("自动播放间隔", selection: $store.slideshowInterval) {
                        ForEach([3.0, 5.0, 10.0, 15.0, 30.0], id: \.self) { seconds in
                            Text("\(Int(seconds)) 秒").tag(seconds)
                        }
                    }
                    Toggle("Ken Burns 缓慢缩放平移", isOn: $store.kenBurnsOn)
                    Text("媒体库切到「图片」点开一张上巨幕，幻灯自动播放、淡入淡出切换，宽高比约 2:1 的全景照片默认 360° 看。Ken Burns 只在自动播放时缓慢推近/拉远，暂停时静止；觉得晕可以关掉。眼镜模式注视菜单可切图、调间隔与模式。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("字幕") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("字幕大小")
                            Spacer()
                            Text("\(Int(store.subtitleSize))")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $store.subtitleSize, in: 14...34)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("字幕位置（距底部）")
                            Spacer()
                            Text("\(Int(store.subtitleBottom))")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $store.subtitleBottom, in: 24...180)
                    }
                }

                Section("服务器") {
                    HStack {
                        Text("盒子地址")
                        Spacer()
                        TextField("192.168.1.12:18081", text: $store.serverAddress)
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                    }
                    HStack {
                        Text("默认文件夹")
                        Spacer()
                        Text(store.serverDefaultPath.isEmpty
                             ? "玩客云"
                             : "玩客云/\(store.serverDefaultPath)")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Text("服务器页从这个地址逐级浏览盒子文件夹找视频，手机和盒子需在同一 WiFi。在服务器页点面包屑旁的图钉可把当前文件夹设为默认，打开服务器页直接到那里。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("存储") {
                    HStack {
                        Text("缓存占用")
                        Spacer()
                        Text(byteString(cacheBytes)).foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("已导入文件")
                        Spacer()
                        Text(byteString(importedBytes)).foregroundStyle(.secondary)
                    }
                    Button("清理缓存", role: .destructive) {
                        store.clearCache()
                        refreshSizes()
                    }
                }

                Section("关于") {
                    HStack {
                        Text("版本")
                        Spacer()
                        Text("0.9.2（注视菜单加退出眼镜）").foregroundStyle(.secondary)
                    }
                    Text("隐私：本 App 零收集、零上报、无广告、无统计 SDK。所有数据只存本机；除你主动打开的链接外，不发起网络请求。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text("全格式解码由 FFmpeg 7.1.1（LGPL-2.1，CI 自编译仅解码版）提供，许可证全文随 App 附带。转3D 深度估计由 Depth Anything V2 Small（Apache-2.0）提供，全部在本机运行。影院/客厅/户外环境照片来自 Poly Haven（CC0），随 App 打包、离线可用。开源许可证：MIT。手机放入眼镜盒子时请顶部朝左，陀螺仪方向才正确；顶部朝右也可自动适配。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("设置")
            .onAppear(perform: refreshSizes)
            .fullScreenCover(isPresented: $showCalibration) {
                CalibrationView(restoreOrientation: .portrait)
                    .environmentObject(store)
            }
        }
    }

    private func refreshSizes() {
        cacheBytes = store.cacheSizeBytes()
        importedBytes = store.importedSizeBytes()
    }

    private func byteString(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
