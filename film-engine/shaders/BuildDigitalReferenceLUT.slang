// BuildDigitalReferenceLUT.slang — GPU-parallel 81-band 33^3 Digital Reference
// unmixed receiver read LUT builder (RA-4 paper bands + Equal-Energy +
// DigitalReferenceUnmixer + optional Auto-Levels ScreenToeBalance).
// Canonical bindings: buffer(0) Uniform, buffer(1) RWStructuredBuffer.

#include "common/spectral_math.slang"

struct DigitalReferenceBuildParams {
    uint   lut_dim;               // 33
    uint   active_film_count;     // <= 81 active paper_sens bands
    uint   active_unmix_count;    // <= 81 active unmixer bands
    uint   use_toe;               // 0 = off, 1 = apply pre-sampled 256-entry ScreenToeBalance
    float4 d_max;                 // xyz = mat.nominal_dmax[0..2], w = red-hold knee
    float4 inv_mid_e;             // xyz = 1 / max(midE[0..2], 1e-12)
    float4 unmix_row0;            // xyz = DigitalReferenceUnmixer::rows_[0], w = red hold: green share
    float4 unmix_row1;            // xyz = DigitalReferenceUnmixer::rows_[1], w = red hold: blue share
    float4 unmix_row2;            // xyz = DigitalReferenceUnmixer::rows_[2], w = red hold: red share
    float4 toe_from;              // xyz = per-channel toe onset
    float4 toe_inv_span;          // xyz = 1 / max(last - from, 1e-6) (0 disables channel)
    float4 film_base_paper[81];   // xyz = exp(-base[w]*ln10) * paper_sens[0..2][w]
    float4 film_q_dyes_ln10[81];  // xyz = (q0*dye0[w], q1*dye1[w], q2*dye2[w]) * ln10
    float4 unmix_band[81];        // xyz = normalized digital reference band weights
    float4 unmix_dye[81];         // xyz = synthetic negative reference dye spectra
    float4 toe_delta[256];        // xyz = smoothstep toe correction offset over [toe_from, toe_last]
};

[[vk::binding(0, 0)]] ConstantBuffer<DigitalReferenceBuildParams> gParams;
[[vk::binding(1, 0)]] RWStructuredBuffer<float4>                  gOutLut;

float3 evalUnmixLogEnergyOnly(float3 u)
{
    float3 uLn = u * kLn10;
    float3 sumE = float3(0.0f);
    for (uint k = 0u; k < gParams.active_unmix_count; ++k) {
        float3 dy = gParams.unmix_dye[k].xyz;
        float t = exp(-dot(uLn, dy));
        sumE += gParams.unmix_band[k].xyz * t;
    }
    return log(max(sumE, float3(1e-20f))) * kInvLn10;
}

bool solveSym3(float n00, float n01, float n02,
               float n11, float n12, float n22,
               float3 rhs, out float3 outX)
{
    outX = float3(0.0f);
    if (n00 <= 1e-10f) return false;
    float f10 = n01 / n00;
    float f20 = n02 / n00;
    float a11 = n11 - f10 * n01;
    float a12 = n12 - f10 * n02;
    float b1  = rhs.y - f10 * rhs.x;
    if (a11 <= 1e-10f) return false;
    float f21 = a12 / a11;
    float a22 = n22 - f20 * n02 - f21 * a12;
    if (a22 <= 1e-10f) return false;
    float z = (rhs.z - f20 * rhs.x - f21 * b1) / a22;
    float y = (b1 - a12 * z) / a11;
    float x = (rhs.x - n01 * y - n02 * z) / n00;
    outX = float3(x, y, z);
    return true;
}

