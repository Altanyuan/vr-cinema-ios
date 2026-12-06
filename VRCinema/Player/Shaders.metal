#include <metal_stdlib>
using namespace metal;

// 与 Swift 侧 RenderUniforms 布局一致
struct Uniforms {
    float4 headQuat;      // 相对回正姿态的四元数 (x, y, z, w)
    float4 ambientColor;  // 视频平均色 rgb + 环境光强度 w
    float2 drag;          // 手指拖动 yaw / pitch（弧度）
    float ipd;            // 瞳距偏移
    float scale;          // 画面缩放
    float yOffset;        // 上下偏移
    float videoAspect;    // 视频宽高比
    float viewAspect;     // 视口宽高比
    float screenSize;     // 虚拟巨幕宽度（米）
    float screenDistance; // 虚拟巨幕距离（米）
    int mode;             // 0 普通 1 左右3D 2 上下3D 3 180全景 4 360全景
    int eyeMode;          // 0 单眼 1 眼镜双眼分屏
    int swapEyes;         // 左右眼交换
    int distortion;       // 桶形畸变预校正开关
    int landscapeFlip;    // 0 手机顶部朝左 1 手机顶部朝右
    int scene;            // 0 纯黑 1 影院 2 客厅 3 户外
    float environmentFade; // 真实环境照片淡入进度 0–1（0=程序化兜底）
    float stereoStrength; // 转3D 立体强度 0–2，默认 1
    int convert3D;        // 1 转3D 模式（mode 5）
    int depthReady;       // 1 深度图已就绪
    int pad2;
    // 图片幻灯过渡：x 淡入进度（1=当前图完全显示）y Ken Burns 缩放
    // （采样窗缩放，1=原图，<1 推近）zw Ken Burns 平移偏移（UV 单位）
    float4 transition;
    // x 上一张图宽高比（淡入时按比例适配，避免拉伸）；其余保留
    float4 extra;
    // 烧录黑边裁剪矩形（UV，xy 左上、zw 右下，y 向下），
    // (0,0,1,1) 为不裁剪。与 Swift 侧 RenderUniforms 末尾字段一致。
    float4 cropRect;
};

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex VertexOut vertexMain(uint vid [[vertex_id]]) {
    float2 pos = float2(float((vid << 1) & 2), float(vid & 2));
    VertexOut out;
    out.position = float4(pos * 2.0 - 1.0, 0.0, 1.0);
    out.uv = float2(pos.x, 1.0 - pos.y);
    return out;
}

static float3 quatRotate(float4 q, float3 v) {
    float3 u = q.xyz;
    return v + 2.0 * cross(u, cross(u, v) + q.w * v);
}

/// 把相机空间视线（x 右、y 上、z 朝向观看者）按手指拖动 + 头部姿态
/// 转到世界空间。全景与虚拟场景共用，保证回正/转头行为一致。
static float3 orientRay(float3 ray, constant Uniforms &u) {
    float cy = cos(u.drag.x), sy = sin(u.drag.x);
    ray = float3(ray.x * cy + ray.z * sy, ray.y, -ray.x * sy + ray.z * cy);
    float cp = cos(u.drag.y), sp = sin(u.drag.y);
    ray = float3(ray.x, ray.y * cp - ray.z * sp, ray.y * sp + ray.z * cp);

    float3 dev;
    if (u.landscapeFlip == 0) {
        dev = float3(ray.y, -ray.x, ray.z);
    } else {
        dev = float3(-ray.y, ray.x, ray.z);
    }
    float3 ref = quatRotate(u.headQuat, dev);
    if (u.landscapeFlip == 0) {
        return normalize(float3(-ref.y, ref.x, ref.z));
    }
    return normalize(float3(ref.y, -ref.x, ref.z));
}

// MARK: - 程序化场景工具

static float hash21(float2 p) {
    p = fract(p * float2(234.34, 435.345));
    p += dot(p, p + 34.23);
    return fract(p.x * p.y);
}

static float noise2(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 v = f * f * (3.0 - 2.0 * f);
    float a = hash21(i);
    float b = hash21(i + float2(1.0, 0.0));
    float c = hash21(i + float2(0.0, 1.0));
    float d = hash21(i + float2(1.0, 1.0));
    return mix(mix(a, b, v.x), mix(c, d, v.x), v.y);
}

static float fbm2(float2 p) {
    float value = 0.0;
    float amplitude = 0.55;
    for (int i = 0; i < 3; i++) {
        value += amplitude * noise2(p);
        p = p * 2.03 + float2(17.3, 9.1);
        amplitude *= 0.5;
    }
    return value;
}

static float sdRoundBox(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + r;
    return length(max(q, float2(0.0))) + min(max(q.x, q.y), 0.0) - r;
}

static float rectMask(float2 p, float2 center, float2 halfSize, float feather) {
    float d = sdRoundBox(p - center, halfSize, 0.025);
    return 1.0 - smoothstep(-feather, feather, d);
}

static float discGlow(float2 p, float2 center, float radius) {
    float2 d = p - center;
    return exp(-dot(d, d) / max(radius * radius, 0.0001));
}

struct ScreenMetrics {
    float2 halfSize;
    float centerY;
    float dist;
    float radius;
    float frameWidth;
};

static ScreenMetrics makeScreenMetrics(constant Uniforms &u) {
    float size = clamp(u.screenSize, 2.4, 8.0);
    float dist = clamp(u.screenDistance, 2.5, 8.0);
    float aspect = clamp(u.videoAspect, 0.2, 4.0);
    float width = size;
    float height = width / aspect;
    float maxHeight = size * 0.74;
    if (height > maxHeight) {
        height = maxHeight;
        width = height * aspect;
    }
    ScreenMetrics metrics;
    metrics.halfSize = float2(width, height) * 0.5;
    // 每场景巨幕中心高度（米）：按坐姿视线微调——屏幕中心只比
    // 水平视线高约 3–5°，低头看前排/茶几、抬头看天花都自然；
    // 与 Swift 侧 VirtualScene 默认大小/距离配套（影院 4.4/4.3、
    // 客厅 3.4/3.5、户外 5.3/4.9），用户上下偏移在此基础上微调。
    float sceneCenterY = 0.18;
    float frameWidth = 0.055;
    if (u.scene == 1) {
        sceneCenterY = 0.22;
        frameWidth = 0.038;
    } else if (u.scene == 2) {
        sceneCenterY = 0.30;
        frameWidth = 0.030;
    } else if (u.scene == 3) {
        sceneCenterY = 0.24;
        frameWidth = 0.034;
    }
    metrics.centerY = sceneCenterY + u.yOffset * 1.4;
    metrics.dist = dist;
    // 弧度只保留轻微包裹感：半径放大后边缘前弯约减半，
    // 避免屏幕像弯曲的播放器窗口，画面几何更接近真实幕布。
    metrics.radius = max(width * 2.75, dist * 2.10);
    metrics.frameWidth = frameWidth;
    return metrics;
}

struct ScreenHit {
    bool hit;
    bool glowHit;
    float t;
    float2 q;          // 屏幕归一化坐标，[-1,1] 为视频区
    float bezelDist;   // 到视频边缘的距离（米），内负外正
};

