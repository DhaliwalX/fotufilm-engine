// EmulsionFft512.slang — Dual-packed 512-point radix-2 Cooley-Tukey FFT in 8 KB groupshared SRAM!
// Packs TWO density levels in parallel (float4(reA, imA, reB, imB)) for 2x throughput and 100% WebGPU Core Baseline.
//
// Modes:
//   mode = 0: Horizontal Forward FFT (row gid.x: gSrc -> gDst)
//   mode = 1: Vertical Forward FFT -> EXACT Jarvis [1 + (2*pi*k_b*f)^2]^(-3/2) Filter -> Vertical Inverse FFT
//             (ALL IN SRAM! Zero intermediate global memory traffic!)
//   mode = 2: Horizontal Inverse FFT -> Coupler Saturation C*(1 - exp(-demand)) -> Accumulate into gDst (gAccumIn + sat)
//   mode = 3: Vertical Forward FFT -> Exact Parseval 48 um Circular Bessel J1 Microdensitometer Power Spectrum
//             reduction (writes per-column float4(meanA, var48A, meanB, var48B) into row 0 of gDst!)
//
// Canonical bindings: buffer(0) Uniform, texture(0) Texture2D<float4> gSrc,
//                     texture(1) Texture2D<float4> gAccumIn, texture(2) WTexture2D<float4> gDst.

struct EmulsionFftParams {
    uint  mode;           // 0 = H-FWD, 1 = V-FWD+Jarvis+V-INV, 2 = H-INV+Saturate+Accum, 3 = V-FWD+Parseval48
    uint  accumulate;     // mode 0: 1=convert D->T=exp(-ln10*D); mode 2: 1=add gAccumIn; mode 3: dst row index
    float decay_mm;       // Sublayer Jarvis diffusion length k_eff(levelA) in mm
    float texel_mm;       // Base tile texel spacing h in mm (0.00075 mm = 0.75 um)
    float capacity;       // Half-coat coupler capacity C / 2
    float aperture_d_mm;  // Microdensitometer circular aperture diameter (0.048 mm)
    float hex_spacing_mm; // Hexagonal Voronoi spacing (0.175 mm) for seam correlation correction
    float decay_mm_b;     // Sublayer Jarvis diffusion length k_eff(levelB) in mm (0 => use decay_mm)
};

[[vk::binding(0, 0)]] ConstantBuffer<EmulsionFftParams>     gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                     gSrc;
[[vk::binding(2, 0)]] Texture2D<float4>                     gAccumIn;
[[vk::binding(3, 0)]] [format("rgba32f")] WTexture2D<float4> gDst;

groupshared float4 sFft[512];

uint bitRev9(uint x)
{
    uint r = 0u;
    r |= (x & 1u) << 8u;
    r |= (x & 2u) << 6u;
    r |= (x & 4u) << 4u;
    r |= (x & 8u) << 2u;
    r |= (x & 16u);
    r |= (x & 32u) >> 2u;
    r |= (x & 64u) >> 4u;
    r |= (x & 128u) >> 6u;
    r |= (x & 256u) >> 8u;
    return r;
}

float4 cmulDual(float4 v, float ca, float sa)
{
    return float4(
        v.x * ca - v.y * sa,
        v.x * sa + v.y * ca,
        v.z * ca - v.w * sa,
        v.z * sa + v.w * ca
    );
}

void runFft512(uint t, float dirSign)
{
    // 9 radix-2 Cooley-Tukey butterfly stages in 8 KB groupshared SRAM.
    for (uint stage = 0u; stage < 9u; ++stage) {
        uint halfSpan = 1u << stage;
        uint span = halfSpan << 1u;
        uint group = t >> stage;
        uint j = t & (halfSpan - 1u);
        uint i0 = group * span + j;
        uint i1 = i0 + halfSpan;
        float theta = dirSign * (6.28318530718f * float(j) / float(span));
        float ca = cos(theta);
        float sa = sin(theta);
        float4 a = sFft[i0];
        float4 b = cmulDual(sFft[i1], ca, sa);
        sFft[i0] = a + b;
        sFft[i1] = a - b;
        GroupMemoryBarrierWithGroupSync();
    }
}

// Exact circular aperture transfer function 2 * J1(x) / x (Airy disc Fourier transform).
float airy2J1OverX(float x)
{
    float ax = abs(x);
    if (ax < 1e-4f) return 1.0f;
    if (ax <= 8.0f) {
        float z = -0.25f * ax * ax;
        float term = 1.0f;
        float sum = 1.0f;
        for (int m = 1; m <= 12; ++m) {
            term *= z / (float(m) * float(m + 1));
            sum += term;
        }
        return sum;
    }
    // Asymptotic Bessel J1(x) for x > 8.
    float j1 = sqrt(0.63661977237f / ax) * cos(ax - 2.35619449019f);
    return 2.0f * j1 / ax;
}

