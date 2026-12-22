// Reading the RPR3 prior's modes and projecting on them. Include after gParams and gPriorBuf.

// The prior's shared basis and residual modes, four modes to a float4, for the workgroup.
groupshared float4 sM[kModes * kBands];
groupshared float  sDTail[kBands];

void loadModes(uint linearTid)
{
    uint R = min(gParams.subspace_rank, kMaxR);
    for (uint idx = linearTid; idx < kModes * kBands; idx += 64u) {
        uint g = idx / kBands, i = idx % kBands;
        float4 four = float4(0.0f);
        for (uint c = 0u; c < 4u; ++c) {
            uint k = g * 4u + c;
            if (k < kMaxR) {
                if (k < R) four[c] = gPriorBuf[gParams.off_basis + k * kBands + i];
            } else {
                four[c] = gPriorBuf[gParams.off_res_cov + (k - kMaxR) * kBands + i];
            }
        }
        sM[idx] = four;
    }
    uint diagOff = gParams.off_res_cov + kResK * kBands;
    for (uint idx = linearTid; idx < kBands; idx += 64u) sDTail[idx] = gPriorBuf[diagOff + idx];
}

// Every mode summed against slope-weighted channel rows. Macros, as arrays passed to a function are copied.
#define PROJECT(ROWS, ox, oy, oz) \
    for (uint h = 0u; h < kModes; h += 3u) { \
        float4 px0 = float4(0.0f), py0 = float4(0.0f), pz0 = float4(0.0f); \
        float4 px1 = float4(0.0f), py1 = float4(0.0f), pz1 = float4(0.0f); \
        float4 px2 = float4(0.0f), py2 = float4(0.0f), pz2 = float4(0.0f); \
        for (uint i = 0u; i < kBands; ++i) { \
            float3 r = gParams.ROWS[i].xyz * sl[i]; \
            float4 b0 = sM[(h + 0u) * kBands + i]; px0 += r.x * b0; py0 += r.y * b0; pz0 += r.z * b0; \
            float4 b1 = sM[(h + 1u) * kBands + i]; px1 += r.x * b1; py1 += r.y * b1; pz1 += r.z * b1; \
            float4 b2 = sM[(h + 2u) * kBands + i]; px2 += r.x * b2; py2 += r.y * b2; pz2 += r.z * b2; \
        } \
        ox[h + 0u] = px0; oy[h + 0u] = py0; oz[h + 0u] = pz0; \
        ox[h + 1u] = px1; oy[h + 1u] = py1; oz[h + 1u] = pz1; \
        ox[h + 2u] = px2; oy[h + 2u] = py2; oz[h + 2u] = pz2; \
    }
// The first 16 of those times the expert's covariance.
#define COVARIANCE(ax, ay, az, ox, oy, oz) \
    for (uint g = 0u; g < 4u; ++g) { \
        float4 px = float4(0.0f), py = float4(0.0f), pz = float4(0.0f); \
        for (uint l = 0u; l < R; ++l) { \
            uint at = covBase + l * M + m, step = R * M, k = g * 4u; \
            float4 c = float4(gPriorBuf[at + k * step], gPriorBuf[at + (k + 1u) * step], \
                              gPriorBuf[at + (k + 2u) * step], gPriorBuf[at + (k + 3u) * step]); \
            px += c * ax[l >> 2][l & 3u]; py += c * ay[l >> 2][l & 3u]; pz += c * az[l >> 2][l & 3u]; \
        } \
        ox[g] = px; oy[g] = py; oz[g] = pz; \
    }
