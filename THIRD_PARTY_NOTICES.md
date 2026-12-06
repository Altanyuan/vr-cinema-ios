# 第三方组件声明

## FFmpeg（M2 全格式解码）

- 版本：FFmpeg 7.1.1，官方发布包 https://ffmpeg.org/releases/ffmpeg-7.1.1.tar.xz
  （SHA-256：`733984395e0dbbe5c046abda2dc49a5544e7e0e1e2366bba849222ae9e3a03b1`）
- 许可证：GNU Lesser General Public License v2.1 or later（LGPL-2.1-or-later）。
  构建参数为 `--disable-gpl --disable-nonfree --disable-version3`，只包含
  LGPL 组件与系统库（VideoToolbox / SecureTransport / iconv / zlib），
  不含 x264、x265 等 GPL 组件。LGPL 全文随 App 附带
  （`VRCinema/Resources/FFmpeg-COPYING.LGPLv2.1.txt`）。
- 构建方式：不使用任何预编译二进制。GitHub Actions 在 macos-15 上运行
  `scripts/build-ffmpeg.sh`，下载上述官方源码、校验 SHA-256 后交叉编译为
  iOS 17+ arm64 静态库（仅解码：白名单 demuxer/decoder/parser/protocol，
  无编码器/封装器），再静态链接进 App。完整 configure 参数见该脚本。
- 源码获取：上述官方发布包即为所用源码的完整对应源码；构建脚本与参数
  在本仓库公开，任何人可按脚本复现同一静态库并替换后重新打包。
- FFmpeg 是 Fabrice Bellard 等 FFmpeg 项目贡献者的商标/项目，官网 https://ffmpeg.org 。
  本项目与 FFmpeg 项目无隶属关系。

## Depth Anything V2 Small（转3D 单目深度估计）

- 模型：Depth Anything V2 Small（24.8M 参数）的 Apple 官方 Core ML 版
  `DepthAnythingV2SmallF16.mlpackage`（Float16，约 49.8MB，输入
  518×392 图像、输出同尺寸灰度深度图），来源
  https://huggingface.co/apple/coreml-depth-anything-v2-small
  固定 revision `cfef6f6f2a70783dedc0bfae40cecbc2052285d3`。
- 许可证：Apache License 2.0。注意 Depth Anything V2 只有 Small
  模型是 Apache-2.0，Base/Large/Giant 为 CC-BY-NC-4.0；本项目只使用
  Small。模型卡 license 字段为 apache-2.0，上游仓库
  https://github.com/DepthAnything/Depth-Anything-V2 亦明确
  「Depth-Anything-V2-Small model is under the Apache-2.0 license」。
  Apache-2.0 全文见 https://www.apache.org/licenses/LICENSE-2.0 。
- 获取方式：模型文件不入仓。CI 运行 `scripts/fetch-depth-model.sh`，
  按上述固定 revision 下载 mlpackage 三个文件并逐个校验 SHA-256
  （Manifest.json `2883ae29…`、model.mlmodel `44ac97a3…`、
  weights/weight.bin `fa60d9b6…`，完整值见脚本）后打进 App。
- 论文：Yang et al., *Depth Anything V2*, NeurIPS 2024
  （arXiv:2406.09414）。本项目与模型作者无隶属关系。

## 其他

- 其余代码为本项目原创（MIT，见 LICENSE），仅使用 Apple 系统框架
  （SwiftUI / AVFoundation / Metal / CoreMotion / VideoToolbox /
  CoreML 等）。