/// 轻微弧面巨幕：竖直圆柱面求交，屏幕中心在 z=-dist，边缘向观看者弯。
static ScreenHit intersectScreen(float3 origin, float3 dir, ScreenMetrics metrics) {
    ScreenHit result;
    result.hit = false;
    result.glowHit = false;
    result.t = 1e6;
    result.q = float2(0.0);
    result.bezelDist = 1e6;

    float centerZ = -metrics.dist + metrics.radius;
    float ox = origin.x;
    float oz = origin.z - centerZ;
    float a = dir.x * dir.x + dir.z * dir.z;
    if (a < 1e-6) return result;
    float b = 2.0 * (ox * dir.x + oz * dir.z);
    float c = ox * ox + oz * oz - metrics.radius * metrics.radius;
    float disc = b * b - 4.0 * a * c;
    if (disc < 0.0) return result;
    // 圆柱半径恒大于巨幕距离、圆心在观看者身后，原点位于圆柱内部，
    // 两个根一负一正，必须取最小正根；取 (-b - sqrt) 恒为负，
    // 会导致三场景巨幕永远求交失败、视频不可见（v0.4.0 真机 bug）。
    float root = sqrt(disc);
    float tNear = (-b - root) / (2.0 * a);
    float tFar = (-b + root) / (2.0 * a);
    float t = tNear > 0.0 ? tNear : tFar;
    if (t <= 0.0) return result;

    float3 point = origin + dir * t;
    float edgeAngle = asin(clamp(metrics.halfSize.x / metrics.radius, -1.0, 1.0));
    float qx = asin(clamp(point.x / metrics.radius, -1.0, 1.0)) / max(edgeAngle, 0.001);
    float qy = (point.y - metrics.centerY) / max(metrics.halfSize.y, 0.001);
    result.t = t;
    result.q = float2(qx, qy);
    result.bezelDist = sdRoundBox(result.q * metrics.halfSize, metrics.halfSize, 0.035);
    float outerDist = sdRoundBox(result.q * metrics.halfSize,
                                 metrics.halfSize + float2(metrics.frameWidth),
                                 0.055);
    result.hit = outerDist < 0.0;
    // glowHit 同时覆盖幕框外安装结构（影院遮幅/舞台口、客厅墙面
    // 阴影与回音壁、户外支架），这些都锚定在巨幕平面上随转头移动。
    result.glowHit = abs(qx) < 1.65 && abs(qy) < 1.85
        && result.bezelDist < 1.10;
    return result;
}

struct EnvHit {
    float3 color;
    float t;
    float3 overlayColor;
    float overlayAlpha;
    float overlayT;
};

static EnvHit makeEnvHit(float3 color, float t) {
    EnvHit result;
    result.color = color;
    result.t = t;
    result.overlayColor = float3(0.0);
    result.overlayAlpha = 0.0;
    result.overlayT = 1e6;
    return result;
}

struct RoomHit {
    float t;
    float3 pos;
    int surface; // 0 地面 1 天花 2 左墙 3 右墙 4 后墙 5 前墙
};

static RoomHit intersectRoom(float3 origin, float3 dir, float3 minBound, float3 maxBound) {
    RoomHit result;
    result.t = 1e6;
    result.pos = origin;
    result.surface = -1;

    if (dir.y < -1e-5) {
        float t = (minBound.y - origin.y) / dir.y;
        if (t > 0.0 && t < result.t) { result.t = t; result.surface = 0; }
    }
    if (dir.y > 1e-5) {
        float t = (maxBound.y - origin.y) / dir.y;
        if (t > 0.0 && t < result.t) { result.t = t; result.surface = 1; }
    }
    if (dir.x < -1e-5) {
        float t = (minBound.x - origin.x) / dir.x;
        if (t > 0.0 && t < result.t) { result.t = t; result.surface = 2; }
    }
    if (dir.x > 1e-5) {
        float t = (maxBound.x - origin.x) / dir.x;
        if (t > 0.0 && t < result.t) { result.t = t; result.surface = 3; }
    }
    if (dir.z < -1e-5) {
        float t = (minBound.z - origin.z) / dir.z;
        if (t > 0.0 && t < result.t) { result.t = t; result.surface = 4; }
    }
    if (dir.z > 1e-5) {
        float t = (maxBound.z - origin.z) / dir.z;
        if (t > 0.0 && t < result.t) { result.t = t; result.surface = 5; }
    }
    result.pos = origin + dir * result.t;
    return result;
}

static float screenGlowFactor(float3 pos, ScreenMetrics metrics) {
    float2 normalized = (pos.xy - float2(0.0, metrics.centerY))
        / max(metrics.halfSize * 1.65, float2(0.001));
    return exp(-dot(normalized, normalized));
}

/// 巨幕安装关系：在真实照片环境上补一层锚定巨幕平面的结构，
/// 让屏幕像装进空间而不是漂浮窗口。影院是两侧遮幅幕布 + 上方
/// 幔帘 + 下方舞台口；客厅是墙面投影阴影 + 壁挂回音壁；户外是
/// 下方支架。全部 smoothstep 羽化、半透明融入照片，不堆装饰。
static float3 applyScreenMount(float3 color, ScreenHit screen,
                               ScreenMetrics metrics,
                               constant Uniforms &u) {
    float2 local = screen.q * metrics.halfSize;
    float frame = metrics.frameWidth;
    float outside = max(screen.bezelDist, 0.0);
    float3 ambient = u.ambientColor.rgb * u.ambientColor.w;

    // 墙面/幕后投影阴影：略向右下偏移，边缘大范围柔化。
    float2 shadowOffset = u.scene == 2 ? float2(0.045, -0.065)
                                       : float2(0.020, -0.050);
    float shadowDist = sdRoundBox(local - shadowOffset,
                                  metrics.halfSize + float2(frame), 0.055);
    float shadow = exp(-max(shadowDist, 0.0)
                       * (u.scene == 2 ? 5.5 : 7.0));
    float shadowGate = smoothstep(frame * 0.45, frame * 1.15,
                                  screen.bezelDist);
    float shadowStrength = u.scene == 2 ? 0.34
        : (u.scene == 1 ? 0.26 : 0.20);
    color *= 1.0 - shadow * shadowGate * shadowStrength;

    // 幕后洗光：银幕平均色在框外形成宽而柔的漫射，不做硬光晕圈。
    float wash = exp(-outside * (u.scene == 1 ? 1.15 : 1.35));
    float washStrength = u.scene == 1 ? 0.105
        : (u.scene == 2 ? 0.130 : 0.060);
    color += ambient * wash * washStrength;

    if (u.scene == 1) {
        float sideInner = metrics.halfSize.x + frame;
        float sideOuter = metrics.halfSize.x + 0.62;
        float sideMask = smoothstep(sideInner, sideInner + 0.035,
                                    abs(local.x))
            * (1.0 - smoothstep(sideOuter - 0.18, sideOuter, abs(local.x)))
            * (1.0 - smoothstep(metrics.halfSize.y + 0.16,
                                metrics.halfSize.y + 0.34,
                                abs(local.y - 0.02)));
        float topInner = metrics.halfSize.y + frame;
        float valanceEdge = topInner + 0.025 * sin(local.x * 7.0);
        float valanceMask = smoothstep(valanceEdge, valanceEdge + 0.035,
                                       local.y)
            * (1.0 - smoothstep(topInner + 0.28, topInner + 0.44, local.y))
            * (1.0 - smoothstep(metrics.halfSize.x + 0.46,
                                metrics.halfSize.x + 0.68, abs(local.x)));
        float fold = 0.70 + 0.30 * sin(abs(local.x) * 34.0
                                       + sin(local.y * 2.0) * 0.7);
        float3 curtain = float3(0.055, 0.012, 0.018) * fold
            + ambient * exp(-max(abs(local.x) - sideInner, 0.0) * 3.0)
                * 0.10;
        color = mix(color, curtain,
                    clamp(max(sideMask, valanceMask), 0.0, 1.0) * 0.88);

        // 舞台口下沿：暗色台口承接幕布，银幕光在台面附近漫开。
        float bottomInner = -metrics.halfSize.y - frame;
        float apronMask = smoothstep(bottomInner - 0.44,
                                     bottomInner - 0.30, local.y)
            * (1.0 - smoothstep(bottomInner - 0.035, bottomInner, local.y))
            * (1.0 - smoothstep(metrics.halfSize.x + 0.42,
                                metrics.halfSize.x + 0.68, abs(local.x)));
        float3 apron = float3(0.034, 0.026, 0.024)
            + ambient * exp(-abs(local.y - bottomInner) * 4.0) * 0.16;
        color = mix(color, apron, apronMask * 0.86);

        // 幕框外一线暖色描边，像舞台口的木质/金属收边。
        float trim = exp(-abs(screen.bezelDist - frame) * 95.0);
        color += float3(0.36, 0.22, 0.10) * trim * 0.34;
    } else if (u.scene == 2) {
        // 壁挂关系：屏幕下方一条回音壁，位置随巨幕走；
        // 壁炉暖光留在更下方，不与屏幕安装结构打架。
        float barY = -metrics.halfSize.y - frame - 0.105;
        float barHalfWidth = min(metrics.halfSize.x * 0.58, 1.05);
        float barMask = rectMask(local, float2(0.0, barY),
                                 float2(barHalfWidth, 0.045), 0.018);
        float3 barColor = float3(0.030, 0.031, 0.036)
            + ambient * 0.05;
        color = mix(color, barColor, barMask * 0.92);
        float led = discGlow(local,
                             float2(barHalfWidth * 0.72, barY), 0.018);
        color += float3(0.25, 0.55, 0.38) * led * barMask * 0.35;
    } else if (u.scene == 3) {
        // 户外投影幕支架：横杆 + 两根立柱，半透明暗色不抢夜景。
        float bottomInner = -metrics.halfSize.y - frame;
        float crossbar = rectMask(local,
                                  float2(0.0, bottomInner - 0.055),
                                  float2(metrics.halfSize.x * 0.82, 0.030),
                                  0.012);
        float postX = metrics.halfSize.x * 0.72;
        float postL = rectMask(local,
                               float2(-postX, bottomInner - 0.52),
                               float2(0.035, 0.47), 0.012);
        float postR = rectMask(local,
                               float2(postX, bottomInner - 0.52),
                               float2(0.035, 0.47), 0.012);
        float standMask = clamp(max(crossbar, max(postL, postR)), 0.0, 1.0);
        color = mix(color, float3(0.018, 0.020, 0.024),
                    standMask * 0.82);
    }
    return color;
}