float3 unmixDigitalRef(float3 rel)
{
    float level = (rel.x + rel.y + rel.z) * (1.0f / 3.0f);
    float3 chroma = rel - float3(level);
    if (max(abs(chroma.x), max(abs(chroma.y), abs(chroma.z))) < 1e-6f) {
        return rel;
    }

    float3 lin = float3(
        dot(gParams.unmix_row0.xyz, chroma),
        dot(gParams.unmix_row1.xyz, chroma),
        dot(gParams.unmix_row2.xyz, chroma)
    );
    float3 u = clamp(-lin, float3(-6.0f), float3(6.0f));
    const float kTol = 2e-6f;
    const float kReg = 1e-7f;

    for (int iter = 0; iter < 8; ++iter) {
        float3 uLn = u * kLn10;
        float3 sumE = float3(0.0f);
        float3 m0 = float3(0.0f);
        float3 m1 = float3(0.0f);
        float3 m2 = float3(0.0f);
        for (uint k = 0u; k < gParams.active_unmix_count; ++k) {
            float3 dy = gParams.unmix_dye[k].xyz;
            float t = exp(-dot(uLn, dy));
            float3 w = gParams.unmix_band[k].xyz * t;
            sumE += w;
            m0 += w.x * dy;
            m1 += w.y * dy;
            m2 += w.z * dy;
        }
        float3 safeSum = max(sumE, float3(1e-20f));
        float3 measured = log(safeSum) * kInvLn10;
        float3 f = measured - chroma;
        if (max(abs(f.x), max(abs(f.y), abs(f.z))) < kTol) break;

        float3 j0 = m0 * (-1.0f / safeSum.x);
        float3 j1 = m1 * (-1.0f / safeSum.y);
        float3 j2 = m2 * (-1.0f / safeSum.z);
        float3 c0 = float3(j0.x, j1.x, j2.x);
        float3 c1 = float3(j0.y, j1.y, j2.y);
        float3 c2 = float3(j0.z, j1.z, j2.z);

        float3 rhs = float3(-dot(c0, f), -dot(c1, f), -dot(c2, f));
        float3 step = float3(0.0f);
        if (!solveSym3(dot(c0, c0) + kReg, dot(c0, c1), dot(c0, c2),
                       dot(c1, c1) + kReg, dot(c1, c2), dot(c2, c2) + kReg,
                       rhs, step)) {
            break;
        }
        if (max(abs(step.x), max(abs(step.y), abs(step.z))) < kTol) break;

        float err = dot(f, f);
        float scale = 1.0f;
        bool accepted = false;
        for (int ls = 0; ls < 6; ++ls) {
            float3 cand = clamp(u + scale * step, float3(-6.0f), float3(6.0f));
            float3 nextVal = evalUnmixLogEnergyOnly(cand);
            float3 nextF = nextVal - chroma;
            if (dot(nextF, nextF) < err) {
                u = cand;
                if (max(abs(nextF.x), max(abs(nextF.y), abs(nextF.z))) < kTol) {
                    return float3(level) - u;
                }
                accepted = true;
                break;
            }
            scale *= 0.5f;
        }
        if (!accepted) break;
    }

    return float3(level) - u;
}

float applyToeChannel(float v, float fromC, float invSpanC, int ch)
{
    if (invSpanC <= 0.0f || v <= fromC) return v;
    float t = clamp((v - fromC) * invSpanC, 0.0f, 1.0f) * 255.0f;
    int i0 = min(int(floor(t)), 254);
    float f = t - float(i0);
    float d0 = (ch == 0) ? gParams.toe_delta[i0].x     : ((ch == 1) ? gParams.toe_delta[i0].y     : gParams.toe_delta[i0].z);
    float d1 = (ch == 0) ? gParams.toe_delta[i0 + 1].x : ((ch == 1) ? gParams.toe_delta[i0 + 1].y : gParams.toe_delta[i0 + 1].z);
    return v + lerp(d0, d1, f);
}

// Same as holdScreenReds in film/graph/screen_colour.hpp.
float3 holdScreenReds(float3 r)
{
    float clear = max(min(r.y, r.z) - r.x, 0.0f);
    float e     = clear * clear / (clear + max(gParams.d_max.w, 1e-6f));
    return r + e * float3(gParams.unmix_row2.w, -gParams.unmix_row0.w, -gParams.unmix_row1.w);
}

[shader("compute")]
[numthreads(4, 4, 4)]
void buildDigitalReferenceLUT(uint3 tid : SV_DispatchThreadID)
{
    uint N = gParams.lut_dim;
    if (tid.x >= N || tid.y >= N || tid.z >= N) return;

    float3 uvw = float3(tid) / float(N - 1u);
    float3 d = uvw * gParams.d_max.xyz;

    float3 sumE = float3(0.0f);
    for (uint k = 0u; k < gParams.active_film_count; ++k) {
        float T = exp(-dot(d, gParams.film_q_dyes_ln10[k].xyz));
        sumE += T * gParams.film_base_paper[k].xyz;
    }

    float3 rel = log(max(sumE, float3(1e-12f)) * gParams.inv_mid_e.xyz) * kInvLn10;
    float3 u = holdScreenReds(unmixDigitalRef(rel));

    if (gParams.use_toe != 0u) {
        u.x = applyToeChannel(u.x, gParams.toe_from.x, gParams.toe_inv_span.x, 0);
        u.y = applyToeChannel(u.y, gParams.toe_from.y, gParams.toe_inv_span.y, 1);
        u.z = applyToeChannel(u.z, gParams.toe_from.z, gParams.toe_inv_span.z, 2);
    }

    uint outIdx = (tid.z * N + tid.y) * N + tid.x;
    gOutLut[outIdx] = float4(u, 0.0f);
}
