// StreamDeliverBakedFrag.slang — film development and delivery for real-time streams, one pass, with
// every function of density or exposure alone read from the tables of StreamBakeCurves and
// StreamBakeDeliver. What stays per pixel is what is spatial: MTF taps, halation, DIR and grain.
//
// Same picture as streamDevelop{Print,Digital,DirectView}{Frag,GrainFrag} to within the tables'
// interpolation. Not for enlarger carriers, bleach-bypass silver grain or display dither.
// Canonical bindings:
//   buffers:  0=Uniform, then GrainCells, GrainAxes (grain builds), GrainLevels (colour grain)
//   textures: 0=Exposure, 1=HaloPyramid, 2=DirBlurred (colour), then Curves, DeliverTable, PackedGrain (grain builds)
//   samplers: 0=LinearClampSampler

#include "common/spectral_math.slang"
#include "common/emulsion_grain.slang"
#include "common/precision.slang"

struct StreamBakedParams {
    float4 inv_size;      // xy = 1 / frame size, zw = inline MTF tap offset in UV
    float4 inline_mtf;    // xyz = share of the blurred taps per layer, w > 0 = on
    float4 halo_weights;   // xyz
    float4 direct_weights; // xyz
    float4 curve_map;     // x, y = table x per log2 exposure and offset, w > 0 = DIR on
    float4 table_scale;   // xyz = (n - 1) / n of the deliver table, w > 0 = the table is stored through deliverTableEncode
    float4 table_bias;    // xyz = 0.5 / n
    float4 dir_map_scale; // xyz = table y per unit of coupler inhibition, per layer
    float4 dir_map_bias;  // xyz
    float4 grain_geom;    // x = grain level entries per level, zw = dither offset in pixels
    float4 grain_mix;     // x = own layer, y = share of the three layers' sum, z, w = packed grain decode
    float4 grain_tile;    // xy = texels from one grain level to the next, in the packed grain
    int4   grain_cells;   // z = cells per row
    uint4  grain_flags;   // x = on, y = 1: draw the density itself, for StreamDeliverMediumFrag
};

[[vk::binding(0, 0)]] ConstantBuffer<StreamBakedParams> gParams;
#ifdef FILM_BAKED_GRAIN
[[vk::binding(1, 0)]] StructuredBuffer<float4>          gGrainCells;
[[vk::binding(2, 0)]] StructuredBuffer<float4>          gGrainAxes;
#ifdef FILM_BAKED_MONO
[[vk::binding(3, 0)]] Texture2D<float4>                 gExposure;
[[vk::binding(4, 0)]] Texture2D<float4>                 gHaloPyramid;
[[vk::binding(5, 0)]] Texture2D<float4>                 gCurves;
[[vk::binding(6, 0)]] Texture3D<float4>                 gDeliver;
[[vk::binding(7, 0)]] Texture2D<float4>                 gGrain;
[[vk::binding(8, 0)]] SamplerState                      gLinearSampler;
#else
[[vk::binding(3, 0)]] StructuredBuffer<float4>          gGrainLevels;
[[vk::binding(4, 0)]] Texture2D<float4>                 gExposure;
[[vk::binding(5, 0)]] Texture2D<float4>                 gHaloPyramid;
[[vk::binding(6, 0)]] Texture2D<float4>                 gDirBlurred;
[[vk::binding(7, 0)]] Texture2D<float4>                 gCurves;
[[vk::binding(8, 0)]] Texture3D<float4>                 gDeliver;
[[vk::binding(9, 0)]] Texture2D<float4>                 gGrain;
[[vk::binding(10, 0)]] SamplerState                     gLinearSampler;
#endif
#else
[[vk::binding(1, 0)]] Texture2D<float4>                 gExposure;
[[vk::binding(2, 0)]] Texture2D<float4>                 gHaloPyramid;
[[vk::binding(3, 0)]] Texture2D<float4>                 gDirBlurred;
[[vk::binding(4, 0)]] Texture2D<float4>                 gCurves;
[[vk::binding(5, 0)]] Texture3D<float4>                 gDeliver;
[[vk::binding(6, 0)]] SamplerState                      gLinearSampler;
#endif

