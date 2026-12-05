// DevelopFinalizeU16.slang — Finalize color DevelopedFilm into exact-zero RGBA16Uint ([-0.34, 4.76] D, zero=4369):
// Combines MTF + global halation + spatial DIR chemical coupling + H&D + optional bleach-bypass silver
// + deterministic film-mm anchored 2-component (clump + mottle) correlated grain.
// Canonical bindings: buffer(0) Uniform, buffer(1) HdCurveBuf,
//                     texture(0) MtfExposure, texture(1) HaloPyramid, texture(2) DirBlurred, texture(3) WTexture2D<uint4>.

#include "common/spectral_math.slang"

struct DevelopFinalizeParams {
    uint   out_width;
    uint   out_height;
    uint   full_width;
    uint   full_height;
    uint   roi_x;            // Global X of output pixel (0,0)
    uint   roi_y;            // Global Y of output pixel (0,0)
    uint   apron_x;          // Offset into MtfExposure & DirBlurred
    uint   apron_y;
    uint   halo_width;
    uint   halo_height;
    uint   curve_n;          // 256
    uint   polarity;         // 0 = Negative, 1 = Positive
    float  logh_min;
    float  logh_max;
    float  bleach_bypass;    // 0.0 .. 1.0 retained metallic silver fraction
    uint   frame_seed;
    float4 halo_weights;
    float4 dmax_inv;         // xyz = 1 / max(dMax[0..2], 1e-6)
    float4 dir_kappa;        // xyz = QDI-Hill release kappa (1.0 = linear)
    float4 dir_row0;         // 3x3 DIR matrix rows
    float4 dir_row1;
    float4 dir_row2;
    float4 grain_sigma48;    // xyz = per-layer 48um RMS sigma at D=1.0, w = enable (>0)
    float4 grain_geom;       // x = px_per_mm_x, y = px_per_mm_y, z = clump_radius_mm, w = luma_corr_share (rho)
    float4 grain_mottle;     // x = mottle_share, y = mottle_radius_ratio, z = grain_density_gamma (0 => 0.5), w = pad
    uint   dst_offset_x;     // Tile destination X offset in gDevelopedOut (enables zero-copy tiled renderStill!)
    uint   dst_offset_y;     // Tile destination Y offset in gDevelopedOut
    uint   pad0;
    uint   pad1;
    float4 dir_gamma;        // xyz = QDI-Hill release exponent gamma (1.0 = linear, 2.0 = midtone-peaked)
    float4 carrier_rect;     // Enlarger negative carrier opening in full-frame pixels: (left, top, right, bottom)
    float4 carrier_geom;     // x = corner px, y = shadow radius px (<0 disables), z = filing depth px, w = filing cell px
};

[[vk::binding(0, 0)]] ConstantBuffer<DevelopFinalizeParams>   gParams;
[[vk::binding(1, 0)]] StructuredBuffer<float4>                gHdCurve;
[[vk::binding(2, 0)]] Texture2D<float4>                       gMtfExposure;
[[vk::binding(3, 0)]] Texture2D<float4>                       gHaloPyramid;
[[vk::binding(4, 0)]] Texture2D<float4>                       gDirBlurred;
[[vk::binding(5, 0)]] [format("rgba16ui")] WTexture2D<uint4>  gDevelopedOut;

groupshared float3 sGrainGauss[24 * 24];
groupshared float  sBoxW[9];
groupshared float3 sHdCurve[256];
groupshared float3 sMotA[11 * 11];
groupshared float3 sMotB[14 * 14];

float3 sampleBilinearTex2D(Texture2D<float4> tex, float2 uv, uint w, uint h)
{
    float2 p = uv * float2(float(w), float(h)) - float2(0.5f);
    int2 i0 = int2(floor(p));
    float2 f = p - float2(i0);
    int2 c0 = clamp(i0, int2(0), int2(int(w) - 1, int(h) - 1));
    int2 c1 = clamp(i0 + int2(1), int2(0), int2(int(w) - 1, int(h) - 1));

    float3 s00 = tex.Load(int3(c0.x, c0.y, 0)).xyz;
    float3 s10 = tex.Load(int3(c1.x, c0.y, 0)).xyz;
    float3 s01 = tex.Load(int3(c0.x, c1.y, 0)).xyz;
    float3 s11 = tex.Load(int3(c1.x, c1.y, 0)).xyz;
    return lerp(lerp(s00, s10, f.x), lerp(s01, s11, f.x), f.y);
}

