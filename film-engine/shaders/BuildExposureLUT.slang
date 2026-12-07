// BuildExposureLUT.slang — GPU-parallel 81-band positive-spectrum maximum-entropy
// AP0-D65 3x97x97 ExposureLUT builder (441 KB, ~1.5 ms on Apple Silicon / WebGPU).
// Canonical bindings: buffer(0) Uniform, buffer(1) RWStructuredBuffer.

#include "common/spectral_math.slang"

struct ExposureBuildParams {
    uint  grid_n;          // 97
    uint  hull_count;      // 39
    float locus_margin;    // 0.995
    float pad0;
    float4 white_xyz;      // xyz = whiteXYZ of scene_prior, w = sum(whiteXYZ)
    float4 ref_denom;      // xyz = sum(ref_illuminant * film_sens[c])
    float4 cmf_prior[81];  // x=tx, y=ty, z=scene_prior*sumCMF, w=scene_prior (0 if invalid)
    float4 film_sens[81];  // xyz = film spectral sensitivity [R, G, B]
    float4 hull_edges[48]; // x=ax, y=ay, z=nx_out, w=ny_out
};

[[vk::binding(0, 0)]] ConstantBuffer<ExposureBuildParams> gParams;
[[vk::binding(1, 0)]] RWStructuredBuffer<float4>          gOutLut;