#ifdef FILM_BAKED_GRAIN
// evalEmulsionVoronoiSimplexStream without its sort: the three cells of the triangle a pixel is in,
// and the unit-power weight of each, zero for the cells it does not reach.
struct GrainLattice {
    int2    v[3];
    hfloat3 a;
};

GrainLattice evalGrainLattice(uint2 px)
{
    float2 q = gGrainAxes[px.x].xy + gGrainAxes[px.y].zw;
    int2 qi = int2(q);
    hfloat2 f = hfloat2(q - float2(qi));
    hfloat s = f.x + f.y;
    bool upper = (s >= hfloat(1.0f));

    GrainLattice g;
    g.v[0] = upper ? (qi + int2(1)) : qi;
    g.v[1] = qi + int2(1, 0);
    g.v[2] = qi + int2(0, 1);
    hfloat3 b = upper ? hfloat3(s - hfloat(1.0f), hfloat(1.0f) - f.y, hfloat(1.0f) - f.x)
                      : hfloat3(hfloat(1.0f) - s, f.x, f.y);
    hfloat3 t = max(b - hfloat3(0.318f), hfloat3(0.0f));
    // Scaled so the squares stay inside a half's range; the scale cancels.
    t *= hfloat(1.0f) / max(t.x, max(t.y, t.z));
    hfloat3 w = t * t;
    g.a = w * rsqrt(dot(w, w));
    return g;
}

float4 grainCell(int2 v)
{
    return gGrainCells[uint(v.y * gParams.grain_cells.z + v.x)];
}

hfloat4 grainTexel(float4 cell, float2 px, float2 slice)
{
    float2 p = (abs(cell.w) > 1.5f) ? px.yx : px;
    return hfloat4(gGrain.Load(int3(int2(cell.xy + slice + p * float2(cell.z, sign(cell.w))), 0)));
}

// Where in the packed grain the pixel's density level is, dithered between the two nearest.
float2 grainSlice(uint2 px, float level)
{
    float dither = interleavedGradientBlueNoise(float2(px) + gParams.grain_geom.zw);
    uint k = min(uint(clamp(level, 0.0f, kEmulsionLevelsF - 1.001f) + dither), 15u);
    return float2(uint2(k & 3u, k >> 2u)) * gParams.grain_tile.xy;
}

hfloat3 correctSkew(hfloat3 y, hfloat deficit, hfloat3 skewHalf)
{
    hfloat3 c = clamp(skewHalf * (deficit * hfloat(0.16666667f)), hfloat3(-0.18f), hfloat3(0.18f));
    return (y + c * (y * y - hfloat3(1.0f))) * rsqrt(hfloat3(1.0f) + hfloat(2.0f) * c * c);
}
#endif

