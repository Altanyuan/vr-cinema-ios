import AVFoundation
import CoreVideo
import Foundation
import QuartzCore

// MARK: - FFmpeg 后端（M2 全格式）
//
// 架构：demux 线程读包 → 视频/音频 packet 队列 → 各自解码线程。
// 视频帧统一转 BGRA CVPixelBuffer 进帧队列，Metal 渲染器按音频主时钟取帧
// （与 AVFoundation 后端共用 currentPixelBuffer 接口，五种 VR 模式/眼镜/
// 陀螺仪全部走同一条 Metal 管线，无平面播放器旁路）。
// 音频：swresample 转 48kHz 立体声 Float → AVAudioPlayerNode +
// AVAudioUnitTimePitch（倍速不变调），playerTime.sampleTime 为主时钟。
// 字幕：内嵌文本轨（ASS/SSA/SRT/mov_text/WebVTT）解码成 cue 列表；
// 本地文件另开扫描线程一次性提取全部 cue，远程流边播边收集。
// H.264/HEVC 等在 MKV 等容器里优先 VideoToolbox 硬解，失败自动软解。

private let kAVTimeBase: Double = 1_000_000
private let kAVNoPTS: Int64 = Int64.min
private let kAVSeekFlagBackward: Int32 = 1
private let kAVDispositionDefault: Int32 = 0x0001
private let kEAGAIN: Int32 = 35 // Darwin EAGAIN
private let kAVErrorEOF: Int32 = -541_478_725 // AVERROR_EOF

private func ffErrorString(_ code: Int32) -> String {
    var buffer = [CChar](repeating: 0, count: 256)
    av_strerror(code, &buffer, buffer.count)
    return String(cString: buffer)
}

/// av_*_free 系列要 **T，统一经 optional 变量释放，避免指针类型不匹配。
private func ffFreePacket(_ packet: UnsafeMutablePointer<AVPacket>) {
    var p: UnsafeMutablePointer<AVPacket>? = packet
    av_packet_free(&p)
}
private func ffFreeFrame(_ frame: UnsafeMutablePointer<AVFrame>) {
    var f: UnsafeMutablePointer<AVFrame>? = frame
    av_frame_free(&f)
}
private func ffFreeCodec(_ codec: UnsafeMutablePointer<AVCodecContext>) {
    var c: UnsafeMutablePointer<AVCodecContext>? = codec
    avcodec_free_context(&c)
}
private func ffCloseInput(_ fmt: UnsafeMutablePointer<AVFormatContext>) {
    var f: UnsafeMutablePointer<AVFormatContext>? = fmt
    avformat_close_input(&f)
}

private func rationalToDouble(_ r: AVRational) -> Double {
    r.den == 0 ? 0 : Double(r.num) / Double(r.den)
}

/// VideoToolbox 硬解优先的 get_format 回调（C 函数指针，不能捕获上下文）。
private func ffmpegGetFormat(
    _ ctx: UnsafeMutablePointer<AVCodecContext>?,
    _ formats: UnsafePointer<AVPixelFormat>?
) -> AVPixelFormat {
    guard let formats else { return AV_PIX_FMT_NONE }
    var index = 0
    var first = AV_PIX_FMT_NONE
    while formats[index] != AV_PIX_FMT_NONE {
        if formats[index] == AV_PIX_FMT_VIDEOTOOLBOX {
            return AV_PIX_FMT_VIDEOTOOLBOX
        }
        if first == AV_PIX_FMT_NONE { first = formats[index] }
        index += 1
    }
    return first
}

/// 打开/读包中断回调：teardown 或打开超时时让 FFmpeg 尽快返回。
private func ffmpegInterruptCallback(_ opaque: UnsafeMutableRawPointer?) -> Int32 {
    guard let opaque else { return 0 }
    let backend = Unmanaged<FFmpegBackend>.fromOpaque(opaque).takeUnretainedValue()
    return backend.shouldInterrupt() ? 1 : 0
}

// MARK: - Packet 队列

private final class PacketQueue {
    private let cond = NSCondition()
    private var packets: [UnsafeMutablePointer<AVPacket>] = []
    private var bytes = 0
    private(set) var generation = 0
    private var eof = false
    private var closed = false
    let maxPackets: Int
    let maxBytes: Int

    init(maxPackets: Int, maxBytes: Int) {
        self.maxPackets = maxPackets
        self.maxBytes = maxBytes
    }

    /// 入队（接管 packet 所有权）。队列满时阻塞等待；被 flush/close 或
    /// shouldAbort 为真时丢弃并返回 false。generation 变化说明已 seek，
    /// 旧包不再入队。
    func push(_ packet: UnsafeMutablePointer<AVPacket>,
              expectedGeneration: Int,
              shouldAbort: () -> Bool) -> Bool {
        cond.lock()
        defer { cond.unlock() }
        while !closed, generation == expectedGeneration,
              packets.count >= maxPackets || bytes >= maxBytes {
            if shouldAbort() {
                var p: UnsafeMutablePointer<AVPacket>? = packet
                av_packet_free(&p)
                return false
            }
            cond.wait(until: Date().addingTimeInterval(0.05))
        }
        guard !closed, generation == expectedGeneration else {
            var p: UnsafeMutablePointer<AVPacket>? = packet
            av_packet_free(&p)
            return false
        }
        packets.append(packet)
        bytes += Int(packet.pointee.size)
        cond.broadcast()
        return true
    }

    enum PopResult {
        case packet(UnsafeMutablePointer<AVPacket>, generation: Int)
        case eof(generation: Int)
        case closed
        case timeout
    }

