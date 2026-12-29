// Shared pure-Slang colorimetric, density packing, tetrahedral LUT, grain, and OutputGrade math
// for the Modular Film Simulation Engine (Phase 1A+).
// Compiles cleanly to Metal MSL, WebGPU WGSL (core baseline), and Vulkan SPIR-V with zero edits.

#pragma once

static const float kLn10 = 2.3025850929940457f;
static const float kInvLn10 = 0.4342944819032518f;

// Canonical exact-zero RGBA16Uint density packing ([-0.34, 4.76] D, span = 5.10 D, 65535/15 = 4369 exact!)
static const float kDensityBiasD  = -0.34f;
static const float kDensitySpanD  =  5.10f;
static const int   kDensityZeroU  =  4369;
static const float kDensityScale  =  65535.0f / 5.10f;
static const float kDensityInvScl =  5.10f / 65535.0f;

uint4 packDensityUint16(float4 d)
{
    float4 code = clamp(round(d * kDensityScale) + float(kDensityZeroU), 0.0f, 65535.0f);
    return uint4(uint(code.x), uint(code.y), uint(code.z), uint(code.w));
}

float4 unpackDensityUint16(uint4 u)
{
    return float4(int4(u) - int4(kDensityZeroU)) * kDensityInvScl;
}

// Color space transforms (linear Rec.2020 <-> AP0-D65 <-> XYZ <-> Display P3 / sRGB)
float3 rec2020ToAP0D65(float3 rgb)
{
    return float3(
        0.670231843f * rgb.x + 0.152168745f * rgb.y + 0.177599412f * rgb.z,
        0.044501114f * rgb.x + 0.854482372f * rgb.y + 0.101016514f * rgb.z,
        0.000000000f * rgb.x + 0.025777047f * rgb.y + 0.974222953f * rgb.z
    );
}

// The least luminance a light may have for its largest component. Must match
// ColorScience.leastLuminanceShare, which says why, and FotufilmHalide/Stages/Exposure.h.
static const float kLeastLuminanceShare = 0.035f;

// A camera matrix can leave a blue or violet LED next to no luminance `y`, or less than none. Mixes
// white into `d` until it has the least a real light has, keeping its largest component, so more of a
// light never exposes less. Every other colour is left as it is. A luminance that is still not
// positive belongs to no light at all.
void liftToRealLight(inout float3 d, inout float y)
{
    float peak = max(d.x, max(d.y, d.z));
    float least = kLeastLuminanceShare * peak;
    if (y < least) {
        d += ((least - y) / (peak - y)) * (float3(peak) - d);
        y = least;
    }
}

float3 ap0D65ToRec2020(float3 e)
{
    return float3(
         1.509371119f * e.x - 0.261310044f * e.y - 0.248061075f * e.z,
        -0.078854123f * e.x + 1.187622946f * e.y - 0.108768823f * e.z,
         0.002086408f * e.x - 0.031423416f * e.y + 1.029337008f * e.z
    );
}

float3 rec2020ToXYZ(float3 rgb)
{
    return float3(
        0.6369580483f * rgb.x + 0.1446169036f * rgb.y + 0.1688809752f * rgb.z,
        0.2627002120f * rgb.x + 0.6779980715f * rgb.y + 0.0593017165f * rgb.z,
        0.0000000000f * rgb.x + 0.0280726930f * rgb.y + 1.0609850577f * rgb.z
    );
}

float3 xyzToRec2020(float3 xyz)
{
    return float3(
         1.7166511880f * xyz.x - 0.3556707838f * xyz.y - 0.2533662814f * xyz.z,
        -0.6666843518f * xyz.x + 1.6164812366f * xyz.y + 0.0157685458f * xyz.z,
         0.0176398574f * xyz.x - 0.0427706133f * xyz.y + 0.9421031212f * xyz.z
    );
}

float3 rec2020ToLinearSRGB(float3 rgb)
{
    return float3(
         1.6604910021f * rgb.x - 0.5876411388f * rgb.y - 0.0728498633f * rgb.z,
        -0.1245504745f * rgb.x + 1.1328998971f * rgb.y - 0.0083494226f * rgb.z,
        -0.0181507634f * rgb.x - 0.1005788980f * rgb.y + 1.1187296614f * rgb.z
    );
}

float3 rec2020ToDisplayP3(float3 rgb)
{
    return float3(
         1.3435782501f * rgb.x - 0.2821796719f * rgb.y - 0.0613985782f * rgb.z,
        -0.0652974555f * rgb.x + 1.0757879164f * rgb.y - 0.0104904609f * rgb.z,
         0.0028217873f * rgb.x - 0.0195984942f * rgb.y + 1.0167767069f * rgb.z
    );
}

float3 displayP3ToRec2020(float3 rgb)
{
    return float3(
        0.7538330344f * rgb.x + 0.1985973691f * rgb.y + 0.0475695966f * rgb.z,
        0.0457438490f * rgb.x + 0.9417772198f * rgb.y + 0.0124789312f * rgb.z,
       -0.0012103404f * rgb.x + 0.0176017173f * rgb.y + 0.9836086231f * rgb.z
    );
}

float linearToSRGBChannel(float c)
{
    c = clamp(c, 0.0f, 1.0f);
    return (c <= 0.0031308f) ? (12.92f * c) : (1.055f * pow(c, 1.0f / 2.4f) - 0.055f);
}

float3 linearToSRGB(float3 rgb)
{
    return float3(linearToSRGBChannel(rgb.x), linearToSRGBChannel(rgb.y), linearToSRGBChannel(rgb.z));
}

float srgbToLinearChannel(float c)
{
    c = clamp(c, 0.0f, 1.0f);
    return (c <= 0.04045f) ? (c / 12.92f) : pow((c + 0.055f) / 1.055f, 2.4f);
}