float3 evalHillRelease(float3 a, float3 k, float3 g)
{
    float3 ac = clamp(a, float3(0.0f), float3(1.0f));
    float3 om = float3(1.0f) - ac;
    if (abs(g.x - 1.0f) < 1e-4f && abs(g.y - 1.0f) < 1e-4f && abs(g.z - 1.0f) < 1e-4f) {
        return ac / max(ac + k * om, float3(1e-8f));
    }
    if (abs(g.x - 2.0f) < 1e-4f && abs(g.y - 2.0f) < 1e-4f && abs(g.z - 2.0f) < 1e-4f) {
        float3 rel = ac * ac;
        float3 ret = om * om;
        return rel / max(rel + k * ret, float3(1e-8f));
    }
    float3 rel = select(ac > float3(0.0f), pow(max(ac, float3(1e-7f)), g), float3(0.0f));
    float3 ret = select(om > float3(0.0f), pow(max(om, float3(1e-7f)), g), float3(0.0f));
    return rel / max(rel + k * ret, float3(1e-8f));
}

float3 evalHdCurve(float3 logH)
{
    float span = max(gParams.logh_max - gParams.logh_min, 1e-6f);
    float3 t = clamp((logH - float3(gParams.logh_min)) / span, float3(0.0f), float3(1.0f)) * float(gParams.curve_n - 1u);
    int3 i0 = min(int3(floor(t)), int3(int(gParams.curve_n) - 2));
    float3 f = t - float3(i0);

    float r = lerp(sHdCurve[i0.x].x, sHdCurve[i0.x + 1].x, f.x);
    float g = lerp(sHdCurve[i0.y].y, sHdCurve[i0.y + 1].y, f.y);
    float b = lerp(sHdCurve[i0.z].z, sHdCurve[i0.z + 1].z, f.z);
    return float3(r, g, b);
}

float3 sampleCorrelatedUnitGauss(int gx, int gy, uint fullW, uint seed, float sqrtRho, float sqrt1mRho)
{
    uint key = uint(max(gy, 0)) * fullW + uint(max(gx, 0));
    uint s = key * 1664525u + seed * 1013904223u + 0x9E3779B9u;
    float2 g01 = hashToGauss2(s ^ 0x13579BDFu, s ^ 0x2468ACE0u);
    float2 g23 = hashToGauss2(s ^ 0x369CF258u, s ^ 0x48C0E173u);
    float zShared = g01.x;
    float3 zIndep = float3(g01.y, g23.x, g23.y);
    return float3(sqrtRho * zShared) + sqrt1mRho * zIndep;
}

