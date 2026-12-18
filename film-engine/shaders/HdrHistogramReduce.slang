// HdrHistogramReduce.slang — GPU Lightroom-style SDR+HDR 384-bin histogram + Chroma/OKLab + Clipping counters.
// Core-baseline WebGPU (11.3 KB < 16 KB workgroupStorageSize, requiredFeatures: []) & Apple Metal.
// Canonical bindings: buffer(0) Uniform, buffer(1) RWStructuredBuffer<Atomic<uint>>, texture(0) LinearIn.

#include "common/spectral_math.slang"

static const uint kHdrHistTotalUints = 2832u;

struct HdrHistogramParams {
    uint  width;
    uint  height;
    uint  stride;
    uint  gamut_mode;             // 0 = sRGB, 1 = DisplayP3, 2 = Rec2020
    float target_headroom_stops;  // Photo target headroom in EV (0 = SDR)
    float display_headroom_stops; // Active display live EDR headroom in EV (0 = SDR)
    uint  is_hdr;                 // 0 = SDR only, 1 = HDR enabled
    uint  pad0;
};

[[vk::binding(0, 0)]] ConstantBuffer<HdrHistogramParams> gParams;
[[vk::binding(1, 0)]] RWStructuredBuffer<Atomic<uint>>   gHistOut; // 2832 uints
[[vk::binding(2, 0)]] Texture2D<float4>                  gLinearIn;

groupshared Atomic<uint> sHist[kHdrHistTotalUints];

uint linearToExtendedBin(float v)
{
    if (v <= 0.0f) return 0u;
    if (v <= 1.0f) {
        float s = linearToSRGBChannel(v);
        // Equal-width 1/256 sRGB bins (0..255) so bin 255 has full width right up to 0 EV.
        return min(uint(floor(s * 256.0f)), 255u);
    }
    // 4 stops above SDR white (+0..+4+ EV), 32 bins per stop -> bins 256..383
    float stops = log2(max(v, 1.0f));
    uint hdrBin = min(uint(floor(stops * 32.0f)), 127u);
    return 256u + hdrBin;
}

float3 linearContainerToXYZ(float3 rgb, uint gamutMode)
{
    if (gamutMode == 0u) {
        return float3(
            0.4123907993f * rgb.x + 0.3575843394f * rgb.y + 0.1804807884f * rgb.z,
            0.2126390059f * rgb.x + 0.7151686788f * rgb.y + 0.0721923154f * rgb.z,
            0.0193308187f * rgb.x + 0.1191947798f * rgb.y + 0.9505321522f * rgb.z
        );
    }
    if (gamutMode == 1u) {
        return float3(
            0.4865709486f * rgb.x + 0.2656676932f * rgb.y + 0.1982172852f * rgb.z,
            0.2289745641f * rgb.x + 0.6917385218f * rgb.y + 0.0792869141f * rgb.z,
            0.0000000000f * rgb.x + 0.0451133819f * rgb.y + 1.0439443689f * rgb.z
        );
    }
    return rec2020ToXYZ(rgb);
}

