// BayesSolve.slang: the posterior spectrum of every expert at every colour and passive brightness, for the
// Tier 1B exposure table. Voxels are (face * (albedo_dim - 1) + slice) * N * N + v * N + u.
//
// Canonical bindings:
//   buffer(0) ConstantBuffer<BayesBuildParams>
//   buffer(1) ConstantBuffer<BayesRange>
//   buffer(2) StructuredBuffer<float>     (factored RPR3 generative prior, about 26 KB)
//   buffer(3) StructuredBuffer<float4>    (BayesColours)
//   buffer(4) RWStructuredBuffer<uint>    (kPosteriorWords per expert, the experts side by side)

#include "common/bayes_exposure.slang"

[[vk::binding(0, 0)]] ConstantBuffer<BayesBuildParams> gParams;
[[vk::binding(1, 0)]] ConstantBuffer<BayesRange>       gRange;
[[vk::binding(2, 0)]] StructuredBuffer<float>          gPriorBuf;
[[vk::binding(3, 0)]] StructuredBuffer<float4>         gColours;
[[vk::binding(4, 0)]] RWStructuredBuffer<uint>         gPosterior;

#include "common/bayes_modes.slang"

[shader("compute")]
[numthreads(16, 4, 1)]
void bayesSolve(uint3 gid : SV_GroupID, uint3 ltid : SV_GroupThreadID)
{
    uint N = gParams.grid_n;
    uint P = gParams.albedo_dim - 1u;
    uint M = min(gParams.expert_count, kMaxM);
    uint R = min(gParams.subspace_rank, kMaxR);
    uint m = ltid.x;

    loadModes(ltid.y * 16u + ltid.x);
    GroupMemoryBarrierWithGroupSync();

    uint at = gid.x * 4u + ltid.y;
    uint voxel = gRange.first + at;
    if (at >= gRange.count || m >= M) return;
    uint u = voxel % N, v = (voxel / N) % N, vz = voxel / (N * N);
    float3 qUnit = bayesColour(vz / P, u, v, N);
    float yFace = dot(qUnit, gParams.cam_luma_weights.xyz);
    float ceiling = gColours[2u * (((vz / P) * N + v) * N + u) + 1u].x;
    if (!bayesNeedsExperts(yFace, ceiling, bayesNeutralGate(qUnit, gParams.cam_luma_weights.w))) return;

    float lum = bayesSliceLuminance(vz % P, ceiling, gParams);
    float3 targetQ = qUnit * (lum / yFace);
    float targetScale = max(abs(targetQ.x) + abs(targetQ.y) + abs(targetQ.z), 1e-6f);
    float resScale = gPriorBuf[gParams.off_res_scale + m];
    uint covBase = gParams.off_cov_sub;

    float z[kBands];
    float mu[kBands];
    float meanAvg = 0.0f;
    for (uint i = 0u; i < kBands; ++i) {
        mu[i] = gPriorBuf[gParams.off_mean + i * M + m];
        meanAvg += mu[i];
    }
    float lumIn = clamp(lum, 1e-4f, 0.9999f);
    float initShift = clamp(log(lumIn / (1.0f - lumIn)) - meanAvg * (1.0f / float(kBands)), -3.0f, 3.0f);
    for (uint i = 0u; i < kBands; ++i) z[i] = clamp(mu[i] + 0.35f * initShift, -20.0f, 20.0f);

    float sl[kBands];
    float dz[kBands];
    float4 jx[kModes], jy[kModes], jz[kModes];   // J times the modes, by channel
    float4 cx[4], cy[4], cz[4];                  // the first 16 of those times the expert's covariance
    float3 gd, go, lam;                          // G's diagonal and its 01, 02, 12; the multipliers
    float err, logDet;

    // Factored KKT damped Newton. The last pass only reads where it has come to.
    for (uint iter = 0u; ; ++iter) {
        float3 pred = float3(0.0f);
        float3 jdz  = float3(0.0f);
        gd = float3(0.0f);
        go = float3(0.0f);
        for (uint i = 0u; i < kBands; ++i) {
            float ri = sigmoidF(z[i]);
            float si = max(ri * (1.0f - ri), 1e-10f);
            sl[i] = si;
            float3 oi = gParams.obs_cam[i].xyz;
            float3 ji = oi * si;
            pred += oi * ri;
            jdz  += ji * (z[i] - mu[i]);
            float3 dj = (resScale * sDTail[i]) * ji;
            gd += dj * ji;
            go += dj.xxy * ji.yzz;
        }
        // G = (J B^T) S_m (J B^T)^T + s_m (J V^T)(J V^T)^T + s_m J diag(d_tail) J^T
        PROJECT(obs_cam, jx, jy, jz)
        COVARIANCE(jx, jy, jz, cx, cy, cz)
        for (uint g = 0u; g < 4u; ++g) {
            gd += float3(dot(cx[g], jx[g]), dot(cy[g], jy[g]), dot(cz[g], jz[g]));
            go += float3(dot(cx[g], jy[g]), dot(cx[g], jz[g]), dot(cy[g], jz[g]));
        }
        for (uint g = 4u; g < kModes; ++g) {
            gd += resScale * float3(dot(jx[g], jx[g]), dot(jy[g], jy[g]), dot(jz[g], jz[g]));
            go += resScale * float3(dot(jx[g], jy[g]), dot(jx[g], jz[g]), dot(jy[g], jz[g]));
        }

        float3 res = targetQ - pred;
        err = max(abs(res.x), max(abs(res.y), abs(res.z))) / targetScale;
        float reg = max(1e-10f * (gd.x + gd.y + gd.z), 1e-20f);
        float3 inv0, inv1, inv2;
        logDet = 50.0f;
        lam = float3(0.0f);
        if (!choleskyInvLogDet3(gd.x + reg, go.x, go.y, gd.y + reg, go.z, gd.z + reg, inv0, inv1, inv2, logDet)) {
            logDet = 50.0f;
            break;
        }
        float3 rhs = res + jdz;
        lam = float3(dot(inv0, rhs), dot(inv1, rhs), dot(inv2, rhs));
        if (iter == kIters) break;

        float4 w0 = cx[0] * lam.x + cy[0] * lam.y + cz[0] * lam.z;
        float4 w1 = cx[1] * lam.x + cy[1] * lam.y + cz[1] * lam.z;
        float4 w2 = cx[2] * lam.x + cy[2] * lam.y + cz[2] * lam.z;
        float4 w3 = cx[3] * lam.x + cy[3] * lam.y + cz[3] * lam.z;
        float4 w4 = resScale * (jx[4] * lam.x + jy[4] * lam.y + jz[4] * lam.z);
        float4 w5 = resScale * (jx[5] * lam.x + jy[5] * lam.y + jz[5] * lam.z);
        float maxStep = 0.0f;
        for (uint i = 0u; i < kBands; ++i) {
            float step = mu[i] - z[i] + (resScale * sDTail[i] * sl[i]) * dot(gParams.obs_cam[i].xyz, lam)
                       + dot(w0, sM[i]) + dot(w1, sM[kBands + i]) + dot(w2, sM[2u * kBands + i])
                       + dot(w3, sM[3u * kBands + i]) + dot(w4, sM[4u * kBands + i]) + dot(w5, sM[5u * kBands + i]);
            dz[i] = step;
            maxStep = max(maxStep, abs(step));
        }
        if (err < 1e-5f && maxStep < 1e-4f) break;
        float damping = (maxStep > 1.5f) ? (1.5f / maxStep) : 1.0f;
        for (uint i = 0u; i < kBands; ++i) z[i] = clamp(z[i] + damping * dz[i], -kLogitRange, kLogitRange);
    }

    // Laplace marginal likelihood
    float3 Glam = float3(gd.x * lam.x + go.x * lam.y + go.y * lam.z,
                         go.x * lam.x + gd.y * lam.y + go.z * lam.z,
                         go.y * lam.x + go.z * lam.y + gd.z * lam.z);
    float feasPen = (err < 1e-3f) ? 0.0f : (-1e4f * err * err);
    float lml = -0.5f * max(dot(lam, Glam), 0.0f) - 0.5f * logDet + feasPen;
    float logWeight = gPriorBuf[gParams.off_log_pi + m] + lml / max(gParams.bma_temp, 1e-4f);

    uint base = voxel * kPosteriorWords * M + m;
    for (uint w = 0u; w + 1u < kPosteriorWords; ++w) {
        uint lo = 2u * w, hi = min(lo + 1u, kBands - 1u);
        float2 s = clamp(float2(z[lo], z[hi]) * (0.5f / kLogitRange) + 0.5f, float2(0.0f), float2(1.0f));
        uint2 q = uint2(s * 65535.0f + 0.5f);
        gPosterior[base + w * M] = q.x | (q.y << 16u);
    }
    gPosterior[base + (kPosteriorWords - 1u) * M] = asuint(logWeight);
}