float3 evaluateFilmGrain(uint gx, uint gy, uint2 ltid, int rad, float sumW, float sumW2, float3 d,
                         int2 m0Min, int m0SpanX, int m0SpanY,
                         int2 m1Min, int m1SpanX, int m1SpanY, bool hasMottleShared)
{
    if (gParams.grain_sigma48.w <= 0.0f) return float3(0.0f);

    const float kR48 = 0.024f;
    const float kA48 = 3.14159265359f * kR48 * kR48;
    float pxPerMMX = max(gParams.grain_geom.x, 1.0f);
    float pxPerMMY = max(gParams.grain_geom.y, 1.0f);
    float pxAreaMM2 = 1.0f / (pxPerMMX * pxPerMMY);
    float rClumpMM = max(gParams.grain_geom.z, 0.0f);
    float rho = clamp(gParams.grain_geom.w, 0.0f, 0.999f);
    float sqrtRho = sqrt(rho);
    float sqrt1mRho = sqrt(max(1.0f - rho, 0.0f));

    float3 clumpZ = float3(0.0f);
    if (rad > 0) {
        int tileSpan = 16 + 2 * rad;
        int baseX = int(ltid.x) + rad;
        int baseY = int(ltid.y) + rad;
        for (int dy = -rad; dy <= rad; ++dy) {
            float wy = sBoxW[dy + rad];
            int rowOff = (baseY + dy) * tileSpan;
            for (int dx = -rad; dx <= rad; ++dx) {
                float w = wy * sBoxW[dx + rad];
                clumpZ += w * sGrainGauss[rowOff + (baseX + dx)];
            }
        }
        clumpZ /= max(sqrt(sumW2), 1e-6f);
    } else {
        clumpZ = sampleCorrelatedUnitGauss(int(gx), int(gy), gParams.full_width, gParams.frame_seed, sqrtRho, sqrt1mRho);
    }

    float nCorr = (sumW * sumW) / max(sumW2, 1e-6f);
    float effAreaMM2 = nCorr * pxAreaMM2;
    float sigEffMM = sqrt(effAreaMM2 / (4.0f * 3.14159265359f));
    float perimFactor = 1.0f + 1.1283791671f * (sigEffMM / kR48); // 2 / sqrt(pi) circular aperture edge factor
    float varScaleClump = (kA48 * perimFactor) / max(effAreaMM2, 1e-9f);

    float mottleShare = clamp(gParams.grain_mottle.x, 0.0f, 0.9f);
    float3 totalNoise = clumpZ * sqrt((1.0f - mottleShare) * varScaleClump);

    if (mottleShare > 1e-4f) {
        float ratio = max(gParams.grain_mottle.y, 1.0f);
        float rMottleMM = max(rClumpMM * ratio, 0.008f);
        float pxPerMM = 0.5f * (pxPerMMX + pxPerMMY);
        float stepPx = max(rMottleMM * pxPerMM, 2.0f);
        float stepMM = stepPx / max(pxPerMM, 1.0f);
        float mottleAreaMM2 = 2.25f * stepMM * stepMM; // Exact 2D bilinear grid correlation area
        // Dual rotated coarse grids (0 deg + 45 deg, scaled by 1/sqrt(2)) eliminate lattice-periodic variance!
        float2 p0 = float2(float(gx), float(gy)) / stepPx;
        int2 m0 = int2(floor(p0));
        float2 mf0 = p0 - float2(m0);
        uint coarseW = max(uint(ceil(float(gParams.full_width) / stepPx)) + 4u, 8u);

        float2 p1 = float2(0.70710678f * float(gx) - 0.70710678f * float(gy),
                           0.70710678f * float(gx) + 0.70710678f * float(gy)) / stepPx + float2(float(coarseW), 0.5f);
        int2 m1 = int2(floor(p1));
        float2 mf1 = p1 - float2(m1);

        float3 n00, n10, n01, n11;
        float3 q00, q10, q01, q11;
        if (hasMottleShared) {
            int2 r0 = clamp(m0 - m0Min, int2(0), int2(m0SpanX - 2, m0SpanY - 2));
            int idx0 = r0.y * m0SpanX + r0.x;
            n00 = sMotA[idx0];
            n10 = sMotA[idx0 + 1];
            n01 = sMotA[idx0 + m0SpanX];
            n11 = sMotA[idx0 + m0SpanX + 1];

            int2 r1 = clamp(m1 - m1Min, int2(0), int2(m1SpanX - 2, m1SpanY - 2));
            int idx1 = r1.y * m1SpanX + r1.x;
            q00 = sMotB[idx1];
            q10 = sMotB[idx1 + 1];
            q01 = sMotB[idx1 + m1SpanX];
            q11 = sMotB[idx1 + m1SpanX + 1];
        } else {
            uint mSeed0 = gParams.frame_seed ^ 0x517CC1B7u;
            n00 = sampleCorrelatedUnitGauss(m0.x,     m0.y,     coarseW, mSeed0, sqrtRho, sqrt1mRho);
            n10 = sampleCorrelatedUnitGauss(m0.x + 1, m0.y,     coarseW, mSeed0, sqrtRho, sqrt1mRho);
            n01 = sampleCorrelatedUnitGauss(m0.x,     m0.y + 1, coarseW, mSeed0, sqrtRho, sqrt1mRho);
            n11 = sampleCorrelatedUnitGauss(m0.x + 1, m0.y + 1, coarseW, mSeed0, sqrtRho, sqrt1mRho);

            uint mSeed1 = gParams.frame_seed ^ 0x9E3779B1u;
            q00 = sampleCorrelatedUnitGauss(m1.x,     m1.y,     coarseW * 2u, mSeed1, sqrtRho, sqrt1mRho);
            q10 = sampleCorrelatedUnitGauss(m1.x + 1, m1.y,     coarseW * 2u, mSeed1, sqrtRho, sqrt1mRho);
            q01 = sampleCorrelatedUnitGauss(m1.x,     m1.y + 1, coarseW * 2u, mSeed1, sqrtRho, sqrt1mRho);
            q11 = sampleCorrelatedUnitGauss(m1.x + 1, m1.y + 1, coarseW * 2u, mSeed1, sqrtRho, sqrt1mRho);
        }
        float3 motA = lerp(lerp(n00, n10, mf0.x), lerp(n01, n11, mf0.x), mf0.y) * 1.5f;
        float3 motB = lerp(lerp(q00, q10, mf1.x), lerp(q01, q11, mf1.x), mf1.y) * 1.5f;

        float3 mottleZ = (motA + motB) * 0.70710678f;
        float varScaleMottle = (kA48 + mottleAreaMM2) / max(pxAreaMM2 + mottleAreaMM2, 1e-9f);
        totalNoise += mottleZ * sqrt(mottleShare * varScaleMottle);
    }

    // Density-dependent Siedentopf granularity anchored at D = 1.0 (stock-parameterized gamma, default 0.5)
    float dGamma = (gParams.grain_mottle.z > 0.05f) ? gParams.grain_mottle.z : 0.5f;
    float3 clampedD = max(d, float3(0.01f));
    float3 dMod = (abs(dGamma - 0.5f) < 1e-4f) ? sqrt(clampedD) : pow(clampedD, float3(dGamma));
    return gParams.grain_sigma48.xyz * dMod * totalNoise;
}

