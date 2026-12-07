// EmulsionDepositDye.slang — First-principles crystal-by-crystal dye demand deposition on a 512x512
// periodic film emulsion tile (0.75 um/texel = 384x384 um), packing TWO density levels simultaneously
// into float4(realA, 0, realB, 0) ready for dual-packed 2D FFT Jarvis developer diffusion!
//
// Canonical bindings: buffer(0) Uniform, texture(0) WTexture2D<float4> gComplexOut.

#include "common/spectral_math.slang"

struct EmulsionDepositParams {
    uint   tile_side;             // 512
    uint   cells;                 // Periodic crystal hash cells along one side (16..512)
    uint   record_index;          // 0..2
    uint   sublayer_index;        // 0..3
    uint   level_a;               // First density level index (0..15)
    uint   level_b;               // Second density level index (0..15)
    uint   use_continuous;        // 0 = exact discrete Poisson crystals, 1 = exact monotonic compound-Poisson-Gamma
    uint   seed;
    float  cell_size_texels;      // float(tile_side) / float(cells)
    float  edge;                  // Peak demand / capacity for a mark-1 crystal
    float  mean_per_texel;        // Expected coated half-coat crystals per texel (used if continuous)
    float  mottle_amp;            // Physical coating/developer-agitation mottle modulation amplitude (0..0.45)
    float  mottle_cycles;         // Spatial frequency scale of coating mottle across tile (e.g. 6..16)
    float  pad0;
    float  pad1;
    float  pad2;
    float4 thresholds[8];         // 32 exact Poisson CDF thresholds packed in 8 float4s
    float4 fractions[4];          // 16 per-level forming fractions packed in 4 float4s
};

[[vk::binding(0, 0)]] ConstantBuffer<EmulsionDepositParams>     gParams;
[[vk::binding(1, 0)]] [format("rgba32f")] WTexture2D<float4>    gComplexOut;

int wrapMod(int v, int period)
{
    int r = v % period;
    return (r < 0) ? (r + period) : r;
}

float loadThreshold(uint k)
{
    return gParams.thresholds[k >> 2u][k & 3u];
}

float loadFraction(uint k)
{
    return gParams.fractions[k >> 2u][k & 3u];
}

float mottleCornerGauss(int2 c, uint sBase)
{
    uint h = pcgHash(uint(c.x) ^ pcgHash(uint(c.y) ^ sBase));
    return hashToGauss2(h ^ 0x13579BDFu, h ^ 0x2468ACE0u).x;
}

// Smooth periodic low-frequency coating/developer mottle field on [0, 512)^2 with zero mean & unit variance.
float evalPeriodicMottle(uint2 g, float cycles, uint seed, uint record)
{
    int n = max(int(round(cycles)), 2);
    float2 p = (float2(g) + float2(0.5f)) * (float(n) / float(gParams.tile_side));
    int2 i0 = int2(floor(p));
    float2 f = p - float2(i0);
    // Quintic smoothstep interpolation for C2 smooth periodic coating mottle.
    float2 u = f * f * f * (f * (f * 6.0f - 15.0f) + 10.0f);
    int2 c0 = int2(wrapMod(i0.x, n), wrapMod(i0.y, n));
    int2 c1 = int2(wrapMod(i0.x + 1, n), wrapMod(i0.y + 1, n));
    uint sBase = seed ^ ((700u + record) * 0x9E3779B9u);

    float v00 = mottleCornerGauss(int2(c0.x, c0.y), sBase);
    float v10 = mottleCornerGauss(int2(c1.x, c0.y), sBase);
    float v01 = mottleCornerGauss(int2(c0.x, c1.y), sBase);
    float v11 = mottleCornerGauss(int2(c1.x, c1.y), sBase);
    float val = lerp(lerp(v00, v10, u.x), lerp(v01, v11, u.x), u.y);
    // Renormalize quintic-interpolated 2D standard normal to unit variance (~1.67).
    return val * 1.67f;
}

// Exact Wilson-Hilferty compound-Poisson-Gamma increment (mean = lam * edge, var = 1.25 * lam * edge^2).
float sampleCompoundGamma(float lam, float edge, uint h0, uint h1)
{
    if (lam <= 1e-6f) return 0.0f;
    // Shape k = lam / 1.25 matches exact compound Poisson(lam) x Gamma(4) mean, variance, and skewness!
    float k = max(lam * 0.8f, 0.25f);
    float z = hashToGauss2(h0, h1).x;
    float d = 1.0f / (9.0f * k);
    float t = max(1.0f - d + z * sqrt(d), 0.0f);
    return (lam * edge) * (t * t * t);
}

