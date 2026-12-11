// DisplayPackFrag.slang — Final fragment gamut-map, transfer-encode, and blue-noise dither pass
// (tail after OutputEffects, targeting any native render surface format without format-baked variants).
// Canonical bindings: buffer(0) Uniform, texture(0) OutputLinearIn, texture(1) GamutHull2D.

#include "common/spectral_math.slang"

struct DisplayPackParams {
    uint          width;
    uint          height;
    uint          dst_offset_x;
    uint          dst_offset_y;
    DisplayParams display;
};

[[vk::binding(0, 0)]] ConstantBuffer<DisplayPackParams> gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                 gLinearIn;
[[vk::binding(2, 0)]] Texture2D<float4>                 gGamutHull;

[shader("fragment")]
float4 displayPackFrag(float4 svPos : SV_Position) : SV_Target0
{
    int2 rel = int2(svPos.xy) - int2(int(gParams.dst_offset_x), int(gParams.dst_offset_y));
    if (rel.x < 0 || rel.y < 0 || uint(rel.x) >= gParams.width || uint(rel.y) >= gParams.height) {
        return float4(0.0f, 0.0f, 0.0f, 1.0f);
    }
    uint2 px = uint2(rel);
    float3 lin = gLinearIn.Load(int3(rel.x, rel.y, 0)).xyz;
    float3 disp = applyDisplayTransform(lin, gParams.display, px, gGamutHull);
    return float4(disp, 1.0f);
}