float3 srgbToLinearRec2020(float3 srgb)
{
    float3 lin = float3(
        srgbToLinearChannel(srgb.x),
        srgbToLinearChannel(srgb.y),
        srgbToLinearChannel(srgb.z)
    );
    return float3(
        0.627403896f * lin.x + 0.329283038f * lin.y + 0.043313066f * lin.z,
        0.069097289f * lin.x + 0.919540395f * lin.y + 0.011362316f * lin.z,
        0.016391439f * lin.x + 0.088013308f * lin.y + 0.895595253f * lin.z
    );
}

float3 linearToPQ(float3 rgb)
{
    // SMPTE ST 2084 PQ OETF anchored at ITU-R BT.2408 HDR reference white:
    // linear 1.0 = 203 cd/m^2 -> scaled by 203 / 10000 = 0.0203 (1.0 encodes to ~0.5807 PQ).
    float3 y = clamp(rgb * 0.0203f, float3(0.0f), float3(1.0f));
    const float m1 = 0.1593017578125f;
    const float m2 = 78.84375f;
    const float c1 = 0.8359375f;
    const float c2 = 18.8515625f;
    const float c3 = 18.6875f;
    float3 ym1 = pow(y, float3(m1));
    return pow((c1 + c2 * ym1) / (1.0f + c3 * ym1), float3(m2));
}

// Manual FP32 tetrahedral interpolation on a Texture3D<float4> (N x N x N) via .Load()
// Guarantees bit-near parity across Metal, WebGPU, and Vulkan (zero hardware sampler 8-bit sub-texel quantization).
float4 sampleLut3DTetrahedral(Texture3D<float4> lutTex, float3 uvw, int dim)
{
    float3 s = clamp(uvw, float3(0.0f), float3(1.0f)) * float(dim - 1);
    int3 i0 = min(int3(floor(s)), int3(dim - 2));
    float3 f = s - float3(i0);

    float4 c000 = lutTex.Load(int4(i0.x,     i0.y,     i0.z,     0));
    float4 c111 = lutTex.Load(int4(i0.x + 1, i0.y + 1, i0.z + 1, 0));

    if (f.x >= f.y) {
        if (f.y >= f.z) {
            float4 c100 = lutTex.Load(int4(i0.x + 1, i0.y,     i0.z,     0));
            float4 c110 = lutTex.Load(int4(i0.x + 1, i0.y + 1, i0.z,     0));
            return c000 + (c100 - c000) * f.x + (c110 - c100) * f.y + (c111 - c110) * f.z;
        } else if (f.x >= f.z) {
            float4 c100 = lutTex.Load(int4(i0.x + 1, i0.y,     i0.z,     0));
            float4 c101 = lutTex.Load(int4(i0.x + 1, i0.y,     i0.z + 1, 0));
            return c000 + (c100 - c000) * f.x + (c111 - c101) * f.y + (c101 - c100) * f.z;
        } else {
            float4 c001 = lutTex.Load(int4(i0.x,     i0.y,     i0.z + 1, 0));
            float4 c101 = lutTex.Load(int4(i0.x + 1, i0.y,     i0.z + 1, 0));
            return c000 + (c101 - c001) * f.x + (c111 - c101) * f.y + (c001 - c000) * f.z;
        }
    } else {
        if (f.z >= f.y) {
            float4 c001 = lutTex.Load(int4(i0.x,     i0.y,     i0.z + 1, 0));
            float4 c011 = lutTex.Load(int4(i0.x,     i0.y + 1, i0.z + 1, 0));
            return c000 + (c111 - c011) * f.x + (c011 - c001) * f.y + (c001 - c000) * f.z;
        } else if (f.z >= f.x) {
            float4 c010 = lutTex.Load(int4(i0.x,     i0.y + 1, i0.z,     0));
            float4 c011 = lutTex.Load(int4(i0.x,     i0.y + 1, i0.z + 1, 0));
            return c000 + (c111 - c011) * f.x + (c010 - c000) * f.y + (c011 - c010) * f.z;
        } else {
            float4 c010 = lutTex.Load(int4(i0.x,     i0.y + 1, i0.z,     0));
            float4 c110 = lutTex.Load(int4(i0.x + 1, i0.y + 1, i0.z,     0));
            return c000 + (c110 - c010) * f.x + (c010 - c000) * f.y + (c111 - c110) * f.z;
        }
    }
}

// Manual FP32 bilinear lookup on packed 3x97x97 ExposureLUT stored in Texture3D(97, 97, 3)
float3 sampleExposureLUT3x97(Texture3D<float4> expLutTex, float3 ap0Unit, int gridN)
{
    int face = 0;
    float2 uv = float2(0.0f);
    if (ap0Unit.x >= ap0Unit.y && ap0Unit.x >= ap0Unit.z) {
        face = 0;
        uv = float2(ap0Unit.y, ap0Unit.z);
    } else if (ap0Unit.y >= ap0Unit.z) {
        face = 1;
        uv = float2(ap0Unit.x, ap0Unit.z);
    } else {
        face = 2;
        uv = float2(ap0Unit.x, ap0Unit.y);
    }

    float2 s = clamp(uv, float2(0.0f), float2(1.0f)) * float(gridN - 1);
    int2 i0 = min(int2(floor(s)), int2(gridN - 2));
    float2 f = s - float2(i0);

    float3 c00 = expLutTex.Load(int4(i0.x,     i0.y,     face, 0)).xyz;
    float3 c10 = expLutTex.Load(int4(i0.x + 1, i0.y,     face, 0)).xyz;
    float3 c01 = expLutTex.Load(int4(i0.x,     i0.y + 1, face, 0)).xyz;
    float3 c11 = expLutTex.Load(int4(i0.x + 1, i0.y + 1, face, 0)).xyz;

    float3 a = lerp(c00, c10, f.x);
    float3 b = lerp(c01, c11, f.x);
    return lerp(a, b, f.y);
}

// Hardware trilinear interpolation on RGBA16Float Texture3D(N, N, N) for real-time 4K60 streams.
// Uses exact texel-center mapping so uvw in [0, 1] maps to centers [0.5/N .. (N-0.5)/N] with zero shift.
float4 sampleLut3DTrilinear(Texture3D<float4> lutTex, SamplerState smp, float3 uvw, int dim)
{
    float invDim = 1.0f / float(dim);
    float3 coord = (clamp(uvw, float3(0.0f), float3(1.0f)) * float(dim - 1) + float3(0.5f)) * invDim;
    return lutTex.SampleLevel(smp, coord, 0.0f);
}