    func pop(timeout: TimeInterval) -> PopResult {
        cond.lock()
        defer { cond.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while packets.isEmpty, !eof, !closed {
            if !cond.wait(until: deadline) { return .timeout }
        }
        if closed { return .closed }
        if !packets.isEmpty {
            let packet = packets.removeFirst()
            bytes -= Int(packet.pointee.size)
            cond.broadcast()
            return .packet(packet, generation: generation)
        }
        return .eof(generation: generation)
    }

    func markEOF() {
        cond.lock()
        eof = true
        cond.broadcast()
        cond.unlock()
    }

    /// seek 时清空并推进 generation，解码线程据此 flush 解码器。
    func flush() {
        cond.lock()
        for packet in packets {
            var p: UnsafeMutablePointer<AVPacket>? = packet
            av_packet_free(&p)
        }
        packets.removeAll()
        bytes = 0
        eof = false
        generation += 1
        cond.broadcast()
        cond.unlock()
    }

    func close() {
        cond.lock()
        closed = true
        for packet in packets {
            var p: UnsafeMutablePointer<AVPacket>? = packet
            av_packet_free(&p)
        }
        packets.removeAll()
        bytes = 0
        cond.broadcast()
        cond.unlock()
    }

    var currentGeneration: Int {
        cond.lock()
        defer { cond.unlock() }
        return generation
    }
}


// MARK: - 后端主体

final class FFmpegBackend {
    struct ReadyInfo {
        var duration: Double
        var videoSize: CGSize
        var audioTracks: [MediaTrackInfo]
        var subtitleTracks: [MediaTrackInfo]
        var selectedAudioID: Int?
        var selectedSubtitleID: Int?
    }

    var onReady: ((ReadyInfo) -> Void)?
    var onError: ((String) -> Void)?
    var onWarning: ((String) -> Void)?
    var onCues: (([SubtitleTrack.Cue]) -> Void)?

    private let urlString: String
    private let isRemote: Bool
    private let initialPosition: Double

    // 状态（cond 保护）
    private let cond = NSCondition()
    private var stopped = false
    private var playing = false
    private var rate: Double = 1.0
    private var seekRequest: Double?
    private var seekTarget: Double = 0
    private var desiredAudioIndex: Int?
    private var desiredSubtitleIndex: Int?
    private var duration: Double = 0
    private var hasVideo = false
    private var hasAudio = false
    private var demuxEOF = false
    private var videoDrained = false
    private var audioDrained = false
    private var endedReported = false
    private var openDeadline = Date().addingTimeInterval(20)
    private var clockBeforeSeek: Double = 0
    private var scanGeneration = 0

    // 时钟（cond 保护）
    private var pausedClock: Double = 0
    private var lastClock: Double = 0
    private var epochPTS: Double?
    private var epochSample: Int64?
    private var pendingEpochPTS: Double?
    private var hostClockBase: Double = 0 // 无音频时：开始播放的 host 时间
    private var scheduledEndPTS: Double?
    private var audioGeneration = 0
    private var buffersInFlight = 0

    // 视频帧队列（cond 保护）
    private var frameQueue: [(pts: Double, buffer: CVPixelBuffer)] = []
    private var lastFrame: CVPixelBuffer?
    private let maxQueuedFrames = 40

    // 字幕 cue（cond 保护）
    private var cues: [SubtitleTrack.Cue] = []
    private var cueKeys: Set<String> = []

    private let videoQueue = PacketQueue(maxPackets: 400, maxBytes: 24 * 1024 * 1024)
    private let audioQueue = PacketQueue(maxPackets: 600, maxBytes: 8 * 1024 * 1024)

    // 音频输出
    private let audioEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private let audioFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private let audioLock = NSLock()
    private var audioEngineStarted = false
    private var volume: Double = 1.0

    init(urlString: String, isRemote: Bool, initialPosition: Double, rate: Double) {
        self.urlString = urlString
        self.isRemote = isRemote
        self.initialPosition = initialPosition
        self.rate = rate
        self.seekTarget = initialPosition
        self.pausedClock = initialPosition
        self.lastClock = initialPosition
    }

    // MARK: 生命周期

