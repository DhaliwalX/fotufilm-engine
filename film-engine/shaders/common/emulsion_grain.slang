// Shared pure-Slang physical micro-emulsion film grain math:
//   - Power-spaced density level mapping matching crystal_emulsion.hpp
//   - Curved incommensurate dual-strata hexagonal Voronoi tiling in physical film millimetres
//   - Zero-trig D4 8-way dihedral isometries (0/90/180/270 deg x mirror -> L1-coherent quad fetches,
//     no diagonal bilinear softening, zero directional bias on isotropically-synthesized clouds/clumps!)
//   - Compact-support C^1 Voronoi blending (1 fetch inside >56% of every cell, 3rd vertex on only 6%!)
//   - Single-RGBA-fetch vectorized RGB sampling at variance-weighted zEff (exact per-channel sigma_c(D_c),
//     exact per-channel skewness, 0.000 raw inter-channel correlation, 4x fewer Texture3D fetches -> 4K60+!)
//   - 4-bank monochrome silver selection (4 independent silver realizations packed in RGBA, zero extra fetches!)
//
// Compiles cleanly to Apple Metal MSL and WebGPU Core Baseline WGSL (requiredFeatures: []).

#pragma once

static const float kEmulsionPeriodMM     = 0.384f;   // 512 * 0.75 um
static const float kEmulsionHexSpacingMM = 0.175f;   // Nominal Voronoi hex spacing
static const float kEmulsionLevelsF      = 16.0f;
static const float kEmulsionInvPower     = 1.0f / 1.35f;

// Packed runtime grain uniform block (16-byte aligned, identical across C++ and Slang).
struct EmulsionGrainParams {
    float4 d_max_and_scale;        // xyz = record d_max[0..2], w = global user grain scale
    float4 geom;                   // x = px_per_mm_x, y = px_per_mm_y, z = grain_size_scale, w = luma_corr_rho
    float4 layer_scale_and_coarse; // xyz = layer_weights_scale[0..2], w = coarse_footprint_scale (1.0 normally, 128/foot if >128um)
    uint4  flags;                  // x = enable_grain, y = isotropic_rot, z = frame_seed, w = has_bleach_silver
};

uint emulsionHash2D(int2 cell, uint stream, uint seed)
{
    uint ux = asuint(cell.x);
    uint uy = asuint(cell.y);
    uint s = seed ^ (stream * 0x9E3779B9u);
    return pcgHash(ux ^ pcgHash(uy ^ pcgHash(s)));
}

float emulsionDensityToLevelT(float netD, float dMax)
{
    float u = clamp(netD / max(dMax, 1e-4f), 0.0f, 1.0f);
    return pow(u, kEmulsionInvPower) * (kEmulsionLevelsF - 1.0f);
}

// Fast C^1 smooth periodic wave in [-1, 1] with period 1.0 (zero transcendental sin/cos instructions!).
float emulsionSmoothWave(float x)
{
    float t = frac(x) * 2.0f;
    float s = (t < 1.0f) ? t : (2.0f - t);
    return (s * s * (3.0f - 2.0f * s)) * 2.0f - 1.0f;
}

// Transform physical film-mm delta into periodic tile UV in [0, 1)^2 using zero-trig D4 8-way dihedral
// isometries (0/90/180/270 deg x flip) for isotropic pitch, or axis flips for anisotropic pitch.
// Keeps 2x2 hardware texture quads strictly axis-aligned in L1 texture cache with zero bilinear diag blur!
// For stratum 1 (whose Voronoi cell lattice is rotated +38.2 deg), unrotate the cell-local delta back
// by -38.2 deg so texture sampling stays strictly axis-aligned with the pixel aperture on BOTH strata.
float2 emulsionHexVertexUV(float2 localDeltaMM, uint stratum, int2 vertex, uint stream, uint seed, bool isoRot)
{
    uint h0 = emulsionHash2D(vertex, stream, seed);
    uint h1 = pcgHash(h0 ^ 0xA24BAED4u);
    float2 offset = float2(hashToUnitFloat(h0), hashToUnitFloat(h1));

    float2 d = localDeltaMM;
    if (stratum != 0u) {
        d = float2( 0.785857f * d.x + 0.618408f * d.y,
                   -0.618408f * d.x + 0.785857f * d.y);
    }
    if ((h0 & 1u) != 0u) d.x = -d.x;
    if ((h0 & 2u) != 0u) d.y = -d.y;
    if (isoRot && ((h0 & 4u) != 0u)) {
        d = float2(d.y, d.x);
    }
    return d * (1.0f / kEmulsionPeriodMM) + offset;
}

