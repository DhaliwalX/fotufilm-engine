// FullscreenVS.slang — Zero-buffer full-screen triangle vertex shader for fragment delivery passes.

struct FullscreenVSOut {
    float4 pos : SV_Position;
    float2 uv  : TEXCOORD0;
};

// Vulkan counts vertices from the draw's first one, which here is always 0. Naming its own index keeps
// the shader free of the DrawParameters capability, which older phones lack.
#ifdef FILM_VULKAN
#define FILM_VERTEX_INDEX SV_VulkanVertexID
#else
#define FILM_VERTEX_INDEX SV_VertexID
#endif

[shader("vertex")]
FullscreenVSOut fullscreenVS(uint vid : FILM_VERTEX_INDEX)
{
    FullscreenVSOut o;
    float2 p = float2((vid == 1u) ? 3.0f : -1.0f, (vid == 2u) ? 3.0f : -1.0f);
    o.pos = float4(p, 0.0f, 1.0f);
    o.uv  = float2(0.5f * p.x + 0.5f, 0.5f - 0.5f * p.y);
    return o;
}
