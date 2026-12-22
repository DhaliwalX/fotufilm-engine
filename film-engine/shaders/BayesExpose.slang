// BayesExpose.slang: what a film's layers get from the solved spectra, the Tier 1B exposure table itself.
// Voxels are (face * albedo_dim + slice) * N * N + v * N + u, as the table is laid out.
//
// Canonical bindings:
//   buffer(0) ConstantBuffer<BayesBuildParams>
//   buffer(1) ConstantBuffer<BayesRange>
//   buffer(2) StructuredBuffer<float>     (factored RPR3 generative prior, about 26 KB)
//   buffer(3) StructuredBuffer<float4>    (BayesColours)
//   buffer(4) StructuredBuffer<uint>      (BayesSolve)
//   buffer(5) RWStructuredBuffer<float4>  (3 * albedo_dim * N * N exposures per unit camera peak; .w the ceiling)

#include "common/bayes_exposure.slang"

[[vk::binding(0, 0)]] ConstantBuffer<BayesBuildParams> gParams;
[[vk::binding(1, 0)]] ConstantBuffer<BayesRange>       gRange;
[[vk::binding(2, 0)]] StructuredBuffer<float>          gPriorBuf;
[[vk::binding(3, 0)]] StructuredBuffer<float4>         gColours;
[[vk::binding(4, 0)]] StructuredBuffer<uint>           gPosterior;
[[vk::binding(5, 0)]] RWStructuredBuffer<float4>       gOutLut;

#include "common/bayes_modes.slang"

groupshared float4 sExpertOut[4u * kMaxM];

// The film's exposure to the fitted emission spectrum.
float3 emissionExposure(float4 fit)
{
    float3 e = float3(0.0f);
    for (uint i = 0u; i < kBands; ++i) {
        float4 oc = gParams.obs_cam[i];
        if (oc.w <= 1e-10f) continue;
        float s = exp(max((fit.x * oc.x + fit.y * oc.y) / oc.w - fit.z, -80.0f)) * fit.w;
        e += s * gParams.film_weights[i].xyz;
    }
    return max(e, float3(0.0f));
}

