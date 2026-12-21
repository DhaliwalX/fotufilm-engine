// BuildBayesExposureLUT.slang — High-throughput GPU Tier 1B Sensor-Native Direct Inversion LUT builder.
// Solves the exact Hierarchical Multi-Modal Logit-Normal Bayesian inverse problem directly in
// white-balanced camera-linear sensor space (O = C_cam * diag(E_cap)), completely bypassing
// lossy 3x3 camera-to-working-space matrices.
//
// Performance architecture:
//   - Factored covariance: Sigma_m = B^T S_m B + s_m (V^T V + diag(d_tail)) (R <= 16, K = 8),
//     eliminating the 81x81 dense inner loop and all 81-element JC0/JC1/JC2 stack arrays while
//     matching the full 81x81 covariance to <0.02% mean Frobenius error.
//   - Expert-parallel workgroups: [numthreads(16, 4, 1)] maps 16 expert lanes across 4 voxels per
//     workgroup, loading B, V, and d_tail once into ~9 KB groupshared SRAM (< 16 KB WebGPU limit)
//     and reading transposed expert means & subspace covariances fully coalesced across SIMD lanes.
//   - All barriers execute in strictly uniform control flow (Metal, WebGPU WGSL, and Vulkan safe).
//
// Canonical bindings:
//   buffer(0) ConstantBuffer<BayesBuildParams>
//   buffer(1) StructuredBuffer<float>          (factored RPR3 generative prior ~26 KB)
//   buffer(2) RWStructuredBuffer<float4>       (output 3 * albedo_dim * N * N RGBA32Float LUT)

#include "common/spectral_math.slang"

struct BayesBuildParams {
    uint   grid_n;          // 33 (or 49)
    uint   albedo_dim;      // 10 (9 passive slices + 1 emission slice)
    uint   expert_count;    // M (14, max 16)
    uint   subspace_rank;   // R (16, max 16)

    uint   off_basis;       // float offset in gPriorBuf: shared_basis [R * 81]
    uint   off_res_cov;     // float offset in gPriorBuf: resV [8 * 81] followed immediately by resDiag [81]
    uint   off_log_pi;      // float offset in gPriorBuf: expert_log_pi [M]
    uint   off_res_scale;   // float offset in gPriorBuf: expert_res_scale [M]

    uint   off_mean;        // float offset in gPriorBuf: coalesced expert_mean [81 * M]
    uint   off_cov_sub;     // float offset in gPriorBuf: coalesced expert_cov_sub [R * R * M]
    float  bma_temp;        // 1.45
    float  jensen_weight;   // 0.5

    float  passive_ceiling; // 0.92
    float  floor_frac;      // 0.004
    float  floor_luminance; // 2.5e-4
    float  emission_span;   // 36.0

    float4 cam_luma_weights; // xyz = luminance weights in white-balanced camera space (sum == 1), w = neutral_gate
    float4 flat_exposure;    // xyz = exact flat neutral (r=1) exposure under film_weights, w = unused
    float4 obs_cam[81];      // xyz = white-balanced camera operator O_cam[c][i] (sum_i O_cam[c][i] == 1), w = O_0+O_1+O_2
    float4 film_weights[81]; // xyz = (scene_illum / sceneY) * film_sens[c] / refDenom[c], w = unused
};

[[vk::binding(0, 0)]] ConstantBuffer<BayesBuildParams> gParams;
[[vk::binding(1, 0)]] StructuredBuffer<float>          gPriorBuf;
[[vk::binding(2, 0)]] RWStructuredBuffer<float4>       gOutLut;

static const uint kBands = 81u;
static const uint kMaxR  = 16u;
static const uint kResK  = 8u;
static const uint kMaxM  = 16u;

// Total threadgroup SRAM = 5184 + 2592 + 324 + 64 + 1024 = 9,188 bytes (< 16 KB WebGPU baseline!)
groupshared float  sB[kMaxR * kBands];
groupshared float  sV[kResK * kBands];
groupshared float  sDTail[kBands];
groupshared float4 sVoxelMeta[4];
groupshared float4 sExpertOut[4 * kMaxM];