    func start(autoplay: Bool) {
        cond.lock()
        playing = autoplay
        cond.unlock()
        let thread = Thread { [self] in demuxLoop() }
        thread.name = "vr.ffmpeg.demux"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func teardown() {
        cond.lock()
        stopped = true
        playing = false
        cond.broadcast()
        cond.unlock()
        videoQueue.close()
        audioQueue.close()
        audioLock.lock()
        playerNode.stop()
        audioEngine.stop()
        audioLock.unlock()
    }

    func shouldInterrupt() -> Bool {
        cond.lock()
        defer { cond.unlock() }
        if stopped { return true }
        // 打开阶段超时中断；正常播放读包不设硬超时（网络抖动靠 reconnect）
        return duration == 0 && Date() > openDeadline
    }

    private var isStopped: Bool {
        cond.lock()
        defer { cond.unlock() }
        return stopped
    }

    // MARK: 播放控制（主线程调用）

    func play() {
        cond.lock()
        if !playing {
            playing = true
            hostClockBase = CACurrentMediaTime()
            cond.broadcast()
        }
        cond.unlock()
        audioLock.lock()
        if audioEngineStarted { playerNode.play() }
        audioLock.unlock()
    }

    func pause() {
        let now = currentTime()
        cond.lock()
        pausedClock = now
        playing = false
        cond.broadcast()
        cond.unlock()
        audioLock.lock()
        playerNode.pause()
        audioLock.unlock()
    }

    func setVolume(_ newVolume: Double) {
        audioLock.lock()
        volume = min(max(newVolume, 0), 1)
        audioEngine.mainMixerNode.outputVolume = Float(volume)
        audioLock.unlock()
    }

    func setRate(_ newRate: Double) {
        let now = currentTime()
        cond.lock()
        pausedClock = now
        hostClockBase = CACurrentMediaTime()
        rate = newRate
        cond.unlock()
        audioLock.lock()
        timePitch.rate = Float(newRate)
        audioLock.unlock()
    }

    func seek(to seconds: Double) {
        cond.lock()
        let target = duration > 0 ? min(max(seconds, 0), max(duration - 0.1, 0)) : max(seconds, 0)
        clockBeforeSeek = currentTimeLocked()
        seekRequest = target
        seekTarget = target
        pausedClock = target
        lastClock = target
        endedReported = false
        cond.broadcast()
        cond.unlock()
    }

    func selectAudio(streamIndex: Int) {
        cond.lock()
        desiredAudioIndex = streamIndex
        cond.unlock()
        seek(to: currentTime())
    }

    func selectSubtitle(streamIndex: Int?) {
        cond.lock()
        desiredSubtitleIndex = streamIndex
        cues.removeAll()
        cueKeys.removeAll()
        scanGeneration += 1
        let generation = scanGeneration
        cond.unlock()
        onCues?([])
        guard let streamIndex else { return }
        if isRemote {
            // 远程流边播边收集：seek 回当前点重新收集后续 cue
            seek(to: currentTime())
        } else {
            startSubtitleScan(streamIndex: streamIndex, generation: generation)
        }
    }

    // MARK: 时钟与帧输出（渲染线程调用）

    func currentTime() -> Double {
        cond.lock()
        defer { cond.unlock() }
        return currentTimeLocked()
    }

    /// 调用方须已持有 cond。
    private func currentTimeLocked() -> Double {
        guard playing else { return pausedClock }
        if hasAudio {
            if epochPTS == nil, let pending = pendingEpochPTS,
               let nodeTime = playerNode.lastRenderTime,
               let playerTime = playerNode.playerTime(forNodeTime: nodeTime) {
                epochPTS = pending
                epochSample = playerTime.sampleTime
                pendingEpochPTS = nil
            }
            if let epochPTS, let epochSample,
               let nodeTime = playerNode.lastRenderTime,
               let playerTime = playerNode.playerTime(forNodeTime: nodeTime) {
                var t = epochPTS + Double(playerTime.sampleTime - epochSample) / 48_000
                if let scheduledEndPTS { t = min(t, scheduledEndPTS) }
                lastClock = max(lastClock, t)
                return lastClock
            }
            return max(lastClock, pausedClock)
        }
        let t = pausedClock + (CACurrentMediaTime() - hostClockBase) * rate
        lastClock = max(lastClock, t)
        return lastClock
    }

    func currentPixelBuffer() -> CVPixelBuffer? {
        let clock = currentTime()
        cond.lock()
        defer { cond.unlock() }
        var popped = false
        while let first = frameQueue.first, first.pts <= clock + 0.03 {
            lastFrame = first.buffer
            frameQueue.removeFirst()
            popped = true
        }
        if popped { cond.broadcast() }
        return lastFrame
    }

    /// 引擎定时器轮询：是否自然播放结束（只报告一次，seek 后重置）。
    func checkEnded() -> Bool {
        cond.lock()
        defer { cond.unlock() }
        guard playing, demuxEOF, !endedReported else { return false }
        let videoDone = !hasVideo || (videoDrained && frameQueue.isEmpty)
        let audioDone = !hasAudio || (audioDrained && buffersInFlight == 0)
        if videoDone && audioDone {
            endedReported = true
            return true
        }
        return false
    }

    var isBuffering: Bool {
        cond.lock()
        defer { cond.unlock() }
        return playing && !demuxEOF && hasAudio && scheduledEndPTS == nil
    }

    // MARK: - 打开与轨道信息

    private func openInput(reportError: Bool = true) -> UnsafeMutablePointer<AVFormatContext>? {
        av_log_set_level(16) // AV_LOG_ERROR
        var fmt: UnsafeMutablePointer<AVFormatContext>? = avformat_alloc_context()
        guard fmt != nil else { return nil }
        fmt!.pointee.interrupt_callback.callback = ffmpegInterruptCallback
        fmt!.pointee.interrupt_callback.opaque = Unmanaged.passUnretained(self).toOpaque()
        var options: OpaquePointer? // AVDictionary*
        if isRemote {
            av_dict_set(&options, "user_agent", "VRCinema/0.2.0", 0)
            av_dict_set(&options, "reconnect", "1", 0)
            av_dict_set(&options, "reconnect_streamed", "1", 0)
            av_dict_set(&options, "reconnect_delay_max", "5", 0)
            av_dict_set(&options, "rw_timeout", "15000000", 0)
        }
        let result = avformat_open_input(&fmt, urlString, nil, &options)
        av_dict_free(&options)
        guard result >= 0, fmt != nil else {
            if reportError, !isStopped {
                onError?("打开失败：\(ffErrorString(result))。链接或文件可能不可用。")
            }
            return nil
        }
        let infoResult = avformat_find_stream_info(fmt, nil)
        guard infoResult >= 0 else {
            if reportError { onError?("读取媒体信息失败：\(ffErrorString(infoResult))") }
            if let fmt { ffCloseInput(fmt) }
            return nil
        }
        return fmt
    }

    private func stream(at index: Int,
                        in fmt: UnsafeMutablePointer<AVFormatContext>) -> UnsafeMutablePointer<AVStream>? {
        guard index >= 0, index < Int(fmt.pointee.nb_streams),
              let streams = fmt.pointee.streams else { return nil }
        return streams[index]
    }

    private func trackInfo(for stream: UnsafeMutablePointer<AVStream>,
                           index: Int) -> MediaTrackInfo {
        let codecpar = stream.pointee.codecpar!
        var title = ""
        var language: String?
        if let metadata = stream.pointee.metadata {
            if let entry = av_dict_get(metadata, "title", nil, 0) {
                title = String(cString: entry.pointee.value)
            }
            if let entry = av_dict_get(metadata, "language", nil, 0) {
                let value = String(cString: entry.pointee.value)
                if value != "und" { language = value }
            }
        }
        let codecName = avcodec_get_name(codecpar.pointee.codec_id)
            .map { String(cString: $0) } ?? ""
        return MediaTrackInfo(
            id: index,
            title: title,
            language: language,
            codec: codecName,
            isDefault: stream.pointee.disposition & kAVDispositionDefault != 0)
    }

    private static let bitmapSubtitleCodecs: [AVCodecID] = [
        AV_CODEC_ID_HDMV_PGS_SUBTITLE, AV_CODEC_ID_DVD_SUBTITLE,
        AV_CODEC_ID_DVB_SUBTITLE, AV_CODEC_ID_XSUB
    ]

    // MARK: - Demux 线程

    private func demuxLoop() {
        guard var fmt = openInput() else { return }
        defer { ffCloseInput(fmt) }

        // 轨道清单与默认选择
        var videoIndex: Int?
        var audioTracks: [MediaTrackInfo] = []
        var subtitleTracks: [MediaTrackInfo] = []
        for index in 0..<Int(fmt.pointee.nb_streams) {
            guard let stream = stream(at: index, in: fmt) else { continue }
            switch stream.pointee.codecpar!.pointee.codec_type {
            case AVMEDIA_TYPE_VIDEO:
                if videoIndex == nil { videoIndex = index }
            case AVMEDIA_TYPE_AUDIO:
                audioTracks.append(trackInfo(for: stream, index: index))
            case AVMEDIA_TYPE_SUBTITLE:
                if !Self.bitmapSubtitleCodecs.contains(stream.pointee.codecpar!.pointee.codec_id) {
                    subtitleTracks.append(trackInfo(for: stream, index: index))
                }
            default:
                break
            }
        }
        if videoIndex == nil && audioTracks.isEmpty {
            onError?("这个文件里没有可播放的音视频轨道。")
            return
        }
        let defaultAudio = audioTracks.first(where: { $0.isDefault })?.id ?? audioTracks.first?.id
        let defaultSubtitle = subtitleTracks.first(where: { $0.isDefault })?.id
            ?? subtitleTracks.first?.id

        var videoSize = CGSize.zero
        if let videoIndex, let stream = stream(at: videoIndex, in: fmt) {
            let par = stream.pointee.codecpar!
            videoSize = CGSize(width: Int(par.pointee.width), height: Int(par.pointee.height))
        }
        let mediaDuration = fmt.pointee.duration > 0
            ? Double(fmt.pointee.duration) / kAVTimeBase : 0

        cond.lock()
        duration = mediaDuration
        hasVideo = videoIndex != nil
        hasAudio = defaultAudio != nil
        desiredAudioIndex = defaultAudio
        desiredSubtitleIndex = defaultSubtitle
        videoDrained = videoIndex == nil
        audioDrained = defaultAudio == nil
        cond.unlock()

        onReady?(ReadyInfo(duration: mediaDuration, videoSize: videoSize,
                           audioTracks: audioTracks, subtitleTracks: subtitleTracks,
                           selectedAudioID: defaultAudio,
                           selectedSubtitleID: defaultSubtitle))

        // 启动解码线程（demux 退出前 join，避免 fmt 先释放的 use-after-free）
        var decodeThreads: [Thread] = []
        if let videoIndex {
            let thread = Thread { [self] in videoDecodeLoop(fmt: fmt, streamIndex: videoIndex) }
            thread.name = "vr.ffmpeg.video"
            thread.qualityOfService = .userInitiated
            thread.start()
            decodeThreads.append(thread)
        }
        if defaultAudio != nil {
            let thread = Thread { [self] in audioDecodeLoop(fmt: fmt) }
            thread.name = "vr.ffmpeg.audio"
            thread.qualityOfService = .userInitiated
            thread.start()
            decodeThreads.append(thread)
        }
        defer {
            let deadline = Date().addingTimeInterval(3)
            for thread in decodeThreads {
                while !thread.isFinished, Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.02)
                }
            }
        }
        if !isRemote, let defaultSubtitle {
            cond.lock()
            scanGeneration += 1
            let generation = scanGeneration
            cond.unlock()
            startSubtitleScan(streamIndex: defaultSubtitle, generation: generation)
        }

