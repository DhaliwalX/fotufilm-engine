// StreamBlurLinear1D.slang — Zero-shmem 16x16 hardware-bilinear tap-paired 1D isotropic Gaussian blur.
// Halves texture fetches via linear tap pairing and achieves 100% GPU occupancy (0 bytes groupshared!).
// Used for half-res DIR diffusion blur (1920x1080 fits inside Apple Silicon SLC!).
// Canonical bindings: buffer(0) Uniform, texture(0) SrcTex, texture(1) WTexture2D<float4>(rgba16f), sampler(0) LinearClamp.

struct StreamLinearBlurParams {
    uint   width;
    uint   height;
    uint   pair_count;  // Number of +/- symmetric paired taps in [0..16]
    float  w0;          // Center tap weight (offset 0)
    float4 step_uv;     // xy = (dir_x / width, dir_y / height), zw = (1/width, 1/height)
    float4 taps[8];     // Up to 16 paired taps: two (offset_px, weight) pairs per float4 (xy, zw)
};

[[vk::binding(0, 0)]] ConstantBuffer<StreamLinearBlurParams> gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                      gSrcTex;
[[vk::binding(2, 0)]] [format("rgba16f")] WTexture2D<float4> gDstTex;
[[vk::binding(3, 0)]] SamplerState                           gLinearSampler;

[shader("compute")]
[numthreads(16, 16, 1)]
void streamBlurLinear1D(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;
    float2 uv = (float2(float(tid.x), float(tid.y)) + float2(0.5f)) * gParams.step_uv.zw;
    float2 axis = gParams.step_uv.xy;

    float4 acc = gSrcTex.SampleLevel(gLinearSampler, uv, 0.0f) * gParams.w0;
    uint nPairs = min(gParams.pair_count, 16u);
    for (uint i = 0u; i < nPairs; ++i) {
        float4 packed = gParams.taps[i >> 1u];
        float2 ow = ((i & 1u) != 0u) ? packed.zw : packed.xy;
        float2 delta = axis * ow.x;
        acc += (gSrcTex.SampleLevel(gLinearSampler, uv + delta, 0.0f)
              + gSrcTex.SampleLevel(gLinearSampler, uv - delta, 0.0f)) * ow.y;
    }
    gDstTex.Store(tid.xy, acc);
}