float sigmoidF(float z)
{
    float c = clamp(z, -24.0f, 24.0f);
    return 1.0f / (1.0f + exp(-c));
}

// Analytical 3x3 symmetric positive-definite inverse + log-determinant (Cholesky L*L^T).
bool choleskyInvLogDet3(float a00, float a01, float a02, float a11, float a12, float a22,
                        out float3 invRow0, out float3 invRow1, out float3 invRow2, out float outLogDet)
{
    invRow0 = float3(0.0f);
    invRow1 = float3(0.0f);
    invRow2 = float3(0.0f);
    outLogDet = 50.0f;

    if (a00 <= 1e-24f) return false;
    float l00 = sqrt(a00);
    float invL00 = 1.0f / l00;
    float l10 = a01 * invL00;
    float l20 = a02 * invL00;

    float d11 = a11 - l10 * l10;
    if (d11 <= 1e-24f) return false;
    float l11 = sqrt(d11);
    float invL11 = 1.0f / l11;
    float l21 = (a12 - l20 * l10) * invL11;

    float d22 = a22 - l20 * l20 - l21 * l21;
    if (d22 <= 1e-24f) return false;
    float l22 = sqrt(d22);
    float invL22 = 1.0f / l22;

    outLogDet = 2.0f * (log(l00) + log(l11) + log(l22));

    float m00 = invL00;
    float m10 = -l10 * invL00 * invL11;
    float m11 = invL11;
    float m20 = (l10 * l21 - l20 * l11) * invL00 * invL11 * invL22;
    float m21 = -l21 * invL11 * invL22;
    float m22 = invL22;

    float i00 = m00 * m00 + m10 * m10 + m20 * m20;
    float i01 = m10 * m11 + m20 * m21;
    float i02 = m20 * m22;
    float i11 = m11 * m11 + m21 * m21;
    float i12 = m21 * m22;
    float i22 = m22 * m22;

    invRow0 = float3(i00, i01, i02);
    invRow1 = float3(i01, i11, i12);
    invRow2 = float3(i02, i12, i22);
    return true;
}

