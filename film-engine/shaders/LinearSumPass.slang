// LinearSumPass.slang — Exact linear latent exposure sum H_total = H_passA + H_passB per emulsion component
// (used for multi-pass split-grade VC B&W paper enlargement BEFORE H&D development).
// Canonical bindings: buffer(0) Uniform, texture(0) PassA, texture(1) PassB, texture(2) WTexture2D<float4>.

struct LinearSumParams {
    uint  width;
    uint  height;
    float weight_a;
    float weight_b;
};

[[vk::binding(0, 0)]] ConstantBuffer<LinearSumParams>       gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                     gPassA;
[[vk::binding(2, 0)]] Texture2D<float4>                     gPassB;
[[vk::binding(3, 0)]] [format("rgba32f")] WTexture2D<float4> gSumOut;

[shader("compute")]
[numthreads(16, 16, 1)]
void linearSumPass(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;
    float4 a = gPassA.Load(int3(int(tid.x), int(tid.y), 0));
    float4 b = gPassB.Load(int3(int(tid.x), int(tid.y), 0));
    gSumOut.Store(tid.xy, a * gParams.weight_a + b * gParams.weight_b);
}