        // 初始断点位置
        if initialPosition > 0 {
            performSeek(fmt: fmt, target: initialPosition)
        }

        // 字幕解码器（demux 线程独占，远程流边播边收集；本地靠扫描线程）
        var subtitleCodec: UnsafeMutablePointer<AVCodecContext>?
        var subtitleCodecIndex: Int?
        defer { avcodec_free_context(&subtitleCodec) }

        while !isStopped {
            // seek 请求优先
            cond.lock()
            let pendingSeek = seekRequest
            seekRequest = nil
            cond.unlock()
            if let pendingSeek {
                performSeek(fmt: fmt, target: pendingSeek)
                continue
            }

            guard var packet = av_packet_alloc() else { break }
            let result = av_read_frame(fmt, packet)
            if result < 0 {
                ffFreePacket(packet)
                if result == kAVErrorEOF {
                    cond.lock()
                    demuxEOF = true
                    cond.broadcast()
                    cond.unlock()
                    videoQueue.markEOF()
                    audioQueue.markEOF()
                    // 等待 seek/停止，EOF 后不退出以便循环重播 seek
                    cond.lock()
                    while !stopped && seekRequest == nil {
                        cond.wait(until: Date().addingTimeInterval(0.2))
                    }
                    cond.unlock()
                    continue
                }
                if isStopped { break }
                // 网络错误等：短暂等待后重试，连续失败由上层超时处理
                Thread.sleep(forTimeInterval: 0.2)
                continue
            }

            let streamIndex = Int(packet.pointee.stream_index)
            cond.lock()
            let audioIndex = desiredAudioIndex
            let subtitleIndex = desiredSubtitleIndex
            cond.unlock()

            if streamIndex == videoIndex {
                let generation = videoQueue.currentGeneration
                _ = videoQueue.push(packet, expectedGeneration: generation,
                                    shouldAbort: { [self] in
                                        cond.lock()
                                        defer { cond.unlock() }
                                        return stopped || seekRequest != nil
                                    })
            } else if streamIndex == audioIndex {
                let generation = audioQueue.currentGeneration
                _ = audioQueue.push(packet, expectedGeneration: generation,
                                    shouldAbort: { [self] in
                                        cond.lock()
                                        defer { cond.unlock() }
                                        return stopped || seekRequest != nil
                                    })
            } else if isRemote, streamIndex == subtitleIndex,
                      let stream = stream(at: streamIndex, in: fmt) {
                if subtitleCodecIndex != streamIndex {
                    avcodec_free_context(&subtitleCodec)
                    subtitleCodec = openDecoder(for: stream, hwAccel: false)
                    subtitleCodecIndex = streamIndex
                }
                if let subtitleCodec {
                    decodeSubtitlePacket(packet, codec: subtitleCodec, stream: stream)
                }
                ffFreePacket(packet)
            } else {
                ffFreePacket(packet)
            }
        }
    }