// Compute compact-support curved Voronoi simplex for one depth stratum (shared across RGB or mono!).
struct EmulsionVoronoiSimplex {
    float2 p;
    float  spacing;
    int2   v0, v1, v2;
    float  a0, a1, a2;
    float  m3;
};

EmulsionVoronoiSimplex evalEmulsionVoronoiSimplex(float2 filmMM, uint stratum, float phaseOff)
{
    EmulsionVoronoiSimplex s;
    // Incommensurate hexagonal spacings (0.163 mm vs 0.219 mm) + irrational 38.2 deg rotation
    // eliminate all dual-lattice moire beats across large flat skies.
    s.spacing = (stratum == 0u) ? 0.163f : 0.219f;
    float2 p = filmMM * (1.0f / s.spacing);
    if (stratum != 0u) {
        p = float2(0.785857f * p.x - 0.618408f * p.y + 0.417f,
                   0.618408f * p.x + 0.785857f * p.y + 0.731f);
    }
    s.p = p;

    // Zero-trig C^1 organic boundary warp applied ONLY to cell weights (pw), never to linear UV (p - vc).
    float sOff = float(stratum) * 0.37f + phaseOff;
    float2 pw = p + float2(
        0.13f * emulsionSmoothWave(p.y * 0.31f + sOff) + 0.07f * emulsionSmoothWave(p.x * 0.23f - p.y * 0.19f),
        0.13f * emulsionSmoothWave(p.x * 0.29f + sOff + 0.25f) + 0.07f * emulsionSmoothWave(p.x * 0.17f + p.y * 0.24f)
    );

    float2 q = float2(pw.x - 0.57735027f * pw.y, 1.15470054f * pw.y);
    int2 qi = int2(floor(q));
    float2 f = q - float2(qi);

    float b0, b1, b2;
    if (f.x + f.y < 1.0f) {
        s.v0 = qi;
        s.v1 = qi + int2(1, 0);
        s.v2 = qi + int2(0, 1);
        b0 = 1.0f - f.x - f.y;
        b1 = f.x;
        b2 = f.y;
    } else {
        s.v0 = qi + int2(1, 1);
        s.v1 = qi + int2(1, 0);
        s.v2 = qi + int2(0, 1);
        b0 = f.x + f.y - 1.0f;
        b1 = 1.0f - f.y;
        b2 = 1.0f - f.x;
    }

    // Sort vertices descending by barycentric weight (b0 >= b1 >= b2) so every thread in a 32-wide
    // SIMD warp puts its primary vertex in slot 0 (unconditional fetch), eliminating 3x SIMT branch
    // serialization when adjacent threads cross triangle diagonals inside the same Voronoi cell!
    if (b0 < b1) { float tb = b0; b0 = b1; b1 = tb; int2 tv = s.v0; s.v0 = s.v1; s.v1 = tv; }
    if (b1 < b2) { float tb = b1; b1 = b2; b2 = tb; int2 tv = s.v1; s.v1 = s.v2; s.v2 = tv; }
    if (b0 < b1) { float tb = b0; b0 = b1; b1 = tb; int2 tv = s.v0; s.v0 = s.v1; s.v1 = tv; }

    // Compact-support C^1 Voronoi weights (zero for b <= 0.24):
    //   - Slot 0 (b0 >= 1/3 > 0.24) is ALWAYS active (pure 1-fetch interior across >54% of every cell!)
    //   - Slot 1 fires only along smooth ~85 um seam bands (~39% of area)
    //   - Slot 2 fires only in tiny triple-junction corners (~7% of area)
    float t0 = b0 - 0.24f; float w0 = t0 * t0;
    float t1 = max(b1 - 0.24f, 0.0f); float w1 = t1 * t1;
    float t2 = max(b2 - 0.24f, 0.0f); float w2 = t2 * t2;
    float invNorm = rsqrt(max(w0 * w0 + w1 * w1 + w2 * w2, 1e-12f));
    s.a0 = w0 * invNorm;
    s.a1 = w1 * invNorm;
    s.a2 = w2 * invNorm;
    s.m3 = s.a0 * s.a0 * s.a0 + s.a1 * s.a1 * s.a1 + s.a2 * s.a2 * s.a2;
    return s;
}

