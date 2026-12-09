// BuildFilmToReceiverLUT.slang — GPU-parallel 81-band 33^3 DevelopedFilm -> Receiver log10(H) LUT builder.
// Supports any receiver spectral sensitivity (Print Film, Reflection Paper, Digital Reference / Scanner).
// Canonical bindings: buffer(0) Uniform, buffer(1) RWStructuredBuffer.

#include "common/spectral_math.slang"

struct FilmToReceiverBuildParams {
    uint   lut_dim;           // 33
    uint   is_monochrome;     // 0 = 3-channel CMY, 1 = 1-channel MonoSilver
    float  callier_blend;     // 0.0 diffuse .. 1.0 specular condenser
    float  pad0;
    float4 d_max;             // xyz = nominal_dmax[0..2]
    float4 callier_q;         // xyzw = callier_q[0..3]
    float4 timing_offset;     // xyz = receiver timing bias in log10(H)
    float4 contrast_scale;    // xyz = per-channel printing contrast scale (1,1,1 = none)
    float4 base_and_lamp[81]; // x = D_base, y = lamp * filter, z = silver_unit_dye, w = unused
    float4 unit_dyes[81];     // xyz = unit_dyes[0..2](lambda) (signed coupler depletion allowed!)
    float4 recv_sens[81];     // xyz = receiver spectral sensitivities [R, G, B]
};

[[vk::binding(0, 0)]] ConstantBuffer<FilmToReceiverBuildParams> gParams;
[[vk::binding(1, 0)]] RWStructuredBuffer<float4>                gOutLut;

[shader("compute")]
[numthreads(4, 4, 4)]
void buildFilmToReceiverLUT(uint3 tid : SV_DispatchThreadID)
{
    uint N = gParams.lut_dim;
    if (tid.x >= N || tid.y >= N || tid.z >= N) return;

    float3 uvw = float3(tid) / float(N - 1u);
    float3 d = uvw * gParams.d_max.xyz;
    float3 q = lerp(float3(1.0f), gParams.callier_q.xyz, clamp(gParams.callier_blend, 0.0f, 1.0f));

    float3 sumE = float3(0.0f);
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
        sumE += (bl.y * T) * gParams.recv_sens[w].xyz;
    }

    float3 logH = log(max(sumE, float3(1e-12f))) * kInvLn10 * gParams.contrast_scale.xyz + gParams.timing_offset.xyz;
    uint outIdx = (tid.z * N + tid.y) * N + tid.x;
    gOutLut[outIdx] = float4(logH, 0.0f);
}