// MARK: - 影院

static EnvHit cinemaEnvironment(float3 origin, float3 dir,
                                constant Uniforms &u, ScreenMetrics metrics) {
    // 房间随巨幕扩张：大小/距离滑杆全范围下地板/天花不吞掉巨幕上下沿
    float floorY = min(-1.7, metrics.centerY - metrics.halfSize.y - 0.45);
    float ceilY = max(4.7, metrics.centerY + metrics.halfSize.y + 0.6);
    float3 minBound = float3(-8.6, floorY, -metrics.dist - 1.35);
    float3 maxBound = float3(8.6, ceilY, 4.2);
    RoomHit room = intersectRoom(origin, dir, minBound, maxBound);
    float3 pos = room.pos;
    float3 ambient = u.ambientColor.rgb * u.ambientColor.w;
    float3 color = float3(0.035, 0.028, 0.04);

    if (room.surface == 0) {
        // 地毯、过道与台阶灯、银幕光在地面上的反射
        float grain = noise2(pos.xz * 3.2);
        color = mix(float3(0.045, 0.032, 0.045), float3(0.085, 0.05, 0.065), grain);
        float aisle = 1.0 - smoothstep(0.24, 0.36, abs(abs(pos.x) - 2.65));
        color = mix(color, float3(0.11, 0.07, 0.075), aisle * 0.55);
        float stepLocal = abs(fract((pos.z + 0.45) / 0.9) - 0.5) * 0.9;
        float stepDist = length(float2(abs(pos.x) - 2.34, stepLocal));
        color += float3(1.0, 0.55, 0.2) * exp(-stepDist * stepDist / 0.004) * 0.55;
        color += ambient * exp(-abs(pos.x) * 0.32)
            * exp(-abs(pos.z + metrics.dist) * 0.30) * 0.30;
    } else if (room.surface == 1) {
        color = float3(0.035, 0.032, 0.045);
        float seam = min(abs(fract(pos.x / 1.7) - 0.5) * 1.7,
                         abs(fract(pos.z / 1.7) - 0.5) * 1.7);
        color *= 0.72 + 0.28 * smoothstep(0.0, 0.045, seam);
        float coveDist = abs(pos.x) - 7.55;
        color += float3(1.0, 0.62, 0.3) * exp(-coveDist * coveDist / 0.10) * 0.16;
    } else if (room.surface == 4) {
        color = float3(0.075, 0.045, 0.06);
        float seam = abs(fract(pos.x / 1.2) - 0.5) * 1.2;
        color *= 0.78 + 0.22 * smoothstep(0.0, 0.035, seam);

        float2 frameHalf = metrics.halfSize + float2(1.62, 0.78);
        float frameDist = abs(sdRoundBox(pos.xy - float2(0.0, metrics.centerY),
                                         frameHalf, 0.08));
        color += float3(0.55, 0.36, 0.16) * exp(-frameDist * 16.0) * 0.35;

        // 两侧幕布与上方幔帘：竖向褶皱明暗
        float top = metrics.centerY + metrics.halfSize.y;
        float sideMask = smoothstep(metrics.halfSize.x + 0.12, metrics.halfSize.x + 0.30, abs(pos.x))
            * (1.0 - smoothstep(metrics.halfSize.x + 1.38, metrics.halfSize.x + 1.58, abs(pos.x)))
            * smoothstep(-1.72, -1.45, pos.y)
            * (1.0 - smoothstep(top + 0.58, top + 0.78, pos.y));
        float valanceBottom = top + 0.14 + 0.07 * sin(pos.x * 4.5);
        float valanceMask = (1.0 - smoothstep(metrics.halfSize.x + 1.38,
                                              metrics.halfSize.x + 1.58, abs(pos.x)))
            * smoothstep(valanceBottom - 0.04, valanceBottom + 0.05, pos.y)
            * (1.0 - smoothstep(top + 0.62, top + 0.80, pos.y));
        float fold = 0.38 + 0.62 * pow(0.5 + 0.5 * sin(pos.x * 23.0 + sin(pos.y * 1.8) * 0.8), 1.5);
        float3 curtain = mix(float3(0.10, 0.018, 0.03), float3(0.34, 0.055, 0.075), fold);
        color = mix(color, curtain, clamp(max(sideMask, valanceMask), 0.0, 1.0));
        color += ambient * screenGlowFactor(pos, metrics) * 0.34;
    } else if (room.surface == 2 || room.surface == 3) {
        color = float3(0.065, 0.042, 0.055);
        float seam = abs(fract(pos.z / 1.1) - 0.5) * 1.1;
        color *= 0.74 + 0.26 * smoothstep(0.0, 0.04, seam);
        color *= 0.82 + 0.18 * smoothstep(0.0, 0.05, abs(pos.y - 0.9));
        // 壁灯
        float sconceLocal = fract((pos.z + 0.6) / 2.2) * 2.2 - 1.1;
        float sconceDist = length(float2(sconceLocal, pos.y - 2.0));
        color += float3(1.0, 0.58, 0.26) * exp(-sconceDist * sconceDist / 0.20) * 0.30;
        float fixture = rectMask(float2(pos.z, pos.y),
                                 float2(pos.z - sconceLocal, 2.0),
                                 float2(0.07, 0.24), 0.02);
        color = mix(color, float3(0.95, 0.62, 0.32), fixture * 0.75);
        // 出口指示牌
        float exitMask = rectMask(float2(pos.z, pos.y),
                                  float2(-metrics.dist + 0.85, 2.42),
                                  float2(0.30, 0.13), 0.025);
        color = mix(color, float3(0.05, 0.55, 0.28), exitMask * 0.8);
        color += ambient * screenGlowFactor(pos, metrics) * 0.10;
    } else {
        // 身后墙：放映窗与门
        color = float3(0.055, 0.04, 0.055);
        float booth = rectMask(pos.xy, float2(0.0, 2.25), float2(0.85, 0.34), 0.03);
        color = mix(color, float3(0.22, 0.34, 0.48), booth * 0.8);
        color += float3(0.35, 0.55, 0.8) * discGlow(pos.xy, float2(0.0, 2.25), 0.55) * 0.18;
        float door = max(rectMask(pos.xy, float2(-3.2, -0.35), float2(0.55, 1.35), 0.03),
                         rectMask(pos.xy, float2(3.2, -0.35), float2(0.55, 1.35), 0.03));
        color = mix(color, float3(0.09, 0.055, 0.06), door);
    }

    EnvHit result = makeEnvHit(color, room.t);

    // 前排座椅剪影（三层，近到远；屏幕太近时自动少一层）
    if (dir.z < -1e-5) {
        for (int row = 0; row < 3; row++) {
            float seatZ = -1.25 - float(row) * 0.8;
            if (seatZ < -metrics.dist + 0.55) continue;
            float t = (seatZ - origin.z) / dir.z;
            if (t <= 0.0 || t >= result.overlayT) continue;
            float3 seatPos = origin + dir * t;
            // 地板下沉时座椅跟随，避免前景剪影挡住巨幕下沿
            float floorDelta = floorY + 1.7;
            float top = -0.90 + float(row) * 0.055 + floorDelta;
            float bottom = -1.72 + floorDelta;
            float pitch = 0.74;
            float localX = (fract((seatPos.x + 0.37) / pitch) - 0.5) * pitch;
            float d = sdRoundBox(float2(localX, seatPos.y - (top + bottom) * 0.5),
                                 float2(0.305, (top - bottom) * 0.5), 0.13);
            d = max(d, 0.20 - abs(seatPos.x)); // 中央小过道
            if (d < 0.0) {
                float shade = 0.75 + 0.25 * smoothstep(-0.30, 0.30, localX);
                float3 seatColor = float3(0.045, 0.035, 0.055) * shade
                    + float3(float(row) * 0.006);
                if (seatPos.y > top - 0.055) {
                    seatColor += float3(0.30, 0.16, 0.08) * 0.35 + ambient * 0.16;
                }
                result.overlayColor = seatColor;
                result.overlayAlpha = 1.0;
                result.overlayT = t;
                break;
            }
        }
    }
    return result;
}

