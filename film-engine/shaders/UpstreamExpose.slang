// UpstreamExpose.slang — Linear Rec.2020 scene -> AP0-D65 luminance-preserving walk
// -> 3x97x97 positive-spectrum max-entropy ExposureLUT -> RGBA32Float ExposureField.
// Supports `sample_stride > 1` box-averaging so the global halation base can be exposed directly
// at bounded <= 1024 px resolution (~10 MB VRAM even for 120 MP inputs, never allocating full-res!).
// Canonical bindings: buffer(0) Uniform, texture(0) SceneLinear, texture(1) ExposureLUT3D, texture(2) WTexture2D<float4>.

#include "common/spectral_math.slang"

struct UpstreamExposeParams {
    uint  width;
    uint  height;
    uint  lut_grid_n;     // 97
    int   roi_offset_x;
    int   roi_offset_y;
    uint  scene_width;
    uint  scene_height;
    float exposure_gain;  // 2^exposure_ev
    uint  sample_stride;  // 1 = 1:1 exact load; >1 = exact box average over stride x stride block (global halo base)
    float wb_r;           // Optional linear Rec.2020 WB multipliers (0 => 1.0 neutral)
    float wb_g;
    float wb_b;
    float camera_preflash;// Uniform additive pre-emulsion preflash relative to mid-grey (0..0.25)
    float hdr_headroom;   // Declared scene headroom linear multiple (> 1 enables HDR highlight compression)
    float hdr_range;      // Fraction of headroom stops kept [0..1]
    float hdr_rolloff;    // Highlight rolloff strength [0..2]
    float4 gate_rect;     // Camera aperture gate in full-frame pixels: (left, top, right, bottom)
    float4 gate_geom;     // x = gate shadow radius px (<0 disables gate), y = gate corner radius px, zw = unused
};

[[vk::binding(0, 0)]] ConstantBuffer<UpstreamExposeParams>   gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                      gSceneIn;
[[vk::binding(2, 0)]] Texture3D<float4>                      gExposureLut;
[[vk::binding(3, 0)]] [format("rgba16f")] WTexture2D<float4> gExposureOut;

[shader("compute")]
[numthreads(16, 16, 1)]
void upstreamExpose(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;

    float3 rec2020 = float3(0.0f);
    float gatePass = 1.0f;
    float preflashGate = 1.0f;
    uint stride = max(gParams.sample_stride, 1u);
    if (stride == 1u) {
        int gx = int(tid.x) + gParams.roi_offset_x;
        int gy = int(tid.y) + gParams.roi_offset_y;
        gatePass = evalGateTransmission(float(gx), float(gy), gParams.gate_rect, gParams.gate_geom.x, gParams.gate_geom.y);
        if (gatePass <= 0.0f) {
            gExposureOut.Store(tid.xy, float4(0.0f, 0.0f, 0.0f, 1.0f));
            return;
        }
        preflashGate = gatePass;
        int sx = clamp(gx, 0, int(gParams.scene_width) - 1);
        int sy = clamp(gy, 0, int(gParams.scene_height) - 1);
        rec2020 = gSceneIn.Load(int3(sx, sy, 0)).xyz;
    } else {
        int bx0 = int(tid.x * stride) + gParams.roi_offset_x;
        int by0 = int(tid.y * stride) + gParams.roi_offset_y;
        float3 sum = float3(0.0f);
        float gateSum = 0.0f;
        float cnt = 0.0f;
        for (uint dy = 0u; dy < stride; ++dy) {
            int gy = by0 + int(dy);
            int sy = clamp(gy, 0, int(gParams.scene_height) - 1);
            for (uint dx = 0u; dx < stride; ++dx) {
                int gx = bx0 + int(dx);
                int sx = clamp(gx, 0, int(gParams.scene_width) - 1);
                float gp = evalGateTransmission(float(gx), float(gy), gParams.gate_rect, gParams.gate_geom.x, gParams.gate_geom.y);
                sum += max(gSceneIn.Load(int3(sx, sy, 0)).xyz, float3(0.0f)) * gp;
                gateSum += gp;
                cnt += 1.0f;
            }
        }
        if (gateSum <= 0.0f) {
            gExposureOut.Store(tid.xy, float4(0.0f, 0.0f, 0.0f, 1.0f));
            return;
        }
        rec2020 = sum / max(cnt, 1.0f);
        preflashGate = gateSum / max(cnt, 1.0f);
    }

    float3 wb = float3(
        (gParams.wb_r > 0.0f) ? gParams.wb_r : 1.0f,
        (gParams.wb_g > 0.0f) ? gParams.wb_g : 1.0f,
        (gParams.wb_b > 0.0f) ? gParams.wb_b : 1.0f
    );
    rec2020 *= wb;

    // Optional scene-referred HDR highlight range & rolloff compression above diffuse white (1.0)
    if (gParams.hdr_headroom > 1.01f && (gParams.hdr_range < 0.999f || gParams.hdr_rolloff > 1e-4f)) {
        float yPre = dot(max(rec2020, float3(0.0f)), float3(0.2627002120f, 0.6779980715f, 0.0593017165f));
        if (yPre > 1.0f) {
            float logH = log2(yPre);
            float maxStops = max(log2(gParams.hdr_headroom), 0.1f);
            float keptStops = maxStops * clamp(gParams.hdr_range, 0.0f, 1.0f);
            float compressed = logH;
            if (gParams.hdr_range < 0.999f) {
                float room = max(keptStops, 0.05f);
                compressed = (room * logH) / (logH + room);
            }
            if (gParams.hdr_rolloff > 1e-4f) {
                float k = clamp(gParams.hdr_rolloff, 0.0f, 2.0f) * 0.35f;
                compressed = compressed / (1.0f + k * (compressed / max(maxStops, 0.5f)));
            }
            float yOut = exp2(compressed);
            rec2020 *= (yOut / max(yPre, 1e-6f));
        }
    }

    float preflash = max(gParams.camera_preflash, 0.0f) * preflashGate;
    float y = dot(rec2020, float3(0.2627002120f, 0.6779980715f, 0.0593017165f));
    if (y <= 0.0f) {
        gExposureOut.Store(tid.xy, float4(preflash, preflash, preflash, 1.0f));
        return;
    }

    float3 d = rec2020ToAP0D65(rec2020);
    bool outside = (d.x < 0.0f || d.y < 0.0f || d.z < 0.0f);
    float3 w = d;
    if (outside) {
        float tr = (d.x < 0.0f) ? (y / (y - d.x)) : 1.0f;
        float tg = (d.y < 0.0f) ? (y / (y - d.y)) : 1.0f;
        float tb = (d.z < 0.0f) ? (y / (y - d.z)) : 1.0f;
        float sWalk = min(tr, min(tg, tb));
        w = max(float3(y) + sWalk * (d - float3(y)), float3(0.0f));
    }

    float radiance = max(w.x, max(w.y, w.z));
    if (radiance <= 1e-12f) {
        gExposureOut.Store(tid.xy, float4(preflash, preflash, preflash, 1.0f));
        return;
    }

    float3 ap0Unit = w / radiance;
    float3 unitExp = sampleExposureLUT3x97(gExposureLut, ap0Unit, int(gParams.lut_grid_n));
    float scale = (radiance * gParams.exposure_gain) / 0.18f;
    float3 exposed = unitExp * (scale * gatePass) + float3(preflash);
    gExposureOut.Store(tid.xy, float4(clamp(exposed, float3(0.0f), float3(65000.0f)), 1.0f));
}
