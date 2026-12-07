// EmulsionPackFineAtlas.slang — Converts accumulated half-coat dye densities (or pre-averaged silver
// transmittance) for a level pair (levelA, levelB) into linear transmittance and writes them cleanly
// into the canonical 512x512x16 RGBA16Float Fine Emulsion Atlas (and optional Parseval scratch buffer).
//
// Canonical bindings: buffer(0) Uniform,
//                     texture(0) Texture2D<float4> gRec0, texture(1) Texture2D<float4> gRec1,
//                     texture(2) Texture2D<float4> gRec2, texture(3) Texture2D<float4> gRec3,
//                     texture(4) WTexture3D<float4> gFineAtlas.

#include "common/spectral_math.slang"

struct EmulsionPackParams {
    uint tile_side;      // 512
    uint level_a;        // 0..15
    uint level_b;        // 0..15
    uint is_mono;        // 1 => only gRec0 is silver transmittance (replicate to RGB), 0 => color dye
    uint has_silver_w;   // 1 => gRec3 holds bleach-bypass silver transmittance
    uint src0_is_trans;  // 1 => gRec0 already holds transmittance (silver), 0 => holds dye density
    uint pad0;
    uint pad1;
};

[[vk::binding(0, 0)]] ConstantBuffer<EmulsionPackParams>      gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                       gRec0;
[[vk::binding(2, 0)]] Texture2D<float4>                       gRec1;
[[vk::binding(3, 0)]] Texture2D<float4>                       gRec2;
[[vk::binding(4, 0)]] Texture2D<float4>                       gRec3;
[[vk::binding(5, 0)]] [format("rgba16f")] WTexture3D<float4>  gFineAtlas;

[shader("compute")]
[numthreads(16, 16, 1)]
void emulsionPackFineAtlas(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.tile_side || tid.y >= gParams.tile_side) return;
    int3 p = int3(int(tid.x), int(tid.y), 0);

    float4 r0 = gRec0.Load(p);
    float t0A = (gParams.src0_is_trans != 0u) ? clamp(r0.x, 1e-5f, 1.0f) : exp(-kLn10 * max(r0.x, 0.0f));
    float t0B = (gParams.src0_is_trans != 0u) ? clamp(r0.z, 1e-5f, 1.0f) : exp(-kLn10 * max(r0.z, 0.0f));

    float4 packA, packB;
    if (gParams.is_mono != 0u) {
        // Pack 4 independent random realizations of the monochrome silver emulsion into RGBA (4x unique area, 0 extra VRAM!).
        float4 r1 = gRec1.Load(p);
        float4 r2 = gRec2.Load(p);
        float4 r3 = gRec3.Load(p);
        packA = float4(t0A, clamp(r1.x, 1e-5f, 1.0f), clamp(r2.x, 1e-5f, 1.0f), clamp(r3.x, 1e-5f, 1.0f));
        packB = float4(t0B, clamp(r1.z, 1e-5f, 1.0f), clamp(r2.z, 1e-5f, 1.0f), clamp(r3.z, 1e-5f, 1.0f));
    } else {
        float4 r1 = gRec1.Load(p);
        float4 r2 = gRec2.Load(p);
        float t1A = exp(-kLn10 * max(r1.x, 0.0f));
        float t1B = exp(-kLn10 * max(r1.z, 0.0f));
        float t2A = exp(-kLn10 * max(r2.x, 0.0f));
        float t2B = exp(-kLn10 * max(r2.z, 0.0f));
        float t3A = 1.0f;
        float t3B = 1.0f;
        if (gParams.has_silver_w != 0u) {
            float4 r3 = gRec3.Load(p);
            t3A = clamp(r3.x, 1e-5f, 1.0f);
            t3B = clamp(r3.z, 1e-5f, 1.0f);
        }
        packA = float4(t0A, t1A, t2A, t3A);
        packB = float4(t0B, t1B, t2B, t3B);
    }

    gFineAtlas.Store(uint3(tid.x, tid.y, gParams.level_a), packA);
    if (gParams.level_b != gParams.level_a) {
        gFineAtlas.Store(uint3(tid.x, tid.y, gParams.level_b), packB);
    }
}