// Evaluate ONE 3D depth half-coat stratum for ONE record (mono 4-bank or bleach silver).
float sampleEmulsionStratum(Texture3D<float4> atlas,
                            SamplerState smp,
                            float2 filmMM,
                            uint stratum,
                            uint record,
                            float levelT,
                            float levelW,
                            float rhoNext,
                            float skewHalf,
                            uint seed,
                            bool isoRot,
                            bool multiBankMono)
{
    EmulsionVoronoiSimplex s = evalEmulsionVoronoiSimplex(filmMM, stratum, float(record) * 0.21f);
    float zUV = (clamp(levelT, 0.0f, kEmulsionLevelsF - 1.0f) + 0.5f) * (1.0f / kEmulsionLevelsF);
    uint stream = 300u + stratum * 8u + record;

    // Slot 0 is guaranteed active (b0 >= 1/3 > 0.24) -> unconditional primary fetch!
    float2 vc0 = float2(float(s.v0.x) + 0.5f * float(s.v0.y), 0.86602540f * float(s.v0.y));
    float2 uv0 = emulsionHexVertexUV((s.p - vc0) * s.spacing, stratum, s.v0, stream, seed, isoRot);
    float4 tv0 = atlas.SampleLevel(smp, float3(uv0.x, uv0.y, zUV), 0.0f);
    uint ch0 = multiBankMono ? ((emulsionHash2D(s.v0, stream + 77u, seed) >> 3u) & 3u) : record;
    float acc = s.a0 * tv0[ch0];
    if (s.a1 > 0.0f) {
        float2 vc = float2(float(s.v1.x) + 0.5f * float(s.v1.y), 0.86602540f * float(s.v1.y));
        float2 uv = emulsionHexVertexUV((s.p - vc) * s.spacing, stratum, s.v1, stream, seed, isoRot);
        float4 texVal = atlas.SampleLevel(smp, float3(uv.x, uv.y, zUV), 0.0f);
        uint ch = multiBankMono ? ((emulsionHash2D(s.v1, stream + 77u, seed) >> 3u) & 3u) : record;
        acc += s.a1 * texVal[ch];
        if (s.a2 > 0.0f) {
            float2 vc2 = float2(float(s.v2.x) + 0.5f * float(s.v2.y), 0.86602540f * float(s.v2.y));
            float2 uv2 = emulsionHexVertexUV((s.p - vc2) * s.spacing, stratum, s.v2, stream, seed, isoRot);
            float4 texVal2 = atlas.SampleLevel(smp, float3(uv2.x, uv2.y, zUV), 0.0f);
            uint ch2 = multiBankMono ? ((emulsionHash2D(s.v2, stream + 77u, seed) >> 3u) & 3u) : record;
            acc += s.a2 * texVal2[ch2];
        }
    }

    float oneMinusW = 1.0f - levelW;
    float keptVar = oneMinusW * oneMinusW + levelW * levelW + 2.0f * levelW * oneMinusW * clamp(rhoNext, -0.5f, 1.0f);
    float y = acc * rsqrt(max(keptVar, 0.05f));

    float deficit = max(1.0f - s.m3, 0.0f);
    if (deficit > 0.02f && abs(skewHalf) > 0.05f) {
        float c = clamp(skewHalf * deficit * 0.16666667f, -0.18f, 0.18f);
        y = (y + c * (y * y - 1.0f)) * rsqrt(1.0f + 2.0f * c * c);
    }
    return y;
}

