// DevelopFinalizeMonoR32F.slang — Finalize MonoSilver DevelopedFilm into 100% core-baseline R32Float.
// Canonical bindings: buffer(0) Uniform, buffer(1) HdCurveBuf,
//                     texture(0) MtfExposure, texture(1) HaloPyramid, texture(2) WTexture2D<float>.

#include "common/spectral_math.slang"

struct DevelopMonoParams {
    uint   out_width;
    uint   out_height;
    uint   full_width;
    uint   full_height;
    uint   roi_x;
    uint   roi_y;
    uint   apron_x;
    uint   apron_y;
    uint   halo_width;
    uint   halo_height;
    uint   curve_n;
    uint   frame_seed;
    float  logh_min;
    float  logh_max;
    float  halo_weight;
    float  grain_sigma48;
    float4 grain_geom;   // x = px_per_mm_x, y = px_per_mm_y, z = clump_radius_mm, w = enable (>0)
    float4 grain_mottle; // x = mottle_share, y = mottle_radius_ratio, z = grain_density_gamma (0 => 0.5), w = pad
    uint   dst_offset_x;
    uint   dst_offset_y;
    uint   pad0;
    uint   pad1;
    float4 carrier_rect;     // Enlarger negative carrier opening in full-frame pixels: (left, top, right, bottom)
    float4 carrier_geom;     // x = corner px, y = shadow radius px (<0 disables), z = filing depth px, w = filing cell px
};

[[vk::binding(0, 0)]] ConstantBuffer<DevelopMonoParams> gParams;
[[vk::binding(1, 0)]] StructuredBuffer<float4>          gHdCurve;
[[vk::binding(2, 0)]] Texture2D<float4>                 gMtfExposure;
[[vk::binding(3, 0)]] Texture2D<float4>                 gHaloPyramid;
[[vk::binding(4, 0)]] [format("r32f")] WTexture2D<float> gDevelopedMonoOut;

groupshared float sGrainGauss[24 * 24];
groupshared float sBoxW[9];
groupshared float sHdCurve[256];
groupshared float sMotA[11 * 11];
groupshared float sMotB[14 * 14];

float sampleHaloMono(Texture2D<float4> tex, float2 uv, uint w, uint h)
{
    float2 p = uv * float2(float(w), float(h)) - float2(0.5f);
    int2 i0 = int2(floor(p));
    float2 f = p - float2(i0);
    int2 c0 = clamp(i0, int2(0), int2(int(w) - 1, int(h) - 1));
    int2 c1 = clamp(i0 + int2(1), int2(0), int2(int(w) - 1, int(h) - 1));
    float s00 = tex.Load(int3(c0.x, c0.y, 0)).x;
    float s10 = tex.Load(int3(c1.x, c0.y, 0)).x;
    float s01 = tex.Load(int3(c0.x, c1.y, 0)).x;
    float s11 = tex.Load(int3(c1.x, c1.y, 0)).x;
    return lerp(lerp(s00, s10, f.x), lerp(s01, s11, f.x), f.y);
}

float evalMonoCurve(float logH)
{
    float span = max(gParams.logh_max - gParams.logh_min, 1e-6f);
    float t = clamp((logH - gParams.logh_min) / span, 0.0f, 1.0f) * float(gParams.curve_n - 1u);
    int i0 = min(int(floor(t)), int(gParams.curve_n) - 2);
    float f = t - float(i0);
    return lerp(sHdCurve[i0], sHdCurve[i0 + 1], f);
}

float sampleMonoGauss(int gx, int gy, uint fullW, uint seed)
{
    uint key = uint(max(gy, 0)) * fullW + uint(max(gx, 0));
    uint s = key * 1664525u + seed * 1013904223u + 0x9E3779B9u;
    return hashToGauss2(s ^ 0x13579BDFu, s ^ 0x2468ACE0u).x;
}

