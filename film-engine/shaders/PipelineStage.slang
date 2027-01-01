// PipelineStage.slang — The cuts of a split pipeline: the developed negative leaving the engine as optical
// density, coming back in as it left, and the film's texture laid over the frame it was developed from.
//
// Density travels as base-10 optical density of the red-, green- and blue-sensitive records, base included,
// in float RGB. It has no colour space. A silver film repeats its one record. The engine's own DevelopedFilm
// holds density over the base on the lattice of packDensityUint16, which every value it writes lands on again.
//
// Canonical bindings:
//   stageDensityIn*:       buffer 0=Uniform; textures 0=Interchange, 1=DevelopedOut (rgba16ui or r32f)
//   stageDensityOut*Frag:  buffer 0=Uniform; textures 0=Developed
//   stageTexture*Frag:     buffer 0=Uniform; textures 0=Developed, 1=DevelopedFlat, 2=Scene

#include "common/spectral_math.slang"

struct PipelineStageParams {
    uint   width;
    uint   height;
    float  carry_sign;     // +1 for a negative, whose denser patch prints lighter; -1 for a positive
    float  bleach_bypass;  // silver a colour film keeps, as the develop leaves it in the fourth channel
    float4 base_density;
};

[[vk::binding(0, 0)]] ConstantBuffer<PipelineStageParams> gParams;

#ifdef FILM_STAGE_MONO
#define DEVELOPED_TEXEL float
float3 developedDensity(float texel) { return float3(texel); }
#else
#define DEVELOPED_TEXEL uint4
float3 developedDensity(uint4 texel) { return unpackDensityUint16(texel).xyz; }
#endif

#if defined(FILM_STAGE_DENSITY_IN)

[[vk::binding(1, 0)]] Texture2D<float4> gInterchange;
#ifdef FILM_STAGE_MONO
[[vk::binding(2, 0)]] [format("r32f")] WTexture2D<float> gDevelopedOut;
#else
[[vk::binding(2, 0)]] [format("rgba16ui")] WTexture2D<uint4> gDevelopedOut;
#endif

[shader("compute")]
[numthreads(16, 16, 1)]
void stageDensityIn(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;
    float3 d = gInterchange.Load(int3(int2(tid.xy), 0)).xyz - gParams.base_density.xyz;
#ifdef FILM_STAGE_MONO
    gDevelopedOut.Store(tid.xy, d.x);
#else
    float silver = max(0.0f, gParams.bleach_bypass * dot(d, float3(0.2126f, 0.7152f, 0.0722f)));
    gDevelopedOut.Store(tid.xy, packDensityUint16(float4(d, silver)));
#endif
}

#elif defined(FILM_STAGE_TEXTURE)

[[vk::binding(1, 0)]] Texture2D<DEVELOPED_TEXEL> gDeveloped;
[[vk::binding(2, 0)]] Texture2D<DEVELOPED_TEXEL> gDevelopedFlat;
[[vk::binding(3, 0)]] Texture2D<float4>          gScene;

// What two developments of the frame differ by, one with the film's spatial stages and one without, carried
// onto the frame as the light a negative of that density difference passes. The print's contrast is colour
// and is left out, so the texture arrives at the negative's own amplitude.
[shader("fragment")]
float4 stageTextureFrag(float4 svPos : SV_Position) : SV_Target0
{
    int3 px = int3(int2(svPos.xy), 0);
    float3 difference = developedDensity(gDeveloped.Load(px)) - developedDensity(gDevelopedFlat.Load(px));
    float4 scene = gScene.Load(px);
    return float4(scene.xyz * exp(gParams.carry_sign * 2.3025851f * difference), scene.w);
}

#else

[[vk::binding(1, 0)]] Texture2D<DEVELOPED_TEXEL> gDeveloped;

[shader("fragment")]
float4 stageDensityOutFrag(float4 svPos : SV_Position) : SV_Target0
{
    int3 px = int3(int2(svPos.xy), 0);
    return float4(developedDensity(gDeveloped.Load(px)) + gParams.base_density.xyz, 1.0f);
}

#endif
