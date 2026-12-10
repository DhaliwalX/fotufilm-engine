// PrintMeterGridMono.slang — Resolution-independent <= 64-cell long-edge spatial grid meter for MonoSilver R32Float.
// Canonical bindings: buffer(0) Uniform, buffer(1) RWGridOut, texture(0) DevelopedFilmR32F, texture(1) FilmToRecvLut3D.

#include "common/spectral_math.slang"

struct PrintMeterGridParams {
    uint   width;
    uint   height;
    uint   grid_w;
    uint   grid_h;
    uint   rect_x0;
    uint   rect_y0;
    uint   rect_x1;
    uint   rect_y1;
    uint   lut_dim;
    uint   is_scan;
    float  opaque_d;
    float  pad0;
    float4 src_d_max;
    float4 silver_recv_attn;
    float4 base_logh_shift;
};

[[vk::binding(0, 0)]] ConstantBuffer<PrintMeterGridParams> gParams;
[[vk::binding(1, 0)]] RWStructuredBuffer<float4>           gGridOut;
[[vk::binding(2, 0)]] Texture2D<float>                     gDevelopedMono;
[[vk::binding(3, 0)]] Texture3D<float4>                    gFilmToRecvLut;

groupshared float4 sAccum[64];

[shader("compute")]
[numthreads(8, 8, 1)]
void printMeterGridMono(uint3 gid : SV_GroupID, uint3 ltid : SV_GroupThreadID, uint lidx : SV_GroupIndex)
{
    uint gx = gid.x;
    uint gy = gid.y;
    bool activeGroup = (gx < gParams.grid_w && gy < gParams.grid_h);

    float3 sumLH = float3(0.0f);
    float validCnt = 0.0f;

    if (activeGroup) {
        uint rx0 = min(gParams.rect_x0, gParams.width);
        uint ry0 = min(gParams.rect_y0, gParams.height);
        uint rx1 = min(max(gParams.rect_x1, rx0 + 1u), gParams.width);
        uint ry1 = min(max(gParams.rect_y1, ry0 + 1u), gParams.height);
        uint rw = rx1 - rx0;
        uint rh = ry1 - ry0;

        uint x0 = rx0 + (gx * rw) / gParams.grid_w;
        uint x1 = max(rx0 + ((gx + 1u) * rw) / gParams.grid_w, min(x0 + 1u, rx1));
        uint y0 = ry0 + (gy * rh) / gParams.grid_h;
        uint y1 = max(ry0 + ((gy + 1u) * rh) / gParams.grid_h, min(y0 + 1u, ry1));

        float invDMax = 1.0f / max(gParams.src_d_max.x, 1e-4f);
        float opaqueCut = max(gParams.opaque_d - 0.15f, 1.0f);

        for (uint y = y0 + ltid.y; y < y1; y += 8u) {
            for (uint x = x0 + ltid.x; x < x1; x += 8u) {
                float d = gDevelopedMono.Load(int3(int(x), int(y), 0));
                bool ok = (gParams.is_scan == 0u) || (d < opaqueCut && d > -0.22f);
                if (ok) {
                    float u = clamp(d * invDMax, 0.0f, 1.0f);
                    float3 logH = sampleLut3DTetrahedral(gFilmToRecvLut, float3(u, 0.0f, 0.0f), int(gParams.lut_dim)).xyz;
                    logH += gParams.base_logh_shift.xyz;
                    sumLH += logH;
                    validCnt += 1.0f;
                }
            }
        }
    }

    sAccum[lidx] = float4(sumLH, validCnt);
    GroupMemoryBarrierWithGroupSync();

    for (uint stride = 32u; stride > 0u; stride >>= 1u) {
        if (lidx < stride) {
            sAccum[lidx] += sAccum[lidx + stride];
        }
        GroupMemoryBarrierWithGroupSync();
    }

    if (lidx == 0u && activeGroup) {
        uint rx0 = min(gParams.rect_x0, gParams.width);
        uint ry0 = min(gParams.rect_y0, gParams.height);
        uint rx1 = min(max(gParams.rect_x1, rx0 + 1u), gParams.width);
        uint ry1 = min(max(gParams.rect_y1, ry0 + 1u), gParams.height);
        uint rw = rx1 - rx0;
        uint rh = ry1 - ry0;
        uint x0 = rx0 + (gx * rw) / gParams.grid_w;
        uint x1 = max(rx0 + ((gx + 1u) * rw) / gParams.grid_w, min(x0 + 1u, rx1));
        uint y0 = ry0 + (gy * rh) / gParams.grid_h;
        uint y1 = max(ry0 + ((gy + 1u) * rh) / gParams.grid_h, min(y0 + 1u, ry1));
        float cellPixels = max(float((x1 - x0) * (y1 - y0)), 1.0f);

        float4 tot = sAccum[0];
        float vCnt = tot.w;
        float3 meanLH = (vCnt > 0.5f) ? (tot.xyz / vCnt) : float3(0.0f);
        gGridOut[gy * gParams.grid_w + gx] = float4(meanLH, clamp(vCnt / cellPixels, 0.0f, 1.0f));

        if (gx == 0u && gy == 0u) {
            float3 baseLH = gFilmToRecvLut.Load(int4(0, 0, 0, 0)).xyz + gParams.base_logh_shift.xyz;
            gGridOut[gParams.grid_w * gParams.grid_h] = float4(baseLH, 1.0f);
        }
    }
}