// Hardware bilinear lookup on RGBA16Float 3x97x97 ExposureLUT (1 TMU sample vs 4 FP32 .Load()s).
float3 sampleExposureLUT3x97Fast(Texture3D<float4> expLutTex, SamplerState smp, float3 ap0Unit, int gridN)
{
    float face = 0.0f;
    float2 uv = float2(0.0f);
    if (ap0Unit.x >= ap0Unit.y && ap0Unit.x >= ap0Unit.z) {
        face = 0.0f;
        uv = float2(ap0Unit.y, ap0Unit.z);
    } else if (ap0Unit.y >= ap0Unit.z) {
        face = 1.0f;
        uv = float2(ap0Unit.x, ap0Unit.z);
    } else {
        face = 2.0f;
        uv = float2(ap0Unit.x, ap0Unit.y);
    }
    float invN = 1.0f / float(gridN);
    float2 uvCoord = (clamp(uv, float2(0.0f), float2(1.0f)) * float(gridN - 1) + float2(0.5f)) * invN;
    float wCoord = (face + 0.5f) * (1.0f / 3.0f);
    return expLutTex.SampleLevel(smp, float3(uvCoord.x, uvCoord.y, wCoord), 0.0f).xyz;
}

// Exact C1 quadratic soft-min for RPR3 relative-ceiling passive/emission transition.
// Returns float2(yPassFrac, passiveShare):
//   - y <= (1 - band) * lim : passiveShare = 1.0 (100% passive, zero emission bleed)
//   - y >= (1 + band) * lim : passiveShare = lim / y (exact physical linear additivity)
float2 softPassiveFraction(float y, float lim, float band)
{
    if (y <= 0.0f || lim <= 1e-6f) {
        return float2(0.0f, 0.0f);
    }
    float r = y / lim;
    float lo = 1.0f - band;
    float hi = 1.0f + band;
    if (r <= lo) {
        return float2(r, 1.0f);
    }
    if (r >= hi) {
        return float2(1.0f, 1.0f / r);
    }
    float u = clamp((r - lo) / max(2.0f * band, 1e-6f), 0.0f, 1.0f);
    float yPassFrac = r - band * u * u;
    return float2(yPassFrac, yPassFrac / r);
}

// Manual FP32 bilinear+linear lookup on packed 3D RPR3 ExposureLUT stored in
// Texture3D(gridN, gridN, 3 * albedoDim), where z = face * albedoDim + slice:
//   slices 0..albedoDim-2 = pure passive exposure (.xyz), slice albedoDim-1 = emission (.xyz) & ceiling (.w).
float3 sampleExposureLUT3D(Texture3D<float4> expLutTex, float3 domUnit, float y,
                           int gridN, int albedoDim, float ceilSoftBand)
{
    int face = 0;
    float2 uv = float2(0.0f);
    if (domUnit.x >= domUnit.y && domUnit.x >= domUnit.z) {
        face = 0;
        uv = float2(domUnit.y, domUnit.z);
    } else if (domUnit.y >= domUnit.z) {
        face = 1;
        uv = float2(domUnit.z, domUnit.x);
    } else {
        face = 2;
        uv = float2(domUnit.x, domUnit.y);
    }

    float2 s = clamp(uv, float2(0.0f), float2(1.0f)) * float(gridN - 1);
    int2 i0 = min(int2(floor(s)), int2(gridN - 2));
    float2 f = s - float2(i0);

    int passiveSlices = albedoDim - 1;
    int zEmis = face * albedoDim + passiveSlices;
    float4 e00 = expLutTex.Load(int4(i0.x,     i0.y,     zEmis, 0));
    float4 e10 = expLutTex.Load(int4(i0.x + 1, i0.y,     zEmis, 0));
    float4 e01 = expLutTex.Load(int4(i0.x,     i0.y + 1, zEmis, 0));
    float4 e11 = expLutTex.Load(int4(i0.x + 1, i0.y + 1, zEmis, 0));
    float4 emisCeil = lerp(lerp(e00, e10, f.x), lerp(e01, e11, f.x), f.y);

    float2 fracShare = softPassiveFraction(y, max(emisCeil.w, 0.0f), ceilSoftBand);
    float passiveShare = fracShare.y;
    if (passiveShare <= 0.0f) {
        return max(emisCeil.xyz, float3(0.0f));
    }

    float spos = sqrt(clamp(fracShare.x, 0.0f, 1.0f)) * float(passiveSlices - 1);
    int si = min(int(floor(spos)), passiveSlices - 2);
    float ts = spos - float(si);
    int z0 = face * albedoDim + si;
    int z1 = z0 + 1;

    float3 p000 = expLutTex.Load(int4(i0.x,     i0.y,     z0, 0)).xyz;
    float3 p100 = expLutTex.Load(int4(i0.x + 1, i0.y,     z0, 0)).xyz;
    float3 p010 = expLutTex.Load(int4(i0.x,     i0.y + 1, z0, 0)).xyz;
    float3 p110 = expLutTex.Load(int4(i0.x + 1, i0.y + 1, z0, 0)).xyz;
    float3 p0 = lerp(lerp(p000, p100, f.x), lerp(p010, p110, f.x), f.y);

    float3 p001 = expLutTex.Load(int4(i0.x,     i0.y,     z1, 0)).xyz;
    float3 p101 = expLutTex.Load(int4(i0.x + 1, i0.y,     z1, 0)).xyz;
    float3 p011 = expLutTex.Load(int4(i0.x,     i0.y + 1, z1, 0)).xyz;
    float3 p111 = expLutTex.Load(int4(i0.x + 1, i0.y + 1, z1, 0)).xyz;
    float3 p1 = lerp(lerp(p001, p101, f.x), lerp(p011, p111, f.x), f.y);

    float3 passExp = lerp(p0, p1, ts);
    return max(lerp(emisCeil.xyz, passExp, passiveShare), float3(0.0f));
}