// MARK: - 客厅

static EnvHit livingEnvironment(float3 origin, float3 dir,
                                constant Uniforms &u, ScreenMetrics metrics) {
    // 房间随巨幕扩张：大小/距离滑杆全范围下地板/天花/侧墙不吞掉巨幕
    float floorY = min(-1.55, metrics.centerY - metrics.halfSize.y - 0.4);
    float ceilY = max(3.15, metrics.centerY + metrics.halfSize.y + 0.5);
    float wallX = max(5.6, metrics.halfSize.x + 1.9);
    float floorDelta = floorY + 1.55;
    float3 minBound = float3(-wallX, floorY, -metrics.dist - 0.5);
    float3 maxBound = float3(wallX, ceilY, 4.2);
    RoomHit room = intersectRoom(origin, dir, minBound, maxBound);
    float3 pos = room.pos;
    float3 ambient = u.ambientColor.rgb * u.ambientColor.w;
    float3 color = float3(0.09, 0.075, 0.065);

    if (room.surface == 0) {
        // 木地板、地毯与银幕反光
        float plank = floor(pos.x / 0.30);
        float seam = fract(pos.x / 0.30);
        float grain = noise2(float2(pos.x * 7.0, pos.z * 1.1));
        color = mix(float3(0.16, 0.10, 0.065), float3(0.25, 0.16, 0.10),
                    0.35 + 0.4 * grain + hash21(float2(plank, 3.0)) * 0.18);
        color *= 0.62 + 0.38 * smoothstep(0.0, 0.045, min(seam, 1.0 - seam));
        float rugDist = sdRoundBox(pos.xz - float2(0.0, -2.45), float2(2.75, 1.25), 0.08);
        float rug = 1.0 - smoothstep(-0.03, 0.03, rugDist);
        float3 rugColor = mix(float3(0.10, 0.13, 0.19), float3(0.28, 0.14, 0.12),
                              0.5 + 0.5 * sin((pos.x + pos.z) * 4.0));
        float rugBorder = exp(-abs(rugDist + 0.16) * 18.0);
        rugColor += float3(0.45, 0.32, 0.18) * rugBorder * 0.5;
        color = mix(color, rugColor, rug * 0.92);
        color += ambient * exp(-abs(pos.x) * 0.38)
            * exp(-abs(pos.z + metrics.dist) * 0.34) * 0.24;
    } else if (room.surface == 1) {
        color = float3(0.13, 0.115, 0.10);
        float localX = abs(pos.x) - 2.1;
        float localZ = fract((pos.z + 0.5) / 1.8) * 1.8 - 0.9;
        float lightDist = length(float2(localX, localZ));
        color += float3(1.0, 0.72, 0.42) * exp(-lightDist * lightDist / 0.16) * 0.20;
    } else if (room.surface == 4) {
        color = float3(0.16, 0.13, 0.11);
        // 电视墙木格栅
        float panel = rectMask(pos.xy,
                               float2(0.0, (metrics.centerY - 0.25)),
                               float2(metrics.halfSize.x + 0.75,
                                      metrics.halfSize.y + 0.72), 0.035);
        float slat = fract(pos.x * 6.5);
        float slatShade = 0.62 + 0.38 * smoothstep(0.0, 0.14, slat)
            * smoothstep(1.0, 0.86, slat);
        float3 panelColor = float3(0.23, 0.15, 0.10) * slatShade;
        color = mix(color, panelColor, panel);
        // 电视柜与回音壁
        float console = rectMask(pos.xy, float2(0.0, -1.22 + floorDelta),
                                 float2(metrics.halfSize.x + 0.5, 0.28), 0.025);
        float consoleGrain = noise2(float2(pos.x * 1.4, pos.y * 22.0));
        color = mix(color, mix(float3(0.13, 0.085, 0.055),
                               float3(0.22, 0.14, 0.09), consoleGrain), console);
        float consoleSeam = abs(fract(pos.x / 1.1) - 0.5) * 1.1;
        color *= 1.0 - console * (1.0 - smoothstep(0.0, 0.025, consoleSeam)) * 0.35;
        float soundbar = rectMask(pos.xy,
                                  float2(0.0, metrics.centerY - metrics.halfSize.y - 0.20),
                                  float2(min(metrics.halfSize.x * 0.62, 1.5), 0.055), 0.02);
        color = mix(color, float3(0.025, 0.025, 0.03), soundbar);

        // 落地灯（右）与绿植（左）
        float lampX = min(metrics.halfSize.x + 1.00, 4.8);
        color += float3(1.0, 0.62, 0.30) * discGlow(pos.xy, float2(lampX, 0.72), 0.85) * 0.34;
        float shade = rectMask(pos.xy, float2(lampX, 0.72), float2(0.28, 0.34), 0.04);
        color = mix(color, float3(0.92, 0.66, 0.38), shade * 0.9);
        if (abs(pos.x - lampX) < 0.025 && pos.y > floorY + 0.07 && pos.y < 0.42) {
            color = float3(0.05, 0.04, 0.035);
        }
        float plantX = -min(metrics.halfSize.x + 0.95, 4.8);
        float pot = rectMask(pos.xy, float2(plantX, -1.28 + floorDelta), float2(0.32, 0.25), 0.04);
        color = mix(color, float3(0.16, 0.10, 0.075), pot);
        for (int i = 0; i < 7; i++) {
            float fi = float(i);
            float2 leafCenter = float2(plantX + sin(fi * 2.4) * 0.36,
                                       -0.58 + floorDelta + cos(fi * 1.7) * 0.44);
            float leafDist = length((pos.xy - leafCenter) / float2(0.36, 0.19));
            if (leafDist < 1.0) {
                color = mix(color, float3(0.035, 0.11, 0.055),
                            (1.0 - leafDist) * 0.9);
            }
        }
        color += ambient * screenGlowFactor(pos, metrics) * 0.26;
    } else if (room.surface == 2) {
        // 左墙：夜窗、月亮与窗帘
        color = float3(0.14, 0.115, 0.10);
        float2 wall = float2(pos.z, pos.y);
        float windowMask = rectMask(wall, float2(-2.35, 1.0), float2(1.05, 1.12), 0.03);
        float3 night = mix(float3(0.035, 0.07, 0.14), float3(0.10, 0.16, 0.28),
                           clamp((pos.y + 0.1) / 2.2, 0.0, 1.0));
        float moon = discGlow(wall, float2(-2.78, 1.58), 0.16);
        night += float3(0.85, 0.88, 0.95) * smoothstep(0.35, 0.95, moon);
        night += float3(0.7, 0.78, 0.95) * moon * 0.18;
        float starCell = hash21(floor(wall * 18.0));
        if (starCell > 0.965) night += float3(0.35);
        color = mix(color, night, windowMask);
        float mullion = windowMask * max(1.0 - smoothstep(0.025, 0.05, abs(pos.z + 2.35)),
                                         1.0 - smoothstep(0.025, 0.05, abs(pos.y - 1.0)));
        color = mix(color, float3(0.05, 0.04, 0.035), mullion);
        float curtain = windowMask * (smoothstep(0.72, 0.95, abs(pos.z + 2.35)));
        float fold = 0.55 + 0.45 * sin(pos.z * 30.0);
        color = mix(color, float3(0.20, 0.13, 0.10) * fold, curtain);
        color += ambient * screenGlowFactor(pos, metrics) * 0.08;
    } else if (room.surface == 3) {
        // 右墙：装饰画
        color = float3(0.145, 0.12, 0.105);
        float2 wall = float2(pos.z, pos.y);
        for (int i = 0; i < 2; i++) {
            float centerZ = i == 0 ? -2.9 : -1.35;
            float frame = rectMask(wall, float2(centerZ, 1.05), float2(0.55, 0.72), 0.025);
            float art = fbm2(wall * 2.4 + float(i) * 7.0);
            float3 artColor = mix(float3(0.10, 0.16, 0.22), float3(0.48, 0.28, 0.16), art);
            color = mix(color, artColor, frame * 0.9);
            float frameEdge = exp(-abs(sdRoundBox(wall - float2(centerZ, 1.05),
                                                  float2(0.55, 0.72), 0.03)) * 22.0);
            color += float3(0.35, 0.24, 0.14) * frameEdge * 0.45;
        }
        color += ambient * screenGlowFactor(pos, metrics) * 0.08;
    } else {
        color = float3(0.125, 0.105, 0.095);
        float door = rectMask(pos.xy, float2(-2.6, -0.25), float2(0.52, 1.30), 0.03);
        color = mix(color, float3(0.09, 0.065, 0.05), door);
        float picture = rectMask(pos.xy, float2(1.8, 1.05), float2(0.85, 0.60), 0.03);
        color = mix(color, mix(float3(0.12, 0.18, 0.24), float3(0.42, 0.26, 0.16),
                               fbm2(pos.xy * 2.0)), picture * 0.9);
    }

    EnvHit result = makeEnvHit(color, room.t);

    // 茶几（远）与沙发背（近）前景剪影
    if (dir.z < -1e-5) {
        if (metrics.dist > 3.0) {
            float tableZ = -2.18;
            float t = (tableZ - origin.z) / dir.z;
            if (t > 0.0) {
                float3 tablePos = origin + dir * t;
                float halfWidth = mix(0.82, 1.08,
                                      smoothstep(-1.52 + floorDelta, -1.06 + floorDelta, tablePos.y));
                bool onTable = abs(tablePos.x) < halfWidth
                    && tablePos.y > -1.52 + floorDelta && tablePos.y < -1.06 + floorDelta;
                bool onBooks = tablePos.x > -0.68 && tablePos.x < -0.24
                    && tablePos.y > -1.06 + floorDelta && tablePos.y < -0.97 + floorDelta;
                if (onTable || onBooks) {
                    result.overlayColor = onBooks
                        ? float3(0.20, 0.12, 0.10)
                        : float3(0.075, 0.052, 0.04);
                    result.overlayAlpha = 1.0;
                    result.overlayT = t;
                }
            }
        }
        float sofaZ = -1.42;
        float sofaT = (sofaZ - origin.z) / dir.z;
        if (sofaT > 0.0 && sofaT < result.overlayT) {
            float3 sofaPos = origin + dir * sofaT;
            float top = (abs(sofaPos.x) > 1.82
                ? -0.68
                : -0.92 + 0.035 * cos(sofaPos.x * 2.2)) + floorDelta;
            if (abs(sofaPos.x) < 2.28 && sofaPos.y < top && sofaPos.y > -1.56 + floorDelta) {
                float seam = abs(fract((sofaPos.x + 1.125) / 0.75) - 0.5) * 0.75;
                float3 sofaColor = float3(0.075, 0.065, 0.075)
                    * (0.72 + 0.28 * smoothstep(0.0, 0.035, seam));
                if (sofaPos.y > top - 0.045) {
                    sofaColor += float3(0.22, 0.14, 0.08) * 0.4 + ambient * 0.14;
                }
                result.overlayColor = sofaColor;
                result.overlayAlpha = 1.0;
                result.overlayT = sofaT;
            }
        }
    }
    return result;
}