[shader("compute")]
[numthreads(8, 8, 1)]
void buildExposureLUT(uint3 tid : SV_DispatchThreadID)
{
    uint N = gParams.grid_n;
    if (tid.x >= N || tid.y >= N || tid.z >= 3u) return;

    float u = float(tid.x) / float(N - 1u);
    float v = float(tid.y) / float(N - 1u);

    float3 ap0Unit;
    if (tid.z == 0u)      ap0Unit = float3(1.0f, u, v);
    else if (tid.z == 1u) ap0Unit = float3(u, 1.0f, v);
    else                  ap0Unit = float3(u, v, 1.0f);

    float3 targetXYZ = rec2020ToXYZ(ap0D65ToRec2020(ap0Unit));
    float3 wXYZ = gParams.white_xyz.xyz;
    float wx = wXYZ.x / gParams.white_xyz.w;
    float wy = wXYZ.y / gParams.white_xyz.w;

    // Continuous C0 boundary walk if any XYZ channel < 0 (virtual AP0 corners)
    float minC = min(targetXYZ.x, min(targetXYZ.y, targetXYZ.z));
    if (minC < 0.0f) {
        float tX = (targetXYZ.x < 0.0f) ? (wXYZ.x / (wXYZ.x - targetXYZ.x)) : 1.0f;
        float tY = (targetXYZ.y < 0.0f) ? (wXYZ.y / (wXYZ.y - targetXYZ.y)) : 1.0f;
        float tZ = (targetXYZ.z < 0.0f) ? (wXYZ.z / (wXYZ.z - targetXYZ.z)) : 1.0f;
        float sWalk = min(tX, min(tY, tZ));
        targetXYZ = max(wXYZ + sWalk * (targetXYZ - wXYZ), float3(0.0f));
    }

    float ss = targetXYZ.x + targetXYZ.y + targetXYZ.z;
    uint outIdx = (tid.z * N + tid.y) * N + tid.x;
    if (ss <= 1e-8f) {
        gOutLut[outIdx] = float4(0.0f, 0.0f, 0.0f, 0.0f);
        return;
    }

    // Continuous C0 radial projection onto locus_margin * CIE 1931 2-deg convex hull
    float txT = targetXYZ.x / ss;
    float tyT = targetXYZ.y / ss;
    float dxR = txT - wx;
    float dyR = tyT - wy;
    float tMin = 1e9f;
    for (uint e = 0u; e < gParams.hull_count; ++e) {
        float4 he = gParams.hull_edges[e];
        float den = dxR * he.z + dyR * he.w;
        if (den > 1e-12f) {
            float num = (he.x - wx) * he.z + (he.y - wy) * he.w;
            tMin = min(tMin, num / den);
        }
    }
    if (tMin * gParams.locus_margin < 1.0f) {
        float sProj = tMin * gParams.locus_margin;
        txT = wx + sProj * dxR;
        tyT = wy + sProj * dyR;
    }

    // Single-pass covariance 2x2 Newton on strictly convex positive-spectrum max-entropy dual
    float c0 = 0.0f;
    float c1 = 0.0f;
    float uMax = 0.0f;
    float W = 1.0f;

    for (int iter = 0; iter < 32; ++iter) {
        uMax = -1e30f;
        for (int i = 0; i < 81; ++i) {
            float4 cp = gParams.cmf_prior[i];
            if (cp.w > 0.0f) {
                uMax = max(uMax, c0 * cp.x + c1 * cp.y);
            }
        }
        float sumW = 0.0f, sx = 0.0f, sy = 0.0f, sxx = 0.0f, sxy = 0.0f, syy = 0.0f;
        for (int i = 0; i < 81; ++i) {
            float4 cp = gParams.cmf_prior[i];
            if (cp.w <= 0.0f) continue;
            float w = cp.z * exp(max((c0 * cp.x + c1 * cp.y) - uMax, -80.0f));
            sumW += w;
            sx   += w * cp.x;
            sy   += w * cp.y;
            sxx  += w * cp.x * cp.x;
            sxy  += w * cp.x * cp.y;
            syy  += w * cp.y * cp.y;
        }
        W = max(sumW, 1e-30f);
        float invW = 1.0f / W;
        float mx = sx * invW;
        float my = sy * invW;
        float gx = mx - txT;
        float gy = my - tyT;
        if (gx * gx + gy * gy < 1e-11f) break;

        float h00 = max(sxx * invW - mx * mx, 0.0f) + 1e-7f;
        float h01 = sxy * invW - mx * my;
        float h11 = max(syy * invW - my * my, 0.0f) + 1e-7f;
        float det = h00 * h11 - h01 * h01;
        if (det <= 1e-18f) break;
        float s0 = -( h11 * gx - h01 * gy) / det;
        float s1 = -(-h01 * gx + h00 * gy) / det;

        float stepNorm = sqrt(s0 * s0 + s1 * s1);
        float alpha = 1.0f;
        if (stepNorm > 6.0f) {
            float phi0 = log(W) + uMax - (c0 * txT + c1 * tyT);
            float gDotS = gx * s0 + gy * s1;
            for (int ls = 0; ls < 12; ++ls) {
                float tc0 = c0 + alpha * s0;
                float tc1 = c1 + alpha * s1;
                float tuMax = -1e30f;
                for (int i = 0; i < 81; ++i) {
                    float4 cp = gParams.cmf_prior[i];
                    if (cp.w > 0.0f) tuMax = max(tuMax, tc0 * cp.x + tc1 * cp.y);
                }
                float tW = 0.0f;
                for (int i = 0; i < 81; ++i) {
                    float4 cp = gParams.cmf_prior[i];
                    if (cp.w > 0.0f) tW += cp.z * exp(max((tc0 * cp.x + tc1 * cp.y) - tuMax, -80.0f));
                }
                float phi1 = log(max(tW, 1e-30f)) + tuMax - (tc0 * txT + tc1 * tyT);
                if (phi1 <= phi0 + 1e-4f * alpha * gDotS) break;
                alpha *= 0.5f;
            }
        }
        c0 += alpha * s0;
        c1 += alpha * s1;
    }

    // Final normalization pass & exact 81-band film sensitivity integration
    uMax = -1e30f;
    for (int i = 0; i < 81; ++i) {
        float4 cp = gParams.cmf_prior[i];
        if (cp.w > 0.0f) uMax = max(uMax, c0 * cp.x + c1 * cp.y);
    }
    W = 0.0f;
    for (int i = 0; i < 81; ++i) {
        float4 cp = gParams.cmf_prior[i];
        if (cp.w > 0.0f) W += cp.z * exp(max((c0 * cp.x + c1 * cp.y) - uMax, -80.0f));
    }
    float scaleS = ss / max(W, 1e-30f);

    float3 rawExp = float3(0.0f);
    for (int i = 0; i < 81; ++i) {
        float4 cp = gParams.cmf_prior[i];
        if (cp.w <= 0.0f) continue;
        float S_i = cp.w * exp(max((c0 * cp.x + c1 * cp.y) - uMax, -80.0f)) * scaleS;
        rawExp += S_i * gParams.film_sens[i].xyz;
    }

    float3 normExp = max(rawExp / max(gParams.ref_denom.xyz, float3(1e-12f)), float3(0.0f));
    gOutLut[outIdx] = float4(normExp, 0.0f);
}
