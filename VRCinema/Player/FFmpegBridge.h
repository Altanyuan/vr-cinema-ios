// FFmpeg C API 桥接头（M2 全格式解码）。
// 静态库由 CI 脚本 scripts/build-ffmpeg.sh 自编译（LGPL-2.1，仅解码），
// 头文件与 .a 位于仓库根目录 FFmpegBuild/（CI 缓存，不进仓库）。
#ifndef VRCINEMA_FFMPEG_BRIDGE_H
#define VRCINEMA_FFMPEG_BRIDGE_H

#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/avutil.h>
#include <libavutil/channel_layout.h>
#include <libavutil/dict.h>
#include <libavutil/frame.h>
#include <libavutil/hwcontext.h>
#include <libavutil/imgutils.h>
#include <libavutil/opt.h>
#include <libavutil/pixfmt.h>
#include <libavutil/rational.h>
#include <libavutil/samplefmt.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>

#endif
