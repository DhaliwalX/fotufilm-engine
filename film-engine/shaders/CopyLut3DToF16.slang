// CopyLut3DToF16.slang — One-time stream prepare helper converting an RGBA32Float 3D LUT
// into a hardware-filterable RGBA16Float Texture3D (core-baseline WebGPU & Metal).
// Canonical bindings: buffer(0) Uniform, texture(0) SrcLut3D, texture(1) WTexture3D<float4> (rgba16f).

struct CopyLut3DParams {
    uint width;
    uint height;
    uint depth;
    uint pad0;
};

[[vk::binding(0, 0)]] ConstantBuffer<CopyLut3DParams>         gParams;
[[vk::binding(1, 0)]] Texture3D<float4>                       gSrcLut;
[[vk::binding(2, 0)]] [format("rgba16f")] WTexture3D<float4>  gDstLut;

[shader("compute")]
[numthreads(8, 8, 4)]
void copyLut3DToF16(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height || tid.z >= gParams.depth) return;
    float4 v = gSrcLut.Load(int4(int(tid.x), int(tid.y), int(tid.z), 0));
    gDstLut.Store(tid, clamp(v, float4(-65000.0f), float4(65000.0f)));
}
