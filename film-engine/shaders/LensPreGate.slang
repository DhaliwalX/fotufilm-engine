// LensPreGate.slang — Pre-gate optical lens pipeline operating on linear Rec.2020 scene light BEFORE FilmSimulator:
//   1. Spectral lens filter matrix (Wratten 85B, 80A, 25 Red, 8 Yellow, 11 Green, or custom 81-band transmittance)
//   2. Optional taking-lens local highlight glare PSF blend (energy-conserving wide-angle glass scatter)
//   3. Optical diffusion / Pro-Mist bloom blend from separable-blurred scene highlight pass
//   4. Natural cos^4 optical vignetting + veiling glare floor (strictly in linear scene radiance before film H&D!)
// Canonical bindings: buffer(0) Uniform,
//                     texture(0) SceneLinearIn, texture(1) BloomBlurredIn, texture(2) GlareBlurredIn, texture(3) SceneOutRW.

#include "common/spectral_math.slang"

struct LensPreGateParams {
    uint   width;
    uint   height;
    float  bloom_strength;      // [0..1] optical diffusion blend
    float  bloom_threshold;     // Linear scene radiance threshold (e.g. 0.5)
    float  veiling_glare;       // Linear veiling glare floor added before film gate
    float  vignette_cos4_power; // Natural optical falloff strength (0 = off, ~1.0 = classic wide-angle)
    float  aspect_ratio;        // width / height for circular radial falloff
    float  glare_strength;      // [0..0.5] energy-conserving taking-lens local highlight glare blend
    uint   glare_width;
    uint   glare_height;
    uint   pad0;
    uint   pad1;
    float4 filter_row0;         // 3x3 spectral Wratten filter transform in linear Rec.2020
    float4 filter_row1;
    float4 filter_row2;
    float4 mean_scene_rgb;      // Scene average radiance for physically proportional veiling glare
};

[[vk::binding(0, 0)]] ConstantBuffer<LensPreGateParams>       gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                       gSceneIn;
[[vk::binding(2, 0)]] Texture2D<float4>                       gBloomIn;
[[vk::binding(3, 0)]] Texture2D<float4>                       gGlareIn;
[[vk::binding(4, 0)]] [format("rgba32f")] WTexture2D<float4>  gSceneOut;

float3 sampleBilinearLoadRGB(Texture2D<float4> tex, float2 uv, uint w, uint h)
{
    float2 f = uv * float2(float(w), float(h)) - 0.5f;
    int2 i0 = int2(floor(f));
    float2 a = f - float2(i0);
    int maxX = int(w) - 1;
    int maxY = int(h) - 1;
    int x0 = clamp(i0.x, 0, maxX);
    int y0 = clamp(i0.y, 0, maxY);
    int x1 = clamp(i0.x + 1, 0, maxX);
    int y1 = clamp(i0.y + 1, 0, maxY);

    float3 c00 = max(tex.Load(int3(x0, y0, 0)).rgb, float3(0.0f));
    float3 c10 = max(tex.Load(int3(x1, y0, 0)).rgb, float3(0.0f));
    float3 c01 = max(tex.Load(int3(x0, y1, 0)).rgb, float3(0.0f));
    float3 c11 = max(tex.Load(int3(x1, y1, 0)).rgb, float3(0.0f));
    return lerp(lerp(c00, c10, a.x), lerp(c01, c11, a.x), a.y);
}

[shader("compute")]
[numthreads(16, 16, 1)]
void lensPreGate(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;

    float4 src = gSceneIn.Load(int3(int(tid.x), int(tid.y), 0));
    float3 rgb = max(src.rgb, float3(0.0f));

    // 1. Pre-gate spectral filter (computed from 81-band Wratten transmittance on host)
    float3 filtered = float3(
        dot(gParams.filter_row0.xyz, rgb),
        dot(gParams.filter_row1.xyz, rgb),
        dot(gParams.filter_row2.xyz, rgb)
    );
    filtered = max(filtered, float3(0.0f));

    // 2. Taking-lens local highlight glare (energy-conserving wide-angle glass PSF scatter; uniform-field invariant!)
    if (gParams.glare_strength > 1e-6f && gParams.glare_width > 0u && gParams.glare_height > 0u) {
        float2 uv = (float2(tid.xy) + 0.5f) / max(float2(float(gParams.width), float(gParams.height)), float2(1.0f));
        float3 glareRgb = sampleBilinearLoadRGB(gGlareIn, uv, gParams.glare_width, gParams.glare_height);
        float3 glareFilt = max(float3(
            dot(gParams.filter_row0.xyz, glareRgb),
            dot(gParams.filter_row1.xyz, glareRgb),
            dot(gParams.filter_row2.xyz, glareRgb)
        ), float3(0.0f));
        filtered = lerp(filtered, glareFilt, clamp(gParams.glare_strength, 0.0f, 0.5f));
    }

    // 3. Optical diffusion / Pro-Mist bloom (energy-conserving pre-gate linear radiance PSF scatter)
    if (gParams.bloom_strength > 1e-6f) {
        float3 blurRgb = max(gBloomIn.Load(int3(int(tid.x), int(tid.y), 0)).rgb, float3(0.0f));
        float3 blurFilt = max(float3(
            dot(gParams.filter_row0.xyz, blurRgb),
            dot(gParams.filter_row1.xyz, blurRgb),
            dot(gParams.filter_row2.xyz, blurRgb)
        ), float3(0.0f));
        float s = clamp(gParams.bloom_strength, 0.0f, 1.0f);
        if (gParams.bloom_threshold <= 1e-6f) {
            // Pure physical energy-conserving optical diffusion PSF blend
            filtered = lerp(filtered, blurFilt, s);
        } else {
            // Energy-bounded highlight diffusion: scatter highlight excess (> threshold) into surround
            // Uniform fields (even > threshold) are strictly invariant (bExcess == excess -> 0 net gain).
            float3 excess  = max(filtered - float3(gParams.bloom_threshold), float3(0.0f));
            float3 bExcess = max(blurFilt - float3(gParams.bloom_threshold), float3(0.0f));
            filtered = max(filtered + s * (bExcess - excess), float3(0.0f));
        }
    }

    // 4. Natural cos^4 lens vignetting (circular in image-circle coordinates)
    if (gParams.vignette_cos4_power > 1e-6f) {
        float2 uv = (float2(tid.xy) + 0.5f) / max(float2(float(gParams.width), float(gParams.height)), float2(1.0f));
        float2 p = (uv - 0.5f) * float2(gParams.aspect_ratio, 1.0f);
        float r2 = dot(p, p);
        float invCos2 = 1.0f + r2 * gParams.vignette_cos4_power;
        float falloff = 1.0f / (invCos2 * invCos2);
        filtered *= falloff;
    }

    // 5. Veiling glare (proportional to filtered mean scene radiance — zero unfiltered channel bleed!)
    if (gParams.veiling_glare > 1e-7f) {
        float3 baseMean = (gParams.mean_scene_rgb.w > 0.5f)
            ? max(gParams.mean_scene_rgb.xyz, float3(0.0f))
            : float3(0.18f);
        float3 filtMean = max(float3(
            dot(gParams.filter_row0.xyz, baseMean),
            dot(gParams.filter_row1.xyz, baseMean),
            dot(gParams.filter_row2.xyz, baseMean)
        ), float3(0.0f));
        filtered += filtMean * gParams.veiling_glare;
    }

    gSceneOut.Store(tid.xy, float4(filtered, src.a));
}
