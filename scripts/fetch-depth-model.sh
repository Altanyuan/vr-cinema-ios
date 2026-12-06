#!/usr/bin/env bash
# 下载 Depth Anything V2 Small 的 Apple 官方 Core ML 版（转3D 深度估计）。
#
# 模型不入仓（约 49.8MB 二进制）：CI 按固定 revision 从 Hugging Face
# apple/coreml-depth-anything-v2-small 下载 DepthAnythingV2SmallF16.mlpackage
# 三个文件，逐个校验 SHA-256 后放进 VRCinema/Resources/ 随 App 打包
# （Xcode 编译为 .mlmodelc）。权重许可证 Apache-2.0（仅 Small；
# Base/Large/Giant 为 CC-BY-NC-4.0，未使用），见 THIRD_PARTY_NOTICES.md。
set -euo pipefail

REVISION="cfef6f6f2a70783dedc0bfae40cecbc2052285d3"
BASE="https://huggingface.co/apple/coreml-depth-anything-v2-small/resolve/${REVISION}/DepthAnythingV2SmallF16.mlpackage"
DEST="VRCinema/Resources/DepthAnythingV2SmallF16.mlpackage"

mkdir -p "${DEST}/Data/com.apple.CoreML/weights"

fetch() {
    local rel="$1" sha="$2"
    local out="${DEST}/${rel}"
    if [ -f "${out}" ] && echo "${sha}  ${out}" | shasum -a 256 -c - >/dev/null 2>&1; then
        echo "cached OK: ${rel}"
        return
    fi
    echo "downloading ${rel}"
    curl -fL --retry 3 --retry-delay 5 -o "${out}.tmp" "${BASE}/${rel}"
    echo "${sha}  ${out}.tmp" | shasum -a 256 -c -
    mv "${out}.tmp" "${out}"
}

fetch "Manifest.json" \
    "2883ae290c48fe916dc5ececac03a7d847fa277165a49ef5652fa1d2b9cb55f7"
fetch "Data/com.apple.CoreML/model.mlmodel" \
    "44ac97a3efcfd52113183fb2862ff59cd0368e9ec2e30a90a54980dd11407042"
fetch "Data/com.apple.CoreML/weights/weight.bin" \
    "fa60d9b6a155734f59029ebb882fd54e549bfaee3539c1a9cbd2cbbab64a0fed"

du -sh "${DEST}"
echo "depth model ready"