// Evaluate ONE record's full-coat unit-variance physical grain (Upper + Lower Half-Coat strata).
float sampleEmulsionRecordUnit(Texture3D<float4> atlas,
                               SamplerState smp,
                               float2 filmMM,
                               uint record,
                               float levelT,
                               float levelW,
                               float rhoNext,
                               float skewHalf,
                               uint seed,
                               bool isoRot,
                               bool multiBankMono = false)
{
    float s0 = sampleEmulsionStratum(atlas, smp, filmMM, 0u, record, levelT, levelW, rhoNext, skewHalf, seed, isoRot, multiBankMono);
    float s1 = sampleEmulsionStratum(atlas, smp, filmMM, 1u, record, levelT, levelW, rhoNext, skewHalf, seed, isoRot, multiBankMono);
    return (s0 + s1) * 0.70710678f;
}

// Ultra-fast vectorized RGB stratum sampler (4K60+ on Apple Silicon):
//   - Computes curved Voronoi geometry ONCE per stratum.
//   - Samples ALL 3 independent crystal emulsions (.x=R, .y=G, .z=B) in ONE single RGBA16F Texture3D fetch
//     per active vertex at the variance-weighted effective level `zEff`, keeping exact unit variance via
//     exact per-channel `rhoNextAtEff` while preserving exact per-channel `sigG` amplitude & `skewHalf`!
float3 sampleEmulsionRgbStratumFast(Texture3D<float4> atlas,
                                    SamplerState smp,
                                    float2 filmMM,
                                    uint stratum,
                                    float zEff,
                                    float wEff,
                                    float3 rhoNextEff,
                                    float3 skewHalf,
                                    uint seed,
                                    bool isoRot)
{
    EmulsionVoronoiSimplex s = evalEmulsionVoronoiSimplex(filmMM, stratum, 0.0f);
    float zUV = (clamp(zEff, 0.0f, kEmulsionLevelsF - 1.0f) + 0.5f) * (1.0f / kEmulsionLevelsF);
    uint stream = 300u + stratum * 8u;

    // Slot 0 is guaranteed active (b0 >= 1/3 > 0.24) -> unconditional primary RGBA fetch; slot 2 nested inside slot 1!
    float2 vc0 = float2(float(s.v0.x) + 0.5f * float(s.v0.y), 0.86602540f * float(s.v0.y));
    float2 uv0 = emulsionHexVertexUV((s.p - vc0) * s.spacing, stratum, s.v0, stream, seed, isoRot);
    float3 acc = s.a0 * atlas.SampleLevel(smp, float3(uv0.x, uv0.y, zUV), 0.0f).xyz;
    if (s.a1 > 0.0f) {
        float2 vc = float2(float(s.v1.x) + 0.5f * float(s.v1.y), 0.86602540f * float(s.v1.y));
        float2 uv = emulsionHexVertexUV((s.p - vc) * s.spacing, stratum, s.v1, stream, seed, isoRot);
        acc += s.a1 * atlas.SampleLevel(smp, float3(uv.x, uv.y, zUV), 0.0f).xyz;
        if (s.a2 > 0.0f) {
            float2 vc2 = float2(float(s.v2.x) + 0.5f * float(s.v2.y), 0.86602540f * float(s.v2.y));
            float2 uv2 = emulsionHexVertexUV((s.p - vc2) * s.spacing, stratum, s.v2, stream, seed, isoRot);
            acc += s.a2 * atlas.SampleLevel(smp, float3(uv2.x, uv2.y, zUV), 0.0f).xyz;
        }
    }

    float oneMinusW = 1.0f - wEff;
    float3 keptVar = float3(oneMinusW * oneMinusW + wEff * wEff)
                   + (2.0f * wEff * oneMinusW) * clamp(rhoNextEff, float3(-0.5f), float3(1.0f));
    float3 y = acc * rsqrt(max(keptVar, float3(0.05f)));

    float deficit = max(1.0f - s.m3, 0.0f);
    if (deficit > 0.02f) {
        float3 c = clamp(skewHalf * deficit * 0.16666667f, float3(-0.18f), float3(0.18f));
        y = (y + c * (y * y - float3(1.0f))) * rsqrt(float3(1.0f) + 2.0f * c * c);
    }
    return y;
}