[shader("fragment")]
float4 streamDeliverBakedFrag(float4 svPos : SV_Position) : SV_Target0
{
    float2 uv = svPos.xy * gParams.inv_size.xy;
    uint2 px = uint2(svPos.xy);

    // Exposure: the film's own MTF as five taps, then the light scattered in and behind the emulsion.
    hfloat3 e = hfloat3(gExposure.Load(int3(int2(px), 0)).xyz);
    if (gParams.inline_mtf.w > 0.0f) {
        // Quartered before they are added: four exposures near the top of the range overflow a half.
        const hfloat q = hfloat(0.25f);
        float2 o = gParams.inv_size.zw;
        hfloat3 around = hfloat3(gExposure.SampleLevel(gLinearSampler, uv + float2(-o.x, -o.y), 0.0f).xyz) * q
                       + hfloat3(gExposure.SampleLevel(gLinearSampler, uv + float2( o.x, -o.y), 0.0f).xyz) * q
                       + hfloat3(gExposure.SampleLevel(gLinearSampler, uv + float2(-o.x,  o.y), 0.0f).xyz) * q
                       + hfloat3(gExposure.SampleLevel(gLinearSampler, uv + float2( o.x,  o.y), 0.0f).xyz) * q;
        e = lerp(e, around, hfloat3(gParams.inline_mtf.xyz));
    }
    e = hfloat3(max(float3(e) * gParams.direct_weights.xyz
                    + gHaloPyramid.SampleLevel(gLinearSampler, uv, 0.0f).xyz * gParams.halo_weights.xyz,
                    float3(0.0f)));
    float3 x = log2(max(float3(e), float3(1e-6f))) * gParams.curve_map.x + gParams.curve_map.y;

#ifdef FILM_BAKED_MONO
    hfloat4 dev = hfloat4(gCurves.SampleLevel(gLinearSampler, float2(x.x, 0.5f), 0.0f));
    float u = float(dev.x);
    if (gParams.grain_flags.x != 0u) {
        GrainLattice g = evalGrainLattice(px);
        float2 slice = grainSlice(px, float(dev.z));
        hfloat y = hfloat(0.0f);
        for (int i = 0; i < 3; ++i) {
            if (g.a[i] > hfloat(0.0f)) {
                float4 cell = grainCell(g.v[i]);
                float bank = floor(cell.x * (1.0f / 32768.0f) + 0.5f);
                cell.x -= bank * 32768.0f;
                y += g.a[i] * grainTexel(cell, float2(px), slice)[uint(bank)];
            }
        }
        y = y * hfloat(gParams.grain_mix.z) + hfloat(gParams.grain_mix.w) * (g.a.x + g.a.y + g.a.z);
        hfloat deficit = hfloat(1.0f) - dot(g.a * g.a, g.a);
        if (deficit > hfloat(0.02f) && abs(dev.w) > hfloat(0.05f)) {
            y = correctSkew(hfloat3(y), deficit, hfloat3(dev.w)).x;
        }
        u += float(y * dev.y);
    }
    if (gParams.grain_flags.y != 0u) return float4(u, 0.0f, 0.0f, 1.0f);
    float3 coord = float3(u, 0.0f, 0.0f) * gParams.table_scale.xyz + gParams.table_bias.xyz;
#else
    // Film curve with DIR in it: down the table goes the coupler inhibition from around the pixel.
    float3 v = gParams.dir_map_bias.xyz;
    if (gParams.curve_map.w > 0.0f) v += gDirBlurred.SampleLevel(gLinearSampler, uv, 0.0f).xyz * gParams.dir_map_scale.xyz;
    hfloat4 r = hfloat4(gCurves.SampleLevel(gLinearSampler, float2(x.x, v.x), 0.0f));
    hfloat4 g = hfloat4(gCurves.SampleLevel(gLinearSampler, float2(x.y, v.y), 0.0f));
    hfloat4 b = hfloat4(gCurves.SampleLevel(gLinearSampler, float2(x.z, v.z), 0.0f));
    float3 u = float3(r.x, g.x, b.x);
#ifdef FILM_BAKED_GRAIN
    {
        hfloat4 sum = r + g + b;
        float grainLevel = float(sum.z) / max(float(sum.w), 1e-6f);
        uint entry = 2u * uint(min(grainLevel, 15.0f) * gParams.grain_geom.x + 0.5f);
        GrainLattice lat = evalGrainLattice(px);
        float2 slice = grainSlice(px, grainLevel);
        hfloat3 y = hfloat3(0.0f);
        for (int i = 0; i < 3; ++i) {
            if (lat.a[i] > hfloat(0.0f)) y += lat.a[i] * grainTexel(grainCell(lat.v[i]), float2(px), slice).xyz;
        }
        y = y * hfloat(gParams.grain_mix.z) + hfloat3(hfloat(gParams.grain_mix.w) * (lat.a.x + lat.a.y + lat.a.z));
        hfloat deficit = hfloat(1.0f) - dot(lat.a * lat.a, lat.a);
        if (deficit > hfloat(0.02f)) {
            y = correctSkew(y, deficit, hfloat3(gGrainLevels[entry + 1u].xyz));
        }
        y = hfloat(gParams.grain_mix.x) * y + hfloat3(hfloat(gParams.grain_mix.y) * (y.x + y.y + y.z));
        u += float3(y * hfloat3(r.y, g.y, b.y) * hfloat3(gGrainLevels[entry].xyz));
    }
#endif
    if (gParams.grain_flags.y != 0u) return float4(u, 1.0f);
    float3 coord = u * gParams.table_scale.xyz + gParams.table_bias.xyz;
#endif

    float3 c = gDeliver.SampleLevel(gLinearSampler, coord, 0.0f).xyz;
    if (gParams.table_scale.w > 0.0f) c = deliverTableDecode(c);
    return float4(c, 1.0f);
}