[shader("compute")]
[numthreads(16, 16, 1)]
void developFinalizeMonoR32F(uint3 tid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID, uint3 gid : SV_GroupID, uint gIdx : SV_GroupIndex)
{
    if (gIdx < gParams.curve_n) {
        sHdCurve[gIdx] = gHdCurve[gIdx].x;
    }

    int rad = 0;
    float sumW = 1.0f;
    float sumW2 = 1.0f;
    int2 m0Min = int2(0), m1Min = int2(0);
    int m0SpanX = 0, m0SpanY = 0, m1SpanX = 0, m1SpanY = 0;
    bool hasMottleShared = false;
    const bool grainEnabled = (gParams.grain_geom.w > 0.0f && gParams.grain_sigma48 > 0.0f);
    if (grainEnabled) {
        float pxPerMM = 0.5f * (max(gParams.grain_geom.x, 1.0f) + max(gParams.grain_geom.y, 1.0f));
        float rClumpMM = max(gParams.grain_geom.z, 0.0f);
        float sigPx = 0.5f * rClumpMM * pxPerMM;
        int grpX0 = int(gid.x * 16u + gParams.roi_x);
        int grpY0 = int(gid.y * 16u + gParams.roi_y);

        rad = (sigPx > 0.05f) ? clamp(int(ceil(2.5f * max(sigPx, 0.4f))), 1, 4) : 0;
        if (rad > 0) {
            if (int(gIdx) < 2 * rad + 1) {
                sBoxW[gIdx] = boxGaussWeight1D(int(gIdx) - rad, sigPx);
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
                sGrainGauss[idx] = sampleMonoGauss(nx, ny, gParams.full_width, gParams.frame_seed);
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
                    sMotA[idx] = sampleMonoGauss(m0Min.x + lx, m0Min.y + ly, coarseW, mSeed0);
                }
                uint mSeed1 = gParams.frame_seed ^ 0x9E3779B1u;
                int m1Total = m1SpanX * m1SpanY;
                for (int idx = int(gIdx); idx < m1Total; idx += 256) {
                    int ly = idx / m1SpanX;
                    int lx = idx - ly * m1SpanX;
                    sMotB[idx] = sampleMonoGauss(m1Min.x + lx, m1Min.y + ly, coarseW * 2u, mSeed1);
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

    float fineE = gMtfExposure.Load(int3(tx, ty, 0)).x;
    float2 fullUv = (float2(float(gx), float(gy)) + float2(0.5f))
                  / float2(float(gParams.full_width), float(gParams.full_height));
    float haloE = sampleHaloMono(gHaloPyramid, fullUv, gParams.halo_width, gParams.halo_height);
    float totalE = lerp(fineE, haloE, clamp(gParams.halo_weight, 0.0f, 0.85f));
    float dNet = evalMonoCurve(log(max(totalE, 1e-6f)) * kInvLn10);

    if (grainEnabled) {
        const float kR48 = 0.024f;
        const float kA48 = 3.14159265359f * kR48 * kR48;
        float pxPerMM = 0.5f * (max(gParams.grain_geom.x, 1.0f) + max(gParams.grain_geom.y, 1.0f));
        float pxAreaMM2 = 1.0f / max(gParams.grain_geom.x * gParams.grain_geom.y, 1.0f);
        float rClumpMM = max(gParams.grain_geom.z, 0.0f);
        float z = 0.0f;
        if (rad > 0) {
            int tileSpan = 16 + 2 * rad;
            int baseX = int(gtid.x) + rad;
            int baseY = int(gtid.y) + rad;
            for (int dy = -rad; dy <= rad; ++dy) {
                float wy = sBoxW[dy + rad];
                int rowOff = (baseY + dy) * tileSpan;
                for (int dx = -rad; dx <= rad; ++dx) {
                    float w = wy * sBoxW[dx + rad];
                    z += w * sGrainGauss[rowOff + (baseX + dx)];
                }
            }
            z /= max(sqrt(sumW2), 1e-6f);
        } else {
            z = sampleMonoGauss(int(gx), int(gy), gParams.full_width, gParams.frame_seed);
        }
        float nCorr = (sumW * sumW) / max(sumW2, 1e-6f);
        float effAreaMM2 = nCorr * pxAreaMM2;
        float sigEffMM = sqrt(effAreaMM2 / (4.0f * 3.14159265359f));
        float perimFactor = 1.0f + 1.1283791671f * (sigEffMM / kR48);
        float varScaleClump = (kA48 * perimFactor) / max(effAreaMM2, 1e-9f);

        float mottleShare = clamp(gParams.grain_mottle.x, 0.0f, 0.9f);
        float totalNoise = z * sqrt((1.0f - mottleShare) * varScaleClump);

        if (mottleShare > 1e-4f) {
            float ratio = max(gParams.grain_mottle.y, 1.0f);
            float rMottleMM = max(rClumpMM * ratio, 0.008f);
            float stepPx = max(rMottleMM * pxPerMM, 2.0f);
            float stepMM = stepPx / max(pxPerMM, 1.0f);
            float mottleAreaMM2 = 2.25f * stepMM * stepMM; // Exact 2D bilinear grid correlation area
            uint coarseW = max(uint(ceil(float(gParams.full_width) / stepPx)) + 4u, 8u);

            float2 p0 = float2(float(gx), float(gy)) / stepPx;
            int2 m0 = int2(floor(p0));
            float2 mf0 = p0 - float2(m0);

            float2 p1 = float2(0.70710678f * float(gx) - 0.70710678f * float(gy),
                               0.70710678f * float(gx) + 0.70710678f * float(gy)) / stepPx + float2(float(coarseW), 0.5f);
            int2 m1 = int2(floor(p1));
            float2 mf1 = p1 - float2(m1);

            float n00, n10, n01, n11;
            float q00, q10, q01, q11;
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
                n00 = sampleMonoGauss(m0.x,     m0.y,     coarseW, mSeed0);
                n10 = sampleMonoGauss(m0.x + 1, m0.y,     coarseW, mSeed0);
                n01 = sampleMonoGauss(m0.x,     m0.y + 1, coarseW, mSeed0);
                n11 = sampleMonoGauss(m0.x + 1, m0.y + 1, coarseW, mSeed0);

                uint mSeed1 = gParams.frame_seed ^ 0x9E3779B1u;
                q00 = sampleMonoGauss(m1.x,     m1.y,     coarseW * 2u, mSeed1);
                q10 = sampleMonoGauss(m1.x + 1, m1.y,     coarseW * 2u, mSeed1);
                q01 = sampleMonoGauss(m1.x,     m1.y + 1, coarseW * 2u, mSeed1);
                q11 = sampleMonoGauss(m1.x + 1, m1.y + 1, coarseW * 2u, mSeed1);
            }
            float motA = lerp(lerp(n00, n10, mf0.x), lerp(n01, n11, mf0.x), mf0.y) * 1.5f;
            float motB = lerp(lerp(q00, q10, mf1.x), lerp(q01, q11, mf1.x), mf1.y) * 1.5f;

            float mottleZ = (motA + motB) * 0.70710678f;
            float varScaleMottle = (kA48 + mottleAreaMM2) / max(pxAreaMM2 + mottleAreaMM2, 1e-9f);
            totalNoise += mottleZ * sqrt(mottleShare * varScaleMottle);
        }

        float dGamma = (gParams.grain_mottle.z > 0.05f) ? gParams.grain_mottle.z : 0.5f;
        float clampedD = max(dNet, 0.01f);
        float dMod = (abs(dGamma - 0.5f) < 1e-4f) ? sqrt(clampedD) : pow(clampedD, dGamma);
        dNet += gParams.grain_sigma48 * dMod * totalNoise;
    }

    float carrierD = evalCarrierDensity(float(gx), float(gy), gParams.carrier_rect, gParams.carrier_geom);
    if (carrierD > 0.0f) {
        dNet += carrierD;
    }

    gDevelopedMonoOut.Store(uint2(tid.x + gParams.dst_offset_x, tid.y + gParams.dst_offset_y), dNet);
}