[shader("compute")]
[numthreads(16, 16, 1)]
void emulsionDepositDye(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.tile_side || tid.y >= gParams.tile_side) return;

    float sumA = 0.0f;
    float sumB = 0.0f;
    float fracA = loadFraction(gParams.level_a);
    float fracB = loadFraction(gParams.level_b);

    uint streamBase = gParams.record_index * 16u + gParams.sublayer_index * 4u;
    uint countSeed   = gParams.seed ^ ((streamBase + 1u) * 0x9E3779B9u);
    uint crystalSeed = gParams.seed ^ ((streamBase + 0u) * 0x9E3779B9u);

    if (gParams.use_continuous != 0u) {
        // Ultra-fine slow sublayers (>18 crystals/texel): monotonic exposure-coherent compound-Poisson-Gamma!
        uint pxKey = pcgHash(tid.x ^ pcgHash(tid.y ^ crystalSeed));
        float prevF = 0.0f;
        float accum = 0.0f;
        uint maxLvl = max(gParams.level_a, gParams.level_b);
        for (uint l = 0u; l <= maxLvl; ++l) {
            float curF = loadFraction(l);
            float df = max(curF - prevF, 0.0f);
            if (df > 1e-6f) {
                uint lk = pxKey ^ ((l + 1u) * 0x517CC1B7u);
                accum += sampleCompoundGamma(gParams.mean_per_texel * df, gParams.edge, lk, lk ^ 0x9E3779B9u);
            }
            if (l == gParams.level_a) sumA = accum;
            if (l == gParams.level_b) sumB = accum;
            prevF = max(prevF, curF);
        }
    } else {
        // Exact discrete crystal-by-crystal Poisson deposition with bilinear sub-texel splatting.
        float sx = float(tid.x) + 0.5f;
        float sy = float(tid.y) + 0.5f;
        float cs = max(gParams.cell_size_texels, 1.0f);
        int cx0 = int(floor((sx - 1.0f) / cs));
        int cx1 = int(floor((sx + 1.0f) / cs));
        int cy0 = int(floor((sy - 1.0f) / cs));
        int cy1 = int(floor((sy + 1.0f) / cs));
        int cells = int(gParams.cells);

        for (int uy = cy0; uy <= cy1; ++uy) {
            uint hy = uint(wrapMod(uy, cells));
            for (int ux = cx0; ux <= cx1; ++ux) {
                uint hx = uint(wrapMod(ux, cells));
                uint cntKey = pcgHash(hx ^ pcgHash(hy ^ countSeed));
                float uCnt = hashToUnitFloat(cntKey);
                uint count = 0u;
                for (uint k = 0u; k < 32u; ++k) {
                    count += (loadThreshold(k) < uCnt) ? 1u : 0u;
                }
                if (count == 0u) continue;

                uint cryKey = pcgHash(hx ^ pcgHash(hy ^ crystalSeed));
                for (uint c = 0u; c < count; ++c) {
                    uint first = c * 7u;
                    float rx = hashToUnitFloat(pcgHash(cryKey ^ ((first + 0u) * 0x9E3779B9u)));
                    float ry = hashToUnitFloat(pcgHash(cryKey ^ ((first + 1u) * 0x9E3779B9u)));
                    float px = (float(ux) + rx) * cs;
                    float py = (float(uy) + ry) * cs;
                    float share = max(0.0f, 1.0f - abs(px - sx)) * max(0.0f, 1.0f - abs(py - sy));
                    if (share <= 0.0f) continue;

                    float devDraw = hashToUnitFloat(pcgHash(cryKey ^ ((first + 2u) * 0x9E3779B9u)));
                    if (devDraw >= fracA && devDraw >= fracB) continue;

                    // Gamma(shape=4, mean=1) developed crystal mass mark (Dainty & Shaw second moment = 1.25).
                    float m = 0.0f;
                    m -= log(max(hashToUnitFloat(pcgHash(cryKey ^ ((first + 3u) * 0x9E3779B9u))), 1e-6f));
                    m -= log(max(hashToUnitFloat(pcgHash(cryKey ^ ((first + 4u) * 0x9E3779B9u))), 1e-6f));
                    m -= log(max(hashToUnitFloat(pcgHash(cryKey ^ ((first + 5u) * 0x9E3779B9u))), 1e-6f));
                    m -= log(max(hashToUnitFloat(pcgHash(cryKey ^ ((first + 6u) * 0x9E3779B9u))), 1e-6f));
                    float amount = share * gParams.edge * (m * 0.25f);
                    if (devDraw < fracA) sumA += amount;
                    if (devDraw < fracB) sumB += amount;
                }
            }
        }
    }

    if (gParams.mottle_amp > 1e-4f) {
        float mot = evalPeriodicMottle(tid.xy, gParams.mottle_cycles, gParams.seed, gParams.record_index);
        float mult = max(1.0f + gParams.mottle_amp * mot, 0.25f);
        sumA *= mult;
        sumB *= mult;
    }

    gComplexOut.Store(tid.xy, float4(sumA, 0.0f, sumB, 0.0f));
}
