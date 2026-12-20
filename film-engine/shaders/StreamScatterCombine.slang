// StreamScatterCombine.slang — High-speed 4K60 streaming optical scatter combiner.
//   - Fuses Tier-A Frieser turbidity-near 2D Gaussian blur (rad <= 4, bit-exact per-channel RGB
//     in 11.5 KB groupshared SRAM) directly into the scatter combine pass, eliminating two full
//     1080p separable blur passes (~64 MB DRAM traffic saved per 4K frame!).
//   - Optionally evaluates a folded wide-MTF lobe (rad <= 4 on Tier A) from the EXACT SAME SRAM
//     tile with zero extra DRAM reads, eliminating 4-pass 4K separable MTF on wide-MTF stocks!
//   - Uses hardware bilinear TMU SampleLevel for Tier-B (turb_wide, halo_near) and Tier-C (halo_base)
//     instead of 4x manual .Load() per lobe.
//
// Canonical bindings:
//   buffer(0)  ConstantBuffer<StreamScatterCombineParams>
//   texture(0) Texture2D<float4> gTierASrc  (raw Tier A when bit5/bit6 set, else pre-blurred turb_near)
//   texture(1) Texture2D<float4> gTurbWide
//   texture(2) Texture2D<float4> gHaloNear
//   texture(3) Texture2D<float4> gHaloBase
//   texture(4) [format("rgba16f")] WTexture2D<float4> gScatterOut
//   sampler(0) SamplerState gLinearSampler

struct StreamScatterCombineParams {
    uint   out_width;
    uint   out_height;
    int    tn_radius;      // [0..4] inline turb_near blur radius
    int    mw_radius;      // [0..4] inline wide-MTF blur radius
    uint   flags;          // bit0=turb_near, bit1=turb_wide, bit2=halo_near, bit3=halo_base, bit4=ret_mat, bit5=blur_tn_inline, bit6=mtf_wide_inline
    uint   pad0;
    uint   pad1;
    uint   pad2;
    float4 w_turb_near;    // Normalized per-channel weights (sum across active lobes == 1.0)
    float4 w_turb_wide;
    float4 w_halo_near;
    float4 w_halo_base;
    float4 w_mtf_wide;
    float4 ret_row0;       // Row-normalized 3x3 halation return matrix (identity when bit4 == 0)
    float4 ret_row1;
    float4 ret_row2;
    float4 w_tn[5];        // Normalized 1D primary weights k=0..4 per RGB channel for turb_near
    float4 w_mw[5];        // Normalized 1D weights k=0..4 per RGB channel for wide-MTF
};

[[vk::binding(0, 0)]] ConstantBuffer<StreamScatterCombineParams> gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                          gTierASrc;
[[vk::binding(2, 0)]] Texture2D<float4>                          gTurbWide;
[[vk::binding(3, 0)]] Texture2D<float4>                          gHaloNear;
[[vk::binding(4, 0)]] Texture2D<float4>                          gHaloBase;
[[vk::binding(5, 0)]] [format("rgba16f")] WTexture2D<float4>     gScatterOut;
[[vk::binding(6, 0)]] SamplerState                               gLinearSampler;

groupshared float3 sRaw[24 * 24];   // 6.91 KB: (16 + 2*4) x (16 + 2*4) Tier-A tile
groupshared float3 sHoriz[24 * 16]; // 4.61 KB: 24 rows x 16 cols horizontally blurred

float3 applyReturnMatrixStream(float3 s)
{
    return float3(
        dot(gParams.ret_row0.xyz, s),
        dot(gParams.ret_row1.xyz, s),
        dot(gParams.ret_row2.xyz, s)
    );
}

