#!/usr/bin/env bash
# 下载虚拟巨幕三场景的真实 360° 环境照片（Poly Haven，CC0）。
#
# 素材不入仓：CI 从 Poly Haven 官方直链下载 8K tonemapped JPG
# （8192×4096 等距柱状图），逐个校验 SHA-256 后用系统 ImageIO
# 降采样为 6144×3072 / JPEG q0.88 放进 VRCinema/Resources/
# 随 App 打包（离线可用）。三张处理后总增量断言 < 15MiB。
# 来源、作者与许可证见 THIRD_PARTY_NOTICES.md。
#
# 选图理由（构图对巨幕落位友好、夜景/人工光不抢视频）：
#   影院 Cinema Hall    真实影厅红座椅，原银幕在正前方，
#                       巨幕默认尺寸完整遮住原银幕
#   客厅 Fireplace      夜间客厅沙发+壁炉，巨幕挂壁炉上方、
#                       火光留在幕下
#   户外 Dikhololo Night 草原银河夜空，地平线低、整体够暗
set -euo pipefail

DEST_DIR="VRCinema/Resources"
BASE="https://dl.polyhaven.org/file/ph-assets/HDRIs/extra/Tonemapped%20JPG"
UA="VRCinema/0.8 (github.com/Altanyuan/vr-cinema-ios)"

mkdir -p "${DEST_DIR}"

fetch_asset() {
    local slug="$1" out="$2" sha="$3"
    local dest="${DEST_DIR}/${out}"
    if [ -f "${dest}" ]; then
        local dims
        dims="$(sips -g pixelWidth -g pixelHeight "${dest}" 2>/dev/null \
            | awk '/pixelWidth|pixelHeight/ {print $2}' | paste -sd 'x' -)"
        if [ "${dims}" = "6144x3072" ]; then
            echo "cached OK: ${out} (${dims})"
            return
        fi
        echo "stale ${out} (${dims:-unknown}), refetching"
    fi
    local tmp
    tmp="$(mktemp -d)"
    echo "downloading ${slug} (8K tonemapped JPG)"
    curl -fL --retry 3 --retry-delay 5 -A "${UA}" \
        -o "${tmp}/source.jpg" "${BASE}/${slug}.jpg"
    echo "${sha}  ${tmp}/source.jpg" | shasum -a 256 -c -
    swift scripts/process-environment-assets.swift \
        "${tmp}/source.jpg" "${dest}.tmp.jpg"
    mv "${dest}.tmp.jpg" "${dest}"
    rm -rf "${tmp}"
}

fetch_asset "cinema_hall" "env-cinema.jpg" \
    "71c5c57938b31028f1ace9466a507bb180e05c82eaf02e6c2c1967ae3c9637a9"
fetch_asset "fireplace" "env-living-room.jpg" \
    "e4eb8633cb6cd9e763d7ed32882567cf83819f960ae1cc0f4bedae6820d7a668"
fetch_asset "dikhololo_night" "env-outdoor.jpg" \
    "731f85f826c34ccfcc991412e8c19e6892a843e90f41e422cccdb10168018eb2"

total=0
for f in env-cinema.jpg env-living-room.jpg env-outdoor.jpg; do
    size="$(stat -f %z "${DEST_DIR}/${f}")"
    echo "${f}: ${size} bytes"
    total=$((total + size))
done
echo "environment assets total: ${total} bytes"
# 总增量预算约 15MB，超了直接失败，逼着降分辨率/质量而不是悄悄膨胀
test "${total}" -lt 15728640
echo "environment assets ready"
