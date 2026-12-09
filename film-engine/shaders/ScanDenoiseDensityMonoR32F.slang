// ScanDenoiseDensityMonoR32F.slang — Edge-preserving density-space à-trous bilateral grain
// smoothing for scanned monochrome silver negatives (R32Float analytical net silver density).
// Canonical bindings: buffer(0) Uniform,
//                     texture(0) DensityIn (r32f), texture(1) WTexture2D<float> DensityOut.

struct ScanDenoiseParams {
    uint  width;
    uint  height;
    uint  step_px;          // Consecutive power-of-2 à-trous stride (1, 2, 4, 8)
    uint  flags;            // bit 0: apply_luma, bit 1: is_final_pass (restore bare-light sentinel)
    float chroma_strength;  // Unused for monochrome
    float luma_strength;    // [0..1] Grain Smoothing slider
    float detail_preserve;  // [0..1] Detail Preservation (0.5 = balanced, 1 = tightest edges)
    float pass_luma_scale;  // Octave sigma decay
    float chroma_blend;     // Unused
    float luma_blend;       // Per-pass luma blend weight
    float opaque_limit;     // Holder guard (~opaque_density * 0.90; mono dye_peak is always 1.0)
    float pad0;
};

[[vk::binding(0, 0)]] ConstantBuffer<ScanDenoiseParams>  gParams;
[[vk::binding(1, 0)]] Texture2D<float>                   gDensityIn;
[[vk::binding(2, 0)]] [format("r32f")] WTexture2D<float> gDensityOut;

bool isValidMono(float d, float opaqueLimit)
{
    return d > -5.0f && d < opaqueLimit;
}

[shader("compute")]
[numthreads(16, 16, 1)]
void scanDenoiseDensityMonoR32F(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;

    float d0 = gDensityIn.Load(int3(int(tid.x), int(tid.y), 0));
    bool isFinal = (gParams.flags & 2u) != 0u;
    float lBlend = ((gParams.flags & 1u) != 0u) ? clamp(gParams.luma_blend, 0.0f, 1.0f) : 0.0f;

    if (!isValidMono(d0, gParams.opaque_limit) || lBlend <= 0.001f) {
        // Restore bare-light sentinel (-10.0) back to 0.0 on the final pass before optical print.
        float outD = (isFinal && d0 <= -5.0f) ? 0.0f : d0;
        gDensityOut.Store(tid.xy, outD);
        return;
    }

    float luma = clamp(gParams.luma_strength, 0.0f, 1.0f);
    float detail = clamp(gParams.detail_preserve, 0.0f, 1.0f);
    float detailMult = exp2((0.5f - detail) * 2.0f);

    float shadowBoost = 1.0f - smoothstep(0.05f, 0.48f, d0);
    float denseBoost  = smoothstep(1.45f, 2.45f, d0);
    float snrL = 1.0f + 0.50f * shadowBoost + 0.35f * denseBoost;

    float sigmaY = (0.028f + 0.068f * sqrt(luma)) * detailMult * snrL * max(gParams.pass_luma_scale, 0.35f);
    float inv2Y = 0.5f / (sigmaY * sigmaY);

    int w = int(gParams.width);
    int h = int(gParams.height);
    int stride = max(int(gParams.step_px), 1);

    float sumD = 0.0f;
    float wSum = 0.0f;

    [unroll]
    for (int dy = -1; dy <= 1; ++dy) {
        int ny = clamp(int(tid.y) + dy * stride, 0, h - 1);
        float wy = (dy == 0) ? 0.5f : 0.25f;
        [unroll]
        for (int dx = -1; dx <= 1; ++dx) {
            int nx = clamp(int(tid.x) + dx * stride, 0, w - 1);
            float wSp = wy * ((dx == 0) ? 0.5f : 0.25f);

            float dn = gDensityIn.Load(int3(nx, ny, 0));
            if (!isValidMono(dn, gParams.opaque_limit)) continue;

            float dd = dn - d0;
            float wl = wSp * exp(-(dd * dd * inv2Y));
            sumD += wl * dn;
            wSum += wl;
        }
    }

    float dOut = (wSum > 1e-6f) ? lerp(d0, sumD / wSum, lBlend) : d0;
    gDensityOut.Store(tid.xy, dOut);
}