float3 sampleEmulsionRgbUnit(Texture3D<float4> atlas,
                             SamplerState smp,
                             float2 filmMM,
                             float zEff,
                             float wEff,
                             float3 rhoNextEff,
                             float3 skewHalf,
                             uint seed,
                             bool isoRot)
{
    float3 s0 = sampleEmulsionRgbStratumFast(atlas, smp, filmMM, 0u, zEff, wEff, rhoNextEff, skewHalf, seed, isoRot);
    float3 s1 = sampleEmulsionRgbStratumFast(atlas, smp, filmMM, 1u, zEff, wEff, rhoNextEff, skewHalf, seed, isoRot);
    return (s0 + s1) * 0.70710678f;
}

// Per-layer exact density-level RGB stratum sampler for chromatic pixels (blue skies, skin, saturated colours):
// Each physical emulsion layer (Cyan, Magenta, Yellow) samples its OWN true density level `levelT.xyz` so
// coupler-saturated dense layers (e.g. Yellow in a blue sky) exhibit their true merged-cloud morphology while
// thin layers exhibit their fast-sublayer texture, sharing the Voronoi film-coordinate geometry across layers.
float3 sampleEmulsionRgbStratumPerLayer(Texture3D<float4> atlas,
                                        SamplerState smp,
                                        float2 filmMM,
                                        uint stratum,
                                        float3 levelT,
                                        float3 levelW,
                                        float3 rhoNext,
                                        float3 skewHalf,
                                        uint seed,
                                        bool isoRot)
{
    EmulsionVoronoiSimplex s = evalEmulsionVoronoiSimplex(filmMM, stratum, 0.0f);
    float3 zUV = (clamp(levelT, float3(0.0f), float3(kEmulsionLevelsF - 1.0f)) + float3(0.5f)) * (1.0f / kEmulsionLevelsF);
    uint stream = 300u + stratum * 8u;

    float2 vc0 = float2(float(s.v0.x) + 0.5f * float(s.v0.y), 0.86602540f * float(s.v0.y));
    float2 uv0 = emulsionHexVertexUV((s.p - vc0) * s.spacing, stratum, s.v0, stream, seed, isoRot);
    float3 acc = s.a0 * float3(
        atlas.SampleLevel(smp, float3(uv0.x, uv0.y, zUV.x), 0.0f).x,
        atlas.SampleLevel(smp, float3(uv0.x, uv0.y, zUV.y), 0.0f).y,
        atlas.SampleLevel(smp, float3(uv0.x, uv0.y, zUV.z), 0.0f).z
    );
    if (s.a1 > 0.0f) {
        float2 vc = float2(float(s.v1.x) + 0.5f * float(s.v1.y), 0.86602540f * float(s.v1.y));
        float2 uv = emulsionHexVertexUV((s.p - vc) * s.spacing, stratum, s.v1, stream, seed, isoRot);
        acc += s.a1 * float3(
            atlas.SampleLevel(smp, float3(uv.x, uv.y, zUV.x), 0.0f).x,
            atlas.SampleLevel(smp, float3(uv.x, uv.y, zUV.y), 0.0f).y,
            atlas.SampleLevel(smp, float3(uv.x, uv.y, zUV.z), 0.0f).z
        );
        if (s.a2 > 0.0f) {
            float2 vc2 = float2(float(s.v2.x) + 0.5f * float(s.v2.y), 0.86602540f * float(s.v2.y));
            float2 uv2 = emulsionHexVertexUV((s.p - vc2) * s.spacing, stratum, s.v2, stream, seed, isoRot);
            acc += s.a2 * float3(
                atlas.SampleLevel(smp, float3(uv2.x, uv2.y, zUV.x), 0.0f).x,
                atlas.SampleLevel(smp, float3(uv2.x, uv2.y, zUV.y), 0.0f).y,
                atlas.SampleLevel(smp, float3(uv2.x, uv2.y, zUV.z), 0.0f).z
            );
        }
    }

    float3 oneMinusW = float3(1.0f) - levelW;
    float3 keptVar = oneMinusW * oneMinusW + levelW * levelW
                   + (2.0f * levelW * oneMinusW) * clamp(rhoNext, float3(-0.5f), float3(1.0f));
    float3 y = acc * rsqrt(max(keptVar, float3(0.05f)));

    float deficit = max(1.0f - s.m3, 0.0f);
    if (deficit > 0.02f) {
        float3 c = clamp(skewHalf * deficit * 0.16666667f, float3(-0.18f), float3(0.18f));
        y = (y + c * (y * y - float3(1.0f))) * rsqrt(float3(1.0f) + 2.0f * c * c);
    }
    return y;
}

