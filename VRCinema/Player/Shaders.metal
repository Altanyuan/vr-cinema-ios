#include <metal_stdlib>
using namespace metal;

// 与 Swift 侧 RenderUniforms 布局一致
struct Uniforms {
    float4 headQuat;    // 相对回正姿态的四元数 (x, y, z, w)
    float2 drag;        // 手指拖动 yaw / pitch（弧度）
    float ipd;          // 瞳距偏移
    float scale;        // 画面缩放
    float yOffset;      // 上下偏移
    float videoAspect;  // 视频宽高比
    float viewAspect;   // 视口宽高比
    int mode;           // 0 普通 1 左右3D 2 上下3D 3 180全景 4 360全景
    int eyeMode;        // 0 单眼 1 眼镜双眼分屏
    int swapEyes;       // 左右眼交换
    int distortion;     // 桶形畸变预校正开关
    int landscapeFlip;  // 0 手机顶部朝左 1 手机顶部朝右
    int pad;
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

fragment float4 fragmentMain(VertexOut in [[stage_in]],
                             texture2d<float> tex [[texture(0)]],
                             constant Uniforms &u [[buffer(0)]]) {
    constexpr sampler s(address::clamp_to_edge, filter::linear);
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

    float2 sampleUV = float2(0.0);
    bool inside = true;

    if (u.mode == 3 || u.mode == 4) {
        // 全景：视线方向 -> 等距柱状投影 UV
        float tanHalf = 1.0 / max(u.scale, 0.2);
        float3 ray = normalize(float3(p.x * eyeAspect * tanHalf, p.y * tanHalf, -1.0));

        // 手指拖动旋转（相机空间：x 右 y 上 z 朝向观看者）
        float cy = cos(u.drag.x), sy = sin(u.drag.x);
        ray = float3(ray.x * cy + ray.z * sy, ray.y, -ray.x * sy + ray.z * cy);
        float cp = cos(u.drag.y), sp = sin(u.drag.y);
        ray = float3(ray.x, ray.y * cp - ray.z * sp, ray.y * sp + ray.z * cp);

        // 相机空间 -> 设备空间，套头部姿态，再转回相机空间
        float3 dev;
        if (u.landscapeFlip == 0) {
            dev = float3(ray.y, -ray.x, ray.z);
        } else {
            dev = float3(-ray.y, ray.x, ray.z);
        }
        float3 ref = quatRotate(u.headQuat, dev);
        float3 dir;
        if (u.landscapeFlip == 0) {
            dir = float3(-ref.y, ref.x, ref.z);
        } else {
            dir = float3(ref.y, -ref.x, ref.z);
        }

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
    return tex.sample(s, sampleUV);
}
