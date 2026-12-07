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

float evalSilverMottle(uint2 g, float cycles, uint seed, uint record)
{
    int n = max(int(round(cycles)), 2);
    float2 p = (float2(g) + float2(0.5f)) * (float(n) / float(gParams.tile_side));
    int2 i0 = int2(floor(p));
    float2 f = p - float2(i0);
    float2 u = f * f * f * (f * (f * 6.0f - 15.0f) + 10.0f);
    int2 c0 = int2(wrapSilver(i0.x, n), wrapSilver(i0.y, n));
    int2 c1 = int2(wrapSilver(i0.x + 1, n), wrapSilver(i0.y + 1, n));
    uint sBase = seed ^ ((750u + record) * 0x9E3779B9u);

    float v00 = silverMottleCorner(int2(c0.x, c0.y), sBase);
    float v10 = silverMottleCorner(int2(c1.x, c0.y), sBase);
    float v01 = silverMottleCorner(int2(c0.x, c1.y), sBase);
    float v11 = silverMottleCorner(int2(c1.x, c1.y), sBase);
    return lerp(lerp(v00, v10, u.x), lerp(v01, v11, u.x), u.y) * 1.67f;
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

    // Single-emulsion shared silver demand across all 4 sublayers (exact Boolean union!).
    float demTotalA[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float demTotalB[4] = {0.0f, 0.0f, 0.0f, 0.0f};

    float mottleMult = 1.0f;
    if (gParams.mottle_amp > 1e-4f) {
        float mot = evalSilverMottle(tid.xy, gParams.mottle_cycles, gParams.seed, gParams.record_index);
        mottleMult = max(1.0f + gParams.mottle_amp * mot, 0.35f);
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
        float eccMax  = max(gParams.sub[b].ecc_max, 1.0f);
        int   cells   = int(gParams.sub[b].cells);

        // Coarse clumps (sigma >= 0.85 texels) are already Nyquist-clean at 1 sample/texel (4x faster!).
        bool  useSub4 = (sigma < 0.85f);
        float reach   = 3.2f * sigma * sqrt(eccMax) + 1.15f * lobeOff + 0.5f;
        float invTwoSig2 = 0.5f / (sigma * sigma);

        int cx0 = int(floor((float(tid.x) - reach) / cs));
        int cx1 = int(floor((float(tid.x) + 1.0f + reach) / cs));
        int cy0 = int(floor((float(tid.y) - reach) / cs));
        int cy1 = int(floor((float(tid.y) + 1.0f + reach) / cs));

        uint streamBase  = gParams.record_index * 16u + b * 4u;
        uint countSeed   = gParams.seed ^ ((streamBase + 1u) * 0x9E3779B9u);
        uint crystalSeed = gParams.seed ^ ((streamBase + 0u) * 0x9E3779B9u);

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

                    // Gamma(4) clump silver mass mark.
                    float m = 0.0f;
                    m -= log(max(hashToUnitFloat(pcgHash(cryKey ^ ((first + 3u) * 0x9E3779B9u))), 1e-6f));
                    m -= log(max(hashToUnitFloat(pcgHash(cryKey ^ ((first + 4u) * 0x9E3779B9u))), 1e-6f));
                    m -= log(max(hashToUnitFloat(pcgHash(cryKey ^ ((first + 5u) * 0x9E3779B9u))), 1e-6f));
                    m -= log(max(hashToUnitFloat(pcgHash(cryKey ^ ((first + 6u) * 0x9E3779B9u))), 1e-6f));
                    float peak = edge * (m * 0.25f);

                    float ang0 = hashToUnitFloat(pcgHash(cryKey ^ ((first + 7u) * 0x9E3779B9u))) * 6.28318530718f;
                    bool hitA = (devDraw < fracA);
                    bool hitB = (devDraw < fracB);

                    // 3 jagged overlapping filamentary lobes per silver clump -> organic metallic silhouette!
                    for (uint l = 0u; l < 3u; ++l) {
                        uint lh = pcgHash(cryKey ^ ((first + 8u + l) * 0x9E3779B9u));
                        float ang = ang0 + float(l) * 2.09439510239f + (hashToUnitFloat(lh) - 0.5f) * 1.05f;
                        float off = lobeOff * (0.35f + 0.80f * hashToUnitFloat(pcgHash(lh ^ 0xA24BAED4u)));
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
                            float val = peak * exp(-r2 * invTwoSig2);
                            if (hitA) scalarAddA += val;
                            if (hitB) scalarAddB += val;
                        } else {
                            for (uint s = 0u; s < 4u; ++s) {
                                float dx = subPos[s].x - lx;
                                float dy = subPos[s].y - ly;
                                float lu = cPhi * dx + sPhi * dy;
                                float lv = -sPhi * dx + cPhi * dy;
                                float r2 = lu * lu * invA2 + lv * lv * invB2;
                                float val = peak * exp(-r2 * invTwoSig2);
                                if (hitA) demTotalA[s] += val;
                                if (hitB) demTotalB[s] += val;
                            }
                        }
                    }
                }
            }
        }

        if (!useSub4) {
            for (uint s = 0u; s < 4u; ++s) {
                demTotalA[s] += scalarAddA;
                demTotalB[s] += scalarAddB;
            }
        }
    }

    // Shared single-coat opaque Boolean silver extinction + exact Beer-Lambert sub-sample transmittance average!
    float cap = max(gParams.shared_cap, 1.0f);
    float tA = 0.0f;
    float tB = 0.0f;
    for (uint s = 0u; s < 4u; ++s) {
        float dA = cap * (1.0f - exp(-demTotalA[s]));
        float dB = cap * (1.0f - exp(-demTotalB[s]));
        tA += exp(-kLn10 * dA);
        tB += exp(-kLn10 * dB);
    }
    tA *= 0.25f;
    tB *= 0.25f;

    gTransOut.Store(tid.xy, float4(tA, 0.0f, tB, 0.0f));
}