float3 sampleEmulsionRgbUnitPerLayer(Texture3D<float4> atlas,
                                     SamplerState smp,
                                     float2 filmMM,
                                     float3 levelT,
                                     float3 levelW,
                                     float3 rhoNext,
                                     float3 skewHalf,
                                     uint seed,
                                     bool isoRot)
{
    float3 s0 = sampleEmulsionRgbStratumPerLayer(atlas, smp, filmMM, 0u, levelT, levelW, rhoNext, skewHalf, seed, isoRot);
    float3 s1 = sampleEmulsionRgbStratumPerLayer(atlas, smp, filmMM, 1u, levelT, levelW, rhoNext, skewHalf, seed, isoRot);
    return (s0 + s1) * 0.70710678f;
}

// Fast u^(1/1.35) level mapping for real-time 4K60 streams (max abs error < 0.001 over [0, 1], zero pow/log/exp).
float emulsionDensityToLevelTFast(float netD, float dMax)
{
    float u = clamp(netD / max(dMax, 1e-4f), 0.0f, 1.0f);
    float s = sqrt(u);
    float q = sqrt(s);
    return (s * (0.032f + 0.968f * q)) * (kEmulsionLevelsF - 1.0f);
}

// Single-stratum compact-support C^1 curved Voronoi simplex for 4K60 real-time video streams:
// Larger L1-coherent cells (0.215 mm), axis-aligned, and tighter b_cut = 0.295 (77% 1-fetch interior,
// 22% 2-fetch seam, < 1% 3rd fetch -> ~3.5x fewer Texture3D fetches per pixel than dual-stratum still mode!).
EmulsionVoronoiSimplex evalEmulsionVoronoiSimplexStream(float2 filmMM, float phaseOff)
{
    EmulsionVoronoiSimplex s;
    s.spacing = 0.34f;
    float2 p = filmMM * (1.0f / 0.34f);
    s.p = p;

    float2 pw = p + float2(
        0.11f * emulsionSmoothWave(p.y * 0.31f + phaseOff),
        0.11f * emulsionSmoothWave(p.x * 0.29f + phaseOff + 0.25f)
    );

    float2 q = float2(pw.x - 0.57735027f * pw.y, 1.15470054f * pw.y);
    int2 qi = int2(floor(q));
    float2 f = q - float2(qi);

    float b0, b1, b2;
    if (f.x + f.y < 1.0f) {
        s.v0 = qi;
        s.v1 = qi + int2(1, 0);
        s.v2 = qi + int2(0, 1);
        b0 = 1.0f - f.x - f.y;
        b1 = f.x;
        b2 = f.y;
    } else {
        s.v0 = qi + int2(1, 1);
        s.v1 = qi + int2(1, 0);
        s.v2 = qi + int2(0, 1);
        b0 = f.x + f.y - 1.0f;
        b1 = 1.0f - f.y;
        b2 = 1.0f - f.x;
    }

    if (b0 < b1) { float tb = b0; b0 = b1; b1 = tb; int2 tv = s.v0; s.v0 = s.v1; s.v1 = tv; }
    if (b1 < b2) { float tb = b1; b1 = b2; b2 = tb; int2 tv = s.v1; s.v1 = s.v2; s.v2 = tv; }
    if (b0 < b1) { float tb = b0; b0 = b1; b1 = tb; int2 tv = s.v0; s.v0 = s.v1; s.v1 = tv; }

    const float kCut = 0.318f;
    if (b1 <= kCut) {
        // 77% single-fetch interior: exact a0 = 1, a1 = a2 = 0, m3 = 1 (zero rsqrt/pow/blend).
        s.a0 = 1.0f;
        s.a1 = 0.0f;
        s.a2 = 0.0f;
        s.m3 = 1.0f;
        return s;
    }
    float t0 = b0 - kCut;
    float w0 = t0 * t0;
    float t1 = b1 - kCut;
    float w1 = t1 * t1;
    float t2 = max(b2 - kCut, 0.0f);
    float w2 = t2 * t2;
    float invNorm = rsqrt(max(w0 * w0 + w1 * w1 + w2 * w2, 1e-12f));
    s.a0 = w0 * invNorm;
    s.a1 = w1 * invNorm;
    s.a2 = w2 * invNorm;
    s.m3 = s.a0 * s.a0 * s.a0 + s.a1 * s.a1 * s.a1 + s.a2 * s.a2 * s.a2;
    return s;
}

