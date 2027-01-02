// PortraitFlare.slang — light that reflects off two surfaces inside the lens before it reaches the film.
//   portraitFlareSurvey: for every pair of reflecting surfaces and every image height, which part of the rear glass leads to
//                        the picture at all.
//   portraitFlareRays:   the light itself, each pair sampled only inside its surveyed box.
// Canonical bindings: buffer(0) Uniform, buffer(1) surfaces, buffer(2) indices, buffer(3) pairs, buffer(4) boxes,
//                     [rays: buffer(5) responses, buffer(6) image heights, buffer(7) sums, texture(0) a smaller picture, sampler(0)].

#include "common/portrait_lens.slang"

[[vk::binding(0, 0)]] ConstantBuffer<PortraitParams> gParams;
[[vk::binding(1, 0)]] StructuredBuffer<float4>       gSurfaces;
[[vk::binding(2, 0)]] StructuredBuffer<float>        gIndices;  // per wavelength, before each surface and after the last
[[vk::binding(3, 0)]] StructuredBuffer<uint2>        gPairs;
#if defined(SURVEY)
[[vk::binding(4, 0)]] RWStructuredBuffer<float4>     gBoxes;
#else
[[vk::binding(4, 0)]] StructuredBuffer<float4>       gBoxes;
[[vk::binding(5, 0)]] StructuredBuffer<float4>       gResponse;
[[vk::binding(6, 0)]] StructuredBuffer<float>        gHeights;  // image height for even steps of the chief ray's tangent
[[vk::binding(7, 0)]] RWStructuredBuffer<float4>     gSums;
[[vk::binding(8, 0)]] Texture2D<float4>              gPicture;
[[vk::binding(9, 0)]] SamplerState                   gLinear;
#endif

// One surface crossed, or bounced off, in either direction. o is relative to its vertex.
bool crossSurface(inout float3 o, inout float3 d, float4 S, float n1, float n2, bool bounce)
{
    float s = d.z < 0.0f ? -1.0f : 1.0f;
    o.z *= s; d.z *= s;
    float c = s * S.x, e = -dot(o, d), Mz = o.z + e * d.z, M2 = dot(o, o) - e * e, q = d.z * d.z - c * (c * M2 - 2.0f * Mz);
    if (q <= 0.0f) return false;
    float E = sqrt(q);
    o += (e + (c * M2 - 2.0f * Mz) / (d.z + E)) * d;
    if (dot(o.xy, o.xy) > S.z) return false;
    float3 N = float3(-c * o.x, -c * o.y, 1.0f - c * o.z);
    if (bounce) d -= 2.0f * E * N;
    else {
        float mu = n1 / n2, k = 1.0f - mu * mu * (1.0f - E * E);
        if (k <= 0.0f) return false;
        d = mu * d + (sqrt(k) - mu * E) * N;
    }
    o.z *= s; d.z *= s;
    return true;
}

bool stopPassed(float3 o, float3 d, float4 S)
{
    return S.w < 0.0f || stopOpen(o.xy + (S.w - o.z) / d.z * d.xy, gParams.opening, gParams.scene.z);
}

// Sensor to scene with a bounce off surface i and then off surface j < i, walked one surface at a time.
bool ghost(inout float3 o, inout float3 d, uint wave, int i, int j)
{
    int n = int(gParams.rays.z), base = int(wave) * (n + 1), s = 0, bounces = 0;
    for (int walked = 0; walked < 3 * 32; walked++) {
        bool bounce = (bounces == 0 && s == i) || (bounces == 1 && s == j);
        bool ahead = d.z > 0.0f;
        float n1 = gIndices[base + (ahead ? s : s + 1)], n2 = gIndices[base + (ahead ? s + 1 : s)];
        if (!crossSurface(o, d, gSurfaces[s], n1, n2, bounce)) return false;
        if (bounce) bounces++;
        if (d.z > 0.0f) {
            if (!stopPassed(o, d, gSurfaces[s])) return false;
            if (s == n - 1) return true;
            o.z -= gSurfaces[s].y; s++;
        } else {
            if (s == 0) return false;
            s--;
            o.z += gSurfaces[s].y;
            if (!stopPassed(o, d, gSurfaces[s])) return false;
        }
    }
    return false;
}

