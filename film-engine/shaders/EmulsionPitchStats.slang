// EmulsionPitchStats.slang — Exact centered statistics + empirical 48 um circular-aperture variance
// across all M x M texels of every density level k in [0..15] for all 4 channels (R, G, B, Silver)
// in a SINGLE GPU dispatch!
// Writes 7 float4s per level (total 112 float4s):
//   out[level * 7 + 0] = mean(R, G, B, W)
//   out[level * 7 + 1] = variance(R, G, B, W)
//   out[level * 7 + 2] = third_central_moment_m3(R, G, B, W)
//   out[level * 7 + 3] = covariance_with_next_level_px(R, G, B, W)
//   out[level * 7 + 4] = empirical_48um_circular_aperture_variance(R, G, B, W)
//   out[level * 7 + 5] = empirical_48um_cross_level_covariance(R, G, B, W)
//   out[level * 7 + 6] = empirical_48um_cross_channel_covariance(RG, GB, RB, 0)
//
// Canonical bindings: buffer(0) Uniform, buffer(1) RWStructuredBuffer<float4> gStatsOut,
//                     texture(0) Texture3D<float4> gPitchDensity.

struct EmulsionPitchStatsParams {
    uint side;    // M (128, 256, or 512)
    uint levels;  // 16
    uint pad0;
    uint pad1;
};

[[vk::binding(0, 0)]] ConstantBuffer<EmulsionPitchStatsParams> gParams;
[[vk::binding(1, 0)]] RWStructuredBuffer<float4>               gStatsOut;
[[vk::binding(2, 0)]] Texture3D<float4>                        gPitchDensity;

groupshared float4 sRedA[256];
groupshared float4 sRedB[256];
groupshared float4 sRedC[256];
groupshared float4 sMeanCur;
groupshared float4 sMeanNxt;

