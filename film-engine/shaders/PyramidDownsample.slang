// PyramidDownsample.slang — Energy-conserving 2x2 box downsample for bounded global halation mip pyramid.
// Canonical bindings: buffer(0) Uniform, texture(0) SrcTex, texture(1) WTexture2D<float4>.

struct DownsampleParams {
    uint src_width;
    uint src_height;
    uint dst_width;
    uint dst_height;
};

[[vk::binding(0, 0)]] ConstantBuffer<DownsampleParams>      gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                     gSrcTex;
[[vk::binding(2, 0)]] [format("rgba16f")] WTexture2D<float4> gDstTex;

[shader("compute")]
[numthreads(16, 16, 1)]
void pyramidDownsample(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.dst_width || tid.y >= gParams.dst_height) return;
    int maxX = int(gParams.src_width) - 1;
    int maxY = int(gParams.src_height) - 1;
    int x0 = min(int(tid.x * 2u), maxX);
    int y0 = min(int(tid.y * 2u), maxY);
    int x1 = int(tid.x * 2u + 1u);
    int y1 = int(tid.y * 2u + 1u);
    float wx1 = (x1 <= maxX) ? 1.0f : 0.0f;
    float wy1 = (y1 <= maxY) ? 1.0f : 0.0f;
    int cx1 = min(x1, maxX);
    int cy1 = min(y1, maxY);

    float4 s = gSrcTex.Load(int3(x0,  y0,  0))
             + gSrcTex.Load(int3(cx1, y0,  0)) * wx1
             + gSrcTex.Load(int3(x0,  cy1, 0)) * wy1
             + gSrcTex.Load(int3(cx1, cy1, 0)) * (wx1 * wy1);
    float cnt = (1.0f + wx1) * (1.0f + wy1);
    gDstTex.Store(tid.xy, s / max(cnt, 1.0f));
}
