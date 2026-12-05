// ResampleLinear.slang — Arbitrary-scale box/bilinear resampler for canonical proxy generation
// and arbitrary preview-scale StillSession targets (both FilmSimulator and FilmScanner).
// Canonical bindings: buffer(0) Uniform, texture(0) SrcTex, texture(1) WTexture2D<float4>.

struct ResampleParams {
    uint src_width;
    uint src_height;
    uint dst_width;
    uint dst_height;
};

[[vk::binding(0, 0)]] ConstantBuffer<ResampleParams>         gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                      gSrcTex;
[[vk::binding(2, 0)]] [format("rgba32f")] WTexture2D<float4> gDstTex;

[shader("compute")]
[numthreads(16, 16, 1)]
void resampleLinear(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.dst_width || tid.y >= gParams.dst_height) return;

    float scaleX = float(gParams.src_width)  / max(float(gParams.dst_width),  1.0f);
    float scaleY = float(gParams.src_height) / max(float(gParams.dst_height), 1.0f);

    if (scaleX > 1.01f || scaleY > 1.01f) {
        // Exact fractional area-weighted box integration over every source texel (energy-conserving at all ratios, zero skip!)
        float fx0 = float(tid.x) * scaleX;
        float fy0 = float(tid.y) * scaleY;
        float fx1 = float(tid.x + 1u) * scaleX;
        float fy1 = float(tid.y + 1u) * scaleY;
        int ix0 = clamp(int(floor(fx0)), 0, int(gParams.src_width)  - 1);
        int iy0 = clamp(int(floor(fy0)), 0, int(gParams.src_height) - 1);
        int ix1 = clamp(int(ceil(fx1)) - 1, ix0, int(gParams.src_width)  - 1);
        int iy1 = clamp(int(ceil(fy1)) - 1, iy0, int(gParams.src_height) - 1);

        float4 acc = float4(0.0f);
        float wSum = 0.0f;
        for (int y = iy0; y <= iy1; ++y) {
            float wy = max(min(float(y + 1), fy1) - max(float(y), fy0), 0.0f);
            float4 rowAcc = float4(0.0f);
            float rowW = 0.0f;
            for (int x = ix0; x <= ix1; ++x) {
                float wx = max(min(float(x + 1), fx1) - max(float(x), fx0), 0.0f);
                rowAcc += gSrcTex.Load(int3(x, y, 0)) * wx;
                rowW += wx;
            }
            acc += rowAcc * wy;
            wSum += rowW * wy;
        }
        gDstTex.Store(tid.xy, acc / max(wSum, 1e-6f));
    } else {
        // Smooth bilinear interpolation for 1:1 or upscale targets
        float2 uv = (float2(tid.xy) + float2(0.5f)) / max(float2(float(gParams.dst_width), float(gParams.dst_height)), float2(1.0f));
        float2 p = uv * float2(float(gParams.src_width), float(gParams.src_height)) - float2(0.5f);
        int2 i0 = int2(floor(p));
        float2 f = p - float2(i0);
        int2 c0 = clamp(i0, int2(0), int2(int(gParams.src_width) - 1, int(gParams.src_height) - 1));
        int2 c1 = clamp(i0 + int2(1), int2(0), int2(int(gParams.src_width) - 1, int(gParams.src_height) - 1));
        float4 s00 = gSrcTex.Load(int3(c0.x, c0.y, 0));
        float4 s10 = gSrcTex.Load(int3(c1.x, c0.y, 0));
        float4 s01 = gSrcTex.Load(int3(c0.x, c1.y, 0));
        float4 s11 = gSrcTex.Load(int3(c1.x, c1.y, 0));
        gDstTex.Store(tid.xy, lerp(lerp(s00, s10, f.x), lerp(s01, s11, f.x), f.y));
    }
}
