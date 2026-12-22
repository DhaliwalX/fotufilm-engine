// StreamBakeCurves.slang — the per-layer functions of one variable that streamDeliverBakedFrag needs,
// as rows of one small filterable texture. Rebuilt only when the film's curves or the grain change.
//
// Colour, one block of dir_rows rows per layer c; x = log10 exposure over [logh_min, logh_max], y =
// coupler inhibition from around the pixel over [dir_lo, dir_lo + dir_range]:
//   x = net density / density range of the table, y = grain sigma in the same unit,
//   z = grain level * weight, w = weight, all at the exposure DIR leaves the layer with
// Monochrome, x = log10 exposure:
//   row  0     x = net density / range, y = grain sigma, z = grain level, w = half skewness
// FILM_BAKE_GRAIN_LEVELS, a buffer over effective grain level [0, 15], two entries a step:
//   1 / RMS kept at the 48 um aperture per layer, then half skewness per layer
//
// Canonical bindings: buffers 0=Uniform, 1=FilmHd, 2=GrainTable; texture 0=Out (rgba16f).
// For the levels: buffers 0=Uniform, 1=GrainTable, 2=Out

#include "common/spectral_math.slang"
#include "common/stream_develop.slang"

struct BakeCurvesParams {
    uint   width;
    uint   curve_n;
    uint   is_mono;
    uint   has_grain;
    float  logh_min;
    float  logh_max;
    float  grain_scale;       // user scale * coarse footprint scale
    float  rho;               // colour correlation the grain mix adds, 0 = leave the RMS as measured
    float4 table_d_max;       // density range of the deliver table
    float4 grain_d_max;
    float4 layer_scale;
    float4 dir_lo;            // xyz per layer, w = rows per layer
    float4 dir_range;         // xyz per layer, w = 1 with DIR on
};

[[vk::binding(0, 0)]] ConstantBuffer<BakeCurvesParams>       gParams;
#ifdef FILM_BAKE_GRAIN_LEVELS
[[vk::binding(1, 0)]] StructuredBuffer<float4>               gGrainTable;
[[vk::binding(2, 0)]] RWStructuredBuffer<float4>             gOut;
#else
[[vk::binding(1, 0)]] StructuredBuffer<float4>               gFilmHd;
[[vk::binding(2, 0)]] StructuredBuffer<float4>               gGrainTable;
[[vk::binding(3, 0)]] [format("rgba16f")] WTexture2D<float4> gOut;
#endif

// Table entry (sigma, _, half skewness, RMS kept at 48 um); an unmeasured RMS counts as 1.
float4 grainEntry(uint rec, uint k)
{
    float4 e = gGrainTable[rec * 16u + k];
    if (gParams.is_mono == 0u && e.w <= 1e-5f) e.w = 1.0f;
    return e;
}

#ifdef FILM_BAKE_GRAIN_LEVELS
[shader("compute")]
[numthreads(64, 1, 1)]
void streamBakeGrainLevels(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width) return;
    float z = float(tid.x) / float(gParams.width - 1u) * 15.0f;
    uint k = min(uint(floor(z)), 14u);
    float w = clamp(z - float(k), 0.0f, 1.0f);
    float4 r0 = grainEntry(0u, k), r1 = grainEntry(0u, k + 1u);
    float4 g0 = grainEntry(1u, k), g1 = grainEntry(1u, k + 1u);
    float4 b0 = grainEntry(2u, k), b1 = grainEntry(2u, k + 1u);
    float3 r = lerp(float3(r0.w, g0.w, b0.w), float3(r1.w, g1.w, b1.w), float3(w));
    float rho = clamp(gParams.rho, 0.0f, 0.999f);
    if (rho > 1e-4f) {
        // RMS after streamDeliverBakedFrag mixes the layers (see evalStreamDevelopColor).
        float a = sqrt(max(1.0f - rho, 0.0f));
        float b = sqrt(1.0f + 2.0f * rho) - a;
        float self = a + b * 0.33333334f;
        float other = b * 0.33333334f;
        float3 c48 = lerp(gGrainTable[64u + k].xyz, gGrainTable[64u + k + 1u].xyz, float3(w));
        float3 r2 = r * r;
        float covRG = c48.x * r.x * r.y;
        float covGB = c48.y * r.y * r.z;
        float covRB = c48.z * r.x * r.z;
        r = sqrt(max(float3(
            self * self * r2.x + other * other * (r2.y + r2.z + 2.0f * covGB) + 2.0f * self * other * (covRG + covRB),
            self * self * r2.y + other * other * (r2.x + r2.z + 2.0f * covRB) + 2.0f * self * other * (covRG + covGB),
            self * self * r2.z + other * other * (r2.x + r2.y + 2.0f * covRG) + 2.0f * self * other * (covGB + covRB)),
            float3(1e-8f)));
    }
    float3 invRms = float3(1.0f) / max(r, float3(1e-3f));
    float3 skew = lerp(float3(r0.z, g0.z, b0.z), float3(r1.z, g1.z, b1.z), float3(w));
    gOut[2u * tid.x]      = float4(invRms, 0.0f);
    gOut[2u * tid.x + 1u] = float4(skew, 0.0f);
}
#else
[shader("compute")]
[numthreads(64, 1, 1)]
void streamBakeCurves(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width) return;
    float logH = lerp(gParams.logh_min, gParams.logh_max, float(tid.x) / float(gParams.width - 1u));
    uint layer = 0u;
    if (gParams.is_mono == 0u) {
        uint rows = uint(gParams.dir_lo.w);
        layer = tid.y / rows;
        if (layer > 2u) return;
        if (gParams.dir_range.w > 0.0f) {
            // DIR: couplers released around the pixel hold it back, measured against an even field.
            float around = gParams.dir_lo[layer] + gParams.dir_range[layer] * float(tid.y - layer * rows) / float(rows - 1u);
            float even = evalStreamCurveTable(gFilmHd, gParams.curve_n, float3(logH), gParams.logh_min, gParams.logh_max, gParams.curve_n)[layer];
            logH += even - around;
        }
    }
    float d = evalStreamCurveTable(gFilmHd, 0u, float3(logH), gParams.logh_min, gParams.logh_max, gParams.curve_n)[layer];
    float invRange = 1.0f / max(gParams.table_d_max[layer], 1e-4f);
    float4 v = float4(d * invRange, 0.0f, 0.0f, 0.0f);
    if (gParams.has_grain != 0u) {
        float t = emulsionDensityToLevelTFast(d, gParams.grain_d_max[layer]);
        uint k = min(uint(floor(t)), 14u);
        float w = clamp(t - float(k), 0.0f, 1.0f);
        float4 a = grainEntry(layer, k);
        float4 b = grainEntry(layer, k + 1u);
        float sigma = lerp(a.x, b.x, w);
        float amp = gParams.grain_scale * gParams.layer_scale[layer] * invRange;
        if (gParams.is_mono != 0u) {
            v.yzw = float3(sigma * amp, t, lerp(a.z, b.z, w));
        } else {
            float weight = sigma * gParams.layer_scale[layer];
            v.yzw = float3(lerp(a.x * a.w, b.x * b.w, w) * amp, t * weight, weight);
        }
    }
    gOut.Store(tid.xy, v);
}
#endif