// Fast 4K60 streaming hardware TMU lookup on RGBA16Float 3D RPR3 ExposureLUT:
// 1 bilinear tap for (E_emission, ceiling) + 1 hardware trilinear tap across contiguous passive slices 0..P-1
// with ZERO cross-face or cross-slice bleed!
float3 sampleExposureLUT3DFast(Texture3D<float4> expLutTex, SamplerState smp, float3 domUnit, float y,
                               int gridN, int albedoDim, float ceilSoftBand)
{
    float face = 0.0f;
    float2 uv = float2(0.0f);
    if (domUnit.x >= domUnit.y && domUnit.x >= domUnit.z) {
        face = 0.0f;
        uv = float2(domUnit.y, domUnit.z);
    } else if (domUnit.y >= domUnit.z) {
        face = 1.0f;
        uv = float2(domUnit.z, domUnit.x);
    } else {
        face = 2.0f;
        uv = float2(domUnit.x, domUnit.y);
    }

    float invN = 1.0f / float(gridN);
    float2 uvCoord = (clamp(uv, float2(0.0f), float2(1.0f)) * float(gridN - 1) + float2(0.5f)) * invN;
    float invDepth = 1.0f / float(3 * albedoDim);
    float fBase = face * float(albedoDim);
    float passiveLast = float(albedoDim - 2);

    float wEmis = (fBase + float(albedoDim - 1) + 0.5f) * invDepth;
    float4 emisCeil = expLutTex.SampleLevel(smp, float3(uvCoord.x, uvCoord.y, wEmis), 0.0f);

    float2 fracShare = softPassiveFraction(y, max(emisCeil.w, 0.0f), ceilSoftBand);
    float passiveShare = fracShare.y;
    if (passiveShare <= 0.0f) {
        return max(emisCeil.xyz, float3(0.0f));
    }

    float spos = clamp(sqrt(clamp(fracShare.x, 0.0f, 1.0f)) * passiveLast, 0.0f, passiveLast);
    float wPass = (fBase + spos + 0.5f) * invDepth;
    float3 passExp = expLutTex.SampleLevel(smp, float3(uvCoord.x, uvCoord.y, wPass), 0.0f).xyz;
    return max(lerp(emisCeil.xyz, passExp, passiveShare), float3(0.0f));
}

#ifdef FILM_STREAM_FAST_LUT
[[vk::binding(FILM_LINEAR_SAMPLER_BINDING, 0)]] SamplerState gLinearClampSampler;
#define FILM_SAMPLE_LUT3D(tex, uvw, dim) sampleLut3DTrilinear((tex), gLinearClampSampler, (uvw), (dim))
#else
#define FILM_SAMPLE_LUT3D(tex, uvw, dim) sampleLut3DTetrahedral((tex), (uvw), (dim))
#endif

