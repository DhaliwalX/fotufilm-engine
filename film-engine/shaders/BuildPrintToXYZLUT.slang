// BuildPrintToXYZLUT.slang — GPU-parallel 81-band 33^3 Film/Print -> log10(XYZ_D65) viewing LUT builder
// with exact Bradford chromatic adaptation from viewing illuminant to D65.
// Canonical bindings: buffer(0) Uniform, buffer(1) RWStructuredBuffer.

#include "common/spectral_math.slang"

struct PrintToXYZBuildParams {
    uint   lut_dim;                 // 33
    uint   is_monochrome;           // 0 = 3-channel CMY, 1 = 1-channel MonoSilver
    uint   adapt_to_d65;            // 1 = Bradford adapt src_white -> dst_white
    float  callier_blend;
    float4 d_max;                   // xyz = nominal_dmax[0..2]
    float4 callier_q;               // xyzw = callier_q[0..3]
    float4 norm_and_flare;          // x = invWhiteY, y = viewing_flare, z = unused, w = unused
    float4 bradford_row0;           // Precomputed 3x3 Bradford adaptation matrix rows (identity if !adapt)
    float4 bradford_row1;
    float4 bradford_row2;
    float4 surface_glare_xyz;       // xyz = surface_reflectance * sum(view_lamp * cmf)
    float4 base_and_lamp[81];       // x = D_base (or -log10(R_sub)), y = (1-glare)*viewing_lamp, z = silver_dye, w = 0
    float4 unit_dyes[81];           // xyz = unit_dyes[0..2](lambda)
    float4 cie_cmf[81];             // xyz = xBar, yBar, zBar
};

[[vk::binding(0, 0)]] ConstantBuffer<PrintToXYZBuildParams> gParams;
[[vk::binding(1, 0)]] RWStructuredBuffer<float4>            gOutLut;

[shader("compute")]
[numthreads(4, 4, 4)]
void buildPrintToXYZLUT(uint3 tid : SV_DispatchThreadID)
{
    uint N = gParams.lut_dim;
    if (tid.x >= N || tid.y >= N || tid.z >= N) return;

    float3 uvw = float3(tid) / float(N - 1u);
    float3 d = uvw * gParams.d_max.xyz;
    float3 q = lerp(float3(1.0f), gParams.callier_q.xyz, clamp(gParams.callier_blend, 0.0f, 1.0f));

    float3 xyz = float3(0.0f);
    for (int w = 0; w < 81; ++w) {
        float4 bl = gParams.base_and_lamp[w];
        float4 dy = gParams.unit_dyes[w];
        float D = bl.x;
        if (gParams.is_monochrome != 0u) {
            D += q.x * d.x * dy.x;
        } else {
            D += q.x * d.x * dy.x + q.y * d.y * dy.y + q.z * d.z * dy.z;
        }
        float T = exp(-D * kLn10);
        xyz += (bl.y * T) * gParams.cie_cmf[w].xyz;
    }

    xyz = (xyz + gParams.surface_glare_xyz.xyz) * gParams.norm_and_flare.x;
    if (gParams.adapt_to_d65 != 0u) {
        xyz = float3(
            dot(gParams.bradford_row0.xyz, xyz),
            dot(gParams.bradford_row1.xyz, xyz),
            dot(gParams.bradford_row2.xyz, xyz)
        );
    }

    // Store log10(max(XYZ, 1e-6)) so tetrahedral interpolation is log-linear in optical density!
    float3 logXYZ = log(max(xyz, float3(1e-6f))) * kInvLn10;
    uint outIdx = (tid.z * N + tid.y) * N + tid.x;
    gOutLut[outIdx] = float4(logXYZ, 0.0f);
}