    private func performSeek(fmt: UnsafeMutablePointer<AVFormatContext>, target: Double) {
        let targetUs = Int64(target * kAVTimeBase)
        let minUs = max(Int64(0), targetUs - 30_000_000)
        let seekResult = avformat_seek_file(fmt, -1, minUs, targetUs, targetUs,
                                            kAVSeekFlagBackward)
        if seekResult < 0 {
            // 服务器不支持 Range / 容器不可定位：不 flush，时钟退回 seek 前，
            // 继续从当前位置播放并明确提示（降级说明）。
            cond.lock()
            let restore = target == initialPosition && clockBeforeSeek == 0
                ? 0 : clockBeforeSeek
            seekTarget = restore
            pausedClock = restore
            lastClock = restore
            hostClockBase = CACurrentMediaTime()
            cond.broadcast()
            cond.unlock()
            if target > 0 {
                onWarning?("此来源不支持拖动定位，已继续从原位置播放。")
            }
            return
        }
        videoQueue.flush()
        audioQueue.flush()
        cond.lock()
        demuxEOF = false
        videoDrained = !hasVideo
        audioDrained = !hasAudio
        frameQueue.removeAll()
        // lastFrame 保留，seek 期间画面不闪黑
        epochPTS = nil
        epochSample = nil
        pendingEpochPTS = nil
        scheduledEndPTS = nil
        buffersInFlight = 0
        audioGeneration += 1
        pausedClock = target
        lastClock = target
        hostClockBase = CACurrentMediaTime()
        let shouldPlay = playing
        cond.broadcast()
        cond.unlock()
        audioLock.lock()
        playerNode.stop()
        if shouldPlay, audioEngineStarted { playerNode.play() }
        audioLock.unlock()
    }

    private func openDecoder(for stream: UnsafeMutablePointer<AVStream>,
                             hwAccel: Bool) -> UnsafeMutablePointer<AVCodecContext>? {
        let codecpar = stream.pointee.codecpar!
        guard let codec = avcodec_find_decoder(codecpar.pointee.codec_id),
              var ctx = avcodec_alloc_context3(codec) else { return nil }
        guard avcodec_parameters_to_context(ctx, codecpar) >= 0 else {
            ffFreeCodec(ctx)
            return nil
        }
        ctx.pointee.thread_count = 0 // 自动（软解多线程）
        if hwAccel {
            var hwDevice: UnsafeMutablePointer<AVBufferRef>?
            if av_hwdevice_ctx_create(&hwDevice, AV_HWDEVICE_TYPE_VIDEOTOOLBOX,
                                      nil, nil, 0) >= 0, let hwDevice {
                ctx.pointee.hw_device_ctx = av_buffer_ref(hwDevice)
                ctx.pointee.get_format = ffmpegGetFormat
                var hwToFree: UnsafeMutablePointer<AVBufferRef>? = hwDevice
                av_buffer_unref(&hwToFree)
            }
        }
        guard avcodec_open2(ctx, codec, nil) >= 0 else {
            ffFreeCodec(ctx)
            return nil
        }
        return ctx
    }

    // MARK: - 视频解码线程

    private func videoDecodeLoop(fmt: UnsafeMutablePointer<AVFormatContext>, streamIndex: Int) {
        guard let stream = stream(at: streamIndex, in: fmt) else { return }
        let timeBase = rationalToDouble(stream.pointee.time_base)
        var codec = openDecoder(for: stream, hwAccel: true)
        if codec == nil {
            codec = openDecoder(for: stream, hwAccel: false)
        }
        guard var codec else {
            onError?("视频解码器打开失败，编码可能不受支持。")
            return
        }
        defer { ffFreeCodec(codec) }
        guard var frame = av_frame_alloc(), var cpuFrame = av_frame_alloc() else { return }
        defer {
            ffFreeFrame(frame)
            ffFreeFrame(cpuFrame)
        }

        var sws: OpaquePointer?
        var swsSrcFormat = AV_PIX_FMT_NONE
        var swsWidth = 0
        var swsHeight = 0
        defer { if let sws { sws_freeContext(sws) } }
        var pixelBufferPool: CVPixelBufferPool?
        var poolWidth = 0
        var poolHeight = 0

        var currentGeneration = videoQueue.currentGeneration
        var flushedForEOF = false

        while !isStopped {
            switch videoQueue.pop(timeout: 0.2) {
            case .closed:
                return
            case .timeout:
                continue
            case .eof(let generation):
                if generation != currentGeneration {
                    avcodec_flush_buffers(codec)
                    currentGeneration = generation
                    flushedForEOF = false
                }
                if !flushedForEOF {
                    flushedForEOF = true
                    _ = avcodec_send_packet(codec, nil)
                    drainVideoFrames(codec: codec, frame: frame, cpuFrame: cpuFrame,
                                     timeBase: timeBase, sws: &sws,
                                     swsSrcFormat: &swsSrcFormat,
                                     swsWidth: &swsWidth, swsHeight: &swsHeight,
                                     pool: &pixelBufferPool,
                                     poolWidth: &poolWidth, poolHeight: &poolHeight)
                    cond.lock()
                    videoDrained = true
                    cond.broadcast()
                    cond.unlock()
                }
                Thread.sleep(forTimeInterval: 0.05)
            case .packet(var packet, let generation):
                if generation != currentGeneration {
                    avcodec_flush_buffers(codec)
                    currentGeneration = generation
                    flushedForEOF = false
                }
                var sendResult = avcodec_send_packet(codec, packet)
                if sendResult == -kEAGAIN {
                    drainVideoFrames(codec: codec, frame: frame, cpuFrame: cpuFrame,
                                     timeBase: timeBase, sws: &sws,
                                     swsSrcFormat: &swsSrcFormat,
                                     swsWidth: &swsWidth, swsHeight: &swsHeight,
                                     pool: &pixelBufferPool,
                                     poolWidth: &poolWidth, poolHeight: &poolHeight)
                    sendResult = avcodec_send_packet(codec, packet)
                }
                ffFreePacket(packet)
                if sendResult >= 0 || sendResult == kAVErrorEOF {
                    drainVideoFrames(codec: codec, frame: frame, cpuFrame: cpuFrame,
                                     timeBase: timeBase, sws: &sws,
                                     swsSrcFormat: &swsSrcFormat,
                                     swsWidth: &swsWidth, swsHeight: &swsHeight,
                                     pool: &pixelBufferPool,
                                     poolWidth: &poolWidth, poolHeight: &poolHeight)
                }
            }
        }
    }

