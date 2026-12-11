// PrintFinishingFrag.slang — Optional post-display presentation layer (fullscreen fragment pass, format-agnostic
// across RGBA8Unorm / BGRA8Unorm / RGB10A2Unorm / RGBA16Float on Metal, Vulkan, and WebGPU core baseline):
//   1. Paper surface scatter / gloss-lustre-matte diffuse black-floor lift + subtle rag paper micro-texture
//   2. Darkroom easel print border / film rebate border framing with smooth mechanical edge
// Canonical bindings: buffer(0) Uniform, texture(0) DisplayIn.

#include "common/spectral_math.slang"

struct PrintFinishingParams {
    uint   width;
    uint   height;
    float  border_fraction;      // [0..0.25] border thickness relative to min(width, height)
    float  border_feather_px;    // Smooth transition width in pixels
    float  surface_matte_lift;   // Diffuse surface glare floor (0.0 glossy, ~0.015 lustre, ~0.035 matte rag)
    float  surface_texture_amp;  // Subtle paper fiber texture amplitude (0 = off)
    uint   frame_seed;
    uint   bounded_sdr;          // Non-zero => keep surface texture noise inside SDR interior bounds (before border!)
    float4 border_color;         // Border RGB (e.g. warm fiber white [0.96, 0.95, 0.92] or rebate black [0.02, 0.02, 0.02])
    uint   full_width;           // Full frame width for ROI-aware easel border & paper texture
    uint   full_height;          // Full frame height
    uint   roi_x;                // Global ROI origin X
    uint   roi_y;                // Global ROI origin Y
};

[[vk::binding(0, 0)]] ConstantBuffer<PrintFinishingParams> gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                    gDisplayIn;

[shader("fragment")]
float4 printFinishingFrag(float4 svPos : SV_Position) : SV_Target0
{
    uint2 px = uint2(svPos.xy);
    if (px.x >= gParams.width || px.y >= gParams.height) return float4(0.0f, 0.0f, 0.0f, 1.0f);

    float4 src = gDisplayIn.Load(int3(int(px.x), int(px.y), 0));
    float3 rgb = src.rgb;

    uint gx = px.x + gParams.roi_x;
    uint gy = px.y + gParams.roi_y;
    uint fullW = max(gParams.full_width, gParams.width);
    uint fullH = max(gParams.full_height, gParams.height);

    // 1. Paper surface gloss/lustre/matte black-floor lift (preserves HDR peaks > 1.0)
    if (gParams.surface_matte_lift > 1e-6f) {
        float lift = clamp(gParams.surface_matte_lift, 0.0f, 0.25f);
        rgb = max(rgb, float3(0.0f));
        rgb = rgb + lift * max(float3(1.0f) - rgb, float3(0.0f));
    }

    // 2. Subtle deterministic paper rag fiber micro-texture (2px smooth global value noise, preserves HDR > 1.0)
    if (gParams.surface_texture_amp > 1e-6f) {
        float2 tp = float2(float(gx), float(gy)) * 0.5f;
        uint2 c0 = uint2(floor(tp));
        float2 tf = tp - float2(c0);
        uint s = gParams.frame_seed * 26699u + 17u;
        float v00 = (float(pcgHash((c0.x)      * 1973u ^ (c0.y)      * 9277u ^ s) & 0xFFFFu) / 65535.0f) * 2.0f - 1.0f;
        float v10 = (float(pcgHash((c0.x + 1u) * 1973u ^ (c0.y)      * 9277u ^ s) & 0xFFFFu) / 65535.0f) * 2.0f - 1.0f;
        float v01 = (float(pcgHash((c0.x)      * 1973u ^ (c0.y + 1u) * 9277u ^ s) & 0xFFFFu) / 65535.0f) * 2.0f - 1.0f;
        float v11 = (float(pcgHash((c0.x + 1u) * 1973u ^ (c0.y + 1u) * 9277u ^ s) & 0xFFFFu) / 65535.0f) * 2.0f - 1.0f;
        float n = lerp(lerp(v00, v10, tf.x), lerp(v01, v11, tf.x), tf.y) * 1.5f;
        float3 origRgb = rgb;
        rgb = max(rgb + float3(n * gParams.surface_texture_amp), float3(0.0f));
        if (gParams.bounded_sdr != 0u) {
            float loCap = min(min(origRgb.r, min(origRgb.g, origRgb.b)), 0.012f);
            float hiCap = max(max(origRgb.r, max(origRgb.g, origRgb.b)), 0.994f);
            rgb = clamp(rgb, float3(loCap), float3(hiCap));
        }
    }

    // 3. Darkroom easel / film rebate border framing in global full-frame coordinates (ROI-invariant!)
    if (gParams.border_fraction > 1e-6f) {
        float minDim = float(min(fullW, fullH));
        float bw = clamp(gParams.border_fraction, 0.0f, 0.25f) * minDim;
        float feather = max(gParams.border_feather_px, 0.5f);

        float dx = min(float(gx) + 0.5f, float(fullW - gx) - 0.5f);
        float dy = min(float(gy) + 0.5f, float(fullH - gy) - 0.5f);
        float dEdge = min(dx, dy);

        float t = clamp((dEdge - bw) / feather, 0.0f, 1.0f);
        float mask = t * t * (3.0f - 2.0f * t);
        rgb = lerp(gParams.border_color.rgb, rgb, mask);
    }

    return float4(rgb, src.a);
}
