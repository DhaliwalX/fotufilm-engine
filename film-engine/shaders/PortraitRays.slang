// PortraitRays.slang — every pixel fires rays through the surfaces of a lens into the photograph as two layers with depth.
// A ray leaves the sensor, refracts at each surface with the indices of its wavelength, passes the stop or not, and is
// followed through the scene until it meets something at the depth it has reached.
// The pixel keeps its place in the photograph: the lens adds what its rays do around the chief ray.
// Canonical bindings: buffer(0) Uniform, buffer(1) surfaces, buffer(2) index ratios, buffer(3) responses,
//                     buffer(4) pupil boxes, buffer(5) image heights, buffer(6) depth ranges, buffer(7) sums,
//                     texture(0) front, texture(1) front smaller, texture(2) back, texture(3) back smaller, texture(4) depths,
//                     sampler(0) linear.

#include "common/portrait_lens.slang"

[[vk::binding(0, 0)]] ConstantBuffer<PortraitParams> gParams;
[[vk::binding(1, 0)]] StructuredBuffer<float4>       gSurfaces; // curvature, gap, clear radius squared, distance to the stop or -1
[[vk::binding(2, 0)]] StructuredBuffer<float>        gRatios;   // per wavelength, index before over index after each surface
[[vk::binding(3, 0)]] StructuredBuffer<float4>       gResponse;
[[vk::binding(4, 0)]] StructuredBuffer<float4>       gPupil;
[[vk::binding(5, 0)]] StructuredBuffer<float>        gHeights;  // image height for even steps of the chief ray's tangent
[[vk::binding(6, 0)]] StructuredBuffer<float2>       gRanges;
[[vk::binding(7, 0)]] RWStructuredBuffer<float4>     gSums;
[[vk::binding(8, 0)]] Texture2D<float4>              gFront;
[[vk::binding(9, 0)]] Texture2D<float4>              gFrontSmall;
[[vk::binding(10, 0)]] Texture2D<float4>             gBack;
[[vk::binding(11, 0)]] Texture2D<float4>             gBackSmall;
[[vk::binding(12, 0)]] Texture2D<float4>             gDepths;   // front, back
[[vk::binding(13, 0)]] SamplerState                  gLinear;

static const float3 kLight = float3(0.3f, 0.5f, 0.2f);

bool traceLens(inout float3 o, inout float3 d, uint wave)
{
    uint n = gParams.rays.z;
    for (uint i = 0u; i < n; i++) {
        float4 S = gSurfaces[i];
        float c = S.x, e = -dot(o, d), Mz = o.z + e * d.z, M2 = dot(o, o) - e * e;
        float q = d.z * d.z - c * (c * M2 - 2.0f * Mz);
        if (q <= 0.0f) return false;
        float E = sqrt(q);
        o += (e + (c * M2 - 2.0f * Mz) / (d.z + E)) * d;
        if (dot(o.xy, o.xy) > S.z) return false;
        float mu = gRatios[wave * n + i], k = 1.0f - mu * mu * (1.0f - E * E);
        if (k <= 0.0f) return false;
        float g = sqrt(k) - mu * E;
        d = float3(mu * d.x - g * c * o.x, mu * d.y - g * c * o.y, mu * d.z - g * c * o.z + g);
        if (S.w >= 0.0f && !stopOpen(o.xy + ((S.w - o.z) / d.z) * d.xy, gParams.opening, gParams.scene.z)) return false;
        o.z -= S.y;
    }
    return true;
}

// Depths sit on the working grid, which the photograph may be finer than.
float2 depthAt(float2 uv)
{
    int2 p = clamp(int2(floor(uv * gParams.scene.xy)), int2(0, 0), int2(gParams.scene.xy) - 1);
    return gDepths.Load(int3(p, 0)).xy;
}

float4 small(Texture2D<float4> sheet, float2 uv, uint level)
{
    uint w, h; sheet.GetDimensions(w, h);
    float4 at = gParams.levels[level];
    return sheet.SampleLevel(gLinear, (at.xy + clamp(uv * at.zw, float2(0.5f, 0.5f), at.zw - 0.5f)) / float2(w, h), 0.0f);
}

float4 blurred(Texture2D<float4> full, Texture2D<float4> sheet, float2 uv, float size)
{
    float l = clamp(log2(max(size, 1.0f)), 0.0f, float(gParams.tables.x));
    uint i = uint(floor(l)); float t = l - float(i);
    float4 a = i == 0u ? full.SampleLevel(gLinear, uv, 0.0f) : small(sheet, uv, i - 1u);
    if (t <= 0.0f || i >= gParams.tables.x) return a;
    return lerp(a, small(sheet, uv, i), t);
}

