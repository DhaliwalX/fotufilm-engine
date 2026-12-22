// StreamPackGrain.slang — the pitch-convolved grain atlas laid out for streamDeliverBakedFrag.
// The atlas is several texels per pixel, so neighbouring pixels of a grain cell read texels that are
// not neighbours, trilinearly. Here every texel that one cell can read at one sub-pixel phase is one
// contiguous block, a pixel per texel, so a cell reads consecutive texels and needs no filtering.
//
// Each block repeats the tile for `border` texels all round, as far as a cell reaches from its centre.
// Blocks of (tile_w + 2 border) x (tile_h + 2 border) texels, 4 * phases a side: slice k at (k % 4, k / 4), phase inside it.
// Canonical bindings: buffer 0=Uniform; textures 0=Atlas, 1=Out; sampler 0=Repeat

struct PackGrainParams {
    uint  tile_w;
    uint  tile_h;
    uint  phases;
    uint  border;
    float scale;   // stored = value * scale + bias
    float bias;
    float pad1;
    float pad2;
};

[[vk::binding(0, 0)]] ConstantBuffer<PackGrainParams>        gParams;
[[vk::binding(1, 0)]] Texture3D<float4>                      gAtlas;
[[vk::binding(2, 0)]] [format("rgba16f")] WTexture2D<float4> gOut;
[[vk::binding(3, 0)]] SamplerState                           gGrainSampler;

[shader("compute")]
[numthreads(8, 8, 1)]
void streamPackGrain(uint3 tid : SV_DispatchThreadID)
{
    uint2 tile = uint2(gParams.tile_w, gParams.tile_h);
    uint2 padded = tile + uint2(2u * gParams.border);
    uint2 block = tid.xy / padded;
    if (block.x >= 4u * gParams.phases || block.y >= 4u * gParams.phases) return;
    float2 texel = float2(tid.xy - block * padded) - float2(float(gParams.border));
    uint2 slice = block / gParams.phases;
    uint2 phase = block - slice * gParams.phases;
    float2 uv = (texel + (float2(phase) + float2(0.5f)) / float(gParams.phases)) / float2(tile);
    float4 v = gAtlas.SampleLevel(gGrainSampler, float3(uv, (float(slice.y * 4u + slice.x) + 0.5f) * (1.0f / 16.0f)), 0.0f);
    gOut.Store(tid.xy, v * gParams.scale + gParams.bias);
}
