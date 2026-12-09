// BuildPrintToXYZStatusALUT.slang — GPU-parallel 81-band 33^3 Status-A unmixed
// Reflection Paper -> log10(XYZ_D65) viewing LUT builder with exact active-set
// nonnegative Gauss-Newton dye unmixing and Bradford chromatic adaptation.
// Canonical bindings: buffer(0) Uniform, buffer(1) RWStructuredBuffer.

#include "common/spectral_math.slang"

struct PrintToXYZStatusABuildParams {
    uint   lut_dim;               // 33
    uint   adapt_to_d65;          // 1 = Bradford adapt
    uint   active_count;          // <= 81 active Status-A bands
    float  norm_scale;            // XYZ normalization scale
    float4 d_max;                 // xyz = nominal_dmax[0..2]
    float4 base_integral_d;       // xyz = forwardGrossDensity(0)
    float4 bradford_row0;         // Precomputed 3x3 Bradford matrix rows
    float4 bradford_row1;
    float4 bradford_row2;
    float4 surface_glare_xyz;     // xyz = surface_reflectance * sum(view_lamp * cmf)
    float4 sa_weights[81];        // xyz = normalized_status_a[0..2][k] * exp(-base[k]*ln10)
    float4 sa_dyes[81];           // xyz = unit_dyes[0..2][k] for active Status-A bands
    float4 view_base_xyz[81];     // xyz = viewing_lamp[w] * exp(-base[w]*ln10) * cmf[w]
    float4 view_q_dyes_ln10[81];  // xyz = (q0*dye0[w], q1*dye1[w], q2*dye2[w]) * ln10
};

[[vk::binding(0, 0)]] ConstantBuffer<PrintToXYZStatusABuildParams> gParams;
[[vk::binding(1, 0)]] RWStructuredBuffer<float4>                   gOutLut;

float3 evalForwardGross(float3 d)
{
    float3 dLn = d * kLn10;
    float3 sumW = float3(0.0f);
    for (uint k = 0u; k < gParams.active_count; ++k) {
        float3 e = gParams.sa_dyes[k].xyz;
        float T = exp(-dot(dLn, e));
        sumW += gParams.sa_weights[k].xyz * T;
    }
    return -log(max(sumW, float3(1e-30f))) * kInvLn10;
}

float evalConstrainedObj(float3 j0, float3 j1, float3 j2, float3 rhs, float3 cur, float reg, float3 x)
{
    float3 r = float3(dot(j0, x), dot(j1, x), dot(j2, x)) - rhs;
    float3 dx = x - cur;
    return dot(r, r) + reg * dot(dx, dx);
}

// Active-set constrained 3-variable quadratic subproblem:
//   min_{x >= 0} 0.5 * || J * x - rhs ||^2 + 0.5 * reg * || x - cur ||^2
float3 solveConstrainedLS3(float3 j0, float3 j1, float3 j2, float3 rhs, float3 cur, float reg)
{
    float3 c0 = float3(j0.x, j1.x, j2.x);
    float3 c1 = float3(j0.y, j1.y, j2.y);
    float3 c2 = float3(j0.z, j1.z, j2.z);

    float n00 = dot(c0, c0) + reg;
    float n01 = dot(c0, c1);
    float n02 = dot(c0, c2);
    float n11 = dot(c1, c1) + reg;
    float n12 = dot(c1, c2);
    float n22 = dot(c2, c2) + reg;

    float g0 = dot(c0, rhs) + reg * cur.x;
    float g1 = dot(c1, rhs) + reg * cur.y;
    float g2 = dot(c2, rhs) + reg * cur.z;

    // 1. Try unconstrained 3x3 solution first
    float m00 = n11 * n22 - n12 * n12;
    float m01 = n01 * n22 - n12 * n02;
    float m02 = n01 * n12 - n11 * n02;
    float det = n00 * m00 - n01 * m01 + n02 * m02;
    if (abs(det) > 1e-18f) {
        float invDet = 1.0f / det;
        float x0 = (g0 * m00 - n01 * (g1 * n22 - n12 * g2) + n02 * (g1 * n12 - n11 * g2)) * invDet;
        float x1 = (n00 * (g1 * n22 - n12 * g2) - g0 * m01 + n02 * (n01 * g2 - g1 * n02)) * invDet;
        float x2 = (n00 * (n11 * g2 - g1 * n12) - n01 * (n01 * g2 - g1 * n02) + g0 * m02) * invDet;
        if (x0 >= 0.0f && x1 >= 0.0f && x2 >= 0.0f) {
            return float3(x0, x1, x2);
        }
    }

    // 2. Enumerate all 7 nonnegative boundary faces/edges/origin
    float3 best = float3(0.0f);
    float bestObj = evalConstrainedObj(j0, j1, j2, rhs, cur, reg, best);

    // 1-variable edges
    if (n00 > 1e-18f) {
        float v = g0 / n00;
        if (v >= 0.0f) {
            float3 cand = float3(v, 0.0f, 0.0f);
            float obj = evalConstrainedObj(j0, j1, j2, rhs, cur, reg, cand);
            if (obj < bestObj) { bestObj = obj; best = cand; }
        }
    }
    if (n11 > 1e-18f) {
        float v = g1 / n11;
        if (v >= 0.0f) {
            float3 cand = float3(0.0f, v, 0.0f);
            float obj = evalConstrainedObj(j0, j1, j2, rhs, cur, reg, cand);
            if (obj < bestObj) { bestObj = obj; best = cand; }
        }
    }
    if (n22 > 1e-18f) {
        float v = g2 / n22;
        if (v >= 0.0f) {
            float3 cand = float3(0.0f, 0.0f, v);
            float obj = evalConstrainedObj(j0, j1, j2, rhs, cur, reg, cand);
            if (obj < bestObj) { bestObj = obj; best = cand; }
        }
    }

    // 2-variable faces: (0,1), (0,2), (1,2)
    float det01 = n00 * n11 - n01 * n01;
    if (abs(det01) > 1e-18f) {
        float v0 = ( n11 * g0 - n01 * g1) / det01;
        float v1 = (-n01 * g0 + n00 * g1) / det01;
        if (v0 >= 0.0f && v1 >= 0.0f) {
            float3 cand = float3(v0, v1, 0.0f);
            float obj = evalConstrainedObj(j0, j1, j2, rhs, cur, reg, cand);
            if (obj < bestObj) { bestObj = obj; best = cand; }
        }
    }
    float det02 = n00 * n22 - n02 * n02;
    if (abs(det02) > 1e-18f) {
        float v0 = ( n22 * g0 - n02 * g2) / det02;
        float v2 = (-n02 * g0 + n00 * g2) / det02;
        if (v0 >= 0.0f && v2 >= 0.0f) {
            float3 cand = float3(v0, 0.0f, v2);
            float obj = evalConstrainedObj(j0, j1, j2, rhs, cur, reg, cand);
            if (obj < bestObj) { bestObj = obj; best = cand; }
        }
    }
    float det12 = n11 * n22 - n12 * n12;
    if (abs(det12) > 1e-18f) {
        float v1 = ( n22 * g1 - n12 * g2) / det12;
        float v2 = (-n12 * g1 + n11 * g2) / det12;
        if (v1 >= 0.0f && v2 >= 0.0f) {
            float3 cand = float3(0.0f, v1, v2);
            float obj = evalConstrainedObj(j0, j1, j2, rhs, cur, reg, cand);
            if (obj < bestObj) { bestObj = obj; best = cand; }
        }
    }

    return best;
}