float3 shade(float2 p0, float2 A, float jitter)
{
    float2 texel = 1.0f / gParams.scene.xy;
    float spacing = gParams.depth.w, focus = gParams.depth.z;
    // The range of depths near the ray, in both layers, bounds where it can meet anything; narrowing twice leaves few steps.
    float dn = gParams.depth.x, df = gParams.depth.y, len = length(A);
    for (uint i = 0u; i < 2u; i++) {
        float reach = len * (dn - df) * 0.5f + 1.5f;
        uint l = uint(max(0.0f, ceil(log2(reach * 0.25f))));
        if (l >= gParams.tables.y) continue;
        uint4 r = gParams.ranges[l];
        uint2 q = min(uint2(clamp(p0 + A * (0.5f * (dn + df)), float2(0.0f, 0.0f), gParams.scene.xy - 1.0f)) >> (l + 2u), r.yz - 1u);
        float2 m = gRanges[r.x + q.y * r.y + q.x];
        dn = min(dn, m.y + 1e-4f); df = max(df, m.x - 1e-4f);
    }
    if (len * (dn - df) < 0.2f) {
        // Everything near the ray is at one distance, so where it meets that is known.
        float d = 0.5f * (dn + df), size = spacing * abs(d - focus);
        float2 q = (p0 + A * d) * texel;
        float a = gFront.SampleLevel(gLinear, q, 0.0f).a;
        float3 near = float3(0.0f, 0.0f, 0.0f);
        if (a > 0.0f) { float4 c = blurred(gFront, gFrontSmall, q, size); near = a * c.rgb / max(c.a, 1e-3f); }
        return a > 0.99f ? near / a : near + (1.0f - a) * blurred(gBack, gBackSmall, q, size).rgb;
    }
    int n = clamp(int(len * (dn - df) / 2.5f) + 1, 1, 40);
    float prev = dn, step = (dn - df) / float(n), T = 1.0f;
    bool inside = false;
    float3 sum = float3(0.0f, 0.0f, 0.0f);
    for (int k = 0; k <= n; k++) {
        float d = k == n ? df : dn - step * (float(k) + jitter);
        float2 s = depthAt((p0 + A * d) * texel);
        if (!inside && s.x >= d) {
            float lo = d, hi = prev;
            for (int b = 0; b < 5; b++) { float m = 0.5f * (lo + hi); if (depthAt((p0 + A * m) * texel).x >= m) lo = m; else hi = m; }
            float2 q = (p0 + A * lo) * texel;
            if (depthAt(q).x - lo < 0.35f * step + 0.03f * lo + 0.004f) {
                float a = gFront.SampleLevel(gLinear, q, 0.0f).a;
                float4 c = blurred(gFront, gFrontSmall, q, spacing * abs(lo - focus));
                sum += T * a * c.rgb / max(c.a, 1e-3f);
                T *= 1.0f - a;
                if (T < 0.01f) return sum / (1.0f - T);
            }
            inside = true;
        } else if (inside && s.x < d) inside = false;
        if (inside && s.y >= d) {
            float lo = d, hi = prev;
            for (int b = 0; b < 5; b++) { float m = 0.5f * (lo + hi); if (depthAt((p0 + A * m) * texel).y >= m) lo = m; else hi = m; }
            return sum + T * blurred(gBack, gBackSmall, (p0 + A * lo) * texel, spacing * abs(lo - focus)).rgb;
        }
        prev = d;
    }
    return sum + T * blurred(gBack, gBackSmall, (p0 + A * df) * texel, spacing * abs(df - focus)).rgb;
}

// Whether 16 by 16 pixels have all the rays they need: the even and the odd rays of a pixel, kept apart as the
// difference between them, agree to within a share of its light.
groupshared Atomic<uint> gMiss, gCount;

bool settled(uint2 at, uint index, bool inside)
{
    if (index == 0u) { gMiss.store(0u); gCount.store(0u); }
    GroupMemoryBarrierWithGroupSync();
    if (inside) {
        uint i = 2u * (at.y * gParams.size.x + at.x);
        float4 sum = gSums[i], white = gSums[i + 1u];
        float light = dot(sum.rgb, kLight), all = max(dot(white.rgb, kLight), 1e-9f);
        float miss = (sum.w - light * (white.w / all)) / (light + all * gParams.noise.y) / gParams.noise.x;
        gMiss.add(uint(min(miss * miss, 64.0f) * 4096.0f)); gCount.add(1u);
    }
    GroupMemoryBarrierWithGroupSync();
    return float(gMiss.load()) < 4096.0f * float(gCount.load());
}