[shader("compute")]
[numthreads(256, 1, 1)]
void emulsionFft512(uint3 gtid : SV_GroupThreadID, uint3 gid : SV_GroupID)
{
    uint t = gtid.x;
    uint lineIdx = gid.x; // Row index (modes 0, 2) or Column index (modes 1, 3)

    if (gParams.mode == 0u) {
        // Horizontal Forward FFT along row `lineIdx`.
        uint r0 = bitRev9(t);
        uint r1 = bitRev9(t + 256u);
        float4 v0 = gSrc.Load(int3(int(t), int(lineIdx), 0));
        float4 v1 = gSrc.Load(int3(int(t + 256u), int(lineIdx), 0));
        if (gParams.accumulate != 0u) {
            // Convert half-coat optical density (x, z) -> linear transmittance for Parseval 48 um readout.
            const float kLn10Fft = 2.30258509299f;
            v0 = float4(exp(-kLn10Fft * max(v0.x, 0.0f)), 0.0f, exp(-kLn10Fft * max(v0.z, 0.0f)), 0.0f);
            v1 = float4(exp(-kLn10Fft * max(v1.x, 0.0f)), 0.0f, exp(-kLn10Fft * max(v1.z, 0.0f)), 0.0f);
        }
        sFft[r0] = v0;
        sFft[r1] = v1;
        GroupMemoryBarrierWithGroupSync();

        runFft512(t, -1.0f);

        gDst.Store(uint2(t, lineIdx), sFft[t]);
        gDst.Store(uint2(t + 256u, lineIdx), sFft[t + 256u]);
    } else if (gParams.mode == 1u) {
        // Vertical Forward FFT -> EXACT Jarvis Transfer Function -> Vertical Inverse FFT (fused in SRAM!).
        uint r0 = bitRev9(t);
        uint r1 = bitRev9(t + 256u);
        sFft[r0] = gSrc.Load(int3(int(lineIdx), int(t), 0));
        sFft[r1] = gSrc.Load(int3(int(lineIdx), int(t + 256u), 0));
        GroupMemoryBarrierWithGroupSync();

        runFft512(t, -1.0f);

        // Apply exact continuous Jarvis MTF independently per density level (reaction-diffusion
        // coupler-depletion broadening: k_eff widens as local coupler is consumed at higher density):
        //   H_lvl(f) = (2*pi*k_lvl^2 / h^2) * [1 + (2*pi*k_lvl*f)^2]^(-3/2)
        float periodMM = 512.0f * gParams.texel_mm;
        float invPeriod = 1.0f / periodMM;
        int su = (lineIdx < 256u) ? int(lineIdx) : (int(lineIdx) - 512);
        float fx = float(su) * invPeriod;
        float kA = max(gParams.decay_mm, 0.0004f);
        float kB = (gParams.decay_mm_b > 0.0002f) ? gParams.decay_mm_b : kA;
        float invH2 = 1.0f / max(gParams.texel_mm * gParams.texel_mm, 1e-12f);
        float twoPiKA = 6.28318530718f * kA;
        float twoPiKB = 6.28318530718f * kB;
        float scaleA = (6.28318530718f * kA * kA * invH2) * (1.0f / 512.0f);
        float scaleB = (6.28318530718f * kB * kB * invH2) * (1.0f / 512.0f);

        uint idxA = t;
        uint idxB = t + 256u;
        int svA = (idxA < 256u) ? int(idxA) : (int(idxA) - 512);
        int svB = (idxB < 256u) ? int(idxB) : (int(idxB) - 512);
        float fyA = float(svA) * invPeriod;
        float fyB = float(svB) * invPeriod;
        float f2A = fx * fx + fyA * fyA;
        float f2B = fx * fx + fyB * fyB;

        float hA_lvlA = scaleA * pow(1.0f + (twoPiKA * twoPiKA) * f2A, -1.5f);
        float hA_lvlB = scaleB * pow(1.0f + (twoPiKB * twoPiKB) * f2A, -1.5f);
        float hB_lvlA = scaleA * pow(1.0f + (twoPiKA * twoPiKA) * f2B, -1.5f);
        float hB_lvlB = scaleB * pow(1.0f + (twoPiKB * twoPiKB) * f2B, -1.5f);

        float4 fA = sFft[idxA] * float4(hA_lvlA, hA_lvlA, hA_lvlB, hA_lvlB);
        float4 fB = sFft[idxB] * float4(hB_lvlA, hB_lvlA, hB_lvlB, hB_lvlB);
        GroupMemoryBarrierWithGroupSync();

        // Bit-reverse for fused Vertical Inverse FFT!
        sFft[bitRev9(idxA)] = fA;
        sFft[bitRev9(idxB)] = fB;
        GroupMemoryBarrierWithGroupSync();

        runFft512(t, +1.0f);

        gDst.Store(uint2(lineIdx, idxA), sFft[idxA]);
        gDst.Store(uint2(lineIdx, idxB), sFft[idxB]);
    } else if (gParams.mode == 2u) {
        // Horizontal Inverse FFT -> Coupler Saturation C * (1 - exp(-demand)) -> Accumulate into gDst!
        uint r0 = bitRev9(t);
        uint r1 = bitRev9(t + 256u);
        sFft[r0] = gSrc.Load(int3(int(t), int(lineIdx), 0));
        sFft[r1] = gSrc.Load(int3(int(t + 256u), int(lineIdx), 0));
        GroupMemoryBarrierWithGroupSync();

        runFft512(t, +1.0f);

        float invN = 1.0f / 512.0f;
        float cap = gParams.capacity;

        uint x0 = t;
        uint x1 = t + 256u;
        float dem0A = max(sFft[x0].x * invN, 0.0f);
        float dem0B = max(sFft[x0].z * invN, 0.0f);
        float dem1A = max(sFft[x1].x * invN, 0.0f);
        float dem1B = max(sFft[x1].z * invN, 0.0f);

        float dye0A = cap * (1.0f - exp(-dem0A));
        float dye0B = cap * (1.0f - exp(-dem0B));
        float dye1A = cap * (1.0f - exp(-dem1A));
        float dye1B = cap * (1.0f - exp(-dem1B));

        float4 out0 = float4(dye0A, 0.0f, dye0B, 0.0f);
        float4 out1 = float4(dye1A, 0.0f, dye1B, 0.0f);
        if (gParams.accumulate != 0u) {
            out0 += gAccumIn.Load(int3(int(x0), int(lineIdx), 0));
            out1 += gAccumIn.Load(int3(int(x1), int(lineIdx), 0));
        }
        gDst.Store(uint2(x0, lineIdx), out0);
        gDst.Store(uint2(x1, lineIdx), out1);
    } else {
        // mode == 3: Vertical Forward FFT -> Exact Parseval 48 um circular aperture Bessel J1 power sum!
        uint r0 = bitRev9(t);
        uint r1 = bitRev9(t + 256u);
        sFft[r0] = gSrc.Load(int3(int(lineIdx), int(t), 0));
        sFft[r1] = gSrc.Load(int3(int(lineIdx), int(t + 256u), 0));
        GroupMemoryBarrierWithGroupSync();

        runFft512(t, -1.0f);

        // Compute weighted power |T_hat(u,v)|^2 / N^4 * |2*J1(pi*d48*f)/(pi*d48*f)|^2 for all (u,v) != (0,0).
        float periodMM = 512.0f * gParams.texel_mm;
        float invPeriod = 1.0f / periodMM;
        int su = (lineIdx < 256u) ? int(lineIdx) : (int(lineIdx) - 512);
        float fx = float(su) * invPeriod;
        float piD = 3.14159265359f * gParams.aperture_d_mm;
        float invN4 = 1.0f / (512.0f * 512.0f * 512.0f * 512.0f);

        float4 cA = sFft[t];
        float4 cB = sFft[t + 256u];

        int svA = (t < 256u) ? int(t) : (int(t) - 512);
        float fyA = float(svA) * invPeriod;
        float airyA = airy2J1OverX(piD * sqrt(fx * fx + fyA * fyA));
        float wA = (lineIdx == 0u && t == 0u) ? 0.0f : (airyA * airyA * invN4);

        uint vB = t + 256u;
        int svB = int(vB) - 512;
        float fyB = float(svB) * invPeriod;
        float airyB = airy2J1OverX(piD * sqrt(fx * fx + fyB * fyB));
        float wB = airyB * airyB * invN4;

        float p0A = (cA.x * cA.x + cA.y * cA.y) * wA + (cB.x * cB.x + cB.y * cB.y) * wB;
        float p0B = (cA.z * cA.z + cA.w * cA.w) * wA + (cB.z * cB.z + cB.w * cB.w) * wB;

        // Capture DC mean transmittance from mode (0,0) before overwriting sFft for parallel reduction.
        float dcMeanA = (lineIdx == 0u && t == 0u) ? (cA.x * (1.0f / (512.0f * 512.0f))) : 0.0f;
        float dcMeanB = (lineIdx == 0u && t == 0u) ? (cA.z * (1.0f / (512.0f * 512.0f))) : 0.0f;
        GroupMemoryBarrierWithGroupSync();

        sFft[t] = float4(dcMeanA, p0A, dcMeanB, p0B);
        GroupMemoryBarrierWithGroupSync();

        for (uint stride = 128u; stride > 0u; stride >>= 1u) {
            if (t < stride) {
                sFft[t] += sFft[t + stride];
            }
            GroupMemoryBarrierWithGroupSync();
        }
        if (t == 0u) {
            gDst.Store(uint2(lineIdx, gParams.accumulate), sFft[0]);
        }
    }
}
