#!/bin/bash
# 自编译 FFmpeg 静态库（iOS arm64 真机，LGPL-2.1，仅解码）供 VR影院 M2 全格式播放。
#
# 选型理由（2026-12 调研）：
# - FFmpegKit 已于 2025 年停止维护，不再采用；社区 fork 的预编译二进制来源与
#   构建参数不可复现，不把来路不明的二进制塞进仓库。
# - 本脚本在 CI（macos-15）从 FFmpeg 官方发布 tarball 现场交叉编译，
#   版本与 SHA-256 固定，configure 参数全部写死在本文件，可复现、可审计。
# - 许可证：--disable-gpl --disable-nonfree --disable-version3，纯 LGPL-2.1-or-later
#   组件（原生解码器 + VideoToolbox/SecureTransport/iconv/zlib 系统库），
#   不含 x264/x265 等 GPL 组件。App 内附 LGPL 文本（Resources/FFmpeg-COPYING.LGPLv2.1.txt），
#   仓库根目录 THIRD_PARTY_NOTICES.md 记录来源与构建方式。
# - 只解码：--disable-everything 后按白名单启用 demuxer/decoder/parser/protocol，
#   无 encoder/muxer/filter/device，体积与攻击面都最小。
# - 缓存：CI 用 actions/cache 缓存 FFmpegBuild/，key 含本脚本哈希；
#   脚本自身也幂等，产物齐全时直接跳过。
set -euo pipefail

FFMPEG_VERSION="7.1.1"
FFMPEG_SHA256="733984395e0dbbe5c046abda2dc49a5544e7e0e1e2366bba849222ae9e3a03b1"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PREFIX="$ROOT/FFmpegBuild"
MARKER="$PREFIX/.build-marker"
MARKER_CONTENT="ffmpeg-$FFMPEG_VERSION-ios17-arm64-lgpl-decodeonly-v1"

if [ -f "$MARKER" ] && [ "$(cat "$MARKER")" = "$MARKER_CONTENT" ] \
   && [ -f "$PREFIX/lib/libavcodec.a" ] && [ -f "$PREFIX/lib/libavformat.a" ]; then
  echo "FFmpeg $FFMPEG_VERSION 已构建（缓存命中），跳过。"
  ls -lh "$PREFIX/lib"
  exit 0
fi

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
CC="$(xcrun --find clang)"
AR="$(xcrun --find ar)"
RANLIB="$(xcrun --find ranlib)"
STRIP="$(xcrun --find strip)"
JOBS="$(sysctl -n hw.ncpu)"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"

echo "下载 FFmpeg $FFMPEG_VERSION 官方源码…"
curl -fL --retry 3 -o "ffmpeg-$FFMPEG_VERSION.tar.xz" \
  "https://ffmpeg.org/releases/ffmpeg-$FFMPEG_VERSION.tar.xz"
echo "$FFMPEG_SHA256  ffmpeg-$FFMPEG_VERSION.tar.xz" | shasum -a 256 -c -
tar xf "ffmpeg-$FFMPEG_VERSION.tar.xz"
cd "ffmpeg-$FFMPEG_VERSION"

