// EmulsionSynthesizeSilver.slang — First-principles GPU shared-coat metallic silver clump synthesizer!
// Synthesizes multi-scale, jagged 3-lobe filamentary Boolean silver clumps across 4 speed sublayers
// sharing ONE opaque metallic silver gelatin half-coat (`shared_cap`), accurately capturing:
//   - 3D vertical overlap & Callier scattering clump scale (`grain_clump_radius_mm`: ~8 um Tri-X/HP5+, ~5 um T-Max 100)
//   - Positive density skew in sparse shadows (isolated opaque clumps print as bright speckles)
//   - Negative density skew in dense highlights (clear interstitial pinholes between overlapping clumps
//     let light through the negative and print as dark charcoal clumps!)
//   - Adaptive 1-sample fast path for resolved coarse clumps + exact 2x2 sub-sample Beer-Lambert averaging
//     for fine sublayers so even fine tabular T-grain never aliases.
//
// Canonical bindings: buffer(0) Uniform, texture(0) WTexture2D<float4> gTransOut.

#include "common/spectral_math.slang"

struct EmulsionSilverSublayerParams {
    uint   active;
    uint   cells;
    float  cell_size_texels;
    float  sigma_texels;       // Per-lobe Gaussian sigma in base texels (0.75 um)
    float  edge;               // Peak demand / capacity (12.0 for opaque silver)
    float  capacity;           // Shared half-coat metallic silver ceiling (~0.68 * D_max)
    float  ecc_max;            // Area-preserving organic filament aspect ratio bound (~1.24..1.38)
    float  frac_a;             // Forming fraction at level A
    float  frac_b;             // Forming fraction at level B
    float  lobe_offset_texels; // 3-lobe irregular cluster spread in base texels
    float  pad1;
    float  pad2;
    float4 thresholds[8];      // 32 exact Poisson CDF thresholds
};

struct EmulsionSilverParams {
    uint   tile_side;          // 512
    uint   record_index;       // 0 (mono) or 3 (bleach-bypass silver)
    uint   seed;
    float  mottle_amp;
    float  mottle_cycles;
    float  shared_cap;         // Shared half-coat silver D_max across all 4 sublayers
    float  pad1;
    float  pad2;
    EmulsionSilverSublayerParams sub[4];
};

[[vk::binding(0, 0)]] ConstantBuffer<EmulsionSilverParams>  gParams;
[[vk::binding(1, 0)]] [format("rgba32f")] WTexture2D<float4> gTransOut;

int wrapSilver(int v, int period)
{
    int r = v % period;
    return (r < 0) ? (r + period) : r;
}

float silverMottleCorner(int2 c, uint sBase)
{
    uint h = pcgHash(uint(c.x) ^ pcgHash(uint(c.y) ^ sBase));
    return hashToGauss2(h ^ 0x13579BDFu, h ^ 0x2468ACE0u).x;
}

float silverMottleOctave(float2 p, int n, uint sBase)
{
    int2 i0 = int2(floor(p));
    float2 f = p - float2(i0);
    float2 u = f * f * f * (f * (f * 6.0f - 15.0f) + 10.0f);
    int2 c0 = int2(wrapSilver(i0.x, n), wrapSilver(i0.y, n));
    int2 c1 = int2(wrapSilver(i0.x + 1, n), wrapSilver(i0.y + 1, n));

    float v00 = silverMottleCorner(int2(c0.x, c0.y), sBase);
    float v10 = silverMottleCorner(int2(c1.x, c0.y), sBase);
    float v01 = silverMottleCorner(int2(c0.x, c1.y), sBase);
    float v11 = silverMottleCorner(int2(c1.x, c1.y), sBase);
    return lerp(lerp(v00, v10, u.x), lerp(v01, v11, u.x), u.y) * 1.67f;
}

float evalSilverMottle(uint2 g, float cycles, uint seed, uint record)
{
    int n0 = max(int(round(cycles)), 3);
    int n1 = max(n0 * 2, 6);
    float2 uv = (float2(g) + float2(0.5f)) * (1.0f / float(gParams.tile_side));
    uint s0 = seed ^ ((750u + record) * 0x9E3779B9u);
    uint s1 = seed ^ ((787u + record) * 0x85EBCA6Bu);
    float m0 = silverMottleOctave(uv * float(n0), n0, s0);
    float m1 = silverMottleOctave(uv * float(n1) + float2(0.41f, 0.59f), n1, s1);
    return 0.78f * m0 + 0.6258f * m1;
}