// Deterministic PCG hash + Box-Muller standard normal for film-mm anchored grain & blue-noise dither
uint pcgHash(uint v)
{
    uint state = v * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

float hashToUnitFloat(uint h)
{
    return (float(h & 0x00FFFFFFu) + 0.5f) * (1.0f / 16777216.0f);
}

float2 hashToGauss2(uint s0, uint s1)
{
    float u1 = max(hashToUnitFloat(pcgHash(s0)), 1e-6f);
    float u2 = hashToUnitFloat(pcgHash(s1));
    float r = sqrt(-2.0f * log(u1));
    float a = 6.28318530718f * u2;
    return float2(r * cos(a), r * sin(a));
}

// Abramowitz-Stegun 7.1.26 error function approximation (max abs error < 1.5e-7)
float erfApprox(float x)
{
    float s = (x < 0.0f) ? -1.0f : 1.0f;
    float ax = abs(x);
    float t = 1.0f / (1.0f + 0.3275911f * ax);
    float poly = (((((1.061405429f * t - 1.453152027f) * t) + 1.421413741f) * t - 0.284496736f) * t + 0.254829592f) * t;
    return s * (1.0f - poly * exp(-ax * ax));
}

// Exact 1D pixel-box-convolved Gaussian clump weight over [k - 0.5, k + 0.5]
float boxGaussWeight1D(int k, float sigPx)
{
    float invRoot2Sig = 0.70710678118f / max(sigPx, 1e-4f);
    return 0.5f * (erfApprox((float(k) + 0.5f) * invRoot2Sig) - erfApprox((float(k) - 0.5f) * invRoot2Sig));
}

// Signed distance from pixel centre (fx + 0.5, fy + 0.5) to rounded rectangle [left, top, right, bottom]:
// positive outside the opening, negative inside. Mirrors UnexposedEdge.roundedDistance and Halide Exposure.h.
float roundedRectDistance(float fx, float fy, float left, float top, float right, float bottom, float corner)
{
    float cx = fx + 0.5f;
    float cy = fy + 0.5f;
    float qx = max(left - cx, cx - right) + corner;
    float qy = max(top - cy, cy - bottom) + corner;
    float ox = max(qx, 0.0f);
    float oy = max(qy, 0.0f);
    return sqrt(ox * ox + oy * oy) + min(max(qx, qy), 0.0f) - corner;
}

// Share of a uniform disc of `radius` on the open side of a straight edge `distance` beyond it.
// Uses Abramowitz & Stegun 4.4.45 acos approximation matching UnexposedEdge.gateTransmission.
float discEdgeShare(float distance, float radius)
{
    float u = clamp(distance / max(radius, 1.0e-6f), -1.0f, 1.0f);
    float v = abs(u);
    float arc = sqrt(max(1.0f - v, 0.0f))
              * (1.5707288f + v * (-0.2121144f + v * (0.0742610f + v * -0.0187293f)));
    float shaded = (arc - v * sqrt(max(1.0f - v * v, 0.0f))) * 0.318309886f;
    return (u >= 0.0f) ? shaded : (1.0f - shaded);
}

// One-dimensional profile fixed to each gate rail. See UnexposedEdge.gateRail and Exposure.h.
float gateNoise(float u, uint seed)
{
    float cell = floor(u);
    uint i = uint(cell);
    uint key = seed * 0x9E3779B9u;
    float a = float(pcgHash(i ^ key) >> 8u) * (2.0f / 16777216.0f) - 1.0f;
    float b = float(pcgHash((i + 1u) ^ key) >> 8u) * (2.0f / 16777216.0f) - 1.0f;
    float f = u - cell;
    return a + (b - a) * (f * f * (3.0f - 2.0f * f));
}

float gateRail(float along, float corner, uint side)
{
    float t = max(along, 0.0f) / max(corner, 1.0e-6f);
    return corner * (0.05f * gateNoise(t * 0.05f, side)
        + 0.02f * gateNoise(t * 0.35f, side + 4u));
}

// The last millimetre of each rail eases into the picture by up to about 0.1 mm.
float gateEase(float position, float along, float corner, float depth)
{
    float near = max(0.0f, 1.0f - (1.0f - abs(position)) * along / max(13.0f * corner, 1.0e-6f));
    return corner * depth * near * near;
}

// How far a movie camera's aperture plate stands out along one side, `tooth` pixels rms. The cut is
// the camera's own, so it is the same on every frame; it wanders over some 20 to 60 times its
// depth and less over shorter lengths, as in overscanned 8 mm film.
float plateTooth(float along, float tooth, uint side)
{
    return tooth * (1.9f * gateNoise(along / (18.0f * tooth), side + 8u)
        + 0.8f * gateNoise(along / (7.0f * tooth), side + 12u));
}

// Global frame coordinates keep the edge continuous across independently developed tiles.
// `gateTooth` > 0 is a movie camera's aperture plate, held against the film: straight, with round
// corners and an uneven cut. Otherwise a still camera's rails, which bow and ease into the corners.
float evalGateTransmission(float fx, float fy, float4 gateRect, float gateRadius, float gateCorner, float gateTooth)
{
    if (gateRadius < 0.0f) return 1.0f;
    float2 p = float2(fx, fy) + 0.5f;
    float2 lo = gateRect.xy - p, hi = p - gateRect.zw;
    float2 d = max(lo, hi);
    // Rails move out by under half a corner radius and in by under 1.3. Skip the hashes away from the edge.
    float outer = max(d.x, d.y);
    if (outer > 1.4f * gateRadius + gateCorner + 3.0f * gateTooth) return 0.0f;
    if (outer < -1.4f * gateRadius - 2.0f * gateCorner - 3.0f * gateTooth) return 1.0f;
    if (gateTooth > 0.0f) {
        d.x += plateTooth(max(-lo.y, 0.0f), gateTooth, lo.x > hi.x ? 0u : 1u);
        d.y += plateTooth(max(-lo.x, 0.0f), gateTooth, lo.y > hi.y ? 2u : 3u);
        float2 round = d + gateCorner;
        float beyond = length(max(round, 0.0f)) + min(max(round.x, round.y), 0.0f) - gateCorner;
        return saturate(discEdgeShare(beyond, gateRadius));
    }
    float2 size = max(gateRect.zw - gateRect.xy, 1.0f);
    float2 uv = clamp((hi - lo) / size, -1.0f, 1.0f);
    float u = uv.x, v = uv.y;
    float tilt = min(0.0011f, 0.32f * gateCorner / max(size.x, size.y));
    float across = u < 0.0f ? -1.0f : 1.0f, down = v < 0.0f ? -1.0f : 1.0f;
    d.x += (lo.x > hi.x ? 1.0f : -1.0f) * tilt * size.y * v
        + gateCorner * (0.10f * v * v - 0.04f)
        + gateEase(v, size.y, gateCorner, 0.60f + 0.14f * across - 0.10f * down + 0.08f * across * down)
        + gateRail(-lo.y, gateCorner, lo.x > hi.x ? 0u : 1u);
    d.y += (lo.y > hi.y ? -1.0f : 1.0f) * tilt * size.x * u
        + gateCorner * (0.15f * u * u - 0.06f)
        + gateEase(u, size.x, gateCorner, 0.55f - 0.09f * across + 0.12f * down + 0.10f * across * down)
        + gateRail(-lo.x, gateCorner, lo.y > hi.y ? 2u : 3u);
    float separation = 1.21f + 0.13f * u + 0.09f * v - 0.15f * u * u;
    float2 q = d + gateCorner;
    float dist = length(max(q, 0.0f)) + min(max(q.x, q.y), 0.0f) - gateCorner;
    return saturate(discEdgeShare(dist / separation, gateRadius));
}

// Smooth value noise in [-1, 1] on a unit lattice for a hand-filed enlarger carrier edge.
float carrierFilingNoise(float x, float y)
{
    float fx = floor(x);
    float fy = floor(y);
    int ix = int(fx);
    int iy = int(fy);
    float tx = x - fx;
    float ty = y - fy;
    float u = tx * tx * (3.0f - 2.0f * tx);
    float v = ty * ty * (3.0f - 2.0f * ty);
    uint h00 = pcgHash(uint(ix)     ^ pcgHash(uint(iy)));
    uint h10 = pcgHash(uint(ix + 1) ^ pcgHash(uint(iy)));
    uint h01 = pcgHash(uint(ix)     ^ pcgHash(uint(iy + 1)));
    uint h11 = pcgHash(uint(ix + 1) ^ pcgHash(uint(iy + 1)));
    float s00 = float(h00 >> 8u) * (2.0f / 16777216.0f) - 1.0f;
    float s10 = float(h10 >> 8u) * (2.0f / 16777216.0f) - 1.0f;
    float s01 = float(h01 >> 8u) * (2.0f / 16777216.0f) - 1.0f;
    float s11 = float(h11 >> 8u) * (2.0f / 16777216.0f) - 1.0f;
    float low  = s00 + (s10 - s00) * u;
    float high = s01 + (s11 - s01) * u;
    return low + (high - low) * v;
}

// Optical density added by an enlarger's filed negative carrier (0 inside or when radius < 0, up to 6 outside).
float evalCarrierDensity(float fx, float fy, float4 carrierRect, float4 carrierGeom)
{
    float radius = carrierGeom.y;
    if (radius < 0.0f) return 0.0f;
    float corner = carrierGeom.x;
    float depth  = carrierGeom.z;
    float cell   = max(carrierGeom.w, 1.0f);
    float dist   = roundedRectDistance(fx, fy, carrierRect.x, carrierRect.y, carrierRect.z, carrierRect.w, corner);
    float wobble = carrierFilingNoise((fx + 0.5f) / cell, (fy + 0.5f) / cell);
    float filed  = dist + depth * clamp(0.5f + 0.5f * wobble, 0.0f, 1.0f);
    float passed = discEdgeShare(filed, radius);
    return -log(max(passed, 1.0e-6f)) * kInvLn10;
}

// Pointwise October-compatible OutputGrade uniform parameter block (zero extra pipelines via uniform branch!)
struct OutputGradeParams {
    uint  enable_output_grade;
    float exposure_ev;
    float contrast;
    float highlights;

    float shadows;
    float whites;
    float blacks;
    float temperature;

    float tint;
    float saturation;
    float vibrance;
    float lift_balance;

    float4 lift_rgb;         // Shadow 3-way wheel tint (rgb + unused)
    float4 gamma_rgb;        // Midtone 3-way wheel tint
    float4 gain_rgb;         // Highlight 3-way wheel tint
    float4 tone_curve_knots; // xyz = Y values at perceptual X = (0.25, 0.50, 0.75), w = strength [0=off..1]
    float4 mixer_row0;            // 3x3 Color Mixer matrix rows in Rec.2020 (mixer_row0.w > 0.5 enables)
    float4 mixer_row1;
    float4 mixer_row2;
    float4 print_finish_gains_sat; // xyz = linear Display P3 PrintFinish gains (1,1,1), w = saturation (1)
    float4 print_finish_tone_vib;  // x = highlights, y = shadows, z = vibrance, w = enable (> 0.5 => active)
};

float evalToneCurveScalar(float x, float3 knots)
{
    // Smooth monotonic 5-point spline through (0,0), (0.25,k0), (0.5,k1), (0.75,k2), (1,1)
    float t = clamp(x, 0.0f, 1.0f);
    float y0 = 0.0f, y1 = clamp(knots.x, 0.0f, 1.0f), y2 = clamp(knots.y, 0.0f, 1.0f), y3 = clamp(knots.z, 0.0f, 1.0f), y4 = 1.0f;
    float u = t * 4.0f;
    if (u <= 1.0f) {
        float s = u * u * (3.0f - 2.0f * u);
        return lerp(y0, y1, lerp(u, s, 0.5f));
    } else if (u <= 2.0f) {
        float f = u - 1.0f;
        float s = f * f * (3.0f - 2.0f * f);
        return lerp(y1, y2, lerp(f, s, 0.5f));
    } else if (u <= 3.0f) {
        float f = u - 2.0f;
        float s = f * f * (3.0f - 2.0f * f);
        return lerp(y2, y3, lerp(f, s, 0.5f));
    } else {
        float f = u - 3.0f;
        float s = f * f * (3.0f - 2.0f * f);
        return lerp(y3, y4, lerp(f, s, 0.5f));
    }
}

float gradingEncodeChannel(float linear)
{
    const float slopeAtWhite = 1.055f / 2.4f;
    if (linear <= 0.0031308f) return linear * 12.92f;
    if (linear >= 1.0f) return 1.0f + (linear - 1.0f) * slopeAtWhite;
    return 1.055f * pow(linear, 1.0f / 2.4f) - 0.055f;
}

float gradingDecodeChannel(float coded)
{
    const float slopeAtWhite = 1.055f / 2.4f;
    if (coded <= 0.04045f) return coded / 12.92f;
    if (coded >= 1.0f) return 1.0f + (coded - 1.0f) / slopeAtWhite;
    return pow((coded + 0.055f) / 1.055f, 2.4f);
}

// Shared PrintDetail dodge/burn hold matching PrintDetail.hold in PrintDetail.swift:
// positive return holds back shadows (lightens), negative return burns in highlights (rolls into white).
float evalPrintDetailHold(float at, float mid, float black, float knee, float white,
                          float shadowDetail, float highlightDetail)
{
    float hold = 0.0f;
    float sh = clamp(shadowDetail, 0.0f, 1.0f);
    float hi = clamp(highlightDetail, 0.0f, 1.0f);
    float span = black - mid;
    if (sh > 1e-5f && span > 0.05f) {
        float u = (at - mid) / max(span, 1e-3f);
        float t1 = clamp(u / 0.7f, 0.0f, 1.0f);
        float s1 = t1 * t1 * (3.0f - 2.0f * t1);
        float t2 = clamp((u - 0.75f) / 0.25f, 0.0f, 1.0f);
        float s2 = t2 * t2 * (3.0f - 2.0f * t2);
        hold = sh * 0.22f * span * s1 * (1.0f - s2);
    }
    float room = knee - white;
    if (hi > 1e-5f && room > 0.05f) {
        float past = max(knee - at, 0.0f);
        hold -= hi * (past * past) / (past + room);
    }
    return hold;
}

float3 applyPointwiseOutputGrade(float3 rgb, OutputGradeParams g)
{
    float3 cIn = rgb;

    // 0. Optional Scanned-Negative PrintFinish on linear Display P3 strictly BEFORE OutputGrade
    //    (mirrors PrintFinish.apply in PrintFinish.swift so Stage 2 remains the true final pass!)
    if (g.print_finish_tone_vib.w > 0.5f) {
        float3 light = rec2020ToDisplayP3(cIn) * g.print_finish_gains_sat.xyz;
        const float3 p3Luma = float3(0.2289746f, 0.6917385f, 0.0792869f);
        float y = dot(light, p3Luma);
        if (y > 1e-6f) {
            float stops = log2(y / 0.18f);
            float tHi = clamp(stops / 3.0f, 0.0f, 1.0f);
            float eHi = tHi * tHi * (3.0f - 2.0f * tHi);
            float tSh = clamp(-stops / 4.0f, 0.0f, 1.0f);
            float eSh = tSh * tSh * (3.0f - 2.0f * tSh);
            float moved = g.print_finish_tone_vib.x * 0.75f * eHi
                        + g.print_finish_tone_vib.y * 0.75f * eSh;
            light *= exp2(moved);
        }
        float luma = dot(light, p3Luma);
        float peak = max(light.x, max(light.y, light.z));
        float low  = min(light.x, min(light.y, light.z));
        float colourfulness = clamp((peak - low) / max(peak, 1e-6f), 0.0f, 1.0f);
        float chroma = g.print_finish_gains_sat.w * (1.0f + g.print_finish_tone_vib.z * (1.0f - colourfulness));
        float3 finishedP3 = float3(luma) + chroma * (light - float3(luma));
        cIn = displayP3ToRec2020(finishedP3);
    }

    if (g.enable_output_grade == 0u) {
        return cIn;
    }

    // 1. Exposure + Temperature/Tint white balance in linear Rec.2020
    float3 wb = float3(
        exp2(g.temperature * 0.35f + g.tint * 0.15f),
        exp2(-g.tint * 0.25f),
        exp2(-g.temperature * 0.35f + g.tint * 0.15f)
    );
    float3 c = max(cIn, float3(0.0f)) * exp2(g.exposure_ev) * wb;

    // 2. Highlights / Shadows / Whites / Blacks tone shaping around 18% mid-grey
    float lum = dot(c, float3(0.2627f, 0.6780f, 0.0593f));
    float logL = log2(max(lum, 1e-5f) / 0.18f);
    float hiW = smoothstep(0.0f, 2.5f, logL);
    float shW = 1.0f - smoothstep(-2.5f, 0.0f, logL);
    float toneShift = g.highlights * 0.5f * hiW + g.shadows * 0.5f * shW
                    + g.whites * 0.35f * hiW * hiW - g.blacks * 0.35f * shW * shW;
    c *= exp2(toneShift);

    // 3. Contrast pivot at 0.18 linear
    float p = max(1.0f + g.contrast * 0.5f, 0.2f);
    c = 0.18f * pow(max(c / 0.18f, float3(0.0f)), float3(p));

    // 4. 3-way Color Grading (Lift / Gamma / Gain + optional Black/White Point & Linear/Encoded space)
    if (g.lift_rgb.w > 0.5f) {
        // Exact ColorGrade.apply(_:in:) mode: lift_rgb.xyz = levelled lift, gain_rgb.xyz = levelled gain,
        // gamma_rgb.xyz = inverseGamma, lift_rgb.w > 1.5 => encoded grading space (else linear).
        bool encodedSpace = (g.lift_rgb.w > 1.5f);
        float3 liftV = g.lift_rgb.xyz;
        float3 gainV = g.gain_rgb.xyz;
        float3 invG  = max(g.gamma_rgb.xyz, float3(1e-4f));
        // ColorGrade works on the display-linear Display P3 print, the basis the Halide kernel
        // grades (`color_grade`), so a pad moves the same channels by the same amount in both
        // engines. Graded in Rec.2020, a lift on one channel lands on the others as well once
        // the picture is carried to the display. What a colour holds outside Display P3 rides
        // around the grade untouched, for the delivery's gamut mapping to place.
        float3 p3 = rec2020ToDisplayP3(c);
        float3 beyond = min(p3, float3(0.0f));
        for (int ch = 0; ch < 3; ++ch) {
            float w = encodedSpace ? gradingEncodeChannel(max(p3[ch], 0.0f)) : max(p3[ch], 0.0f);
            float lifted = w * (gainV[ch] - liftV[ch]) + liftV[ch];
            float graded = pow(max(lifted, 0.0f), invG[ch]);
            p3[ch] = max(encodedSpace ? gradingDecodeChannel(graded) : graded, 0.0f);
        }
        c = max(displayP3ToRec2020(p3 + beyond), float3(0.0f));
    } else {
        c = max(c * (float3(1.0f) + g.gain_rgb.xyz * 0.25f) + g.lift_rgb.xyz * 0.03f, float3(0.0f));
        float3 gammaExp = max(float3(1.0f) - g.gamma_rgb.xyz * 0.35f, float3(0.25f));
        c = pow(c, gammaExp);
    }

    // 5. Optional 5-point Tone Curve (perceptual gamma-2.2 domain, preserves HDR peaks > 1.0)
    if (g.tone_curve_knots.w > 1e-5f) {
        float str = clamp(g.tone_curve_knots.w, 0.0f, 1.0f);
        float3 base = min(c, float3(1.0f));
        float3 hdrExcess = max(c - float3(1.0f), float3(0.0f));
        float3 p = pow(max(base, float3(0.0f)), float3(1.0f / 2.2f));
        float3 q = float3(
            evalToneCurveScalar(p.x, g.tone_curve_knots.xyz),
            evalToneCurveScalar(p.y, g.tone_curve_knots.xyz),
            evalToneCurveScalar(p.z, g.tone_curve_knots.xyz)
        );
        float3 mapped = pow(max(q, float3(0.0f)), float3(2.2f)) + hdrExcess;
        c = lerp(c, mapped, str);
    }

    // 6. Optional 3x3 Color Mixer in linear Rec.2020
    if (g.mixer_row0.w > 0.5f) {
        c = max(float3(
            dot(g.mixer_row0.xyz, c),
            dot(g.mixer_row1.xyz, c),
            dot(g.mixer_row2.xyz, c)
        ), float3(0.0f));
    }

    // 7. Saturation & Vibrance (Rec.2020 luminance preserving)
    float l2 = dot(c, float3(0.2627f, 0.6780f, 0.0593f));
    float cMax = max(c.x, max(c.y, c.z));
    float cMin = min(c.x, min(c.y, c.z));
    float curSat = (cMax > 1e-5f) ? ((cMax - cMin) / cMax) : 0.0f;
    float satMult = max(0.0f, 1.0f + g.saturation + g.vibrance * (1.0f - curSat));
    c = max(lerp(float3(l2), c, satMult), float3(0.0f));
    return c;
}

float3 linearToHLG(float3 rgb)
{
    // ITU-R BT.2100 HLG inverse OOTF + OETF (matching FilmOutputConversion.rec2020HLG / HLGTransfer):
    // Display-linear 1.0 (diffuse white) maps to exact HLG signal 0.75; peak ceiling 4.92 (+2.3 EV) maps to 1.0.
    const float a = 0.17883277f;
    const float b = 0.28466892f;
    const float c = 0.55991073f;
    const float hlgSystemGamma = 1.2f;
    const float hlgHeadroom = 3.7745158f; // 1 / hlgSceneLight(0.75)

    float3 wide = max(rgb, float3(0.0f));
    float lum = 0.2627002120f * wide.x + 0.6779980715f * wide.y + 0.0593017165f * wide.z;
    if (lum <= 1e-6f) {
        return float3(0.0f);
    }
    float ootfScale = pow(lum, (1.0f - hlgSystemGamma) / hlgSystemGamma);
    float3 x = clamp(wide * (ootfScale / hlgHeadroom), float3(0.0f), float3(1.0f));
    float3 lo = sqrt(3.0f * x);
    float3 hi = a * log(max(12.0f * x - b, float3(1e-7f))) + c;
    return float3(
        x.x <= (1.0f / 12.0f) ? lo.x : hi.x,
        x.y <= (1.0f / 12.0f) ? lo.y : hi.y,
        x.z <= (1.0f / 12.0f) ? lo.z : hi.z
    );
}

#include "display_delivery.slang"

float3 applyDisplayTransform(float3 rec2020, DisplayParams d, uint2 pixelCoord, Texture2D<float4> gamutHull)
{
    float3 c;
    if (d.delivery_intent == kDeliveryIntentSDRBounded && d.transfer_mode != 3u && d.transfer_mode != 4u) {
        // Stage 2 Safe SDR/JPEG Delivery (runs identically on LINEAR & SRGB/Gamma2.2 transfers!)
        c = applySDRBoundedDeliveryLinear(rec2020 * d.white_scale, d, gamutHull);
    } else if (d.delivery_intent == kDeliveryIntentHDR && d.hdr_headroom_stops > 1e-4f) {
        // Stage 2 Print HDR Delivery: soft gamut compression + per-channel filmic HDR shoulder + highlight chroma
        c = applyFilmicHDRDeliveryLinear(rec2020 * d.white_scale, d);
    } else {
        // Legacy / Passthrough / Unbounded HDR path (bit-exact golden match at delivery_intent == 0!)
        c = rec2020 * d.white_scale;
        if (d.gamut_mode == 0u) {
            c = rec2020ToLinearSRGB(c);
        } else if (d.gamut_mode == 1u) {
            c = rec2020ToDisplayP3(c);
        }
#ifdef FILM_BAKE_KEEPS_NEGATIVE
        // A table of linear output keeps what lies outside the gamut, so a read across its edge does not
        // round the corner; the read clips instead.
        if (d.transfer_mode != 1u)
#endif
        c = max(c, float3(0.0f));
        if (d.shoulder_knee > 1e-4f && d.shoulder_knee < 0.9999f) {
            float k = clamp(d.shoulder_knee, 0.0f, 1.0f);
            float room = 1.0f - k;
            for (int ch = 0; ch < 3; ++ch) {
                if (c[ch] > k) {
                    float over = c[ch] - k;
                    c[ch] = k + room * over / (over + room);
                }
            }
        }
    }

    if (d.transfer_mode == 0u) {
        c = linearToSRGB(c);
    } else if (d.transfer_mode == 2u) {
        c = pow(clamp(c, float3(0.0f), float3(1.0f)), float3(1.0f / 2.2f));
    } else if (d.transfer_mode == 3u) {
        c = linearToPQ(c);
    } else if (d.transfer_mode == 4u) {
        c = linearToHLG(c);
    }

    if (d.dither_bits > 0u && (d.delivery_intent == 0u || d.transfer_mode != 1u)) {
        float2 gp = float2(float(pixelCoord.x + d.origin_x), float(pixelCoord.y + d.origin_y));
        float u0 = interleavedGradientBlueNoise(gp);
        float u1 = interleavedGradientBlueNoise(gp + float2(17.0f, 31.0f));
        float tri = u0 + u1 - 1.0f; // Triangular PDF in [-1, 1] with high-pass blue-noise spectrum
        float lsb = 1.0f / float((1u << d.dither_bits) - 1u);
        c = clamp(c + float3(tri * lsb), float3(0.0f), float3(1.0f));
    }
    return c;
}

// How the baked delivery table holds linear light: a signed square root that straightens out near zero.
// Strong print colours cross the edge of the display's gamut, where one channel passes zero; a plain root is
// so steep there that a read between two nodes came out several 8-bit steps too dark. Pushed film sets the
// nodes further apart in light, so the straight part has to reach well up the scale. Decoding clips.
static const float kDeliverTableToe = 0.25f;

float3 deliverTableEncode(float3 c)
{
    return sign(c) * (sqrt(abs(c) + kDeliverTableToe * kDeliverTableToe) - kDeliverTableToe);
}

float3 deliverTableDecode(float3 s)
{
    return max(s, float3(0.0f)) * (s + 2.0f * kDeliverTableToe);
}

// The light Shadows meters a pixel by: the geometric mean of its luminance and its strongest channel.
// Luminance alone calls a saturated red or blue far darker than the layer that records it does, and so
// lifts it as if it were near black. The two agree on a neutral, whose lift is unchanged. A blue LED whose
// luminance is near or below zero is metered at the least a real light has.
float sceneShadowMeter(float3 rgb, float3 lumaWeights)
{
    float peak = max(rgb.x, max(rgb.y, rgb.z));
    float luminance = max(dot(rgb, lumaWeights), kLeastLuminanceShare * max(peak, 0.0f));
    return sqrt(luminance * max(peak, luminance));
}
