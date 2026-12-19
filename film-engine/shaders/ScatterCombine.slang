// ScatterCombine.slang — Combines the 3-tier global optical scatter pyramid
// (Frieser emulsion turbidity near + wide lobes, plus two-lobe base-reflection halation
// with optional row-normalized 3x3 cross-layer return matrix) into one RGBA16Float scatter
// field consumed by DevelopPreDir, DevelopFinalizeEmulsion, and StreamDevelop.
//
// Canonical bindings:
//   buffer(0)  ConstantBuffer<ScatterCombineParams>
//   texture(0) Texture2D<float4> gTurbNear
//   texture(1) Texture2D<float4> gTurbWide
//   texture(2) Texture2D<float4> gHaloNear
//   texture(3) Texture2D<float4> gHaloBase
//   texture(4) WTexture2D<float4> gScatterOut (rgba16f)

struct ScatterCombineParams {
    uint   out_width;
    uint   out_height;
    uint   turb_near_w;
    uint   turb_near_h;
    uint   turb_wide_w;
    uint   turb_wide_h;
    uint   halo_near_w;
    uint   halo_near_h;
    uint   halo_base_w;
    uint   halo_base_h;
    uint   flags;         // bit0=turb_near, bit1=turb_wide, bit2=halo_near, bit3=halo_base, bit4=has_ret_mat
    uint   pad0;
    float4 w_turb_near;   // Normalized per-channel weights (sum across active tiers == 1.0)
    float4 w_turb_wide;
    float4 w_halo_near;
    float4 w_halo_base;
    float4 ret_row0;      // Row-normalized 3x3 halation return matrix (identity when bit4 == 0)
    float4 ret_row1;
    float4 ret_row2;
};

[[vk::binding(0, 0)]] ConstantBuffer<ScatterCombineParams>   gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                      gTurbNear;
[[vk::binding(2, 0)]] Texture2D<float4>                      gTurbWide;
[[vk::binding(3, 0)]] Texture2D<float4>                      gHaloNear;
[[vk::binding(4, 0)]] Texture2D<float4>                      gHaloBase;
[[vk::binding(5, 0)]] [format("rgba16f")] WTexture2D<float4> gScatterOut;

float3 sampleBilinear2D(Texture2D<float4> tex, float2 uv, uint w, uint h)
{
    float2 p = uv * float2(float(w), float(h)) - float2(0.5f);
    int2 i0 = int2(floor(p));
    float2 f = p - float2(i0);
    int2 maxC = int2(max(int(w) - 1, 0), max(int(h) - 1, 0));
    int2 c0 = clamp(i0, int2(0), maxC);
    int2 c1 = clamp(i0 + int2(1), int2(0), maxC);

    float3 s00 = tex.Load(int3(c0.x, c0.y, 0)).xyz;
    float3 s10 = tex.Load(int3(c1.x, c0.y, 0)).xyz;
    float3 s01 = tex.Load(int3(c0.x, c1.y, 0)).xyz;
    float3 s11 = tex.Load(int3(c1.x, c1.y, 0)).xyz;
    return lerp(lerp(s00, s10, f.x), lerp(s01, s11, f.x), f.y);
}

float3 applyReturnMatrix(float3 s)
{
    return float3(
        dot(gParams.ret_row0.xyz, s),
        dot(gParams.ret_row1.xyz, s),
        dot(gParams.ret_row2.xyz, s)
    );
}

[shader("compute")]
[numthreads(16, 16, 1)]
void scatterCombine(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.out_width || tid.y >= gParams.out_height) return;

    float2 uv = (float2(float(tid.x), float(tid.y)) + float2(0.5f))
              / float2(float(max(gParams.out_width, 1u)), float(max(gParams.out_height, 1u)));
    uint flags = gParams.flags;
    bool useRetMat = ((flags & 16u) != 0u);

    float3 acc = float3(0.0f);
    if ((flags & 1u) != 0u) {
        float3 sTN = (gParams.turb_near_w == gParams.out_width && gParams.turb_near_h == gParams.out_height)
            ? gTurbNear.Load(int3(int(tid.x), int(tid.y), 0)).xyz
            : sampleBilinear2D(gTurbNear, uv, gParams.turb_near_w, gParams.turb_near_h);
        acc += gParams.w_turb_near.xyz * sTN;
    }
    if ((flags & 2u) != 0u) {
        float3 sTW = (gParams.turb_wide_w == gParams.out_width && gParams.turb_wide_h == gParams.out_height)
            ? gTurbWide.Load(int3(int(tid.x), int(tid.y), 0)).xyz
            : sampleBilinear2D(gTurbWide, uv, gParams.turb_wide_w, gParams.turb_wide_h);
        acc += gParams.w_turb_wide.xyz * sTW;
    }
    if ((flags & 4u) != 0u) {
        float3 sHN = (gParams.halo_near_w == gParams.out_width && gParams.halo_near_h == gParams.out_height)
            ? gHaloNear.Load(int3(int(tid.x), int(tid.y), 0)).xyz
            : sampleBilinear2D(gHaloNear, uv, gParams.halo_near_w, gParams.halo_near_h);
        if (useRetMat) sHN = applyReturnMatrix(sHN);
        acc += gParams.w_halo_near.xyz * sHN;
    }
    if ((flags & 8u) != 0u) {
        float3 sHB = (gParams.halo_base_w == gParams.out_width && gParams.halo_base_h == gParams.out_height)
            ? gHaloBase.Load(int3(int(tid.x), int(tid.y), 0)).xyz
            : sampleBilinear2D(gHaloBase, uv, gParams.halo_base_w, gParams.halo_base_h);
        if (useRetMat) sHB = applyReturnMatrix(sHB);
        acc += gParams.w_halo_base.xyz * sHB;
    }

    gScatterOut.Store(tid.xy, float4(max(acc, float3(0.0f)), 1.0f));
}