    private func drainVideoFrames(
        codec: UnsafeMutablePointer<AVCodecContext>,
        frame: UnsafeMutablePointer<AVFrame>,
        cpuFrame: UnsafeMutablePointer<AVFrame>,
        timeBase: Double,
        sws: inout OpaquePointer?,
        swsSrcFormat: inout AVPixelFormat,
        swsWidth: inout Int,
        swsHeight: inout Int,
        pool: inout CVPixelBufferPool?,
        poolWidth: inout Int,
        poolHeight: inout Int
    ) {
        while !isStopped {
            let result = avcodec_receive_frame(codec, frame)
            if result == -kEAGAIN || result == kAVErrorEOF { return }
            guard result >= 0 else { return }
            defer { av_frame_unref(frame) }

            let ptsValue = frame.pointee.best_effort_timestamp
            let pts = ptsValue == kAVNoPTS ? currentTime() : Double(ptsValue) * timeBase

            // 硬解帧先传回 CPU（NV12 等），再统一 swscale 到 BGRA
            var sourceFrame = frame
            if AVPixelFormat(rawValue: frame.pointee.format) == AV_PIX_FMT_VIDEOTOOLBOX {
                av_frame_unref(cpuFrame)
                guard av_hwframe_transfer_data(cpuFrame, frame, 0) >= 0 else { continue }
                sourceFrame = cpuFrame
            }
            let width = Int(sourceFrame.pointee.width)
            let height = Int(sourceFrame.pointee.height)
            guard width > 0, height > 0 else { continue }
            let srcFormat = AVPixelFormat(rawValue: sourceFrame.pointee.format)

            if sws == nil || swsSrcFormat != srcFormat || swsWidth != width || swsHeight != height {
                if let old = sws { sws_freeContext(old) }
                sws = sws_getContext(Int32(width), Int32(height), srcFormat,
                                     Int32(width), Int32(height), AV_PIX_FMT_BGRA,
                                     SWS_BILINEAR, nil, nil, nil)
                swsSrcFormat = srcFormat
                swsWidth = width
                swsHeight = height
            }
            guard let swsContext = sws else { continue }

            if pool == nil || poolWidth != width || poolHeight != height {
                pool = makePixelBufferPool(width: width, height: height)
                poolWidth = width
                poolHeight = height
            }
            guard let pool else { continue }
            var pixelBuffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer) == kCVReturnSuccess,
                  let pixelBuffer else { continue }

            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            let srcData: [UnsafePointer<UInt8>?] = [
                sourceFrame.pointee.data.0.map { UnsafePointer($0) },
                sourceFrame.pointee.data.1.map { UnsafePointer($0) },
                sourceFrame.pointee.data.2.map { UnsafePointer($0) },
                sourceFrame.pointee.data.3.map { UnsafePointer($0) }
            ]
            let srcStride: [Int32] = [
                sourceFrame.pointee.linesize.0, sourceFrame.pointee.linesize.1,
                sourceFrame.pointee.linesize.2, sourceFrame.pointee.linesize.3
            ]
            var dstData: [UnsafeMutablePointer<UInt8>?] = [
                CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt8.self),
                nil, nil, nil
            ]
            var dstStride: [Int32] = [Int32(CVPixelBufferGetBytesPerRow(pixelBuffer)), 0, 0, 0]
            srcData.withUnsafeBufferPointer { srcPtr in
                srcStride.withUnsafeBufferPointer { srcStridePtr in
                    dstData.withUnsafeMutableBufferPointer { dstPtr in
                        dstStride.withUnsafeMutableBufferPointer { dstStridePtr in
                            _ = sws_scale(swsContext,
                                          srcPtr.baseAddress, srcStridePtr.baseAddress,
                                          0, Int32(height),
                                          dstPtr.baseAddress, dstStridePtr.baseAddress)
                        }
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

            enqueueFrame(pts: pts, buffer: pixelBuffer)
        }
    }

    private func makePixelBufferPool(width: Int, height: Int) -> CVPixelBufferPool? {
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        return status == kCVReturnSuccess ? pool : nil
    }

    private func enqueueFrame(pts: Double, buffer: CVPixelBuffer) {
        cond.lock()
        // seek 点之前的预卷帧只留最后一帧作静帧，不入队
        if pts < seekTarget - 0.05 {
            lastFrame = buffer
            cond.unlock()
            return
        }
        while frameQueue.count >= maxQueuedFrames, !stopped, seekRequest == nil {
            cond.wait(until: Date().addingTimeInterval(0.05))
        }
        if !stopped, seekRequest == nil {
            frameQueue.append((pts: pts, buffer: buffer))
            frameQueue.sort { $0.pts < $1.pts }
        }
        cond.broadcast()
        cond.unlock()
    }

    // MARK: - 音频解码线程

    private func audioDecodeLoop(fmt: UnsafeMutablePointer<AVFormatContext>) {
        setupAudioEngine()
        guard var frame = av_frame_alloc() else { return }
        defer { ffFreeFrame(frame) }

        var codec: UnsafeMutablePointer<AVCodecContext>?
        var codecStreamIndex: Int?
        var swr: OpaquePointer?
        var swrInFormat = AV_SAMPLE_FMT_NONE
        var swrInRate: Int32 = 0
        var swrInChannels: Int32 = 0
        defer {
            avcodec_free_context(&codec)
            if swr != nil { swr_free(&swr) }
        }

        var currentGeneration = audioQueue.currentGeneration
        var flushedForEOF = false

        while !isStopped {
            switch audioQueue.pop(timeout: 0.2) {
            case .closed:
                return
            case .timeout:
                continue
            case .eof(let generation):
                if generation != currentGeneration {
                    if let codec { avcodec_flush_buffers(codec) }
                    currentGeneration = generation
                    flushedForEOF = false
                }
                if !flushedForEOF {
                    flushedForEOF = true
                    if let codec {
                        _ = avcodec_send_packet(codec, nil)
                        drainAudioFrames(codec: codec, frame: frame, fmt: fmt,
                                         codecStreamIndex: codecStreamIndex,
                                         swr: &swr, swrInFormat: &swrInFormat,
                                         swrInRate: &swrInRate,
                                         swrInChannels: &swrInChannels)
                    }
                    cond.lock()
                    audioDrained = true
                    cond.broadcast()
                    cond.unlock()
                }
                Thread.sleep(forTimeInterval: 0.05)
            case .packet(var packet, let generation):
                if generation != currentGeneration {
                    if let codec { avcodec_flush_buffers(codec) }
                    currentGeneration = generation
                    flushedForEOF = false
                }
                // 音轨切换：desired 与当前解码器不一致时重开
                cond.lock()
                let desired = desiredAudioIndex
                cond.unlock()
                if desired != codecStreamIndex {
                    avcodec_free_context(&codec)
                    codec = nil
                    codecStreamIndex = desired
                    if let desired, let stream = stream(at: desired, in: fmt) {
                        codec = openDecoder(for: stream, hwAccel: false)
                        if codec == nil {
                            onWarning?("所选音轨解码失败，已静音播放。")
                            cond.lock()
                            hasAudio = false
                            pausedClock = lastClock
                            hostClockBase = CACurrentMediaTime()
                            cond.broadcast()
                            cond.unlock()
                        }
                    }
                }
                guard let codec else {
                    ffFreePacket(packet)
                    continue
                }
                var sendResult = avcodec_send_packet(codec, packet)
                if sendResult == -kEAGAIN {
                    drainAudioFrames(codec: codec, frame: frame, fmt: fmt,
                                     codecStreamIndex: codecStreamIndex,
                                     swr: &swr, swrInFormat: &swrInFormat,
                                     swrInRate: &swrInRate,
                                     swrInChannels: &swrInChannels)
                    sendResult = avcodec_send_packet(codec, packet)
                }
                ffFreePacket(packet)
                if sendResult >= 0 || sendResult == kAVErrorEOF {
                    drainAudioFrames(codec: codec, frame: frame, fmt: fmt,
                                     codecStreamIndex: codecStreamIndex,
                                     swr: &swr, swrInFormat: &swrInFormat,
                                     swrInRate: &swrInRate,
                                     swrInChannels: &swrInChannels)
                }
            }
        }
    }

    private func setupAudioEngine() {
        audioLock.lock()
        defer { audioLock.unlock() }
        guard !audioEngineStarted else { return }
        audioEngine.attach(playerNode)
        audioEngine.attach(timePitch)
        audioEngine.connect(playerNode, to: timePitch, format: audioFormat)
        audioEngine.connect(timePitch, to: audioEngine.mainMixerNode, format: audioFormat)
        audioEngine.mainMixerNode.outputVolume = Float(volume)
        cond.lock()
        timePitch.rate = Float(rate)
        let shouldPlay = playing
        cond.unlock()
        do {
            try audioEngine.start()
            audioEngineStarted = true
            if shouldPlay { playerNode.play() }
        } catch {
            onWarning?("音频引擎启动失败，将静音播放。")
            cond.lock()
            hasAudio = false
            pausedClock = lastClock
            hostClockBase = CACurrentMediaTime()
            cond.broadcast()
            cond.unlock()
        }
    }

    private func drainAudioFrames(
        codec: UnsafeMutablePointer<AVCodecContext>,
        frame: UnsafeMutablePointer<AVFrame>,
        fmt: UnsafeMutablePointer<AVFormatContext>,
        codecStreamIndex: Int?,
        swr: inout OpaquePointer?,
        swrInFormat: inout AVSampleFormat,
        swrInRate: inout Int32,
        swrInChannels: inout Int32
    ) {
        let timeBase: Double
        if let codecStreamIndex, let stream = stream(at: codecStreamIndex, in: fmt) {
            timeBase = rationalToDouble(stream.pointee.time_base)
        } else {
            timeBase = 0
        }
        while !isStopped {
            let result = avcodec_receive_frame(codec, frame)
            if result == -kEAGAIN || result == kAVErrorEOF { return }
            guard result >= 0 else { return }
            defer { av_frame_unref(frame) }

            let inFormat = AVSampleFormat(rawValue: frame.pointee.format)
            let inRate = frame.pointee.sample_rate
            var inChannels = frame.pointee.ch_layout.nb_channels
            if inChannels <= 0 { inChannels = 2 }
            guard inRate > 0, frame.pointee.nb_samples > 0 else { continue }

            if swr == nil || swrInFormat != inFormat || swrInRate != inRate
                || swrInChannels != inChannels {
                if let old = swr { swr_free(&swr); _ = old }
                var outLayout = AVChannelLayout()
                av_channel_layout_default(&outLayout, 2)
                var inLayout = frame.pointee.ch_layout
                if inLayout.nb_channels <= 0 {
                    av_channel_layout_default(&inLayout, inChannels)
                }
                var newSwr: OpaquePointer?
                let allocResult = swr_alloc_set_opts2(
                    &newSwr, &outLayout, AV_SAMPLE_FMT_FLT, 48_000,
                    &inLayout, inFormat, inRate, 0, nil)
                av_channel_layout_uninit(&outLayout)
                guard allocResult >= 0, let newSwr, swr_init(newSwr) >= 0 else {
                    if newSwr != nil { var s = newSwr; swr_free(&s) }
                    continue
                }
                swr = newSwr
                swrInFormat = inFormat
                swrInRate = inRate
                swrInChannels = inChannels
            }
            guard let swrContext = swr else { continue }

            let outCapacity = Int(Double(frame.pointee.nb_samples) * 48_000 / Double(inRate)) + 1024
            var interleaved = [Float](repeating: 0, count: outCapacity * 2)
            let extendedData = frame.pointee.extended_data
            let inPlanes: [UnsafePointer<UInt8>?] = (0..<Int(inChannels)).map { channel in
                extendedData?[channel].map { UnsafePointer($0) }
            }
            let converted: Int32 = interleaved.withUnsafeMutableBufferPointer { outPtr in
                var outPlanes: [UnsafeMutablePointer<UInt8>?] = [
                    outPtr.baseAddress.map {
                        UnsafeMutableRawPointer($0).assumingMemoryBound(to: UInt8.self)
                    }
                ]
                return inPlanes.withUnsafeBufferPointer { inPtr in
                    outPlanes.withUnsafeMutableBufferPointer { outPlanesPtr in
                        swr_convert(swrContext, outPlanesPtr.baseAddress, Int32(outCapacity),
                                    inPtr.baseAddress, frame.pointee.nb_samples)
                    }
                }
            }
            guard converted > 0 else { continue }

            let ptsValue = frame.pointee.best_effort_timestamp
            var bufferPTS = ptsValue == kAVNoPTS
                ? (scheduledEndPTSSnapshot() ?? currentTime())
                : Double(ptsValue) * timeBase
            var startSample = 0
            var sampleCount = Int(converted)

            cond.lock()
            let target = seekTarget
            cond.unlock()
            let bufferEnd = bufferPTS + Double(sampleCount) / 48_000
            if bufferEnd <= target { continue } // seek 点之前的预卷音频丢弃
            if bufferPTS < target {
                let skip = Int((target - bufferPTS) * 48_000)
                if skip > 0, skip < sampleCount {
                    startSample = skip
                    sampleCount -= skip
                    bufferPTS = target
                }
            }

            guard let pcmBuffer = AVAudioPCMBuffer(
                pcmFormat: audioFormat,
                frameCapacity: AVAudioFrameCount(sampleCount)) else { continue }
            pcmBuffer.frameLength = AVAudioFrameCount(sampleCount)
            if let channels = pcmBuffer.floatChannelData {
                for i in 0..<sampleCount {
                    channels[0][i] = interleaved[(startSample + i) * 2]
                    channels[1][i] = interleaved[(startSample + i) * 2 + 1]
                }
            }
            scheduleAudioBuffer(pcmBuffer, pts: bufferPTS)
        }
    }

    private func scheduledEndPTSSnapshot() -> Double? {
        cond.lock()
        defer { cond.unlock() }
        return scheduledEndPTS
    }

    private func scheduleAudioBuffer(_ buffer: AVAudioPCMBuffer, pts: Double) {
        // 已排队音频超过 3 秒就等一等，避免 seek 时浪费与内存膨胀
        while !isStopped {
            cond.lock()
            let ahead = (scheduledEndPTS ?? pts) - lastClock
            let pendingSeek = seekRequest != nil
            cond.unlock()
            if pendingSeek { return }
            if ahead < 3.0 { break }
            Thread.sleep(forTimeInterval: 0.03)
        }
        cond.lock()
        if pendingEpochPTS == nil, epochPTS == nil {
            pendingEpochPTS = pts
        }
        scheduledEndPTS = pts + Double(buffer.frameLength) / 48_000
        buffersInFlight += 1
        let generation = audioGeneration
        cond.unlock()

        audioLock.lock()
        guard audioEngineStarted, !isStopped else {
            audioLock.unlock()
            cond.lock()
            buffersInFlight = max(0, buffersInFlight - 1)
            cond.unlock()
            return
        }
        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            self.cond.lock()
            if self.audioGeneration == generation {
                self.buffersInFlight = max(0, self.buffersInFlight - 1)
            }
            self.cond.broadcast()
            self.cond.unlock()
        }
        audioLock.unlock()
    }

