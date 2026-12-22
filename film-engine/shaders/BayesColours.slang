// BayesColours.slang: what depends only on the camera and a colour, for the Tier 1B exposure table.
//
// Canonical bindings:
//   buffer(0) ConstantBuffer<BayesBuildParams>
//   buffer(1) RWStructuredBuffer<float4>  (2 per colour: the emission fit; the passive ceiling in luminance)

#include "common/bayes_exposure.slang"

[[vk::binding(0, 0)]] ConstantBuffer<BayesBuildParams> gParams;
[[vk::binding(1, 0)]] RWStructuredBuffer<float4>       gColours;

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

// Camera-space bandwidth-guarded MaxEnt emission spectrum per unit camera peak: band i is
// exp(c0 * px_i + c1 * py_i - uMax) * scale, returned as (c0, c1, uMax, scale).
float4 fitCameraEmission(float3 qUnit)
{
    float qSum = qUnit.x + qUnit.y + qUnit.z;
    if (qSum <= 1e-8f) return float4(0.0f);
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
    return float4(c0, c1, uMax, scaleS);
}

[shader("compute")]
[numthreads(64, 1, 1)]
void bayesColours(uint3 tid : SV_DispatchThreadID)
{
    uint N = gParams.grid_n;
    uint colour = tid.x;
    if (colour >= 3u * N * N) return;
    float3 qUnit = bayesColour(colour / (N * N), colour % N, (colour / N) % N, N);
    float yFace = dot(qUnit, gParams.cam_luma_weights.xyz);
    float ceiling = 0.0f;
    if (yFace > 1e-6f) {
        float peakMax = solveCameraPassivePeakLimit(qUnit);
        ceiling = (peakMax >= 5e-3f) ? (gParams.passive_ceiling * peakMax * yFace) : 0.0f;
    }
    gColours[2u * colour]      = fitCameraEmission(qUnit);
    gColours[2u * colour + 1u] = float4(ceiling, 0.0f, 0.0f, 0.0f);
}