[shader("compute")]
[numthreads(16, 4, 1)]
void bayesExpose(uint3 gid : SV_GroupID, uint3 ltid : SV_GroupThreadID)
{
    uint N = gParams.grid_n;
    uint S = gParams.albedo_dim;
    uint P = S - 1u;
    uint M = min(gParams.expert_count, kMaxM);
    uint R = min(gParams.subspace_rank, kMaxR);
    uint m = ltid.x;

    loadModes(ltid.y * 16u + ltid.x);
    GroupMemoryBarrierWithGroupSync();

    uint at = gid.x * 4u + ltid.y;
    uint voxel = gRange.first + at;
    bool inBounds = at < gRange.count;
    uint u = voxel % N, v = (voxel / N) % N, vz = voxel / (N * N);
    uint face = vz / S, slice = vz % S;
    uint colour = (face * N + v) * N + u;
    float3 qUnit = bayesColour(face, u, v, N);
    float yFace = dot(qUnit, gParams.cam_luma_weights.xyz);
    float ceiling = inBounds ? gColours[2u * colour + 1u].x : 0.0f;
    float neutGate = bayesNeutralGate(qUnit, gParams.cam_luma_weights.w);

    if (inBounds && slice < P && m < M && bayesNeedsExperts(yFace, ceiling, neutGate)) {
        float peakSlice = bayesSliceLuminance(slice, ceiling, gParams) / yFace;
        float resScale = gPriorBuf[gParams.off_res_scale + m];
        uint covBase = gParams.off_cov_sub;
        uint base = (((face * P + slice) * N + v) * N + u) * kPosteriorWords * M + m;

        float3 E_m = float3(0.0f), priorVar = float3(0.0f);
        float3 gd = float3(0.0f), go = float3(0.0f);
        float3 jw0 = float3(0.0f), jw1 = float3(0.0f), jw2 = float3(0.0f);
        float sl[kBands];
        uint pair = 0u;
        for (uint i = 0u; i < kBands; ++i) {
            if ((i & 1u) == 0u) pair = gPosterior[base + (i >> 1u) * M];
            else pair >>= 16u;
            float ri = sigmoidF((float(pair & 0xFFFFu) * (2.0f / 65535.0f) - 1.0f) * kLogitRange);
            float si = max(ri * (1.0f - ri), 1e-10f);
            sl[i] = si;
            float3 fi = gParams.film_weights[i].xyz;
            float3 ji = gParams.obs_cam[i].xyz * si;
            float3 wi = fi * si;
            E_m += ri * fi;
            float di = resScale * sDTail[i];
            float3 dj = di * ji;
            gd += dj * ji;
            go += dj.xxy * ji.yzz;
            priorVar += di * (wi * wi);
            jw0 += dj.x * wi;
            jw1 += dj.y * wi;
            jw2 += dj.z * wi;
        }

        // Exact factored Jensen variance of what the film gets, given what the camera saw
        float4 jx[kModes], jy[kModes], jz[kModes], cx[4], cy[4], cz[4];
        float4 fx[kModes], fy[kModes], fz[kModes], ex[4], ey[4], ez[4];
        PROJECT(obs_cam, jx, jy, jz)
        COVARIANCE(jx, jy, jz, cx, cy, cz)
        PROJECT(film_weights, fx, fy, fz)
        COVARIANCE(fx, fy, fz, ex, ey, ez)
        for (uint g = 0u; g < kModes; ++g) {
            float4 ax = resScale * jx[g], ay = resScale * jy[g], az = resScale * jz[g];
            float4 bx = resScale * fx[g], by = resScale * fy[g], bz = resScale * fz[g];
            if (g < 4u) {
                ax = cx[g]; ay = cy[g]; az = cz[g];
                bx = ex[g]; by = ey[g]; bz = ez[g];
            }
            gd += float3(dot(ax, jx[g]), dot(ay, jy[g]), dot(az, jz[g]));
            go += float3(dot(ax, jy[g]), dot(ax, jz[g]), dot(ay, jz[g]));
            priorVar += float3(dot(bx, fx[g]), dot(by, fy[g]), dot(bz, fz[g]));
            jw0 += float3(dot(ax, fx[g]), dot(ax, fy[g]), dot(ax, fz[g]));
            jw1 += float3(dot(ay, fx[g]), dot(ay, fy[g]), dot(ay, fz[g]));
            jw2 += float3(dot(az, fx[g]), dot(az, fy[g]), dot(az, fz[g]));
        }
        float reg = max(1e-10f * (gd.x + gd.y + gd.z), 1e-20f);
        float3 inv0, inv1, inv2;
        float logDet;
        bool okDet = choleskyInvLogDet3(gd.x + reg, go.x, go.y, gd.y + reg, go.z, gd.z + reg, inv0, inv1, inv2, logDet);

        float3 jensen = float3(0.0f);
        if (gParams.jensen_weight > 0.0f && okDet) {
            float3 c0 = float3(jw0.x, jw1.x, jw2.x);
            float3 c1 = float3(jw0.y, jw1.y, jw2.y);
            float3 c2 = float3(jw0.z, jw1.z, jw2.z);
            float3 obsVar = float3(
                dot(c0, float3(dot(inv0, c0), dot(inv1, c0), dot(inv2, c0))),
                dot(c1, float3(dot(inv0, c1), dot(inv1, c1), dot(inv2, c1))),
                dot(c2, float3(dot(inv0, c2), dot(inv1, c2), dot(inv2, c2)))
            );
            float3 postVar = max(priorVar - obsVar, float3(0.0f));
            float3 eSafe = max(E_m, float3(1e-12f));
            float invLn2 = 1.44269504089f;
            jensen = -gParams.jensen_weight * min(postVar / (eSafe * eSafe), float3(0.35f)) * invLn2;
        }
        float3 log2E = log2(max(E_m / max(peakSlice, 1e-12f), float3(1e-12f))) + jensen;
        sExpertOut[ltid.y * kMaxM + m] = float4(log2E, asfloat(gPosterior[base + (kPosteriorWords - 1u) * M]));
    }

    GroupMemoryBarrierWithGroupSync();

    // Lane 0 of each voxel weighs the experts and writes the entry
    if (!inBounds || m != 0u) return;
    if (yFace <= 1e-6f) {
        gOutLut[voxel] = float4(0.0f);
    } else if (slice == P || ceiling <= 1e-5f) {
        gOutLut[voxel] = float4(emissionExposure(gColours[2u * colour]), ceiling);
    } else if (neutGate > 1.0f - 1e-6f) {
        gOutLut[voxel] = float4(gParams.flat_exposure.xyz, ceiling);
    } else {
        uint row = ltid.y * kMaxM;
        float maxLp = -1e30f;
        for (uint e = 0u; e < M; ++e) maxLp = max(maxLp, sExpertOut[row + e].w);
        float sumResp = 0.0f;
        float3 accLog2 = float3(0.0f);
        for (uint e = 0u; e < M; ++e) {
            float4 eo = sExpertOut[row + e];
            float w = exp(max(eo.w - maxLp, -80.0f));
            sumResp += w;
            accLog2 += w * eo.xyz;
        }
        float3 expBayes = exp2(accLog2 / max(sumResp, 1e-30f));
        if (neutGate > 1e-5f) expBayes = lerp(expBayes, gParams.flat_exposure.xyz, neutGate);
        gOutLut[voxel] = float4(max(expBayes, float3(0.0f)), ceiling);
    }
}
