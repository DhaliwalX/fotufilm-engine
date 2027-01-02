// PortraitLayers.slang — the two layers at the photograph's own size, and the smaller pictures blur reads from.
//   portraitCompose: layers worked out on a smaller copy carried to the full photograph. Coverage is read from the full
//                    photograph's colours with the straight line each neighbourhood was given; where the front or back
//                    is the photograph's own, its own detail stays.
//   portraitHalve:   one level of the sheet of smaller pictures from the one above it.
// Canonical bindings: compose: buffer(0) Uniform, texture(0) a band of the photograph, texture(1) front, texture(2) back, texture(3) line,
//                              texture(4) mixed, texture(5) front out, texture(6) back out, sampler(0).
//                     halve:   buffer(0) Uniform, texture(0) source, texture(1) out.

struct LayerParams {
    uint4 from;  // place and size of the level read; for compose, x is 1 where the layers are the photograph's own size, y its band's first row
    uint4 to;    // place and size of the level written; for compose, y is the band's rows
};

[[vk::binding(0, 0)]] ConstantBuffer<LayerParams> gParams;

#if defined(COMPOSE)
[[vk::binding(1, 0)]] Texture2D<float4> gPhoto;
[[vk::binding(2, 0)]] Texture2D<float4> gFront;
[[vk::binding(3, 0)]] Texture2D<float4> gBack;
[[vk::binding(4, 0)]] Texture2D<float4> gLine;
[[vk::binding(5, 0)]] Texture2D<float4> gMixed;
[[vk::binding(6, 0)]] [format("rgba16f")] WTexture2D<float4> gFrontOut;
[[vk::binding(7, 0)]] [format("rgba16f")] WTexture2D<float4> gBackOut;
[[vk::binding(8, 0)]] SamplerState gLinear;

[shader("compute")]
[numthreads(16, 16, 1)]
void portraitCompose(uint3 id : SV_DispatchThreadID)
{
    if (id.x >= gParams.to.z || id.y >= gParams.to.y) return;
    uint2 at = id.xy + uint2(0, gParams.from.y);
    float2 uv = (float2(at) + 0.5f) / float2(gParams.to.zw);
    float3 photo = max(gPhoto.Load(int3(int2(id.xy), 0)).rgb, float3(0.0f, 0.0f, 0.0f));
    float4 front = gFront.SampleLevel(gLinear, uv, 0.0f), back = gBack.SampleLevel(gLinear, uv, 0.0f);
    float mixed = saturate(gMixed.SampleLevel(gLinear, uv, 0.0f).r);
    float alpha = front.a;
    float3 F = photo, B = lerp(photo, back.rgb, saturate(back.a));
    if (mixed > 0.0f) {
        float4 line = gLine.SampleLevel(gLinear, uv, 0.0f);
        alpha = lerp(front.a, saturate(dot(photo, line.rgb) + line.w), mixed);
        // The two sides' colours, moved together by what their blend misses of the photograph.
        float3 f = front.rgb, miss = photo - (alpha * f + (1.0f - alpha) * B);
        f = max(f + miss * alpha / max(alpha * alpha + (1.0f - alpha) * (1.0f - alpha), 1e-3f), float3(0.0f, 0.0f, 0.0f));
        F = lerp(photo, f, mixed);
    }
    if (gParams.from.x == 1u) { F = front.rgb; alpha = front.a; B = back.rgb; }
    gFrontOut.Store(at, float4(F * alpha, alpha));
    gBackOut.Store(at, float4(B, 1.0f));
}
#else
[[vk::binding(1, 0)]] Texture2D<float4> gSource;
[[vk::binding(2, 0)]] [format("rgba16f")] WTexture2D<float4> gOut;

[shader("compute")]
[numthreads(16, 16, 1)]
void portraitHalve(uint3 id : SV_DispatchThreadID)
{
    if (id.x >= gParams.to.z || id.y >= gParams.to.w) return;
    int2 p = int2(id.xy) * 2, last = int2(gParams.from.zw) - 1, base = int2(gParams.from.xy);
    float4 sum = gSource.Load(int3(base + min(p, last), 0)) + gSource.Load(int3(base + min(p + int2(1, 0), last), 0))
               + gSource.Load(int3(base + min(p + int2(0, 1), last), 0)) + gSource.Load(int3(base + min(p + int2(1, 1), last), 0));
    gOut.Store(gParams.to.xy + id.xy, sum * 0.25f);
}
#endif