[shader("compute")]
[numthreads(16, 16, 1)]
void developFinalizeU16(uint3 tid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID, uint3 gid : SV_GroupID, uint gIdx : SV_GroupIndex)
{
    // Stage 256-entry H&D curve into groupshared SRAM (1 load per thread, eliminates 80M global reads/4K frame!)
    if (gIdx < gParams.curve_n) {
        sHdCurve[gIdx] = gHdCurve[gIdx].xyz;
    }

    // Cooperatively stage clump + dual-grid mottle Gaussian grain samples into groupshared SRAM (10x-25x fewer Box-Muller ops!)
    int rad = 0;
    float sumW = 1.0f;
    float sumW2 = 1.0f;
    int2 m0Min = int2(0), m1Min = int2(0);
    int m0SpanX = 0, m0SpanY = 0, m1SpanX = 0, m1SpanY = 0;
    bool hasMottleShared = false;
    if (gParams.grain_sigma48.w > 0.0f) {
        float pxPerMMX = max(gParams.grain_geom.x, 1.0f);
        float pxPerMMY = max(gParams.grain_geom.y, 1.0f);
        float pxPerMM = 0.5f * (pxPerMMX + pxPerMMY);
        float rClumpMM = max(gParams.grain_geom.z, 0.0f);
        float sigClumpPx = 0.5f * rClumpMM * pxPerMM;
        float rho = clamp(gParams.grain_geom.w, 0.0f, 0.999f);
        float sqrtRho = sqrt(rho);
        float sqrt1mRho = sqrt(max(1.0f - rho, 0.0f));
        int grpX0 = int(gid.x * 16u + gParams.roi_x);
        int grpY0 = int(gid.y * 16u + gParams.roi_y);

        rad = (sigClumpPx > 0.05f) ? clamp(int(ceil(2.5f * max(sigClumpPx, 0.4f))), 1, 4) : 0;
        if (rad > 0) {
            if (int(gIdx) < 2 * rad + 1) {
                sBoxW[gIdx] = boxGaussWeight1D(int(gIdx) - rad, sigClumpPx);
            }
            int tileSpan = 16 + 2 * rad;
            int totalCells = tileSpan * tileSpan;
            int grpOriginX = grpX0 - rad;
            int grpOriginY = grpY0 - rad;
            for (int idx = int(gIdx); idx < totalCells; idx += 256) {
                int ly = idx / tileSpan;
                int lx = idx - ly * tileSpan;
                int nx = clamp(grpOriginX + lx, 0, int(gParams.full_width) - 1);
                int ny = clamp(grpOriginY + ly, 0, int(gParams.full_height) - 1);
                sGrainGauss[idx] = sampleCorrelatedUnitGauss(nx, ny, gParams.full_width, gParams.frame_seed, sqrtRho, sqrt1mRho);
            }
        }

        float mottleShare = clamp(gParams.grain_mottle.x, 0.0f, 0.9f);
        if (mottleShare > 1e-4f) {
            float ratio = max(gParams.grain_mottle.y, 1.0f);
            float rMottleMM = max(rClumpMM * ratio, 0.008f);
            float stepPx = max(rMottleMM * pxPerMM, 2.0f);
            uint coarseW = max(uint(ceil(float(gParams.full_width) / stepPx)) + 4u, 8u);
            int grpX1 = grpX0 + 15;
            int grpY1 = grpY0 + 15;

            m0Min = int2(floor(float2(float(grpX0), float(grpY0)) / stepPx));
            int2 m0Max = int2(floor(float2(float(grpX1), float(grpY1)) / stepPx)) + int2(1);
            m0SpanX = m0Max.x - m0Min.x + 1;
            m0SpanY = m0Max.y - m0Min.y + 1;

            float p1MinX = (0.70710678f * float(grpX0) - 0.70710678f * float(grpY1)) / stepPx + float(coarseW);
            float p1MaxX = (0.70710678f * float(grpX1) - 0.70710678f * float(grpY0)) / stepPx + float(coarseW);
            float p1MinY = (0.70710678f * float(grpX0) + 0.70710678f * float(grpY0)) / stepPx + 0.5f;
            float p1MaxY = (0.70710678f * float(grpX1) + 0.70710678f * float(grpY1)) / stepPx + 0.5f;
            m1Min = int2(int(floor(p1MinX)), int(floor(p1MinY)));
            int2 m1Max = int2(int(floor(p1MaxX)) + 1, int(floor(p1MaxY)) + 1);
            m1SpanX = m1Max.x - m1Min.x + 1;
            m1SpanY = m1Max.y - m1Min.y + 1;

            if (m0SpanX >= 2 && m0SpanY >= 2 && m0SpanX <= 11 && m0SpanY <= 11 &&
                m1SpanX >= 2 && m1SpanY >= 2 && m1SpanX <= 14 && m1SpanY <= 14) {
                hasMottleShared = true;
                uint mSeed0 = gParams.frame_seed ^ 0x517CC1B7u;
                int m0Total = m0SpanX * m0SpanY;
                for (int idx = int(gIdx); idx < m0Total; idx += 256) {
                    int ly = idx / m0SpanX;
                    int lx = idx - ly * m0SpanX;
                    sMotA[idx] = sampleCorrelatedUnitGauss(m0Min.x + lx, m0Min.y + ly, coarseW, mSeed0, sqrtRho, sqrt1mRho);
                }
                uint mSeed1 = gParams.frame_seed ^ 0x9E3779B1u;
                int m1Total = m1SpanX * m1SpanY;
                for (int idx = int(gIdx); idx < m1Total; idx += 256) {
                    int ly = idx / m1SpanX;
                    int lx = idx - ly * m1SpanX;
                    sMotB[idx] = sampleCorrelatedUnitGauss(m1Min.x + lx, m1Min.y + ly, coarseW * 2u, mSeed1, sqrtRho, sqrt1mRho);
                }
            }
        }
    }
    GroupMemoryBarrierWithGroupSync();
    if (rad > 0) {
        float s1 = 0.0f, s2 = 0.0f;
        for (int k = 0; k < 2 * rad + 1; ++k) {
            float w = sBoxW[k];
            s1 += w;
            s2 += w * w;
        }
        sumW = s1 * s1;
        sumW2 = s2 * s2;
    }

    if (tid.x >= gParams.out_width || tid.y >= gParams.out_height) return;

    int tx = int(tid.x + gParams.apron_x);
    int ty = int(tid.y + gParams.apron_y);
    uint gx = tid.x + gParams.roi_x;
    uint gy = tid.y + gParams.roi_y;

    float3 fineE = gMtfExposure.Load(int3(tx, ty, 0)).xyz;
    float2 fullUv = (float2(float(gx), float(gy)) + float2(0.5f))
                  / float2(float(gParams.full_width), float(gParams.full_height));
    float3 haloE = sampleBilinearTex2D(gHaloPyramid, fullUv, gParams.halo_width, gParams.halo_height);

    float3 hw = clamp(gParams.halo_weights.xyz, float3(0.0f), float3(0.85f));
    float3 totalE = lerp(fineE, haloE, hw);
    float3 logH = log(max(totalE, float3(1e-6f))) * kInvLn10;

    float3 rBlurred = gDirBlurred.Load(int3(tx, ty, 0)).xyz;
    float3 invDMax = gParams.dmax_inv.xyz;
    float3 k = max(gParams.dir_kappa.xyz, float3(1e-6f));
    float3 g = max(gParams.dir_gamma.xyz, float3(0.1f));
    // Neutral-axis-preserving QDI-Hill DIR: subtract each receiver layer's neutral-axis release at logH[r]
    // so any uniform neutral ramp reproduces the exact datasheet curve across the entire exposure scale.
    float3 dNR = evalHdCurve(float3(logH.x));
    float3 dNG = evalHdCurve(float3(logH.y));
    float3 dNB = evalHdCurve(float3(logH.z));
    float3 aNR = (gParams.polarity != 0u) ? clamp(float3(1.0f) - dNR * invDMax, float3(0.0f), float3(1.0f))
                                          : clamp(dNR * invDMax, float3(0.0f), float3(1.0f));
    float3 aNG = (gParams.polarity != 0u) ? clamp(float3(1.0f) - dNG * invDMax, float3(0.0f), float3(1.0f))
                                          : clamp(dNG * invDMax, float3(0.0f), float3(1.0f));
    float3 aNB = (gParams.polarity != 0u) ? clamp(float3(1.0f) - dNB * invDMax, float3(0.0f), float3(1.0f))
                                          : clamp(dNB * invDMax, float3(0.0f), float3(1.0f));
    float3 rNR = evalHillRelease(aNR, k, g);
    float3 rNG = evalHillRelease(aNG, k, g);
    float3 rNB = evalHillRelease(aNB, k, g);
    float3 inhib = float3(
        dot(gParams.dir_row0.xyz, rBlurred - rNR),
        dot(gParams.dir_row1.xyz, rBlurred - rNG),
        dot(gParams.dir_row2.xyz, rBlurred - rNB)
    );

    float3 dNet = evalHdCurve(logH - inhib);
    float3 grain = evaluateFilmGrain(gx, gy, gtid.xy, rad, sumW, sumW2, dNet,
                                     m0Min, m0SpanX, m0SpanY, m1Min, m1SpanX, m1SpanY, hasMottleShared);
    float3 dFinal = dNet + grain;
    float carrierD = evalCarrierDensity(float(gx), float(gy), gParams.carrier_rect, gParams.carrier_geom);
    if (carrierD > 0.0f) {
        dFinal += float3(carrierD);
    }

    float silverD = 0.0f;
    if (gParams.bleach_bypass > 0.0f) {
        silverD = max(0.0f, gParams.bleach_bypass * dot(dFinal, float3(0.2126f, 0.7152f, 0.0722f)));
    }

    gDevelopedOut.Store(uint2(tid.x + gParams.dst_offset_x, tid.y + gParams.dst_offset_y),
                        packDensityUint16(float4(dFinal, silverD)));
}
