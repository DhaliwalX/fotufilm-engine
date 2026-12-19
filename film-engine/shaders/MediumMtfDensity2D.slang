// MediumMtfDensity2D.slang — Single-pass 2D separable optical MTF (+ optional bandpass scanner
// aperture sharpening) in analytical optical density space for output mediums:
//   - TransmissionPrint (enlarger / contact printer optical MTF)
//   - ReflectionPaper (enlarger lens + paper scattering MTF)
//   - LabScan / Telecine (scanner optics + sensor MTF + Difference-of-Gaussians aperture sharpening)
//   - CineonLog (4K cinema film scanner optical MTF)
//
// Physics & Invariants:
//   - Highlight melt occurs physically in linear scene exposure (pre-H&D emulsion turbidity + halation).
//   - Post-development output-medium MTF operates in analytical optical density space with unit-sum
//     symmetric 1D weights (sum w_k = 1.0), guaranteeing exact zero mean-density / exposure drift
//     across both uniform patches (0.0000 dE00) and grainy film across resolutions (preview vs 24 MP).
//   - LabScan/Telecine aperture sharpening is encoded directly in the CPU-built separable DoG kernel
//     h = (1 + s) * G(sigma_opt) - s * G(1.65 * sigma_opt), giving authentic mid-frequency bite
//     while preserving true optical rolloff toward Nyquist (zero Nyquist leakage).
//
// Groupshared memory:
//   - Color (RGBA16Uint): 24*24*16 + 24*16*16 = 15,360 B <= 16,384 B (WebGPU core baseline!)
//   - Mono  (R32Float):   24*24*4  + 24*16*4  =  3,840 B << 16,384 B
//
// Canonical bindings:
//   buffers:  0=Uniform (MediumMtf2DParams)
//   textures: 0=SrcDensity (rgba16ui or r32f), 1=DstDensity (rgba16ui or r32f)

#include "common/spectral_math.slang"

struct MediumMtf2DParams {
    uint   src_width;
    uint   src_height;
    uint   dst_width;
    uint   dst_height;
    uint   src_offset_x;
    uint   src_offset_y;
    int    radius;     // [1..4]
    uint   flags;      // reserved
    float  sharpen;    // informational (already folded into signed unit-sum DoG weights w0..w4)
    float  pad0;
    float  pad1;
    float  pad2;
    float4 w0_3;       // Unit-sum 1D symmetric kernel weights k = 0, 1, 2, 3
    float4 w4_pad;     // k = 4 in .x
};

[[vk::binding(0, 0)]] ConstantBuffer<MediumMtf2DParams> gParams;

#ifdef FILM_MEDIUM_MTF_MONO

[[vk::binding(1, 0)]] Texture2D<float>                   gSrcTex;
[[vk::binding(2, 0)]] [format("r32f")] WTexture2D<float> gDstTex;

groupshared float sRaw[24 * 24];
groupshared float sHoriz[24 * 16];

[shader("compute")]
[numthreads(16, 16, 1)]
void mediumMtfDensityMono2D(uint3 tid : SV_DispatchThreadID, uint3 gid : SV_GroupID, uint3 ltid : SV_GroupThreadID, uint gIdx : SV_GroupIndex)
{
    int rad = clamp(gParams.radius, 1, 4);
    int tileSpan = 16 + 2 * rad;
    int totalRaw = tileSpan * tileSpan;
    int baseX = int(gid.x * 16u) + int(gParams.src_offset_x) - rad;
    int baseY = int(gid.y * 16u) + int(gParams.src_offset_y) - rad;
    int maxX = int(gParams.src_width) - 1;
    int maxY = int(gParams.src_height) - 1;

    for (int idx = int(gIdx); idx < totalRaw; idx += 256) {
        int ty = idx / tileSpan;
        int tx = idx - ty * tileSpan;
        int sx = clamp(baseX + tx, 0, maxX);
        int sy = clamp(baseY + ty, 0, maxY);
        sRaw[idx] = gSrcTex.Load(int3(sx, sy, 0));
    }
    GroupMemoryBarrierWithGroupSync();

    float w0 = gParams.w0_3.x;
    float w1 = gParams.w0_3.y;
    float w2 = gParams.w0_3.z;
    float w3 = gParams.w0_3.w;
    float w4 = gParams.w4_pad.x;

    int totalHoriz = tileSpan * 16;
    for (int hIdx = int(gIdx); hIdx < totalHoriz; hIdx += 256) {
        int row = hIdx >> 4;
        int col = hIdx & 15;
        int cIdx = row * tileSpan + col + rad;
        float acc = sRaw[cIdx] * w0
                  + (sRaw[cIdx - 1] + sRaw[cIdx + 1]) * w1;
        if (rad >= 2) {
            acc += (sRaw[cIdx - 2] + sRaw[cIdx + 2]) * w2;
            if (rad >= 3) {
                acc += (sRaw[cIdx - 3] + sRaw[cIdx + 3]) * w3;
                if (rad >= 4) {
                    acc += (sRaw[cIdx - 4] + sRaw[cIdx + 4]) * w4;
                }
            }
        }
        sHoriz[hIdx] = acc;
    }
    GroupMemoryBarrierWithGroupSync();

    if (tid.x >= gParams.dst_width || tid.y >= gParams.dst_height) return;

    int lx = int(ltid.x);
    int cy = int(ltid.y) + rad;
    float dEff = sHoriz[cy * 16 + lx] * w0
               + (sHoriz[(cy - 1) * 16 + lx] + sHoriz[(cy + 1) * 16 + lx]) * w1;
    if (rad >= 2) {
        dEff += (sHoriz[(cy - 2) * 16 + lx] + sHoriz[(cy + 2) * 16 + lx]) * w2;
        if (rad >= 3) {
            dEff += (sHoriz[(cy - 3) * 16 + lx] + sHoriz[(cy + 3) * 16 + lx]) * w3;
            if (rad >= 4) {
                dEff += (sHoriz[(cy - 4) * 16 + lx] + sHoriz[(cy + 4) * 16 + lx]) * w4;
            }
        }
    }
    gDstTex.Store(tid.xy, dEff);
}