[shader("compute")]
[numthreads(16, 16, 1)]
void hdrHistogramReduce(uint3 tid : SV_DispatchThreadID, uint gIdx : SV_GroupIndex)
{
    for (uint i = gIdx; i < kHdrHistTotalUints; i += 256u) {
        sHist[i].store(0u);
    }
    GroupMemoryBarrierWithGroupSync();

    uint step = max(gParams.stride, 1u);
    uint px = tid.x * step;
    uint py = tid.y * step;
    if (px < gParams.width && py < gParams.height) {
        float4 sampleVal = gLinearIn.Load(int3(int(px), int(py), 0));
        if (sampleVal.w > 0.001f) {
            float3 rgb = max(sampleVal.xyz, float3(0.0f));
            float3 weights = (gParams.gamut_mode == 0u)
                ? float3(0.2126390f, 0.7151687f, 0.0721923f)
                : (gParams.gamut_mode == 1u)
                    ? float3(0.2289746f, 0.6917385f, 0.0792869f)
                    : float3(0.2627002f, 0.6779981f, 0.0593017f);
            float lum = max(dot(rgb, weights), 0.0f);

            // 4 x 384-bin SDR+HDR channels: R, G, B, Luma
            sHist[   0u + linearToExtendedBin(rgb.x)].add(1u);
            sHist[ 384u + linearToExtendedBin(rgb.y)].add(1u);
            sHist[ 768u + linearToExtendedBin(rgb.z)].add(1u);
            sHist[1152u + linearToExtendedBin(lum)].add(1u);

            // Chroma Cb/Cr (encoded [0..1] SDR projection matching Fotufilm's existing Chroma view)
            float sr = linearToSRGBChannel(rgb.x);
            float sg = linearToSRGBChannel(rgb.y);
            float sb = linearToSRGBChannel(rgb.z);
            float sy = sg + weights.x * (sr - sg) + weights.z * (sb - sg);
            float cb = clamp(0.5f + (sb - sy) / max(2.0f * (1.0f - weights.z), 1e-4f), 0.0f, 1.0f);
            float cr = clamp(0.5f + (sr - sy) / max(2.0f * (1.0f - weights.x), 1e-4f), 0.0f, 1.0f);
            sHist[1536u + min(uint(cb * 255.0f + 0.5f), 255u)].add(1u);
            sHist[1792u + min(uint(cr * 255.0f + 0.5f), 255u)].add(1u);

            // OKLab L, a, b (SDR-normalized lightness clamped to [0, 1] for OKLab L view)
            float3 xyz = linearContainerToXYZ(min(rgb, float3(1.0f)), gParams.gamut_mode);
            float3 lab = xyzToOklabSafe(xyz);
            uint binL = min(uint(clamp(lab.x, 0.0f, 1.0f) * 255.0f + 0.5f), 255u);
            uint binA = (abs(lab.y) < 1e-6f) ? 128u : min(uint(clamp(lab.y / 0.8f + 0.5f, 0.0f, 1.0f) * 255.0f + 0.5f), 255u);
            uint binB = (abs(lab.z) < 1e-6f) ? 128u : min(uint(clamp(lab.z / 0.8f + 0.5f, 0.0f, 1.0f) * 255.0f + 0.5f), 255u);
            sHist[2048u + binL].add(1u);
            sHist[2304u + binA].add(1u);
            sHist[2560u + binB].add(1u);

            // Summary & Lightroom Clipping Triangle Counters
            sHist[2816u].add(1u);

            if (rgb.x <= 0.0005f) sHist[2817u].add(1u);
            if (rgb.y <= 0.0005f) sHist[2818u].add(1u);
            if (rgb.z <= 0.0005f) sHist[2819u].add(1u);

            if (rgb.x >= 0.996f) sHist[2820u].add(1u);
            if (rgb.y >= 0.996f) sHist[2821u].add(1u);
            if (rgb.z >= 0.996f) sHist[2822u].add(1u);

            float targetPeak = exp2(max(gParams.target_headroom_stops, 0.0f));
            float targetThresh = targetPeak * 0.985f;
            if (rgb.x >= targetThresh) sHist[2823u].add(1u);
            if (rgb.y >= targetThresh) sHist[2824u].add(1u);
            if (rgb.z >= targetThresh) sHist[2825u].add(1u);

            float dispPeak = exp2(max(gParams.display_headroom_stops, 0.0f));
            float dispThresh = dispPeak * 1.005f;
            if (rgb.x > dispThresh) sHist[2826u].add(1u);
            if (rgb.y > dispThresh) sHist[2827u].add(1u);
            if (rgb.z > dispThresh) sHist[2828u].add(1u);

            float peak = max(rgb.x, max(rgb.y, rgb.z));
            if (peak > 1.002f) sHist[2829u].add(1u);
            uint peakQ10 = uint(clamp(peak, 0.0f, 64.0f) * 1024.0f + 0.5f);
            sHist[2830u].max(peakQ10);
        }
    }
    GroupMemoryBarrierWithGroupSync();

    for (uint i = gIdx; i < kHdrHistTotalUints; i += 256u) {
        uint v = sHist[i].load();
        if (v != 0u) {
            if (i == 2830u) {
                gHistOut[i].max(v);
            } else {
                gHistOut[i].add(v);
            }
        }
    }
}