    // MARK: - 内嵌字幕

    private func decodeSubtitlePacket(_ packet: UnsafeMutablePointer<AVPacket>,
                                      codec: UnsafeMutablePointer<AVCodecContext>,
                                      stream: UnsafeMutablePointer<AVStream>) {
        var subtitle = AVSubtitle()
        var gotSubtitle: Int32 = 0
        let result = avcodec_decode_subtitle2(codec, &subtitle, &gotSubtitle, packet)
        guard result >= 0, gotSubtitle != 0 else { return }
        defer { avsubtitle_free(&subtitle) }

        let timeBase = rationalToDouble(stream.pointee.time_base)
        let packetPTS = packet.pointee.pts == kAVNoPTS
            ? currentTime() : Double(packet.pointee.pts) * timeBase
        var start = packetPTS + Double(subtitle.start_display_time) / 1000
        var end = packetPTS + Double(subtitle.end_display_time) / 1000
        if end <= start {
            let packetDuration = packet.pointee.duration > 0
                ? Double(packet.pointee.duration) * timeBase : 3.0
            end = start + max(packetDuration, 1.0)
        }
        if start < 0 { start = 0 }

        var texts: [String] = []
        for index in 0..<Int(subtitle.num_rects) {
            guard let rects = subtitle.rects, let rect = rects[index] else { continue }
            switch rect.pointee.type {
            case SUBTITLE_ASS:
                if let ass = rect.pointee.ass {
                    let cleaned = Self.cleanEmbeddedASS(String(cString: ass))
                    if !cleaned.isEmpty { texts.append(cleaned) }
                }
            case SUBTITLE_TEXT:
                if let text = rect.pointee.text {
                    let cleaned = String(cString: text)
                        .replacingOccurrences(of: "<[^>]+>", with: "",
                                              options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty { texts.append(cleaned) }
                }
            default:
                break // 图形字幕不渲染
            }
        }
        guard !texts.isEmpty else { return }
        appendCue(SubtitleTrack.Cue(start: start, end: end,
                                    text: texts.joined(separator: "\n")))
    }

    /// FFmpeg ASS 解码器输出的 rect.ass 形如
    /// "ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text"，
    /// 取第 9 个字段起的全部文字并清理覆盖标签。
    static func cleanEmbeddedASS(_ raw: String) -> String {
        var rest = Substring(raw)
        for _ in 0..<8 {
            guard let comma = rest.firstIndex(of: ",") else {
                return SubtitleTrack.cleanASSText(raw)
            }
            rest = rest[rest.index(after: comma)...]
        }
        return SubtitleTrack.cleanASSText(String(rest))
    }

    private func appendCue(_ cue: SubtitleTrack.Cue) {
        cond.lock()
        let key = "\(Int(cue.start * 1000))|\(cue.text)"
        if cueKeys.insert(key).inserted {
            cues.append(cue)
            cues.sort { $0.start < $1.start }
        }
        let snapshot = cues
        cond.unlock()
        onCues?(snapshot)
    }

    /// 本地文件：第二遍只读字幕包，一次性提取全部 cue（切轨时重扫）。
    private func startSubtitleScan(streamIndex: Int, generation: Int) {
        let thread = Thread { [self] in
            cond.lock()
            openDeadline = Date().addingTimeInterval(20)
            cond.unlock()
            guard var fmt = openInput(reportError: false) else { return }
            defer { ffCloseInput(fmt) }
            guard let stream = stream(at: streamIndex, in: fmt),
                  var codec = openDecoder(for: stream, hwAccel: false) else { return }
            defer { ffFreeCodec(codec) }
            while !isStopped {
                cond.lock()
                let stale = scanGeneration != generation
                cond.unlock()
                if stale { return }
                guard var packet = av_packet_alloc() else { return }
                let result = av_read_frame(fmt, packet)
                if result < 0 {
                    ffFreePacket(packet)
                    return
                }
                if Int(packet.pointee.stream_index) == streamIndex {
                    decodeSubtitlePacket(packet, codec: codec, stream: stream)
                }
                ffFreePacket(packet)
            }
        }
        thread.name = "vr.ffmpeg.subtitle-scan"
        thread.qualityOfService = .utility
        thread.start()
    }
}