#if defined(SURVEY)
[shader("compute")]
[numthreads(8, 4, 1)]
void portraitFlareSurvey(uint3 id : SV_DispatchThreadID)
{
    if (id.x >= gParams.tables.w || id.y > 32u) return;
    const int G = 48;
    float rear = gParams.flare.x, st = 2.0f * rear / float(G), r = float(id.y) * gParams.scene.w / 32.0f;
    float4 b = float4(1e9f, -1e9f, 0.0f, 0.0f);
    uint2 pair = gPairs[id.x];
    for (int y = 0; y < G / 2; y++) for (int x = 0; x < G; x++) for (uint wave = 0u; wave < kWavelengths; wave += 6u) {
        float2 pp = float2((float(x) + 0.5f) * st - rear, (float(y) + 0.5f) * st);
        if (dot(pp, pp) > rear * rear) continue;
        float3 o = float3(pp, 0.0f), d = normalize(float3(pp - float2(r, 0.0f), gParams.lens.x));
        if (!ghost(o, d, wave, int(pair.x), int(pair.y)) || length(d.xy) > gParams.flare.z * d.z) continue;
        b = float4(min(b.x, pp.x - 1.5f * st), max(b.y, pp.x + 1.5f * st), max(b.z, pp.y + 1.5f * st), 1.0f);
    }
    gBoxes[id.y * gParams.tables.w + id.x] = b;
}
#else
[shader("compute")]
[numthreads(8, 8, 1)]
void portraitFlareRays(uint3 id : SV_DispatchThreadID)
{
    uint2 px = id.xy + uint2(0u, gParams.size.z);
    if (px.x >= gParams.size.x || px.y >= gParams.size.y) return;
    uint idx = px.y * gParams.size.x + px.x, seed = pcg(idx * 2654435761u + 91u);
    float4 shift = float4(rnd(seed), rnd(seed), rnd(seed), rnd(seed));
    uint turn = uint(rnd(seed) * 13.0f), last = gParams.tables.z - 1u;
    float rear = gParams.flare.x, focal = gParams.place.z;
    float3 sum = float3(0.0f, 0.0f, 0.0f);
    float2 middle = ((float2(px) + 0.5f) * gParams.place.w - gParams.place.xy) * (gParams.lens.z / focal);
    float tangent = length(middle), ti = min(tangent / gParams.lens.w, 1.0f) * float(last);
    uint t0 = min(uint(ti), last - 1u);
    float height = lerp(gHeights[t0], gHeights[t0 + 1u], ti - float(t0));
    float2 er = tangent > 1e-7f ? -middle / tangent : float2(0.0f, 1.0f), et = float2(-er.y, er.x);
    uint b0 = uint(min(height / gParams.scene.w, 0.999f) * 32.0f);
    float pitch = gHeights[1] * float(last) / gParams.lens.w * gParams.lens.z / focal * gParams.place.w;  // millimetres of sensor per pixel
    for (uint p = 0u; p < gParams.tables.w; p++) {
        float4 a = gBoxes[b0 * gParams.tables.w + p], b = gBoxes[(b0 + 1u) * gParams.tables.w + p];
        if (a.w + b.w == 0.0f) continue;
        float x0 = min(a.x, b.x), x1 = max(a.y, b.y), y1 = max(a.z, b.z), area = (x1 - x0) * 2.0f * y1;
        float3 part = float3(0.0f, 0.0f, 0.0f);
        uint2 pair = gPairs[p];
        for (uint m = 0u; m < gParams.rays.x; m++) {
            uint k = gParams.rays.y + m;
            float4 u = frac(shift + frac(float4(0.8566748838545029f, 0.7338918566271260f, 0.6287067210378087f, 0.5385972572236101f) * float(k + p * 17u)));
            float2 off = er * height + (u.zw - 0.5f) * pitch;
            float2 pp = er * lerp(x0, x1, u.x) + et * lerp(-y1, y1, u.y);
            if (dot(pp, pp) > rear * rear) continue;
            float3 o = float3(pp, 0.0f), d = normalize(float3(pp - off, gParams.lens.x));
            float cosine = d.z;
            uint wave = (k + turn) % kWavelengths;
            if (!ghost(o, d, wave, int(pair.x), int(pair.y))) continue;
            float2 q = (gParams.place.xy + focal / gParams.lens.z * d.xy / d.z) / gParams.scene.xy;
            if (any(q < float2(0.0f, 0.0f)) || any(q > float2(1.0f, 1.0f))) continue;
            float4 at = gParams.levels[2];
            uint w, h; gPicture.GetDimensions(w, h);
            float2 uv = (at.xy + clamp(q * at.zw, float2(0.5f, 0.5f), at.zw - 0.5f)) / float2(w, h);
            float4 c = gPicture.SampleLevel(gLinear, uv, 0.0f);
            part += cosine * cosine * cosine * cosine * gResponse[wave].rgb * c.rgb / max(c.a, 1e-3f);
        }
        sum += part * area;
    }
    gSums[id.y * gParams.size.x + id.x] += float4(sum * gParams.flare.y, float(gParams.rays.x));
}
#endif