[shader("compute")]
[numthreads(16, 16, 1)]
void emulsionSynthesizeSilver(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.tile_side || tid.y >= gParams.tile_side) return;

    float2 centerPos = float2(float(tid.x) + 0.5f, float(tid.y) + 0.5f);
    float2 subPos[4] = {
        float2(float(tid.x) + 0.25f, float(tid.y) + 0.25f),
        float2(float(tid.x) + 0.75f, float(tid.y) + 0.25f),
        float2(float(tid.x) + 0.25f, float(tid.y) + 0.75f),
        float2(float(tid.x) + 0.75f, float(tid.y) + 0.75f)
    };

    // 3D Multi-Depth Stacked Silver Optical Density across 4 physical depth strata:
    // Each stratum saturates softly at its own metallic silver ceiling `sub[b].capacity`
    // and strata stack additively in optical density (transmittance multiplies through the
    // 10-15 um gelatin depth -> organic multi-level silver grain with natural kurtosis!).
    float dTotalA[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float dTotalB[4] = {0.0f, 0.0f, 0.0f, 0.0f};

    float mottleMult = 1.0f;
    if (gParams.mottle_amp > 1e-4f) {
        float mot = evalSilverMottle(tid.xy, gParams.mottle_cycles, gParams.seed, gParams.record_index);
        float amp = min(gParams.mottle_amp, 0.45f);
        mottleMult = exp(clamp(amp * mot - 0.5f * amp * amp, -1.2f, 1.2f));
    }

    for (uint b = 0u; b < 4u; ++b) {
        if (gParams.sub[b].active == 0u) continue;
        float fracA = gParams.sub[b].frac_a;
        float fracB = gParams.sub[b].frac_b;
        if (fracA <= 1e-6f && fracB <= 1e-6f) continue;

        float sigma   = max(gParams.sub[b].sigma_texels, 0.35f);
        float lobeOff = max(gParams.sub[b].lobe_offset_texels, 0.0f);
        float cs      = max(gParams.sub[b].cell_size_texels, 1.0f);
        float edge    = gParams.sub[b].edge * mottleMult;
        float subCap  = max(gParams.sub[b].capacity, 0.15f);
        float eccMax  = max(gParams.sub[b].ecc_max, 1.0f);
        int   cells   = int(gParams.sub[b].cells);

        // Coarse filaments (sigma >= 0.90 texels) are Nyquist-clean at 1 sample/texel; fine filaments use 2x2 sub-sampling.
        bool  useSub4 = (sigma < 0.90f);
        float reach   = 3.0f * sigma * sqrt(eccMax) + 1.25f * lobeOff + 0.5f;
        float invTwoSig2 = 0.5f / (sigma * sigma);

        int cx0 = int(floor((float(tid.x) - reach) / cs));
        int cx1 = int(floor((float(tid.x) + 1.0f + reach) / cs));
        int cy0 = int(floor((float(tid.y) - reach) / cs));
        int cy1 = int(floor((float(tid.y) + 1.0f + reach) / cs));

        uint streamBase  = gParams.record_index * 16u + b * 4u;
        uint countSeed   = gParams.seed ^ ((streamBase + 1u) * 0x9E3779B9u);
        uint crystalSeed = gParams.seed ^ ((streamBase + 0u) * 0x9E3779B9u);

        float demSubA[4] = {0.0f, 0.0f, 0.0f, 0.0f};
        float demSubB[4] = {0.0f, 0.0f, 0.0f, 0.0f};
        float scalarAddA = 0.0f;
        float scalarAddB = 0.0f;

        for (int uy = cy0; uy <= cy1; ++uy) {
            uint hy = uint(wrapSilver(uy, cells));
            for (int ux = cx0; ux <= cx1; ++ux) {
                uint hx = uint(wrapSilver(ux, cells));
                uint cntKey = pcgHash(hx ^ pcgHash(hy ^ countSeed));
                float uCnt = hashToUnitFloat(cntKey);
                uint count = 0u;
                for (uint k = 0u; k < 32u; ++k) {
                    count += (gParams.sub[b].thresholds[k >> 2u][k & 3u] < uCnt) ? 1u : 0u;
                }
                if (count == 0u) continue;

                uint cryKey = pcgHash(hx ^ pcgHash(hy ^ crystalSeed));
                for (uint c = 0u; c < count; ++c) {
                    uint first = c * 11u;
                    float devDraw = hashToUnitFloat(pcgHash(cryKey ^ ((first + 2u) * 0x9E3779B9u)));
                    if (devDraw >= fracA && devDraw >= fracB) continue;

                    float rx = hashToUnitFloat(pcgHash(cryKey ^ ((first + 0u) * 0x9E3779B9u)));
                    float ry = hashToUnitFloat(pcgHash(cryKey ^ ((first + 1u) * 0x9E3779B9u)));
                    float px = (float(ux) + rx) * cs;
                    float py = (float(uy) + ry) * cs;

                    // Quick AABB rejection against the base texel [tid.x, tid.x+1] x [tid.y, tid.y+1].
                    if (px < float(tid.x) - reach || px > float(tid.x) + 1.0f + reach ||
                        py < float(tid.y) - reach || py > float(tid.y) + 1.0f + reach) {
                        continue;
                    }

                    // Gamma(3) metallic silver crystal mass mark (broader organic dispersion CV=0.577).
                    float m = 0.0f;
                    m -= log(max(hashToUnitFloat(pcgHash(cryKey ^ ((first + 3u) * 0x9E3779B9u))), 1e-6f));
                    m -= log(max(hashToUnitFloat(pcgHash(cryKey ^ ((first + 4u) * 0x9E3779B9u))), 1e-6f));
                    m -= log(max(hashToUnitFloat(pcgHash(cryKey ^ ((first + 5u) * 0x9E3779B9u))), 1e-6f));
                    float peak = edge * (m * 0.33333334f);

                    float ang0 = hashToUnitFloat(pcgHash(cryKey ^ ((first + 7u) * 0x9E3779B9u))) * 6.28318530718f;
                    bool hitA = (devDraw < fracA);
                    bool hitB = (devDraw < fracB);

                    // 4 irregular Neyman-Scott solvent-aggregated silver filaments per cluster!
                    for (uint l = 0u; l < 4u; ++l) {
                        uint lh = pcgHash(cryKey ^ ((first + 6u + l) * 0x9E3779B9u));
                        float ang = ang0 + float(l) * 1.57079632679f + (hashToUnitFloat(lh) - 0.5f) * 1.25f;
                        float off = lobeOff * (0.20f + 1.00f * hashToUnitFloat(pcgHash(lh ^ 0xA24BAED4u)));
                        float lobeWt = 0.55f + 0.90f * hashToUnitFloat(pcgHash(lh ^ 0x517CC1B7u));
                        float cPhi = cos(ang);
                        float sPhi = sin(ang);
                        float lx = px + off * cPhi;
                        float ly = py + off * sPhi;

                        float ecc = 1.0f + (eccMax - 1.0f) * hashToUnitFloat(pcgHash(lh ^ 0x9FB21C65u));
                        float invA2 = 1.0f / ecc;
                        float invB2 = ecc;

                        if (!useSub4) {
                            float dx = centerPos.x - lx;
                            float dy = centerPos.y - ly;
                            float lu = cPhi * dx + sPhi * dy;
                            float lv = -sPhi * dx + cPhi * dy;
                            float r2 = lu * lu * invA2 + lv * lv * invB2;
                            float val = (peak * lobeWt) * exp(-r2 * invTwoSig2);
                            if (hitA) scalarAddA += val;
                            if (hitB) scalarAddB += val;
                        } else {
                            for (uint s = 0u; s < 4u; ++s) {
                                float dx = subPos[s].x - lx;
                                float dy = subPos[s].y - ly;
                                float lu = cPhi * dx + sPhi * dy;
                                float lv = -sPhi * dx + cPhi * dy;
                                float r2 = lu * lu * invA2 + lv * lv * invB2;
                                float val = (peak * lobeWt) * exp(-r2 * invTwoSig2);
                                if (hitA) demSubA[s] += val;
                                if (hitB) demSubB[s] += val;
                            }
                        }
                    }
                }
            }
        }

        if (!useSub4) {
            float dA = subCap * (1.0f - exp(-scalarAddA));
            float dB = subCap * (1.0f - exp(-scalarAddB));
            for (uint s = 0u; s < 4u; ++s) {
                dTotalA[s] += dA;
                dTotalB[s] += dB;
            }
        } else {
            for (uint s = 0u; s < 4u; ++s) {
                dTotalA[s] += subCap * (1.0f - exp(-demSubA[s]));
                dTotalB[s] += subCap * (1.0f - exp(-demSubB[s]));
            }
        }
    }

    // Exact Beer-Lambert sub-sample linear transmittance average across all 4 stacked 3D silver strata!
    float tA = 0.0f;
    float tB = 0.0f;
    for (uint s = 0u; s < 4u; ++s) {
        tA += exp(-kLn10 * dTotalA[s]);
        tB += exp(-kLn10 * dTotalB[s]);
    }
    tA *= 0.25f;
    tB *= 0.25f;

    gTransOut.Store(tid.xy, float4(tA, 0.0f, tB, 0.0f));
}