# 解码器白名单：常见视频（H.264/HEVC/MPEG-4/WMV/VC-1/FLV/RV/VP8/VP9/AV1…）、
# 音频（AAC/MP3/AC3/DTS/Vorbis/Opus/FLAC/WMA/Cook/RealAudio/PCM/ADPCM…）、
# 文本字幕（ASS/SSA/SRT/mov_text/WebVTT）。图形字幕（PGS/VobSub）不解码。
DECODERS="h264,hevc,mpeg4,msmpeg4v1,msmpeg4v2,msmpeg4v3,wmv1,wmv2,wmv3,vc1,flv,rv10,rv20,rv30,rv40,vp8,vp9,av1,mjpeg,mpeg1video,mpeg2video,theora,h263,prores"
DECODERS="$DECODERS,aac,aac_latm,mp3,mp3float,ac3,eac3,dca,vorbis,opus,flac,wmav1,wmav2,wmapro,wmalossless,cook,ra_144,ra_288,sipr,atrac1,atrac3,atrac3p,alac,amrnb,amrwb,gsm,nellymoser,qdm2,mace3,mace6,shorten,tta,wavpack,truehd,mlp,speex,g723_1,g729,ilbc"
DECODERS="$DECODERS,pcm_alaw,pcm_mulaw,pcm_s8,pcm_s8_planar,pcm_u8,pcm_s16le,pcm_s16be,pcm_s16le_planar,pcm_s24le,pcm_s24be,pcm_s32le,pcm_s32be,pcm_f32le,pcm_f32be,pcm_f64le,pcm_dvd,pcm_bluray,pcm_lxf"
DECODERS="$DECODERS,adpcm_ima_wav,adpcm_ima_qt,adpcm_ms,adpcm_yamaha,adpcm_g722,adpcm_g726,adpcm_swf,adpcm_thp"
DECODERS="$DECODERS,ass,ssa,subrip,movtext,webvtt,text,realtext"
DEMUXERS="matroska,avi,asf,flv,rm,mov,m4v,mpegts,mpegps,ogg,mp3,flac,wav,aac,hls,amr,ape,tta,wv,aiff,au,dsf,iff,voc,w64,mpegvideo,rawvideo,image2,srt,ass,webvtt,realtext,dash"
PARSERS="h264,hevc,aac,aac_latm,mpegaudio,mpeg4video,mpegvideo,vc1,vp8,vp9,av1,flac,opus,vorbis,cook,ac3,dca,amr,gsm,mjpeg"
PROTOCOLS="file,http,https,tcp,udp,tls,crypto,data,cache,async,hls"
BSFS="aac_adtstoasc,h264_mp4toannexb,hevc_mp4toannexb,av1_frame_merge,extract_extradata"

./configure \
  --prefix="$PREFIX" \
  --target-os=darwin \
  --arch=arm64 \
  --enable-cross-compile \
  --sysroot="$SDK" \
  --cc="$CC" \
  --ar="$AR" \
  --ranlib="$RANLIB" \
  --strip="$STRIP" \
  --extra-cflags="-arch arm64 -miphoneos-version-min=17.0 -isysroot $SDK" \
  --extra-ldflags="-arch arm64 -miphoneos-version-min=17.0 -isysroot $SDK" \
  --disable-gpl \
  --disable-nonfree \
  --disable-version3 \
  --disable-autodetect \
  --enable-videotoolbox \
  --enable-securetransport \
  --enable-iconv \
  --enable-zlib \
  --disable-audiotoolbox \
  --disable-avfoundation \
  --disable-coreimage \
  --enable-static \
  --disable-shared \
  --enable-pic \
  --disable-programs \
  --disable-doc \
  --disable-avdevice \
  --disable-avfilter \
  --disable-postproc \
  --enable-swscale \
  --enable-swresample \
  --enable-network \
  --disable-everything \
  --enable-decoder="$DECODERS" \
  --enable-demuxer="$DEMUXERS" \
  --enable-parser="$PARSERS" \
  --enable-protocol="$PROTOCOLS" \
  --enable-bsf="$BSFS" \
  --enable-hwaccel=h264_videotoolbox,hevc_videotoolbox,mpeg4_videotoolbox,mpeg2_videotoolbox,mpeg1_videotoolbox,h263_videotoolbox,vp9_videotoolbox,prores_videotoolbox

make -j"$JOBS"
make install

# 记录构建溯源（随缓存一起保存，不进 App 包）
{
  echo "FFmpeg $FFMPEG_VERSION (https://ffmpeg.org/releases/ffmpeg-$FFMPEG_VERSION.tar.xz)"
  echo "SHA-256: $FFMPEG_SHA256"
  echo "License: LGPL-2.1-or-later (--disable-gpl --disable-nonfree --disable-version3)"
  echo "Target: iOS 17.0+ arm64 (iphoneos), static, decode-only"
  grep -m1 "configuration:" config.log || true
} > "$PREFIX/build-info.txt"
cp COPYING.LGPLv2.1 "$PREFIX/COPYING.LGPLv2.1"
echo "$MARKER_CONTENT" > "$MARKER"

echo "FFmpeg 构建完成："
ls -lh "$PREFIX/lib"
