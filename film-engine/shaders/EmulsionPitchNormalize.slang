// EmulsionPitchNormalize.slang — Normalizes raw aperture-convolved pitch densities to exact
// zero-mean, unit-variance RGBA16Float Texture3D ready for hardware-trilinear hexagonal sampling!
//
// Canonical bindings: buffer(0) Uniform, buffer(1) StructuredBuffer<float4> gStats,
//                     texture(0) Texture3D<float4> gPitchDensity, texture(1) WTexture3D<float4> gPitchUnitOut.

struct EmulsionNormParams {
    uint side;
    uint levels;
    uint pad0;
    uint pad1;
};

[[vk::binding(0, 0)]] ConstantBuffer<EmulsionNormParams>     gParams;
[[vk::binding(1, 0)]] StructuredBuffer<float4>               gStats;
[[vk::binding(2, 0)]] Texture3D<float4>                      gPitchDensity;
[[vk::binding(3, 0)]] [format("rgba16f")] WTexture3D<float4> gPitchUnitOut;

[shader("compute")]
[numthreads(16, 16, 1)]
void emulsionPitchNormalize(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.side || tid.y >= gParams.side || tid.z >= gParams.levels) return;

    float4 unitVal = float4(0.0f);
    for (uint c = 0u; c < 4u; ++c) {
        uint useZ = tid.z;
        float varC = gStats[useZ * 5u + 1u][c];
        // If slice `z` has zero crystals (e.g. D=0 with zero fog), borrow the nearest active
        // density slice's unit-variance spatial texture so hardware Z-interpolation between slice 0
        // and slice 1 maintains exact unit variance while `sigma_full` scales D=0 cleanly to zero!
        if (varC <= 1e-12f) {
            for (uint step = 1u; step < gParams.levels; ++step) {
                if (tid.z + step < gParams.levels && gStats[(tid.z + step) * 5u + 1u][c] > 1e-12f) {
                    useZ = tid.z + step;
                    varC = gStats[useZ * 5u + 1u][c];
                    break;
                }
                if (tid.z >= step && gStats[(tid.z - step) * 5u + 1u][c] > 1e-12f) {
                    useZ = tid.z - step;
                    varC = gStats[useZ * 5u + 1u][c];
                    break;
                }
            }
        }
        if (varC > 1e-12f) {
            float meanC = gStats[useZ * 5u + 0u][c];
            float dC = gPitchDensity.Load(int4(int(tid.x), int(tid.y), int(useZ), 0))[c];
            unitVal[c] = (dC - meanC) * rsqrt(varC);
        }
    }
    // Clamp extreme >12 sigma numerical outliers to preserve FP16 safety.
    gPitchUnitOut.Store(tid, clamp(unitVal, float4(-12.0f), float4(12.0f)));
}