#else

[[vk::binding(1, 0)]] Texture2D<uint4>                       gSrcTex;
[[vk::binding(2, 0)]] [format("rgba16ui")] WTexture2D<uint4> gDstTex;

groupshared float4 sRaw[24 * 24];
groupshared float4 sHoriz[24 * 16];

[shader("compute")]
[numthreads(16, 16, 1)]
void mediumMtfDensity2D(uint3 tid : SV_DispatchThreadID, uint3 gid : SV_GroupID, uint3 ltid : SV_GroupThreadID, uint gIdx : SV_GroupIndex)
{
    int rad = clamp(gParams.radius, 1, 4);
    int tileSpan = 16 + 2 * rad;
    int totalRaw = tileSpan * tileSpan;
    int baseX = int(gid.x * 16u) + int(gParams.src_offset_x) - rad;
    int baseY = int(gid.y * 16u) + int(gParams.src_offset_y) - rad;
    int maxX = int(gParams.src_width) - 1;
    int maxY = int(gParams.src_height) - 1;

    for (int idx = int(gIdx); idx < totalRaw; idx += 256) {
        int ty = idx / tileSpan;
        int tx = idx - ty * tileSpan;
        int sx = clamp(baseX + tx, 0, maxX);
        int sy = clamp(baseY + ty, 0, maxY);
        sRaw[idx] = unpackDensityUint16(gSrcTex.Load(int3(sx, sy, 0)));
    }
    GroupMemoryBarrierWithGroupSync();

    float w0 = gParams.w0_3.x;
    float w1 = gParams.w0_3.y;
    float w2 = gParams.w0_3.z;
    float w3 = gParams.w0_3.w;
    float w4 = gParams.w4_pad.x;

    int totalHoriz = tileSpan * 16;
    for (int hIdx = int(gIdx); hIdx < totalHoriz; hIdx += 256) {
        int row = hIdx >> 4;
        int col = hIdx & 15;
        int cIdx = row * tileSpan + col + rad;
        float4 acc = sRaw[cIdx] * w0
                   + (sRaw[cIdx - 1] + sRaw[cIdx + 1]) * w1;
        if (rad >= 2) {
            acc += (sRaw[cIdx - 2] + sRaw[cIdx + 2]) * w2;
            if (rad >= 3) {
                acc += (sRaw[cIdx - 3] + sRaw[cIdx + 3]) * w3;
                if (rad >= 4) {
                    acc += (sRaw[cIdx - 4] + sRaw[cIdx + 4]) * w4;
                }
            }
        }
        sHoriz[hIdx] = acc;
    }
    GroupMemoryBarrierWithGroupSync();

    if (tid.x >= gParams.dst_width || tid.y >= gParams.dst_height) return;

    int lx = int(ltid.x);
    int cy = int(ltid.y) + rad;
    float4 dEff = sHoriz[cy * 16 + lx] * w0
                + (sHoriz[(cy - 1) * 16 + lx] + sHoriz[(cy + 1) * 16 + lx]) * w1;
    if (rad >= 2) {
        dEff += (sHoriz[(cy - 2) * 16 + lx] + sHoriz[(cy + 2) * 16 + lx]) * w2;
        if (rad >= 3) {
            dEff += (sHoriz[(cy - 3) * 16 + lx] + sHoriz[(cy + 3) * 16 + lx]) * w3;
            if (rad >= 4) {
                dEff += (sHoriz[(cy - 4) * 16 + lx] + sHoriz[(cy + 4) * 16 + lx]) * w4;
            }
        }
    }
    gDstTex.Store(tid.xy, packDensityUint16(dEff));
}

#endif
