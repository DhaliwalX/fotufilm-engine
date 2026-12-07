// EmulsionApertureConvolve.slang — Separable periodic continuous-aperture convolution of the
// 512x512x16 Fine Transmittance Atlas in LINEAR TRANSMITTANCE, with optional 1x/2x/4x output stride
// and final -log10(mean_T) conversion into raw per-pitch optical density!
//
// Pass 0 (dir = 0): Horizontal convolution on gSrc (in_w x in_h x 16) -> gDst (out_w x out_h x 16) in transmittance.
// Pass 1 (dir = 1): Vertical convolution on gSrc (in_w x in_h x 16) -> gDst (out_w x out_h x 16), converting to -log10(T).
//
// Canonical bindings: buffer(0) Uniform, buffer(1) StructuredBuffer<float4> gKernel,
//                     texture(0) Texture3D<float4> gSrc, texture(1) WTexture3D<float4> gDst.

#include "common/spectral_math.slang"

struct EmulsionApertureParams {
    uint  in_w;
    uint  in_h;
    uint  out_w;
    uint  out_h;
    uint  levels;       // 16
    uint  dir;          // 0 = horizontal (transmittance out), 1 = vertical (-log10(T) density out)
    uint  stride;       // 1, 2, or 4 (in_dim / out_dim)
    int   radius;       // Half-width of 1D kernel (taps = 2 * radius + 1), indexed relative to tid * stride
};

[[vk::binding(0, 0)]] ConstantBuffer<EmulsionApertureParams> gParams;
[[vk::binding(1, 0)]] StructuredBuffer<float4>               gKernel;
[[vk::binding(2, 0)]] Texture3D<float4>                      gSrc;
[[vk::binding(3, 0)]] [format("rgba16f")] WTexture3D<float4> gDst;

int wrapDim(int v, int dim)
{
    int r = v % dim;
    return (r < 0) ? (r + dim) : r;
}

[shader("compute")]
[numthreads(16, 16, 1)]
void emulsionApertureConvolve(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.out_w || tid.y >= gParams.out_h || tid.z >= gParams.levels) return;

    int rad = gParams.radius;
    int z = int(tid.z);
    float4 acc = float4(0.0f);

    if (gParams.dir == 0u) {
        int inW = int(gParams.in_w);
        int base = int(tid.x * gParams.stride);
        int y = int(tid.y);
        for (int k = -rad; k <= rad; ++k) {
            float4 w = gKernel[uint(k + rad)];
            int sx = wrapDim(base + k, inW);
            acc += w * gSrc.Load(int4(sx, y, z, 0));
        }
        gDst.Store(tid, acc);
    } else {
        int inH = int(gParams.in_h);
        int base = int(tid.y * gParams.stride);
        int x = int(tid.x);
        for (int k = -rad; k <= rad; ++k) {
            float4 w = gKernel[uint(k + rad)];
            int sy = wrapDim(base + k, inH);
            acc += w * gSrc.Load(int4(x, sy, z, 0));
        }
        // Convert aperture-averaged linear transmittance to optical density!
        float4 d = -log(max(acc, float4(1e-5f))) * kInvLn10;
        gDst.Store(tid, d);
    }
}
