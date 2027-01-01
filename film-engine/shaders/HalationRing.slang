// HalationRing.slang — 24-tap isotropic 2D total-internal-reflection (TIR) caustic ring +
// sub-critical inner disk convolution on Tier B (pre-blurred by sigma_ring_mm[0..2]).
//
// Evaluates per channel c:
//   out[c] = alpha_inner[c] * center[c] + (1 - alpha_inner[c]) * avg_{k=0..23} gSrc(uv + ring_uv[c] * dir_k)
//
// Because r_ring / sigma_ring ~ 3.0..4.3, 24 uniform circular taps have azimuthal quadrature error
// < 1e-8 (Jacobi-Anger I_24), strictly nonnegative weights summing identically to 1.0 (0/255 uniform
// field invariance), exact isotropic circular aspect in mm, and WebGPU Core Baseline compliance.
//
// Canonical bindings:
//   buffers:  0=Uniform (HalationRingParams)
//   textures: 0=gSrc (pre-blurred Tier B), 1=gDst (rgba16f storage)
//   samplers: 0=gLinearSampler (linear clamp-to-edge)

struct HalationRingParams {
    uint   width;
    uint   height;
    uint   flags;          // bit0=per_channel_radii (chromatic Cauchy/depth ring dispersion)
    uint   pad0;
    float4 ring_uv_x;      // xyz = r_ring_px[c] / width
    float4 ring_uv_y;      // xyz = r_ring_px[c] / height (isotropic pixel pitch!)
    float4 alpha_inner;    // xyz = w_inner[c] / max(w_inner[c] + w_ring[c], 1e-7)
};

[[vk::binding(0, 0)]] ConstantBuffer<HalationRingParams>     gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                      gSrc;
[[vk::binding(2, 0)]] [format("rgba16f")] WTexture2D<float4> gDst;
[[vk::binding(3, 0)]] SamplerState                           gLinearSampler;

static const float2 kRingDirs[24] = {
    float2( 1.00000000f,  0.00000000f),
    float2( 0.96592583f,  0.25881905f),
    float2( 0.86602540f,  0.50000000f),
    float2( 0.70710678f,  0.70710678f),
    float2( 0.50000000f,  0.86602540f),
    float2( 0.25881905f,  0.96592583f),
    float2( 0.00000000f,  1.00000000f),
    float2(-0.25881905f,  0.96592583f),
    float2(-0.50000000f,  0.86602540f),
    float2(-0.70710678f,  0.70710678f),
    float2(-0.86602540f,  0.50000000f),
    float2(-0.96592583f,  0.25881905f),
    float2(-1.00000000f,  0.00000000f),
    float2(-0.96592583f, -0.25881905f),
    float2(-0.86602540f, -0.50000000f),
    float2(-0.70710678f, -0.70710678f),
    float2(-0.50000000f, -0.86602540f),
    float2(-0.25881905f, -0.96592583f),
    float2( 0.00000000f, -1.00000000f),
    float2( 0.25881905f, -0.96592583f),
    float2( 0.50000000f, -0.86602540f),
    float2( 0.70710678f, -0.70710678f),
    float2( 0.86602540f, -0.50000000f),
    float2( 0.96592583f, -0.25881905f),
};

[shader("compute")]
[numthreads(16, 16, 1)]
void halationRing(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;

    float2 uv = (float2(float(tid.x), float(tid.y)) + float2(0.5f))
              / float2(float(gParams.width), float(gParams.height));
    float3 center = gSrc.SampleLevel(gLinearSampler, uv, 0.0f).xyz;
    float3 aIn = clamp(gParams.alpha_inner.xyz, float3(0.0f), float3(1.0f));

    float3 ring = float3(0.0f);
    if ((gParams.flags & 1u) == 0u) {
        float2 rad = float2(gParams.ring_uv_x.x, gParams.ring_uv_y.x);
        for (int k = 0; k < 24; ++k) {
            ring += gSrc.SampleLevel(gLinearSampler, uv + kRingDirs[k] * rad, 0.0f).xyz;
        }
        ring *= (1.0f / 24.0f);
    } else {
        float2 radR = float2(gParams.ring_uv_x.x, gParams.ring_uv_y.x);
        float2 radG = float2(gParams.ring_uv_x.y, gParams.ring_uv_y.y);
        float2 radB = float2(gParams.ring_uv_x.z, gParams.ring_uv_y.z);
        float accR = 0.0f;
        float accG = 0.0f;
        float accB = 0.0f;
        for (int k = 0; k < 24; ++k) {
            accR += gSrc.SampleLevel(gLinearSampler, uv + kRingDirs[k] * radR, 0.0f).x;
            accG += gSrc.SampleLevel(gLinearSampler, uv + kRingDirs[k] * radG, 0.0f).y;
            accB += gSrc.SampleLevel(gLinearSampler, uv + kRingDirs[k] * radB, 0.0f).z;
        }
        ring = float3(accR, accG, accB) * (1.0f / 24.0f);
    }

    float3 outVal = max(lerp(ring, center, aIn), float3(0.0f));
    gDst.Store(tid.xy, float4(outVal, 1.0f));
}