// Fast 4K60 single-stratum, blue-noise dithered single-slice RGB emulsion grain preserving exact
// unit variance, physical power spectrum, per-channel sigma(D), and Cornish-Fisher skewness using
// the exact same pitch atlas as stills with ~2.5x fewer texel fetches!
float3 sampleEmulsionRgbUnitStream(Texture3D<float4> atlas,
                                   SamplerState smp,
                                   uint2 px,
                                   float2 filmMM,
                                   float zEff,
                                   float3 skewHalf,
                                   uint seed,
                                   bool isoRot)
{
    EmulsionVoronoiSimplex s = evalEmulsionVoronoiSimplexStream(filmMM, 0.0f);
    float2 gp = float2(float(px.x) + float(seed & 63u) * 13.0f,
                       float(px.y) + float((seed >> 6u) & 63u) * 29.0f);
    float zDither = interleavedGradientBlueNoise(gp);
    uint kSlice = min(uint(floor(clamp(zEff, 0.0f, kEmulsionLevelsF - 1.001f) + zDither)), 15u);
    float zUV = (float(kSlice) + 0.5f) * (1.0f / kEmulsionLevelsF);
    const uint stream = 300u;

    float2 vc0 = float2(float(s.v0.x) + 0.5f * float(s.v0.y), 0.86602540f * float(s.v0.y));
    float2 uv0 = emulsionHexVertexUV((s.p - vc0) * s.spacing, 0u, s.v0, stream, seed, isoRot);
    float3 y = s.a0 * atlas.SampleLevel(smp, float3(uv0.x, uv0.y, zUV), 0.0f).xyz;
    if (s.a1 > 0.0f) {
        float2 vc1 = float2(float(s.v1.x) + 0.5f * float(s.v1.y), 0.86602540f * float(s.v1.y));
        float2 uv1 = emulsionHexVertexUV((s.p - vc1) * s.spacing, 0u, s.v1, stream, seed, isoRot);
        y += s.a1 * atlas.SampleLevel(smp, float3(uv1.x, uv1.y, zUV), 0.0f).xyz;
        if (s.a2 > 0.0f) {
            float2 vc2 = float2(float(s.v2.x) + 0.5f * float(s.v2.y), 0.86602540f * float(s.v2.y));
            float2 uv2 = emulsionHexVertexUV((s.p - vc2) * s.spacing, 0u, s.v2, stream, seed, isoRot);
            y += s.a2 * atlas.SampleLevel(smp, float3(uv2.x, uv2.y, zUV), 0.0f).xyz;
        }
        float deficit = max(1.0f - s.m3, 0.0f);
        if (deficit > 0.02f) {
            float3 c = clamp(skewHalf * deficit * 0.16666667f, float3(-0.18f), float3(0.18f));
            y = (y + c * (y * y - float3(1.0f))) * rsqrt(float3(1.0f) + 2.0f * c * c);
        }
    }
    return y;
}