// Camera-space MacAdam passive peak limit via the 2D convex zonotope support dual:
//   peak_max(q) = min_{u, v} sum_i max(0, dot(a(u, v), O_i))
// Every (u, v) is an upper bound (weak duality), so the smallest value seen is kept. The objective is
// piecewise linear: its curvature exists only within `eps` of a zero crossing, so a bare Newton step
// overshoots from one linear piece to another and cycles. Three things make it converge:
//   - it starts at the dominant axis (qUnit's channel that is 1), where the objective is sum_i O_dom,i = 1,
//     which is also the hard upper bound for any reflectance in [0, 1];
//   - each step is accepted only if the smoothed objective falls (Armijo backtracking);
//   - the smoothing starts wide and narrows only once the current width has converged.
float solveCameraPassivePeakLimit(float3 qUnit)
{
    float q2 = dot(qUnit, qUnit);
    if (q2 <= 1e-12f) return 0.0f;
    float3 a0 = qUnit / q2;
    float3 qn = qUnit / sqrt(q2);

    float3 refAxis = (abs(qn.x) < 0.8f) ? float3(1.0f, 0.0f, 0.0f) : float3(0.0f, 1.0f, 0.0f);
    float3 e1 = normalize(cross(qn, refAxis));
    float3 e2 = cross(qn, e1);

    float3 axis = (qUnit.x >= qUnit.y && qUnit.x >= qUnit.z) ? float3(1.0f, 0.0f, 0.0f)
                : ((qUnit.y >= qUnit.z) ? float3(0.0f, 1.0f, 0.0f) : float3(0.0f, 0.0f, 1.0f));
    float2 uv = float2(dot(axis - a0, e1), dot(axis - a0, e2));

    const float epsLast = 1e-4f;
    float eps = 3e-2f;
    float best = 1.0f;

    for (int iter = 0; iter < 48; ++iter) {
        float3 a = a0 + uv.x * e1 + uv.y * e2;
        float eps2 = eps * eps;
        float gu = 0.0f, gv = 0.0f, h00 = 0.0f, h01 = 0.0f, h11 = 0.0f, f0 = 0.0f;
        for (uint i = 0u; i < kBands; ++i) {
            float3 oi = gParams.obs_cam[i].xyz;
            float x = dot(a, oi);
            float p1 = dot(e1, oi);
            float p2 = dot(e2, oi);
            float root = sqrt(x * x + eps2);
            float s = 0.5f * (1.0f + x / root);
            float d2 = 0.5f * eps2 / (root * root * root);
            f0 += 0.5f * (x + root);
            gu += s * p1;
            gv += s * p2;
            h00 += d2 * p1 * p1;
            h01 += d2 * p1 * p2;
            h11 += d2 * p2 * p2;
        }
        float ridge = 1e-6f * (h00 + h11) + 1e-12f;
        h00 += ridge;
        h11 += ridge;
        float det = h00 * h11 - h01 * h01;
        float2 stepUV = (det > 0.0f)
            ? float2(-(h11 * gu - h01 * gv) / det, -(h00 * gv - h01 * gu) / det)
            : float2(-gu, -gv);
        float slope = gu * stepUV.x + gv * stepUV.y;

        float t = 1.0f;
        bool moved = false;
        if (slope < 0.0f) {
            for (int ls = 0; ls < 8; ++ls) {
                float2 uvTry = uv + t * stepUV;
                float3 aTry = a0 + uvTry.x * e1 + uvTry.y * e2;
                float fSoft = 0.0f, fHard = 0.0f;
                for (uint i = 0u; i < kBands; ++i) {
                    float x = dot(aTry, gParams.obs_cam[i].xyz);
                    fSoft += 0.5f * (x + sqrt(x * x + eps2));
                    fHard += max(x, 0.0f);
                }
                if (fSoft <= f0 + 1e-4f * t * slope) {
                    uv = uvTry;
                    best = min(best, fHard);
                    moved = true;
                    break;
                }
                t *= 0.5f;
            }
        }
        if (!moved || -slope <= 1e-2f * max(f0, 1e-3f)) {
            if (eps <= epsLast) break;
            eps = max(0.25f * eps, epsLast);
        }
    }
    return max(best, 0.0f);
}