// MARK: - 户外

static float sphereHit(float3 origin, float3 dir, float3 center, float3 radius) {
    float3 oc = (origin - center) / radius;
    float3 d = dir / radius;
    float a = dot(d, d);
    float b = 2.0 * dot(oc, d);
    float c = dot(oc, oc) - 1.0;
    float disc = b * b - 4.0 * a * c;
    if (disc < 0.0 || a < 1e-6) return 1e6;
    float t = (-b - sqrt(disc)) / (2.0 * a);
    return t > 0.0 ? t : 1e6;
}

static EnvHit outdoorEnvironment(float3 origin, float3 dir,
                                 constant Uniforms &u, ScreenMetrics metrics) {
    float3 ambient = u.ambientColor.rgb * u.ambientColor.w;
    float azimuth = atan2(dir.x, -dir.z);
    float elevation = dir.y;

    // 黄昏夜空、落日余晖、星与月
    float skyMix = clamp(elevation * 1.55 + 0.12, 0.0, 1.0);
    float3 color = mix(float3(0.24, 0.13, 0.16), float3(0.018, 0.045, 0.11), skyMix);
    float sunset = pow(max(dot(dir, normalize(float3(-0.38, 0.05, -1.0))), 0.0), 7.0);
    color += float3(0.85, 0.34, 0.13) * sunset * 0.38;
    float2 starGrid = float2(azimuth * 22.0, asin(clamp(elevation, -1.0, 1.0)) * 22.0);
    float2 starCell = floor(starGrid);
    float starHash = hash21(starCell);
    float starDist = length(fract(starGrid) - float2(hash21(starCell + 4.7),
                                                     hash21(starCell + 9.3)));
    float star = smoothstep(0.10, 0.015, starDist)
        * step(0.90, starHash)
        * smoothstep(0.06, 0.28, elevation);
    color += float3(0.75, 0.82, 1.0) * star * 0.65;
    float moonDot = dot(dir, normalize(float3(-0.58, 0.62, -1.0)));
    color += float3(0.88, 0.90, 0.96) * smoothstep(0.99925, 0.99965, moonDot) * 0.9;
    color += float3(0.45, 0.55, 0.80) * pow(max(moonDot, 0.0), 180.0) * 0.22;
    float cloud = fbm2(float2(azimuth * 2.3, elevation * 7.0 + 2.0));
    color = mix(color, float3(0.10, 0.08, 0.16),
                smoothstep(0.52, 0.78, cloud) * smoothstep(0.02, 0.18, elevation) * 0.42);

    // 远山与树线（方向剪影）
    float ridgeFar = 0.055 + 0.050 * fbm2(float2(azimuth * 1.7, 3.7));
    float ridgeNear = 0.022 + 0.038 * fbm2(float2(azimuth * 2.6, 8.2));
    if (elevation < ridgeFar) {
        color = mix(color, float3(0.055, 0.085, 0.14),
                    smoothstep(ridgeFar, ridgeFar - 0.018, elevation));
    }
    if (elevation < ridgeNear) {
        color = mix(color, float3(0.028, 0.065, 0.075),
                    smoothstep(ridgeNear, ridgeNear - 0.014, elevation));
    }
    float treeLine = 0.010 + 0.016 * noise2(float2(azimuth * 34.0, 1.0));
    if (elevation < treeLine) {
        color = mix(color, float3(0.012, 0.035, 0.028),
                    smoothstep(treeLine, treeLine - 0.010, elevation));
    }
    color += ambient * exp(-abs(azimuth) * 1.4)
        * exp(-abs(elevation - 0.03) * 5.0) * 0.16;

    float envT = 80.0;

    // 草地、野餐垫与灯笼光（地面随巨幕下沿下沉，不吞巨幕）
    float groundY = min(-1.6, metrics.centerY - metrics.halfSize.y - 0.45);
    if (dir.y < -1e-5) {
        float groundT = (groundY - origin.y) / dir.y;
        if (groundT > 0.0 && groundT < 80.0) {
            float3 groundPos = origin + dir * groundT;
            float grassNoise = fbm2(groundPos.xz * 2.6);
            float3 ground = mix(float3(0.018, 0.055, 0.030),
                                float3(0.045, 0.105, 0.045), grassNoise);
            float blanketDist = sdRoundBox(groundPos.xz - float2(0.0, -2.35),
                                           float2(2.35, 1.05), 0.08);
            float blanket = 1.0 - smoothstep(-0.03, 0.03, blanketDist);
            float3 blanketColor = mix(float3(0.16, 0.10, 0.13),
                                      float3(0.30, 0.13, 0.12),
                                      0.5 + 0.5 * sin((groundPos.x + groundPos.z) * 5.0));
            ground = mix(ground, blanketColor, blanket * 0.9);
            float lantern = discGlow(groundPos.xz, float2(-2.95, -2.7), 0.85)
                + discGlow(groundPos.xz, float2(2.95, -2.7), 0.85);
            ground += float3(1.0, 0.58, 0.22) * lantern * 0.20;
            ground += ambient * exp(-abs(groundPos.x) * 0.35)
                * exp(-abs(groundPos.z + metrics.dist) * 0.30) * 0.22;
            float fog = exp(-groundT * 0.035);
            color = mix(float3(0.055, 0.075, 0.10), ground, fog);
            envT = groundT;
        }
    }

    // 两侧近景树（树干圆柱 + 树冠椭球，带真实视差）
    float treeAbsX = max(4.6, metrics.halfSize.x + 2.1);
    float treeZ = -(metrics.dist + 1.4);
    for (int side = 0; side < 2; side++) {
        float treeX = side == 0 ? -treeAbsX : treeAbsX;
        float canopyT = sphereHit(origin, dir,
                                  float3(treeX, 3.0, treeZ),
                                  float3(1.75, 1.30, 1.25));
        if (canopyT < envT) {
            float3 canopyPos = origin + dir * canopyT;
            float leafNoise = fbm2(canopyPos.xy * 2.8 + float(side) * 11.0);
            color = mix(float3(0.012, 0.040, 0.026),
                        float3(0.035, 0.095, 0.045), leafNoise);
            envT = canopyT;
        }
        float ox = origin.x - treeX;
        float oz = origin.z - treeZ;
        float a = dir.x * dir.x + dir.z * dir.z;
        if (a > 1e-6) {
            float b = 2.0 * (ox * dir.x + oz * dir.z);
            float c = ox * ox + oz * oz - 0.16 * 0.16;
            float disc = b * b - 4.0 * a * c;
            if (disc >= 0.0) {
                float trunkT = (-b - sqrt(disc)) / (2.0 * a);
                float3 trunkPos = origin + dir * trunkT;
                if (trunkT > 0.0 && trunkT < envT && trunkPos.y < 2.9) {
                    color = float3(0.045, 0.030, 0.022)
                        * (0.75 + 0.25 * noise2(trunkPos.xy * 9.0));
                    envT = trunkT;
                }
            }
        }
    }

    // 幕布支架立柱与横杆
    if (dir.z < -1e-5) {
        float postZ = -metrics.dist + 0.03;
        float postT = (postZ - origin.z) / dir.z;
        if (postT > 0.0 && postT < envT) {
            float3 postPos = origin + dir * postT;
            float screenBottom = metrics.centerY - metrics.halfSize.y;
            bool onPost = abs(abs(postPos.x) - (metrics.halfSize.x - 0.28)) < 0.055
                && postPos.y > groundY - 0.02 && postPos.y < screenBottom + 0.12;
            bool onBar = abs(postPos.x) < metrics.halfSize.x + 0.15
                && postPos.y > screenBottom - 0.17 && postPos.y < screenBottom - 0.05;
            if (onPost || onBar) {
                color = float3(0.055, 0.038, 0.028);
                envT = postT;
            }
        }
    }

    EnvHit result = makeEnvHit(color, envT);

    // 串灯：一条悬链线 + 等距灯泡，位于巨幕前方
    if (dir.z < -1e-5) {
        float lightZ = -metrics.dist + 0.9;
        float lightT = (lightZ - origin.z) / dir.z;
        if (lightT > 0.0) {
            float3 lightPos = origin + dir * lightT;
            if (abs(lightPos.x) < 5.2) {
                float lightsBaseY = max(1.95, metrics.centerY + metrics.halfSize.y + 0.42);
                float curveY = lightsBaseY + 0.016 * lightPos.x * lightPos.x;
                float wireDist = abs(lightPos.y - curveY);
                float bulbX = round(lightPos.x / 0.62) * 0.62;
                float bulbY = lightsBaseY + 0.016 * bulbX * bulbX - 0.09;
                float bulbDist = length(lightPos.xy - float2(bulbX, bulbY));
                float glow = exp(-bulbDist * bulbDist / 0.055);
                float core = smoothstep(0.075, 0.035, bulbDist);
                float wire = 1.0 - smoothstep(0.008, 0.016, wireDist);
                float alpha = clamp(max(wire * 0.85, glow * 0.55 + core), 0.0, 1.0);
                if (alpha > 0.01) {
                    float3 bulbColor = mix(float3(0.02, 0.018, 0.02),
                                           float3(1.0, 0.66, 0.30),
                                           clamp(glow + core, 0.0, 1.0));
                    result.overlayColor = bulbColor;
                    result.overlayAlpha = alpha;
                    result.overlayT = lightT;
                }
            }
        }
    }
    return result;
}