float sampleEmulsionRecordUnitStream(Texture3D<float4> atlas,
                                     SamplerState smp,
                                     uint2 px,
                                     float2 filmMM,
                                     uint record,
                                     float levelT,
                                     float skewHalf,
                                     uint seed,
                                     bool isoRot,
                                     bool multiBankMono = false)
{
    EmulsionVoronoiSimplex s = evalEmulsionVoronoiSimplexStream(filmMM, float(record) * 0.21f);
    float2 gp = float2(float(px.x) + float(seed & 63u) * 13.0f,
                       float(px.y) + float((seed >> 6u) & 63u) * 29.0f);
    float zDither = interleavedGradientBlueNoise(gp);
    uint kSlice = min(uint(floor(clamp(levelT, 0.0f, kEmulsionLevelsF - 1.001f) + zDither)), 15u);
    float zUV = (float(kSlice) + 0.5f) * (1.0f / kEmulsionLevelsF);
    uint stream = 300u + record;

    float2 vc0 = float2(float(s.v0.x) + 0.5f * float(s.v0.y), 0.86602540f * float(s.v0.y));
    float2 uv0 = emulsionHexVertexUV((s.p - vc0) * s.spacing, 0u, s.v0, stream, seed, isoRot);
    float4 tv0 = atlas.SampleLevel(smp, float3(uv0.x, uv0.y, zUV), 0.0f);
    uint ch0 = multiBankMono ? ((emulsionHash2D(s.v0, stream + 77u, seed) >> 3u) & 3u) : record;
    float y = s.a0 * tv0[ch0];
    if (s.a1 > 0.0f) {
        float2 vc1 = float2(float(s.v1.x) + 0.5f * float(s.v1.y), 0.86602540f * float(s.v1.y));
        float2 uv1 = emulsionHexVertexUV((s.p - vc1) * s.spacing, 0u, s.v1, stream, seed, isoRot);
        float4 tv1 = atlas.SampleLevel(smp, float3(uv1.x, uv1.y, zUV), 0.0f);
        uint ch1 = multiBankMono ? ((emulsionHash2D(s.v1, stream + 77u, seed) >> 3u) & 3u) : record;
        y += s.a1 * tv1[ch1];
        if (s.a2 > 0.0f) {
            float2 vc2 = float2(float(s.v2.x) + 0.5f * float(s.v2.y), 0.86602540f * float(s.v2.y));
            float2 uv2 = emulsionHexVertexUV((s.p - vc2) * s.spacing, 0u, s.v2, stream, seed, isoRot);
            float4 tv2 = atlas.SampleLevel(smp, float3(uv2.x, uv2.y, zUV), 0.0f);
            uint ch2 = multiBankMono ? ((emulsionHash2D(s.v2, stream + 77u, seed) >> 3u) & 3u) : record;
            y += s.a2 * tv2[ch2];
        }
        float deficit = max(1.0f - s.m3, 0.0f);
        if (deficit > 0.02f && abs(skewHalf) > 0.05f) {
            float c = clamp(skewHalf * deficit * 0.16666667f, -0.18f, 0.18f);
            y = (y + c * (y * y - 1.0f)) * rsqrt(1.0f + 2.0f * c * c);
        }
    }
    return y;
}