// Camera-space bandwidth-guarded MaxEnt emission exposure per unit camera peak.
float3 solveCameraEmissionExposure(float3 qUnit)
{
    float qSum = qUnit.x + qUnit.y + qUnit.z;
    if (qSum <= 1e-8f) return float3(0.0f);
    float tx = qUnit.x / qSum;
    float ty = qUnit.y / qSum;

    float c0 = 0.0f;
    float c1 = 0.0f;
    float spanCap = max(gParams.emission_span, 8.0f);

    for (int iter = 0; iter < 24; ++iter) {
        float uMax = -1e30f;
        float uMin =  1e30f;
        for (uint i = 0u; i < kBands; ++i) {
            float4 oc = gParams.obs_cam[i];
            if (oc.w <= 1e-10f) continue;
            float invW = 1.0f / oc.w;
            float e = c0 * (oc.x * invW) + c1 * (oc.y * invW);
            uMax = max(uMax, e);
            uMin = min(uMin, e);
        }
        float sumW = 0.0f, sx = 0.0f, sy = 0.0f, sxx = 0.0f, sxy = 0.0f, syy = 0.0f;
        for (uint i = 0u; i < kBands; ++i) {
            float4 oc = gParams.obs_cam[i];
            if (oc.w <= 1e-10f) continue;
            float invW = 1.0f / oc.w;
            float px = oc.x * invW;
            float py = oc.y * invW;
            float w = oc.w * exp(max((c0 * px + c1 * py) - uMax, -80.0f));
            sumW += w;
            sx   += w * px;
            sy   += w * py;
            sxx  += w * px * px;
            sxy  += w * px * py;
            syy  += w * py * py;
        }
        float invS = 1.0f / max(sumW, 1e-30f);
        float mx = sx * invS;
        float my = sy * invS;
        float gx = mx - tx;
        float gy = my - ty;
        if (gx * gx + gy * gy < 1e-10f) break;

        float h00 = max(sxx * invS - mx * mx, 0.0f) + 1e-6f;
        float h01 = sxy * invS - mx * my;
        float h11 = max(syy * invS - my * my, 0.0f) + 1e-6f;
        float det = h00 * h11 - h01 * h01;
        if (det <= 1e-18f) break;
        float s0 = -( h11 * gx - h01 * gy) / det;
        float s1 = -(-h01 * gx + h00 * gy) / det;
        float sn = sqrt(s0 * s0 + s1 * s1);
        if (sn > 4.0f) {
            float sc = 4.0f / sn;
            s0 *= sc;
            s1 *= sc;
        }
        float nc0 = c0 + s0;
        float nc1 = c1 + s1;
        float nMax = -1e30f, nMin = 1e30f;
        for (uint i = 0u; i < kBands; ++i) {
            float4 oc = gParams.obs_cam[i];
            if (oc.w <= 1e-10f) continue;
            float invW = 1.0f / oc.w;
            float e = nc0 * (oc.x * invW) + nc1 * (oc.y * invW);
            nMax = max(nMax, e);
            nMin = min(nMin, e);
        }
        float curSpan = uMax - uMin;
        float newSpan = nMax - nMin;
        if (newSpan > spanCap) {
            float t = clamp((spanCap - curSpan) / max(newSpan - curSpan, 1e-6f), 0.0f, 1.0f);
            c0 += t * s0;
            c1 += t * s1;
            break;
        }
        c0 = nc0;
        c1 = nc1;
    }

    float uMax = -1e30f;
    for (uint i = 0u; i < kBands; ++i) {
        float4 oc = gParams.obs_cam[i];
        if (oc.w <= 1e-10f) continue;
        float invW = 1.0f / oc.w;
        uMax = max(uMax, c0 * (oc.x * invW) + c1 * (oc.y * invW));
    }
    float denom = 0.0f;
    for (uint i = 0u; i < kBands; ++i) {
        float4 oc = gParams.obs_cam[i];
        if (oc.w <= 1e-10f) continue;
        float invW = 1.0f / oc.w;
        denom += oc.w * exp(max((c0 * (oc.x * invW) + c1 * (oc.y * invW)) - uMax, -80.0f));
    }
    float scaleS = qSum / max(denom, 1e-30f);

    float3 expOut = float3(0.0f);
    for (uint i = 0u; i < kBands; ++i) {
        float4 oc = gParams.obs_cam[i];
        if (oc.w <= 1e-10f) continue;
        float invW = 1.0f / oc.w;
        float si = exp(max((c0 * (oc.x * invW) + c1 * (oc.y * invW)) - uMax, -80.0f)) * scaleS;
        expOut += si * gParams.film_weights[i].xyz;
    }
    return max(expOut, float3(0.0f));
}

