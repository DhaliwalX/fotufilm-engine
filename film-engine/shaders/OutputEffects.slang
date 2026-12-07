// OutputEffects.slang — Optional standalone spatial Detail (sharpening/clarity) + post-crop Vignette
// Executed strictly AFTER pointwise OutputGrade with explicit apron offsets (`apron_x`, `apron_y`) so
// tiled and full-frame renders achieve EXACT 0-code seam invariance!
// Canonical bindings: buffer(0) Uniform, texture(0) GradedLinearIn, texture(1) BlurredLinearIn, texture(2) WTexture2D<float4>.

struct OutputEffectsParams {
    uint  width;
    uint  height;
    uint  full_width;
    uint  full_height;
    uint  roi_x;
    uint  roi_y;
    uint  apron_x;          // Offset into apron-padded gGradedIn / gBlurredIn
    uint  apron_y;
    float sharpen_amount;   // Unsharp mask amount (0 = off)
    float clarity_amount;   // Midtone local contrast amount (0 = off)
    float vignette_amount;  // Post-crop vignette stops (< 0 darkens corners, > 0 lightens corners)
    float vignette_midpoint;// Radial midpoint [0..1] (default 0.5)
    float vignette_feather; // Radial feather [0.05..1.0] (default 0.5)
    float pad0;
    float pad1;
    float pad2;
};

[[vk::binding(0, 0)]] ConstantBuffer<OutputEffectsParams>   gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                     gGradedIn;
[[vk::binding(2, 0)]] Texture2D<float4>                     gBlurredIn;
[[vk::binding(3, 0)]] [format("rgba32f")] WTexture2D<float4> gEffectsOut;

[shader("compute")]
[numthreads(16, 16, 1)]
void outputEffects(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;

    int3 srcCoord = int3(int(tid.x + gParams.apron_x), int(tid.y + gParams.apron_y), 0);
    float3 orig = gGradedIn.Load(srcCoord).xyz;
    float3 blur = gBlurredIn.Load(srcCoord).xyz;
    float3 detail = orig - blur;

    // Luminance-weighted detail prevents chroma haloing while preserving crisp microcontrast
    float lum = dot(orig, float3(0.2627f, 0.6780f, 0.0593f));
    float midWeight = 4.0f * clamp(lum, 0.0f, 1.0f) * (1.0f - clamp(lum, 0.0f, 1.0f));
    float3 c = max(orig + detail * (gParams.sharpen_amount + gParams.clarity_amount * midWeight), float3(0.0f));

    // Tile- and ROI-invariant post-crop vignette in full-frame normalized coordinates
    if (abs(gParams.vignette_amount) > 1e-5f) {
        float2 uv = (float2(float(tid.x + gParams.roi_x), float(tid.y + gParams.roi_y)) + float2(0.5f))
                  / float2(float(gParams.full_width), float(gParams.full_height));
        float2 d = (uv - float2(0.5f)) * 2.0f;
        float r = length(d) / 1.41421356f;
        float f = max(gParams.vignette_feather, 0.05f);
        float mask = smoothstep(gParams.vignette_midpoint - 0.5f * f, gParams.vignette_midpoint + 0.5f * f, r);
        c *= exp2(gParams.vignette_amount * mask);
    }

    gEffectsOut.Store(tid.xy, float4(c, 1.0f));
}