static EnvHit sceneEnvironment(float3 origin, float3 dir,
                               constant Uniforms &u, ScreenMetrics metrics) {
    if (u.scene == 1) return cinemaEnvironment(origin, dir, u, metrics);
    if (u.scene == 2) return livingEnvironment(origin, dir, u, metrics);
    return outdoorEnvironment(origin, dir, u, metrics);
}

/// 真实 360° 环境照片 skybox（Poly Haven CC0 等距柱状图）。
/// 每场景的 centerU 把照片里最适合落巨幕的方向转到正前方：
/// 影院对准原银幕中心（巨幕默认尺寸完整遮住原银幕），客厅对准
/// 壁炉烟囱（巨幕像投影幕挂在壁炉上方、火光留在幕下），户外
/// 对准银河与地平线余晖之间。照片在无穷远、无视差，巨幕仍是
/// 空间中的弧面屏、双眼真视差不变。曝光/饱和度逐场景压暗，
/// 不抢视频；再叠一层随银幕平均色的淡淡染色，让环境像被
/// 银幕光照亮。
static float3 photoEnvironment(float3 dir, texture2d<float> envTex,
                               constant Uniforms &u, ScreenMetrics metrics) {
    float centerU = 0.54;
    float exposure = 0.70;
    float saturation = 0.90;
    float3 tint = float3(0.94, 0.98, 1.06);
    float3 shadowLift = float3(0.010, 0.011, 0.014);
    if (u.scene == 1) {          // Cinema Hall：真实影厅、红座椅、原银幕
        centerU = 0.7547;
        exposure = 0.50;
        saturation = 0.78;
        tint = float3(0.95, 0.97, 1.02);
        shadowLift = float3(0.014, 0.012, 0.016);
    } else if (u.scene == 2) {   // Fireplace：夜间客厅、沙发与壁炉火光
        centerU = 0.575;
        exposure = 0.72;
        saturation = 0.82;
        tint = float3(0.99, 0.97, 1.00);
        shadowLift = float3(0.034, 0.024, 0.016);
    }
    float lon = atan2(dir.x, -dir.z);
    float lat = asin(clamp(dir.y, -1.0, 1.0));
    float2 uv = float2(centerU + lon / (2.0 * M_PI_F), 0.5 - lat / M_PI_F);
    constexpr sampler envSampler(s_address::repeat,
                                 t_address::clamp_to_edge,
                                 mag_filter::linear,
                                 min_filter::linear,
                                 mip_filter::linear);
    // 前景轻微虚化：影院前排座椅、客厅近处家具用 mip bias 压低
    // 细节权重，视线自然留在巨幕；幕布与远景保持清晰。
    float foreground = 1.0 - smoothstep(-0.50, -0.14, dir.y);
    float mipBias = u.scene == 1 ? foreground * 1.7
        : (u.scene == 2 ? foreground * 0.8 : foreground * 0.5);
    float3 color = envTex.sample(envSampler, uv, bias(mipBias)).rgb;
    float luminance = dot(color, float3(0.2126, 0.7152, 0.0722));
    color = mix(float3(luminance), color, saturation);
    color *= exposure * tint;
    // 暗部托底：保留房间结构，不让天花/墙角死黑成空洞。
    float shadow = pow(clamp(1.0 - luminance, 0.0, 1.0), 2.0);
    color += shadowLift * shadow;

    // 空间明暗分级（全部 smoothstep 过渡，无生硬边界）：
    // 影院压天花与红座椅、突出幕布舞台；客厅托起上半部房间、
    // 只压两侧近景家具，壁炉火光保留；户外轻压近处地面。
    if (u.scene == 1) {
        float ceiling = smoothstep(0.30, 0.72, dir.y);
        color *= 1.0 - 0.36 * ceiling;
        float seatLuma = dot(color, float3(0.2126, 0.7152, 0.0722));
        color = mix(color, float3(seatLuma), foreground * 0.38);
        color *= 1.0 - 0.30 * foreground;
    } else if (u.scene == 2) {
        float upper = smoothstep(0.22, 0.72, dir.y);
        color += float3(0.030, 0.020, 0.012) * upper * shadow;
        float sideForeground = foreground
            * smoothstep(0.18, 0.55, abs(dir.x));
        color *= 1.0 - 0.12 * sideForeground;
    } else {
        color *= 1.0 - 0.16 * foreground;
        float sky = smoothstep(0.35, 0.85, dir.y);
        color *= 1.0 - 0.08 * sky;
    }

    // 银幕光漫射：朝向巨幕最明显，并向舞台/地面/前排柔和 spill；
    // 转头看别处自动变淡。系数按场景区分，环境永不压过屏幕。
    float3 screenDir = normalize(float3(0.0, metrics.centerY, -metrics.dist));
    float facing = pow(max(dot(dir, screenDir), 0.0), 2.1);
    float downward = 1.0 - smoothstep(-0.58, 0.12, dir.y);
    float baseLight = 0.006;
    float frontLight = 0.035;
    float spillLight = 0.018;
    if (u.scene == 1) {
        baseLight = 0.010;
        frontLight = 0.075;
        spillLight = 0.055;
    } else if (u.scene == 2) {
        baseLight = 0.014;
        frontLight = 0.062;
        spillLight = 0.032;
    }
    color += u.ambientColor.rgb * u.ambientColor.w
        * (baseLight + frontLight * facing
           + spillLight * facing * downward);
    return color;
}

