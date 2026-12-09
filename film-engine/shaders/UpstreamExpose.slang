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
    float4 gate_geom;     // x = gate shadow radius px (<0 disables gate), y = gate corner radius px, z = scene_tone_key (stops), w = unused
    float4 scene_creative;// x = highlights [-1..1], y = shadows [-1..1], z = saturation offset (sat=1+z), w = vibrance [-1..1]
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

    // 1. Continuous scene-referred HDR highlight range compression (HDRHighlightRange):
    // Compresses stops above knee=0.75 via s' = s / (1 + c * s) so declared peak lands on H^range.
    // Smooth and C1-continuous all the way to range = 1.0 (c = 0 => exact identity).
    float keptHeadroom = 1.0f;
    if (gParams.hdr_headroom > 1.0f) {
        const float kKnee = 0.75f;
        float rClamp = clamp(gParams.hdr_range, 0.0f, 1.0f);
        keptHeadroom = exp2(rClamp * log2(gParams.hdr_headroom));
        float fullStops = log2(gParams.hdr_headroom / kKnee);
        float keptStops = log2(keptHeadroom / kKnee);
        float curvature = (fullStops > keptStops && keptStops > 0.0f)
            ? ((fullStops - keptStops) / (fullStops * keptStops))
            : 0.0f;
        float srcPeak = max(rec2020.x, max(rec2020.y, rec2020.z));
        if (curvature > 0.0f && srcPeak > kKnee) {
            float over = log2(srcPeak / kKnee);
            float rangeEv = over / (1.0f + curvature * over) - over;
            rec2020 *= exp2(rangeEv);
        }
    }

    // 2. White balance adaptation (before creative tone/chroma so grey cards stay neutral)
    float3 wb = float3(
        (gParams.wb_r > 0.0f) ? gParams.wb_r : 1.0f,
        (gParams.wb_g > 0.0f) ? gParams.wb_g : 1.0f,
        (gParams.wb_b > 0.0f) ? gParams.wb_b : 1.0f
    );
    rec2020 *= wb;

    // 3. Pre-emulsion creative scene shaping (matches Exposure.h creative_exposure):
    // +/-3 EV smoothstep highlight/shadow masks over +/-6 stops around 18% mid-grey,
    // plus HDR roll-off highlight hold and pre-emulsion saturation/vibrance.
    float effHighlights = gParams.scene_creative.x;
    if (keptHeadroom > 1.0f && gParams.hdr_rolloff > 0.0f) {
        const float kDiffuseWhiteStops = 2.4739312f; // log2(1 / 0.18)
        float topStops = kDiffuseWhiteStops + log2(keptHeadroom);
        float tTop = clamp(topStops / 6.0f, 0.0f, 1.0f);
        float maskTop = tTop * tTop * (3.0f - 2.0f * tTop);
        float excess = max(log2(keptHeadroom), 0.0f);
        float hdrHold = -min(1.0f, excess / max(3.0f * maskTop, 1e-3f));
        effHighlights = clamp(effHighlights + clamp(gParams.hdr_rolloff, 0.0f, 2.0f) * hdrHold, -1.0f, 1.0f);
    }
    float effShadows = gParams.scene_creative.y;
    if (abs(effHighlights) > 1e-5f || abs(effShadows) > 1e-5f) {
        float metered = dot(rec2020, float3(0.2627002120f, 0.6779980715f, 0.0593017165f))
                      * gParams.exposure_gain * (1.0f / 0.18f);
        float stops = log2(max(metered, 1e-6f)) - gParams.gate_geom.z;
        float hi = clamp(stops * (1.0f / 6.0f), 0.0f, 1.0f);
        float lo = clamp(-stops * (1.0f / 6.0f), 0.0f, 1.0f);
        float hiMask = hi * hi * (3.0f - 2.0f * hi);
        float loMask = lo * lo * (3.0f - 2.0f * lo);
        float toneEv = 3.0f * (effHighlights * hiMask + effShadows * loMask);
        rec2020 *= exp2(toneEv);
    }
    float satOffset = gParams.scene_creative.z;
    float vib = gParams.scene_creative.w;
    if (abs(satOffset) > 1e-5f || abs(vib) > 1e-5f) {
        float luma = dot(rec2020, float3(0.2627002120f, 0.6779980715f, 0.0593017165f));
        float peakC = max(rec2020.x, max(rec2020.y, rec2020.z));
        float minC  = min(rec2020.x, min(rec2020.y, rec2020.z));
        float colourfulness = clamp((peakC - minC) / max(peakC, 1e-6f), 0.0f, 1.0f);
        float chroma = max(1.0f + satOffset, 0.0f) * (1.0f + vib * (1.0f - colourfulness));
        rec2020 = float3(luma) + chroma * (rec2020 - float3(luma));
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
