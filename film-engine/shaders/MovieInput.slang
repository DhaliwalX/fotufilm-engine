// MovieInput.slang — a movie decoder's frame as the scene the film stages take: upright, linear
// Rec.2020, at the size the render asks for.
//
// The planes are read where they lie: luma with interleaved Cb/Cr at any subsampling and depth, or
// packed R'G'B' codes. A resize averages the signal, as the CPU reader does, and the picture may be
// turned, mirrored and cut on the way (`uv_x`, `uv_y`). The signal then goes through the source's own
// transfer curve, which the host supplies as a table, and its primaries.
//
// Canonical bindings:
//   buffers:  0=Uniform
//   textures: 0=Luma or R'G'B', 1=Cb/Cr, 2=Curve (N x 1), 3=SceneOut(rgba16f)
//   samplers: 0=LinearClampSampler

struct MovieInputParams {
    uint4  size;        // xy = output size, z = 1 when the first plane is packed R'G'B', w = unused
    uint4  taps;        // xy = luma reads across and down one output pixel, zw = chroma reads
    float4 uv_x;        // source u = dot(uv_x.xyz, (output u, output v, 1))
    float4 uv_y;        // source v, the same
    float4 chroma_uv;   // xy = scale from luma uv to chroma uv, zw = offset
    float4 signal_r;    // signal R' = dot(signal_r, (Y, Cb, Cr, 1)), of the planes' normalised samples
    float4 signal_g;
    float4 signal_b;
    float4 curve;       // x = signal of the first entry, y = 1 / span, z = entries, w = unused
    float4 to_linear_r; // light through the source's primaries, to P3 where it is clipped, else to Rec.2020
    float4 to_linear_g;
    float4 to_linear_b;
    float4 to_scene_r;  // and from there to Rec.2020; x of each row's w: 1 clips to 0...1 before it
    float4 to_scene_g;  // w = the exponent of an inverse OOTF on the result's luminance, 0 for none
    float4 to_scene_b;
};

[[vk::binding(0, 0)]] ConstantBuffer<MovieInputParams>       gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                      gLuma;
[[vk::binding(2, 0)]] Texture2D<float4>                      gChroma;
[[vk::binding(3, 0)]] Texture2D<float4>                      gCurve;
[[vk::binding(4, 0)]] [format("rgba16f")] WTexture2D<float4> gSceneOut;
[[vk::binding(5, 0)]] SamplerState                           gLinearSampler;

float curveAt(float signal)
{
    float t = clamp((signal - gParams.curve.x) * gParams.curve.y, 0.0f, 1.0f);
    float u = (t * (gParams.curve.z - 1.0f) + 0.5f) / gParams.curve.z;
    return gCurve.SampleLevel(gLinearSampler, float2(u, 0.5f), 0.0f).x;
}

float2 sourceUV(float2 uv)
{
    float3 p = float3(uv, 1.0f);
    return float2(dot(gParams.uv_x.xyz, p), dot(gParams.uv_y.xyz, p));
}

[shader("compute")]
[numthreads(16, 16, 1)]
void movieInput(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.size.x || tid.y >= gParams.size.y) return;
    float2 texel = float2(1.0f) / float2(gParams.size.xy);
    float2 corner = float2(tid.xy) * texel;

    float3 first = float3(0.0f);
    float2 n = float2(gParams.taps.xy);
    for (uint j = 0u; j < gParams.taps.y; ++j) {
        for (uint i = 0u; i < gParams.taps.x; ++i) {
            float2 uv = sourceUV(corner + (float2(float(i), float(j)) + 0.5f) / n * texel);
            first += gLuma.SampleLevel(gLinearSampler, uv, 0.0f).xyz;
        }
    }
    first /= n.x * n.y;

    float3 signal = first;
    if (gParams.size.z == 0u) {
        float2 chroma = float2(0.0f);
        float2 m = float2(gParams.taps.zw);
        for (uint j = 0u; j < gParams.taps.w; ++j) {
            for (uint i = 0u; i < gParams.taps.z; ++i) {
                float2 uv = sourceUV(corner + (float2(float(i), float(j)) + 0.5f) / m * texel);
                chroma += gChroma.SampleLevel(gLinearSampler, uv * gParams.chroma_uv.xy + gParams.chroma_uv.zw, 0.0f).xy;
            }
        }
        chroma /= m.x * m.y;
        float4 ycc = float4(first.x, chroma, 1.0f);
        signal = float3(dot(gParams.signal_r, ycc), dot(gParams.signal_g, ycc), dot(gParams.signal_b, ycc));
    }

    float3 light = float3(curveAt(signal.x), curveAt(signal.y), curveAt(signal.z));
    light = float3(dot(gParams.to_linear_r.xyz, light), dot(gParams.to_linear_g.xyz, light),
                   dot(gParams.to_linear_b.xyz, light));
    if (gParams.to_scene_r.w > 0.5f) light = clamp(light, float3(0.0f), float3(1.0f));
    float3 scene = float3(dot(gParams.to_scene_r.xyz, light), dot(gParams.to_scene_g.xyz, light),
                          dot(gParams.to_scene_b.xyz, light));
    if (gParams.to_scene_g.w != 0.0f) {
        float y = dot(scene, float3(0.2627f, 0.6780f, 0.0593f));
        scene = (y > 1e-6f) ? (scene * exp2(log2(y) * gParams.to_scene_g.w)) : float3(0.0f);
    }
    gSceneOut.Store(tid.xy, float4(clamp(scene, float3(-65000.0f), float3(65000.0f)), 1.0f));
}
