// FullscreenVS.slang — Zero-buffer full-screen triangle vertex shader for fragment delivery passes.

struct FullscreenVSOut {
    float4 pos : SV_Position;
    float2 uv  : TEXCOORD0;
};

[shader("vertex")]
FullscreenVSOut fullscreenVS(uint vid : SV_VertexID)
{
    FullscreenVSOut o;
    float2 p = float2((vid == 1u) ? 3.0f : -1.0f, (vid == 2u) ? 3.0f : -1.0f);
    o.pos = float4(p, 0.0f, 1.0f);
    o.uv  = float2(0.5f * p.x + 0.5f, 0.5f - 0.5f * p.y);
    return o;
}