// MARK: - 转3D 深度 warp

/// DIBR 式双眼反向水平偏移：近处（深度图亮）在左眼右移、右眼左移，
/// 逆映射采样即反向取样。深度边缘四邻域平均羽化减少拉扯；
/// 边缘空洞靠 clamp 拉伸边缘像素填充（伪 3D 固有瑕疵，强度越大越明显）。
/// 仅眼镜分屏时生效：单眼同图偏移只会扭曲画面，没有立体意义。
static float2 stereoWarpUV(float2 uv, int eye,
                           texture2d<float> depthTex,
                           constant Uniforms &u) {
    if (u.convert3D == 0 || u.depthReady == 0 || u.eyeMode == 0) return uv;
    constexpr sampler ds(address::clamp_to_edge, filter::linear);
    float2 duv = clamp(uv, float2(0.0), float2(1.0));
    float d = depthTex.sample(ds, duv).r;
    float2 texel = float2(1.5 / 518.0, 1.5 / 392.0);
    float feather = 0.25 * (depthTex.sample(ds, duv + float2(texel.x, 0.0)).r
                          + depthTex.sample(ds, duv - float2(texel.x, 0.0)).r
                          + depthTex.sample(ds, duv + float2(0.0, texel.y)).r
                          + depthTex.sample(ds, duv - float2(0.0, texel.y)).r);
    d = mix(d, feather, 0.5);
    // 强度 1 时单眼最大偏移约 ±1.75% 画面宽（双眼总视差约 3.5%）
    float disparity = (d - 0.5) * u.stereoStrength * 0.035;
    int srcEye = u.swapEyes == 1 ? 1 - eye : eye;
    float eyeSign = srcEye == 0 ? 1.0 : -1.0;
    uv.x = clamp(uv.x - eyeSign * disparity, 0.001, 0.999);
    return uv;
}

// MARK: - 图片幻灯过渡（淡入淡出 + Ken Burns）

/// Ken Burns：采样窗缓慢缩放/平移。仅普通/转3D 模式应用
/// （全景模式缩放会扭曲投影，不做）；视频路径 transition 为恒等值。
static float2 kenBurnsUV(float2 uv, constant Uniforms &u) {
    if (u.mode != 0 && u.mode != 5) return uv;
    float2 result = (uv - 0.5) * u.transition.y + 0.5 + u.transition.zw;
    return clamp(result, float2(0.001), float2(0.999));
}

/// 烧录黑边裁剪：把画面区 UV 映射进裁剪矩形（渲染器检测的
/// letterbox/pillarbox 边带）。仅普通/转3D 模式，cropRect 为
/// (0,0,1,1) 时恒等。巨幕宽高比已按裁剪后画面比例生成，
/// 这里只负责采样对齐，两者配套才不出现大面积黑边。
static float2 applyCrop(float2 uv, constant Uniforms &u) {
    if (u.mode != 0 && u.mode != 5) return uv;
    return u.cropRect.xy + uv * (u.cropRect.zw - u.cropRect.xy);
}

/// 采样当前帧，幻灯切换时与上一张交叉淡化。上一张按自身宽高比
/// 在当前画面矩形内适配（fit-inside），比例不同也不拉伸，
/// 适配范围外按黑色淡出。视频路径 fade=1，直通当前帧。
static float3 sampleFrame(texture2d<float> tex, texture2d<float> prevTex,
                          float2 uv, constant Uniforms &u) {
    constexpr sampler s(address::clamp_to_edge, filter::linear);
    float3 current = tex.sample(s, uv).rgb;
    float fade = clamp(u.transition.x, 0.0, 1.0);
    if (fade >= 0.999) return current;
    float prevAspect = max(u.extra.x, 0.05);
    float currentAspect = max(u.videoAspect, 0.05);
    float2 fraction = float2(min(1.0, prevAspect / currentAspect),
                             min(1.0, currentAspect / prevAspect));
    float2 prevUV = 0.5 + (uv - 0.5) / fraction;
    float3 previous = float3(0.0);
    if (prevUV.x >= 0.0 && prevUV.x <= 1.0 && prevUV.y >= 0.0 && prevUV.y <= 1.0) {
        previous = prevTex.sample(s, prevUV).rgb;
    }
    return mix(previous, current, fade);
}

// MARK: - 主片段

