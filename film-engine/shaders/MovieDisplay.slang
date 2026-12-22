// MovieDisplay.slang — a movie's light as the display takes it: through one matrix, then each channel
// through a table the host makes. With no film that is its own grade, shoulder and display transfer, to
// 8-bit codes; for an HDR display the table ends in linear light, to half floats (FILM_MOVIE_HDR).
//
// Canonical bindings:
//   buffers:  0=Uniform
//   textures: 0=SceneIn, 1=Curve (N x 1, one channel each), 2=DisplayOut(rgba8 or rgba16f)
//   samplers: 0=LinearClampSampler

struct MovieDisplayParams {
    uint4  size;     // xy = size
    float4 row_r;    // light = dot(row, scene); row_r.w = the light at the table's last entry
    float4 row_g;    // row_g.w = entries in the table, which are even in the light's square root
    float4 row_b;
};

[[vk::binding(0, 0)]] ConstantBuffer<MovieDisplayParams>   gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                    gSceneIn;
[[vk::binding(2, 0)]] Texture2D<float4>                    gCurve;
#ifdef FILM_MOVIE_HDR
[[vk::binding(3, 0)]] [format("rgba16f")] WTexture2D<float4> gDisplayOut;
#else
[[vk::binding(3, 0)]] [format("rgba8")] WTexture2D<float4> gDisplayOut;
#endif
[[vk::binding(4, 0)]] SamplerState                         gLinearSampler;

float2 curveUV(float light)
{
    float t = sqrt(clamp(light / gParams.row_r.w, 0.0f, 1.0f));
    return float2((t * (gParams.row_g.w - 1.0f) + 0.5f) / gParams.row_g.w, 0.5f);
}

[shader("compute")]
[numthreads(16, 16, 1)]
void movieDisplay(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.size.x || tid.y >= gParams.size.y) return;
    float3 scene = gSceneIn.Load(int3(int2(tid.xy), 0)).xyz;
    float3 light = float3(dot(gParams.row_r.xyz, scene), dot(gParams.row_g.xyz, scene), dot(gParams.row_b.xyz, scene));
    gDisplayOut.Store(tid.xy, float4(gCurve.SampleLevel(gLinearSampler, curveUV(light.x), 0.0f).x,
                                     gCurve.SampleLevel(gLinearSampler, curveUV(light.y), 0.0f).y,
                                     gCurve.SampleLevel(gLinearSampler, curveUV(light.z), 0.0f).z, 1.0f));
}