[shader("compute")]
[numthreads(256, 1, 1)]
void emulsionPitchStats(uint3 gtid : SV_GroupThreadID, uint3 gid : SV_GroupID)
{
    uint level = gid.x;
    if (level >= gParams.levels) return;
    uint nextLevel = min(level + 1u, gParams.levels - 1u);
    uint t = gtid.x;
    uint side = gParams.side;
    uint total = side * side;
    float invTotal = 1.0f / float(max(total, 1u));

    // Pass 1: exact mean of `level` and `nextLevel`.
    float4 sumCur = float4(0.0f);
    float4 sumNxt = float4(0.0f);
    for (uint i = t; i < total; i += 256u) {
        int y = int(i / side);
        int x = int(i - uint(y) * side);
        sumCur += gPitchDensity.Load(int4(x, y, int(level), 0));
        if (nextLevel != level) {
            sumNxt += gPitchDensity.Load(int4(x, y, int(nextLevel), 0));
        }
    }
    sRedA[t] = sumCur;
    sRedB[t] = sumNxt;
    GroupMemoryBarrierWithGroupSync();

    for (uint s = 128u; s > 0u; s >>= 1u) {
        if (t < s) {
            sRedA[t] += sRedA[t + s];
            sRedB[t] += sRedB[t + s];
        }
        GroupMemoryBarrierWithGroupSync();
    }
    if (t == 0u) {
        sMeanCur = sRedA[0] * invTotal;
        sMeanNxt = (nextLevel != level) ? (sRedB[0] * invTotal) : sMeanCur;
    }
    GroupMemoryBarrierWithGroupSync();

    float4 meanCur = sMeanCur;
    float4 meanNxt = sMeanNxt;

    // Pass 2: exact centered variance (m2), third moment (m3), and cross-level covariance (cov).
    float4 m2 = float4(0.0f);
    float4 m3 = float4(0.0f);
    float4 cov = float4(0.0f);
    for (uint i = t; i < total; i += 256u) {
        int y = int(i / side);
        int x = int(i - uint(y) * side);
        float4 dc = gPitchDensity.Load(int4(x, y, int(level), 0)) - meanCur;
        float4 dc2 = dc * dc;
        m2 += dc2;
        m3 += dc2 * dc;
        if (nextLevel != level) {
            float4 dn = gPitchDensity.Load(int4(x, y, int(nextLevel), 0)) - meanNxt;
            cov += dc * dn;
        } else {
            cov += dc2;
        }
    }
    sRedA[t] = m2;
    sRedB[t] = m3;
    sRedC[t] = cov;
    GroupMemoryBarrierWithGroupSync();

    for (uint s = 128u; s > 0u; s >>= 1u) {
        if (t < s) {
            sRedA[t] += sRedA[t + s];
            sRedB[t] += sRedB[t + s];
            sRedC[t] += sRedC[t + s];
        }
        GroupMemoryBarrierWithGroupSync();
    }
    if (t == 0u) {
        uint base = level * 7u;
        gStatsOut[base + 0u] = meanCur;
        gStatsOut[base + 1u] = sRedA[0] * invTotal;
        gStatsOut[base + 2u] = sRedB[0] * invTotal;
        gStatsOut[base + 3u] = sRedC[0] * invTotal;
    }
    GroupMemoryBarrierWithGroupSync();

    // Pass 3: exact empirical 48 um circular-aperture variance & cross-level covariance directly on
    // post-Box, post-PSF density across 32x32 = 1024 overlapping 48 um apertures (Nyquist for apMean^2!)
    // on the 384x384 um tile. Stagger sub-center parities when step=2 so all texel parities contribute.
    float rTex = float(side) * (24.0f / 384.0f);
    float rTex2 = rTex * rTex;
    int iRad = int(ceil(rTex));
    int step = (side >= 512u) ? 2 : 1;
    float cellStep = float(side) * (1.0f / 32.0f);
    int iSide = int(side);
    uint gx0 = (t & 15u) * 2u;
    uint gy0 = (t >> 4u) * 2u;

    float4 sumVar = float4(0.0f);
    float4 sumCov = float4(0.0f);
    float4 sumCross = float4(0.0f);
    for (uint oy = 0u; oy < 2u; ++oy) {
        for (uint ox = 0u; ox < 2u; ++ox) {
            float cx = (float(gx0 + ox) + 0.5f) * cellStep;
            float cy = (float(gy0 + oy) + 0.5f) * cellStep;
            int ix0 = int(floor(cx)) - iRad + int(ox & uint(step - 1));
            int ix1 = int(floor(cx)) + iRad;
            int iy0 = int(floor(cy)) - iRad + int(oy & uint(step - 1));
            int iy1 = int(floor(cy)) + iRad;

            float4 apSumCur = float4(0.0f);
            float4 apSumNxt = float4(0.0f);
            float wCnt = 0.0f;
            for (int y = iy0; y <= iy1; y += step) {
                float dy = (float(y) + 0.5f) - cy;
                float dy2 = dy * dy;
                if (dy2 > rTex2) continue;
                int wy = y % iSide;
                if (wy < 0) wy += iSide;
                for (int x = ix0; x <= ix1; x += step) {
                    float dx = (float(x) + 0.5f) - cx;
                    if (dx * dx + dy2 <= rTex2) {
                        int wx = x % iSide;
                        if (wx < 0) wx += iSide;
                        apSumCur += gPitchDensity.Load(int4(wx, wy, int(level), 0)) - meanCur;
                        if (nextLevel != level) {
                            apSumNxt += gPitchDensity.Load(int4(wx, wy, int(nextLevel), 0)) - meanNxt;
                        }
                        wCnt += 1.0f;
                    }
                }
            }
            float4 apMeanCur = (wCnt > 0.0f) ? (apSumCur / wCnt) : float4(0.0f);
            float4 apMeanNxt = (nextLevel != level) ? ((wCnt > 0.0f) ? (apSumNxt / wCnt) : float4(0.0f)) : apMeanCur;
            sumVar += apMeanCur * apMeanCur;
            sumCov += apMeanCur * apMeanNxt;
            sumCross += float4(apMeanCur.x * apMeanCur.y, apMeanCur.y * apMeanCur.z, apMeanCur.x * apMeanCur.z, 0.0f);
        }
    }
    sRedA[t] = sumVar * 0.25f;
    sRedB[t] = sumCov * 0.25f;
    sRedC[t] = sumCross * 0.25f;
    GroupMemoryBarrierWithGroupSync();

    for (uint s = 128u; s > 0u; s >>= 1u) {
        if (t < s) {
            sRedA[t] += sRedA[t + s];
            sRedB[t] += sRedB[t + s];
            sRedC[t] += sRedC[t + s];
        }
        GroupMemoryBarrierWithGroupSync();
    }
    if (t == 0u) {
        uint base = level * 7u;
        gStatsOut[base + 4u] = sRedA[0] * (1.0f / 256.0f);
        gStatsOut[base + 5u] = sRedB[0] * (1.0f / 256.0f);
        gStatsOut[base + 6u] = sRedC[0] * (1.0f / 256.0f);
    }
}