fragment float4 fragmentMain(VertexOut in [[stage_in]],
                             texture2d<float> tex [[texture(0)]],
                             texture2d<float> depthTex [[texture(1)]],
                             texture2d<float> prevTex [[texture(2)]],
                             texture2d<float> envTex [[texture(3)]],
                             constant Uniforms &u [[buffer(0)]]) {
    float2 uv = in.uv;

    int eye = 0;
    float2 local = uv;
    float eyeAspect = u.viewAspect;
    if (u.eyeMode == 1) {
        eye = uv.x < 0.5 ? 0 : 1;
        local = float2(fract(uv.x * 2.0), uv.y);
        eyeAspect = u.viewAspect * 0.5;
        local.x += (eye == 0 ? u.ipd : -u.ipd);
    }

    // p: [-1,1]，y 向上
    float2 p = float2(local.x * 2.0 - 1.0, 1.0 - local.y * 2.0);

    if (u.eyeMode == 1 && u.distortion == 1) {
        float r2 = dot(p, p);
        p *= (1.0 + 0.20 * r2 + 0.05 * r2 * r2);
    }

    // 虚拟巨幕场景：普通/转3D 模式 + 非纯黑场景（转3D 可叠加在巨幕上），
    // 纯黑保持原平面路径不变
    if ((u.mode == 0 || u.mode == 5) && u.scene != 0) {
        float tanHalf = 0.72 / max(u.scale, 0.2);
        float3 cameraRay = normalize(float3(p.x * eyeAspect * tanHalf,
                                            p.y * tanHalf, -1.0));
        float3 dir = orientRay(cameraRay, u);

        // 双眼相机原点按瞳距分离，场景与巨幕产生真实视差
        float3 origin = float3(0.0);
        if (u.eyeMode == 1) {
            float separation = clamp(0.064 + u.ipd * 0.05, 0.045, 0.085);
            origin.x = (eye == 0 ? -0.5 : 0.5) * separation;
        }

        ScreenMetrics metrics = makeScreenMetrics(u);
        // 真实环境照片优先；纹理未加载/加载失败时程序化场景兜底，
        // 加载完成后 0.35 秒淡入，避免硬切。照片在无穷远（t 极大），
        // 巨幕永远在环境之前；程序化前景层随淡入同步退场。
        EnvHit env;
        float envFade = clamp(u.environmentFade, 0.0, 1.0);
        if (envFade >= 0.999) {
            env = makeEnvHit(photoEnvironment(dir, envTex, u, metrics), 1e5);
        } else {
            env = sceneEnvironment(origin, dir, u, metrics);
            if (envFade > 0.0) {
                env.color = mix(env.color,
                                photoEnvironment(dir, envTex, u, metrics),
                                envFade);
                env.t = mix(env.t, 1e5, envFade);
                env.overlayAlpha *= 1.0 - envFade;
            }
        }
        // 环境暗角：只压环境、不动视频，视线自然收向巨幕；
        // 范围放宽、强度降低，避免边缘像被黑盒子切掉。
        float vignette = 1.0 - 0.15 * smoothstep(0.55, 1.45,
                                                 length(p * float2(0.78, 1.0)));
        env.color *= vignette;
        ScreenHit screen = intersectScreen(origin, dir, metrics);
        float3 ambient = u.ambientColor.rgb * u.ambientColor.w;

        float3 color;
        float chosenT;
        if (screen.hit && screen.t < env.t) {
            chosenT = screen.t;
            if (abs(screen.q.x) <= 1.0 && abs(screen.q.y) <= 1.0) {
                float2 sampleUV = float2(screen.q.x * 0.5 + 0.5,
                                         0.5 - screen.q.y * 0.5);
                sampleUV = applyCrop(kenBurnsUV(sampleUV, u), u);
                sampleUV = stereoWarpUV(sampleUV, eye, depthTex, u);
                color = sampleFrame(tex, prevTex, sampleUV, u);
                // 银幕轻微反光 + 边缘内阴影/环境光描边，让画面像在
                // 真实幕布上发光，而不是贴纸；不改变视频主体观感。
                float sheen = smoothstep(0.15, 1.0, screen.q.y)
                    * (1.0 - abs(screen.q.x) * 0.35);
                color += float3(0.012, 0.014, 0.017) * sheen;
                float edge = min(1.0 - abs(screen.q.x),
                                 1.0 - abs(screen.q.y));
                color *= 0.97 + 0.03 * smoothstep(0.0, 0.030, edge);
                color += ambient * exp(-max(edge, 0.0) * 34.0) * 0.030;
            } else {
                // 细幕框：深灰而非死黑，上沿带轻微高光、下沿压暗，
                // 内沿吃一点银幕光；宽度由每场景 frameWidth 控制，
                // 不再是抢眼的厚黑边。
                float3 frameColor = float3(0.030, 0.030, 0.034);
                if (u.scene == 1) frameColor = float3(0.032, 0.027, 0.029);
                else if (u.scene == 2) frameColor = float3(0.036, 0.037, 0.041);
                float frameShade = 0.86;
                if (abs(screen.q.y) >= abs(screen.q.x)) {
                    frameShade = screen.q.y > 0.0 ? 1.16 : 0.72;
                }
                color = frameColor * frameShade;
                float innerRim = exp(-abs(screen.bezelDist) * 85.0);
                float outerRim = exp(-abs(screen.bezelDist
                                           - metrics.frameWidth) * 95.0);
                color += ambient * (innerRim * 0.30 + outerRim * 0.12);
            }
        } else {
            chosenT = env.t;
            color = env.color;
            // 安装结构 + 银幕外溢光：先补遮幅/舞台口/墙面阴影等
            // 安装关系，再叠宽而柔的平均色漫射；接触阴影已并入
            // applyScreenMount，不再用硬光晕圈把屏幕框出来。
            if (screen.glowHit && screen.t < env.t) {
                color = applyScreenMount(color, screen, metrics, u);
                float outside = max(screen.bezelDist, 0.0);
                float halo = (exp(-outside * 1.35) * 0.16
                              + exp(-outside * 5.0) * 0.13)
                    * u.ambientColor.w;
                color += u.ambientColor.rgb * halo;
            }
        }

        // 前景层：座椅 / 沙发 / 茶几 / 串灯
        if (env.overlayAlpha > 0.0 && env.overlayT < chosenT) {
            color = mix(color, env.overlayColor, env.overlayAlpha);
        }
        return float4(color, 1.0);
    }

    float2 sampleUV = float2(0.0);
    bool inside = true;

    if (u.mode == 3 || u.mode == 4) {
        // 全景：视线方向 -> 等距柱状投影 UV
        float tanHalf = 1.0 / max(u.scale, 0.2);
        float3 ray = normalize(float3(p.x * eyeAspect * tanHalf, p.y * tanHalf, -1.0));
        float3 dir = orientRay(ray, u);

        float lon = atan2(dir.x, -dir.z);
        float lat = asin(clamp(dir.y, -1.0, 1.0));
        if (u.mode == 4) {
            sampleUV = float2(0.5 + lon / (2.0 * M_PI_F), 0.5 - lat / M_PI_F);
        } else {
            if (abs(lon) > M_PI_2_F) inside = false;
            sampleUV = float2(0.5 + lon / M_PI_F, 0.5 - lat / M_PI_F);
        }
        sampleUV.y += u.yOffset;
    } else {
        // 平面模式：按宽高比适配（letterbox）
        float contentAspect = u.videoAspect;
        if (u.mode == 1) contentAspect = u.videoAspect * 0.5;
        if (u.mode == 2) contentAspect = u.videoAspect * 2.0;

        float2 q = p / max(u.scale, 0.2);
        q.y += u.yOffset * 2.0;

        float2 fit;
        if (eyeAspect > contentAspect) {
            fit = float2(q.x * eyeAspect / contentAspect, q.y);
        } else {
            fit = float2(q.x, q.y * contentAspect / eyeAspect);
        }
        if (abs(fit.x) > 1.0 || abs(fit.y) > 1.0) inside = false;

        float2 baseUV = float2(fit.x * 0.5 + 0.5, 0.5 - fit.y * 0.5);
        int srcEye = eye;
        if (u.swapEyes == 1) srcEye = 1 - eye;
        if (u.mode == 1) {
            sampleUV = float2(baseUV.x * 0.5 + (srcEye == 1 ? 0.5 : 0.0), baseUV.y);
        } else if (u.mode == 2) {
            sampleUV = float2(baseUV.x, baseUV.y * 0.5 + (srcEye == 1 ? 0.5 : 0.0));
        } else {
            sampleUV = baseUV;
        }
    }

    if (!inside) return float4(0.0, 0.0, 0.0, 1.0);
    if (sampleUV.x < 0.0 || sampleUV.x > 1.0 || sampleUV.y < 0.0 || sampleUV.y > 1.0) {
        return float4(0.0, 0.0, 0.0, 1.0);
    }
    // 转3D 平面路径（纯黑场景）：深度 warp 后采样；其余模式 convert3D=0 直通。
    // 图片幻灯：Ken Burns 采样窗（普通/转3D）+ 与上一张交叉淡化。
    // 视频烧录黑边：applyCrop 裁到画面区（普通/转3D，余模式恒等）。
    float2 finalUV = stereoWarpUV(applyCrop(kenBurnsUV(sampleUV, u), u),
                                  eye, depthTex, u);
    return float4(sampleFrame(tex, prevTex, finalUV, u), 1.0);
}