[shader("compute")]
[numthreads(16, 16, 1)]
void portraitRays(uint3 id : SV_DispatchThreadID, uint index : SV_GroupIndex)
{
    uint2 px = id.xy + uint2(uint(gParams.flare.w), gParams.size.z);
    bool inside = px.x < gParams.size.x && px.y < gParams.size.y;
    if (gParams.rays.y >= uint(gParams.noise.z) && settled(id.xy, index, inside)) return;
    if (!inside) return;
    // A white scene takes one run of rays, the same at every tangent, a piece of it in each row.
    bool even = gParams.rays.w == 1u;
    uint seed = pcg((even ? 0u : px.y * gParams.size.x + px.x) * 2654435761u + 17u), own = pcg(seed);
    float4 shift = float4(rnd(seed), rnd(seed), rnd(seed), rnd(seed));
    uint turn = uint(rnd(seed) * 13.0f);
    float gap = gParams.lens.x, focal = gParams.place.z, scale = gParams.lens.z;
    uint last = gParams.tables.z - 1u;
    float3 sum = float3(0.0f, 0.0f, 0.0f), white = sum;
    float sumSplit = 0.0f, whiteSplit = 0.0f;
    // The image height is the pixel's own; across one pixel the lens does not change.
    float2 middle = (float2(px) + 0.5f) * gParams.place.w;
    if (even) middle = gParams.place.xy + float2(float(px.x) * gParams.place.w, 0.0f);
    float2 aim = (middle - gParams.place.xy) * (scale / focal);
    float tangent = length(aim);
    float2 radial = tangent > 1e-7f ? aim / tangent : float2(0.0f, 1.0f);
    float ti = min(tangent / gParams.lens.w, 1.0f) * float(last);
    uint t0 = min(uint(ti), last - 1u);
    float height = lerp(gHeights[t0], gHeights[t0 + 1u], ti - float(t0));
    float2 off = -radial * height;  // the sensor is upside down
    float2 er = -radial, et = float2(-er.y, er.x);
    float bi = min(height / gParams.scene.w, 0.999f) * 32.0f;
    uint b0 = uint(bi);
    float4 b = lerp(gPupil[b0], gPupil[b0 + 1u], bi - float(b0));
    float area = (b.y - b.x) * 2.0f * b.z;
    for (uint i = 0u; i < gParams.rays.x; i++) {
        uint k = gParams.rays.y + i + (even ? px.y * gParams.rays.x : 0u);
        seed = pcg(own ^ pcg(k));
        // R4 points over the pupil and the pixel's box, wavelengths in strict rotation.
        float4 q = frac(shift + float4(uint4(k, k, k, k) * uint4(3679390610u, 3152041523u, 2700274805u, 2313257605u)) * 2.3283064365386963e-10f);
        float2 u = q.xy;
        uint wave = (k + turn) % kWavelengths;
        float2 at = (float2(px) + q.zw) * gParams.place.w;
        float2 slope = (at - gParams.place.xy) * (scale / focal);
        float2 pp = er * lerp(b.x, b.y, u.x) + et * lerp(-b.z, b.z, u.y);
        float3 d = normalize(float3(pp - off, gap)), o = float3(pp, 0.0f);
        float cosine = d.z;
        if (!traceLens(o, d, wave)) continue;
        float weight = area * cosine * cosine * cosine * cosine;
        float3 response = gResponse[wave].rgb;
        float odd = (k & 1u) == 0u ? 1.0f : -1.0f;
        response *= weight;
        white += response; whiteSplit += odd * dot(response, kLight);
        if (even) continue;
        // z = 0 is now the front glass and +z the scene. A point at inverse depth D images at p0 + A D.
        float2 sl = d.xy / d.z, a = o.xy + sl * (-gParams.lens.y - o.z);
        float2 p0 = at + focal * (sl - slope), A = focal * a * 1e-3f;
        response *= shade(p0, A, rnd(seed));
        sum += response; sumSplit += odd * dot(response, kLight);
    }
    uint to = 2u * (id.y * gParams.size.x + id.x);
    gSums[to] += float4(sum, sumSplit);
    gSums[to + 1u] += float4(white, whiteSplit);
}