[shader("compute")]
[numthreads(4, 4, 4)]
void buildPrintToXYZStatusALUT(uint3 tid : SV_DispatchThreadID)
{
    uint N = gParams.lut_dim;
    if (tid.x >= N || tid.y >= N || tid.z >= N) return;

    float3 uvw = float3(tid) / float(N - 1u);
    float3 targetNet = uvw * gParams.d_max.xyz;
    float3 targetGross = gParams.base_integral_d.xyz + targetNet;

    // Diagonal-dominant warm start converges in ~3-5 Gauss-Newton iterations
    float3 d = max(targetNet, float3(0.0f));
    const float kTol = 1e-5f;
    const float kStepTol = 1e-6f;
    const float kReg = 1e-6f;

    for (int iter = 0; iter < 24; ++iter) {
        float3 dLn = d * kLn10;
        float3 sumW = float3(0.0f);
        float3 num0 = float3(0.0f);
        float3 num1 = float3(0.0f);
        float3 num2 = float3(0.0f);
        for (uint k = 0u; k < gParams.active_count; ++k) {
            float3 e = gParams.sa_dyes[k].xyz;
            float T = exp(-dot(dLn, e));
            float3 w = gParams.sa_weights[k].xyz * T;
            sumW += w;
            num0 += w.x * e;
            num1 += w.y * e;
            num2 += w.z * e;
        }
        float3 safeSum = max(sumW, float3(1e-30f));
        float3 curD = -log(safeSum) * kInvLn10;
        float3 res = curD - targetGross;
        float maxRes = max(abs(res.x), max(abs(res.y), abs(res.z)));
        if (maxRes < kTol) break;

        float3 j0 = num0 / safeSum.x;
        float3 j1 = num1 / safeSum.y;
        float3 j2 = num2 / safeSum.z;
        float3 rhs = float3(dot(j0, d), dot(j1, d), dot(j2, d)) - res;
        float3 cand = solveConstrainedLS3(j0, j1, j2, rhs, d, kReg);
        float3 step = cand - d;
        float maxStep = max(abs(step.x), max(abs(step.y), abs(step.z)));
        if (maxStep < kStepTol) break;

        float curErr2 = dot(res, res);
        float alpha = 1.0f;
        bool accepted = false;
        for (int ls = 0; ls < 12; ++ls) {
            float3 trial = clamp(d + alpha * step, float3(0.0f), float3(12.0f));
            float3 td = evalForwardGross(trial);
            float3 tr = td - targetGross;
            if (dot(tr, tr) < curErr2) {
                d = trial;
                accepted = true;
                break;
            }
            alpha *= 0.5f;
        }
        if (!accepted) break;
    }

    // Integrate viewing XYZ across all 81 bands with solved analytical dye amounts
    float3 xyz = float3(0.0f);
    for (int w = 0; w < 81; ++w) {
        float T = exp(-dot(d, gParams.view_q_dyes_ln10[w].xyz));
        xyz += T * gParams.view_base_xyz[w].xyz;
    }

    xyz = (xyz + gParams.surface_glare_xyz.xyz) * gParams.norm_scale;
    if (gParams.adapt_to_d65 != 0u) {
        xyz = float3(
            dot(gParams.bradford_row0.xyz, xyz),
            dot(gParams.bradford_row1.xyz, xyz),
            dot(gParams.bradford_row2.xyz, xyz)
        );
    }

    float3 logXYZ = log(max(xyz, float3(1e-6f))) * kInvLn10;
    uint outIdx = (tid.z * N + tid.y) * N + tid.x;
    gOutLut[outIdx] = float4(logXYZ, 0.0f);
}