[shader("compute")]
[numthreads(16, 4, 1)]
void buildBayesExposureLUT(uint3 gid : SV_GroupID, uint3 ltid : SV_GroupThreadID)
{
    uint N = gParams.grid_n;
    uint S = gParams.albedo_dim;
    uint P = S - 1u;
    uint M = min(gParams.expert_count, kMaxM);
    uint R = min(gParams.subspace_rank, kMaxR);

    uint linearTid = ltid.y * 16u + ltid.x;
    uint vx = gid.x;
    uint vy = gid.y * 4u + ltid.y;
    uint vz = gid.z;
    bool inBounds = (vx < N && vy < N && vz < 3u * S);

    // 1. Collaboratively load shared basis B [R*81], residual modes V [8*81], and diagonal tail [81]
    uint bCount = R * kBands;
    for (uint idx = linearTid; idx < bCount; idx += 64u) {
        sB[idx] = gPriorBuf[gParams.off_basis + idx];
    }
    uint vCount = kResK * kBands;
    for (uint idx = linearTid; idx < vCount; idx += 64u) {
        sV[idx] = gPriorBuf[gParams.off_res_cov + idx];
    }
    uint diagOff = gParams.off_res_cov + vCount;
    for (uint idx = linearTid; idx < kBands; idx += 64u) {
        sDTail[idx] = gPriorBuf[diagOff + idx];
    }

    // 2. Lane 0 of each of the 4 voxels computes qUnit and exact camera passive ceiling once
    if (ltid.x == 0u) {
        if (inBounds) {
            uint face = vz / S;
            float invN1 = 1.0f / float(N - 1u);
            float u = float(vx) * invN1;
            float v = float(vy) * invN1;
            float3 qUnit;
            if (face == 0u)      qUnit = float3(1.0f, u, v);
            else if (face == 1u) qUnit = float3(v, 1.0f, u);
            else                 qUnit = float3(u, v, 1.0f);
            float yFace = dot(qUnit, gParams.cam_luma_weights.xyz);
            float ceilVal = 0.0f;
            if (yFace > 1e-6f) {
                float peakMax = solveCameraPassivePeakLimit(qUnit);
                ceilVal = (peakMax >= 5e-3f) ? (gParams.passive_ceiling * peakMax * yFace) : 0.0f;
            }
            sVoxelMeta[ltid.y] = float4(qUnit, ceilVal);
        } else {
            sVoxelMeta[ltid.y] = float4(0.0f);
        }
    }

    GroupMemoryBarrierWithGroupSync();

    float4 meta = sVoxelMeta[ltid.y];
    float3 qUnit = meta.xyz;
    float ceiling = meta.w;
    float yFace = dot(qUnit, gParams.cam_luma_weights.xyz);
    uint slice = vz % S;

    float qSum = qUnit.x + qUnit.y + qUnit.z;
    float3 qChroma = qUnit / max(qSum, 1e-8f);
    float dNeut = length(qChroma - float3(1.0f / 3.0f));
    float gateSigma = max(gParams.cam_luma_weights.w, 1e-4f);
    float neutGate = exp(-0.5f * (dNeut / gateSigma) * (dNeut / gateSigma));

    bool isPassiveWork = inBounds && (yFace > 1e-6f) && (slice < P) && (ceiling > 1e-5f) && (neutGate <= 1.0f - 1e-6f);
    uint m = ltid.x;

    // 3. All M experts for each voxel execute in parallel across SIMD lanes ltid.x = 0..M-1
    if (isPassiveWork && m < M) {
        float sNorm = float(slice) / float(P - 1u);
        float frac = max(gParams.floor_frac, sNorm * sNorm);
        float lum = max(min(frac * ceiling, ceiling), min(gParams.floor_luminance, 0.5f * ceiling));
        float peakSlice = lum / yFace;
        float3 targetQ = qUnit * peakSlice;
        float targetScale = max(abs(targetQ.x) + abs(targetQ.y) + abs(targetQ.z), 1e-6f);

        float invTemp = 1.0f / max(gParams.bma_temp, 1e-4f);
        float invLn2 = 1.44269504089f;
        float resScale = gPriorBuf[gParams.off_res_scale + m];
        float logPi    = gPriorBuf[gParams.off_log_pi + m];
        uint meanBase  = gParams.off_mean;
        uint covBase   = gParams.off_cov_sub;

        float z[kBands];
        float lumLogit = log(clamp(lum, 1e-4f, 0.9999f) / (1.0f - clamp(lum, 1e-4f, 0.9999f)));
        float meanAvg = 0.0f;
        for (uint i = 0u; i < kBands; ++i) {
            float mu = gPriorBuf[meanBase + i * M + m];
            z[i] = mu;
            meanAvg += mu;
        }
        float initShift = clamp(lumLogit - meanAvg * (1.0f / float(kBands)), -3.0f, 3.0f);
        for (uint i = 0u; i < kBands; ++i) {
            z[i] = clamp(z[i] + 0.35f * initShift, -20.0f, 20.0f);
        }

        float3 jb[kMaxR];
        float3 jbs[kMaxR];
        float3 jv[kResK];
        float wSub[kMaxR];
        float wRes[kResK];

        // Factored KKT damped Newton (zero 81x81 loop, zero JC arrays, 100% SRAM basis reads)
        for (int iter = 0; iter < 14; ++iter) {
            float3 pred = float3(0.0f);
            float3 jdz  = float3(0.0f);
            float g00 = 0.0f, g01 = 0.0f, g02 = 0.0f, g11 = 0.0f, g12 = 0.0f, g22 = 0.0f;

            for (uint k = 0u; k < R; ++k) jb[k] = float3(0.0f);
            for (uint q = 0u; q < kResK; ++q) jv[q] = float3(0.0f);

            for (uint i = 0u; i < kBands; ++i) {
                float ri = sigmoidF(z[i]);
                float sl = max(ri * (1.0f - ri), 1e-10f);
                float3 oi = gParams.obs_cam[i].xyz;
                float3 ji = oi * sl;
                pred += oi * ri;
                jdz  += ji * (z[i] - gPriorBuf[meanBase + i * M + m]);

                float di = resScale * sDTail[i];
                g00 += di * ji.x * ji.x;
                g01 += di * ji.x * ji.y;
                g02 += di * ji.x * ji.z;
                g11 += di * ji.y * ji.y;
                g12 += di * ji.y * ji.z;
                g22 += di * ji.z * ji.z;

                for (uint k = 0u; k < R; ++k) {
                    jb[k] += ji * sB[k * kBands + i];
                }
                for (uint q = 0u; q < kResK; ++q) {
                    jv[q] += ji * sV[q * kBands + i];
                }
            }

            float3 res = targetQ - pred;
            float err = max(abs(res.x), max(abs(res.y), abs(res.z))) / targetScale;

            // G = (J B^T) S_m (J B^T)^T + s_m (J V^T)(J V^T)^T + s_m J diag(d_tail) J^T
            for (uint k = 0u; k < R; ++k) {
                float3 acc = float3(0.0f);
                uint rowBase = k * R;
                for (uint l = 0u; l < R; ++l) {
                    acc += jb[l] * gPriorBuf[covBase + (rowBase + l) * M + m];
                }
                jbs[k] = acc;
                g00 += acc.x * jb[k].x;
                g01 += acc.x * jb[k].y;
                g02 += acc.x * jb[k].z;
                g11 += acc.y * jb[k].y;
                g12 += acc.y * jb[k].z;
                g22 += acc.z * jb[k].z;
            }
            for (uint q = 0u; q < kResK; ++q) {
                float3 vq = jv[q];
                g00 += resScale * vq.x * vq.x;
                g01 += resScale * vq.x * vq.y;
                g02 += resScale * vq.x * vq.z;
                g11 += resScale * vq.y * vq.y;
                g12 += resScale * vq.y * vq.z;
                g22 += resScale * vq.z * vq.z;
            }

            float reg = max(1e-10f * (g00 + g11 + g22), 1e-20f);
            float3 inv0, inv1, inv2;
            float logDet = 50.0f;
            if (!choleskyInvLogDet3(g00 + reg, g01, g02, g11 + reg, g12, g22 + reg, inv0, inv1, inv2, logDet)) {
                break;
            }
            float3 rhs = res + jdz;
            float3 lam = float3(dot(inv0, rhs), dot(inv1, rhs), dot(inv2, rhs));

            for (uint k = 0u; k < R; ++k) wSub[k] = dot(jbs[k], lam);
            for (uint q = 0u; q < kResK; ++q) wRes[q] = resScale * dot(jv[q], lam);

            float maxStep = 0.0f;
            for (uint i = 0u; i < kBands; ++i) {
                float ri = sigmoidF(z[i]);
                float sl = max(ri * (1.0f - ri), 1e-10f);
                float tgt = gPriorBuf[meanBase + i * M + m]
                          + (resScale * sDTail[i] * sl) * dot(gParams.obs_cam[i].xyz, lam);
                for (uint k = 0u; k < R; ++k) tgt += wSub[k] * sB[k * kBands + i];
                for (uint q = 0u; q < kResK; ++q) tgt += wRes[q] * sV[q * kBands + i];
                maxStep = max(maxStep, abs(tgt - z[i]));
            }
            if (err < 1e-5f && maxStep < 1e-4f) {
                break;
            }
            float damping = (maxStep > 1.5f) ? (1.5f / maxStep) : 1.0f;
            for (uint i = 0u; i < kBands; ++i) {
                float ri = sigmoidF(z[i]);
                float sl = max(ri * (1.0f - ri), 1e-10f);
                float tgt = gPriorBuf[meanBase + i * M + m]
                          + (resScale * sDTail[i] * sl) * dot(gParams.obs_cam[i].xyz, lam);
                for (uint k = 0u; k < R; ++k) tgt += wSub[k] * sB[k * kBands + i];
                for (uint q = 0u; q < kResK; ++q) tgt += wRes[q] * sV[q * kBands + i];
                z[i] = clamp(z[i] + damping * (tgt - z[i]), -24.0f, 24.0f);
            }
        }

        // Final KKT evaluation + factored Laplace marginal likelihood + exact factored Jensen variance
        float3 pred = float3(0.0f);
        float3 jdz  = float3(0.0f);
        float3 E_m  = float3(0.0f);
        float g00 = 0.0f, g01 = 0.0f, g02 = 0.0f, g11 = 0.0f, g12 = 0.0f, g22 = 0.0f;
        float3 priorVar = float3(0.0f);
        float3 jw0 = float3(0.0f), jw1 = float3(0.0f), jw2 = float3(0.0f);

        float3 wb[kMaxR];
        float3 wv[kResK];
        for (uint k = 0u; k < R; ++k) { jb[k] = float3(0.0f); wb[k] = float3(0.0f); }
        for (uint q = 0u; q < kResK; ++q) { jv[q] = float3(0.0f); wv[q] = float3(0.0f); }

        for (uint i = 0u; i < kBands; ++i) {
            float ri = sigmoidF(z[i]);
            float sl = max(ri * (1.0f - ri), 1e-10f);
            float3 oi = gParams.obs_cam[i].xyz;
            float3 fi = gParams.film_weights[i].xyz;
            float3 ji = oi * sl;
            float3 wsi = fi * sl;

            pred += oi * ri;
            jdz  += ji * (z[i] - gPriorBuf[meanBase + i * M + m]);
            E_m  += ri * fi;

            float di = resScale * sDTail[i];
            g00 += di * ji.x * ji.x; g01 += di * ji.x * ji.y; g02 += di * ji.x * ji.z;
            g11 += di * ji.y * ji.y; g12 += di * ji.y * ji.z; g22 += di * ji.z * ji.z;
            priorVar += di * (wsi * wsi);
            jw0 += (di * ji.x) * wsi;
            jw1 += (di * ji.y) * wsi;
            jw2 += (di * ji.z) * wsi;

            for (uint k = 0u; k < R; ++k) {
                float bki = sB[k * kBands + i];
                jb[k] += ji * bki;
                wb[k] += wsi * bki;
            }
            for (uint q = 0u; q < kResK; ++q) {
                float vqi = sV[q * kBands + i];
                jv[q] += ji * vqi;
                wv[q] += wsi * vqi;
            }
        }

        float3 res = targetQ - pred;
        float finalErr = max(abs(res.x), max(abs(res.y), abs(res.z))) / targetScale;

        for (uint k = 0u; k < R; ++k) {
            float3 accJ = float3(0.0f);
            float3 accW = float3(0.0f);
            uint rowBase = k * R;
            for (uint l = 0u; l < R; ++l) {
                float ckl = gPriorBuf[covBase + (rowBase + l) * M + m];
                accJ += jb[l] * ckl;
                accW += wb[l] * ckl;
            }
            g00 += accJ.x * jb[k].x; g01 += accJ.x * jb[k].y; g02 += accJ.x * jb[k].z;
            g11 += accJ.y * jb[k].y; g12 += accJ.y * jb[k].z; g22 += accJ.z * jb[k].z;
            priorVar += wb[k] * accW;
            jw0 += accJ.x * wb[k];
            jw1 += accJ.y * wb[k];
            jw2 += accJ.z * wb[k];
        }
        for (uint q = 0u; q < kResK; ++q) {
            float3 vq = jv[q];
            float3 wq = wv[q];
            g00 += resScale * vq.x * vq.x; g01 += resScale * vq.x * vq.y; g02 += resScale * vq.x * vq.z;
            g11 += resScale * vq.y * vq.y; g12 += resScale * vq.y * vq.z; g22 += resScale * vq.z * vq.z;
            priorVar += resScale * (wq * wq);
            jw0 += (resScale * vq.x) * wq;
            jw1 += (resScale * vq.y) * wq;
            jw2 += (resScale * vq.z) * wq;
        }

        float reg = max(1e-10f * (g00 + g11 + g22), 1e-20f);
        float3 inv0, inv1, inv2;
        float logDet = 50.0f;
        bool okDet = choleskyInvLogDet3(g00 + reg, g01, g02, g11 + reg, g12, g22 + reg, inv0, inv1, inv2, logDet);
        float3 rhs = res + jdz;
        float3 lam = okDet ? float3(dot(inv0, rhs), dot(inv1, rhs), dot(inv2, rhs)) : float3(0.0f);
        float3 Glam = float3(
            g00 * lam.x + g01 * lam.y + g02 * lam.z,
            g01 * lam.x + g11 * lam.y + g12 * lam.z,
            g02 * lam.x + g12 * lam.y + g22 * lam.z
        );
        float quad = max(dot(lam, Glam), 0.0f);
        float feasPen = (finalErr < 1e-3f) ? 0.0f : (-1e4f * finalErr * finalErr);
        float lml = -0.5f * quad - 0.5f * (okDet ? logDet : 50.0f) + feasPen;
        float lp = logPi + lml * invTemp;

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
            jensen = -gParams.jensen_weight * min(postVar / (eSafe * eSafe), float3(0.35f)) * invLn2;
        }
        float3 mLog2E = log2(max(E_m / max(peakSlice, 1e-12f), float3(1e-12f))) + jensen;
        sExpertOut[ltid.y * kMaxM + m] = float4(mLog2E, lp);
    }

    GroupMemoryBarrierWithGroupSync();

    // 4. Lane 0 of each active voxel performs exact BMA softmax reduction and writes the LUT entry
    if (inBounds && ltid.x == 0u) {
        uint outIdx = (vz * N + vy) * N + vx;
        if (yFace <= 1e-6f) {
            gOutLut[outIdx] = float4(0.0f, 0.0f, 0.0f, 0.0f);
        } else if (slice == P || ceiling <= 1e-5f) {
            float3 emisExp = solveCameraEmissionExposure(qUnit);
            gOutLut[outIdx] = float4(emisExp, ceiling);
        } else if (neutGate > 1.0f - 1e-6f) {
            gOutLut[outIdx] = float4(gParams.flat_exposure.xyz, ceiling);
        } else {
            uint baseOut = ltid.y * kMaxM;
            float maxLp = -1e30f;
            for (uint em = 0u; em < M; ++em) {
                maxLp = max(maxLp, sExpertOut[baseOut + em].w);
            }
            float sumResp = 0.0f;
            float3 accLog2 = float3(0.0f);
            for (uint em = 0u; em < M; ++em) {
                float4 eo = sExpertOut[baseOut + em];
                float w = exp(max(eo.w - maxLp, -80.0f));
                sumResp += w;
                accLog2 += w * eo.xyz;
            }
            float3 expBayes = exp2(accLog2 / max(sumResp, 1e-30f));
            if (neutGate > 1e-5f) {
                expBayes = lerp(expBayes, gParams.flat_exposure.xyz, neutGate);
            }
            gOutLut[outIdx] = float4(max(expBayes, float3(0.0f)), ceiling);
        }
    }
}