[shader("compute")]
[numthreads(16, 16, 1)]
void streamScatterCombine(uint3 tid : SV_DispatchThreadID, uint3 gid : SV_GroupID, uint3 ltid : SV_GroupThreadID, uint gIdx : SV_GroupIndex)
{
    uint flags = gParams.flags;
    bool blurTn = ((flags & 32u) != 0u) && (gParams.tn_radius > 0);
    bool blurMw = ((flags & 64u) != 0u) && (gParams.mw_radius > 0);
    bool useTile = blurTn || blurMw;

    int maxRad = 0;
    if (blurTn) maxRad = max(maxRad, clamp(gParams.tn_radius, 1, 4));
    if (blurMw) maxRad = max(maxRad, clamp(gParams.mw_radius, 1, 4));
    int tileSpan = 16 + 2 * maxRad;

    if (useTile) {
        int totalRaw = tileSpan * tileSpan;
        int baseX = int(gid.x * 16u) - maxRad;
        int baseY = int(gid.y * 16u) - maxRad;
        int maxX = max(int(gParams.out_width) - 1, 0);
        int maxY = max(int(gParams.out_height) - 1, 0);
        for (int idx = int(gIdx); idx < totalRaw; idx += 256) {
            int ty = idx / tileSpan;
            int tx = idx - ty * tileSpan;
            int sx = clamp(baseX + tx, 0, maxX);
            int sy = clamp(baseY + ty, 0, maxY);
            sRaw[idx] = gTierASrc.Load(int3(sx, sy, 0)).xyz;
        }
        GroupMemoryBarrierWithGroupSync();
    }

    float3 sTN = float3(0.0f);
    if (blurTn) {
        int rad = clamp(gParams.tn_radius, 1, 4);
        float3 w0 = gParams.w_tn[0].xyz;
        float3 w1 = gParams.w_tn[1].xyz;
        float3 w2 = gParams.w_tn[2].xyz;
        float3 w3 = gParams.w_tn[3].xyz;
        float3 w4 = gParams.w_tn[4].xyz;
        int totalHoriz = tileSpan * 16;
        for (int hIdx = int(gIdx); hIdx < totalHoriz; hIdx += 256) {
            int row = hIdx >> 4;
            int col = hIdx & 15;
            int cIdx = row * tileSpan + col + maxRad;
            float3 a = sRaw[cIdx] * w0 + (sRaw[cIdx - 1] + sRaw[cIdx + 1]) * w1;
            if (rad >= 2) {
                a += (sRaw[cIdx - 2] + sRaw[cIdx + 2]) * w2;
                if (rad >= 3) {
                    a += (sRaw[cIdx - 3] + sRaw[cIdx + 3]) * w3;
                    if (rad >= 4) {
                        a += (sRaw[cIdx - 4] + sRaw[cIdx + 4]) * w4;
                    }
                }
            }
            sHoriz[hIdx] = a;
        }
        GroupMemoryBarrierWithGroupSync();

        int lx = int(ltid.x);
        int cy = int(ltid.y) + maxRad;
        float3 v = sHoriz[cy * 16 + lx] * w0
                 + (sHoriz[(cy - 1) * 16 + lx] + sHoriz[(cy + 1) * 16 + lx]) * w1;
        if (rad >= 2) {
            v += (sHoriz[(cy - 2) * 16 + lx] + sHoriz[(cy + 2) * 16 + lx]) * w2;
            if (rad >= 3) {
                v += (sHoriz[(cy - 3) * 16 + lx] + sHoriz[(cy + 3) * 16 + lx]) * w3;
                if (rad >= 4) {
                    v += (sHoriz[(cy - 4) * 16 + lx] + sHoriz[(cy + 4) * 16 + lx]) * w4;
                }
            }
        }
        sTN = v;
    }

    float3 sMW = float3(0.0f);
    if (blurMw) {
        if (blurTn) {
            GroupMemoryBarrierWithGroupSync();
        }
        int rad = clamp(gParams.mw_radius, 1, 4);
        float3 w0 = gParams.w_mw[0].xyz;
        float3 w1 = gParams.w_mw[1].xyz;
        float3 w2 = gParams.w_mw[2].xyz;
        float3 w3 = gParams.w_mw[3].xyz;
        float3 w4 = gParams.w_mw[4].xyz;
        int totalHoriz = tileSpan * 16;
        for (int hIdx = int(gIdx); hIdx < totalHoriz; hIdx += 256) {
            int row = hIdx >> 4;
            int col = hIdx & 15;
            int cIdx = row * tileSpan + col + maxRad;
            float3 a = sRaw[cIdx] * w0 + (sRaw[cIdx - 1] + sRaw[cIdx + 1]) * w1;
            if (rad >= 2) {
                a += (sRaw[cIdx - 2] + sRaw[cIdx + 2]) * w2;
                if (rad >= 3) {
                    a += (sRaw[cIdx - 3] + sRaw[cIdx + 3]) * w3;
                    if (rad >= 4) {
                        a += (sRaw[cIdx - 4] + sRaw[cIdx + 4]) * w4;
                    }
                }
            }
            sHoriz[hIdx] = a;
        }
        GroupMemoryBarrierWithGroupSync();

        int lx = int(ltid.x);
        int cy = int(ltid.y) + maxRad;
        float3 v = sHoriz[cy * 16 + lx] * w0
                 + (sHoriz[(cy - 1) * 16 + lx] + sHoriz[(cy + 1) * 16 + lx]) * w1;
        if (rad >= 2) {
            v += (sHoriz[(cy - 2) * 16 + lx] + sHoriz[(cy + 2) * 16 + lx]) * w2;
            if (rad >= 3) {
                v += (sHoriz[(cy - 3) * 16 + lx] + sHoriz[(cy + 3) * 16 + lx]) * w3;
                if (rad >= 4) {
                    v += (sHoriz[(cy - 4) * 16 + lx] + sHoriz[(cy + 4) * 16 + lx]) * w4;
                }
            }
        }
        sMW = v;
    }

    if (tid.x >= gParams.out_width || tid.y >= gParams.out_height) return;

    float2 uv = (float2(float(tid.x), float(tid.y)) + float2(0.5f))
              / float2(float(max(gParams.out_width, 1u)), float(max(gParams.out_height, 1u)));
    bool useRetMat = ((flags & 16u) != 0u);
    float3 acc = float3(0.0f);

    if ((flags & 1u) != 0u) {
        if (!blurTn) {
            sTN = gTierASrc.SampleLevel(gLinearSampler, uv, 0.0f).xyz;
        }
        acc += gParams.w_turb_near.xyz * sTN;
    }
    if ((flags & 64u) != 0u) {
        if (!blurMw) {
            sMW = useTile
                ? sRaw[(int(ltid.y) + maxRad) * tileSpan + (int(ltid.x) + maxRad)]
                : gTierASrc.SampleLevel(gLinearSampler, uv, 0.0f).xyz;
        }
        acc += gParams.w_mtf_wide.xyz * sMW;
    }
    if ((flags & 2u) != 0u) {
        acc += gParams.w_turb_wide.xyz * gTurbWide.SampleLevel(gLinearSampler, uv, 0.0f).xyz;
    }
    if ((flags & 4u) != 0u) {
        float3 sHN = gHaloNear.SampleLevel(gLinearSampler, uv, 0.0f).xyz;
        if (useRetMat) sHN = applyReturnMatrixStream(sHN);
        acc += gParams.w_halo_near.xyz * sHN;
    }
    if ((flags & 8u) != 0u) {
        float3 sHB = gHaloBase.SampleLevel(gLinearSampler, uv, 0.0f).xyz;
        if (useRetMat) sHB = applyReturnMatrixStream(sHB);
        acc += gParams.w_halo_base.xyz * sHB;
    }

    gScatterOut.Store(tid.xy, float4(max(acc, float3(0.0f)), 1.0f));
}
