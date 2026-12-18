// HdrPreviewComposite.slang — ISO 21496-1 Adaptive Display Rendering + Synchronized Lightroom HDR Zone & Clipping Overlays.
// Interpolates smoothly between the photo's matched SDR and HDR linear renditions according to live display EDR headroom,
// supports instant `Preview SDR` soft-proofing, and composites HDR stop-zone false-color + shadow/highlight clipping overlays.
// Canonical bindings: buffer(0) Uniform, texture(0) HdrLinearIn, texture(1) SdrLinearIn, texture(2) WTexture2D<float4> Out.

#include "common/spectral_math.slang"

static const uint kOverlayHdrZones       = 1u << 0u;
static const uint kOverlayShadowClip     = 1u << 1u;
static const uint kOverlayHighlightClip  = 1u << 2u;

struct HdrPreviewCompositeParams {
    uint  width;
    uint  height;
    uint  overlay_flags;          // bit0 = HDR zones, bit1 = shadow clip, bit2 = highlight/HDR clip
    uint  flags;                  // bit0 = preview_sdr, bit1 = encode_srgb, bit2 = is_hdr_mode
    float target_headroom_stops;  // Photo target headroom in EV (e.g. 3.0)
    float display_headroom_stops; // Active screen live EDR headroom in EV (0.0 for SDR monitor)
    float sdr_trim_gain;          // Linear gain for SDR rendition trim (2^sdr_trim_ev)
    float sdr_rolloff;            // [0..1] SDR companion highlight rolloff knee adjuster
};

[[vk::binding(0, 0)]] ConstantBuffer<HdrPreviewCompositeParams> gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                         gHdrIn;
[[vk::binding(2, 0)]] Texture2D<float4>                         gSdrIn;
[[vk::binding(3, 0)]] [format("rgba16f")] WTexture2D<float4>    gOut;

float3 applySdrCompanionAdjust(float3 sdr, float trimGain, float rolloff)
{
    float3 c = max(sdr, float3(0.0f)) * max(trimGain, 0.1f);
    // rolloff in [0..1]: 0.5 is neutral; higher softens highlight roll-off toward 1.0, lower keeps crisper highlights.
    float knee = lerp(0.95f, 0.62f, clamp(rolloff, 0.0f, 1.0f));
    float room = max(1.0f - knee, 0.02f);
    for (int ch = 0; ch < 3; ++ch) {
        if (c[ch] > knee) {
            float t = (c[ch] - knee) / room;
            c[ch] = knee + room * stableGenPower(t, 2.2f);
        }
    }
    return clamp(c, float3(0.0f), float3(1.0f));
}

[shader("compute")]
[numthreads(16, 16, 1)]
void hdrPreviewComposite(uint3 tid : SV_DispatchThreadID)
{
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;

    int3 coord = int3(int(tid.x), int(tid.y), 0);
    float4 hdrPx = gHdrIn.Load(coord);
    float4 sdrPx = gSdrIn.Load(coord);

    bool previewSdr = (gParams.flags & 1u) != 0u;
    bool encodeSrgb = (gParams.flags & 2u) != 0u;
    bool isHdrMode  = (gParams.flags & 4u) != 0u;

    float3 sdr = applySdrCompanionAdjust(sdrPx.xyz, gParams.sdr_trim_gain, gParams.sdr_rolloff);
    float3 hdr = max(hdrPx.xyz, float3(0.0f));

    float targetStops  = max(gParams.target_headroom_stops, 0.0f);
    float displayStops = max(gParams.display_headroom_stops, 0.0f);

    float3 outRgb;
    if (!isHdrMode || previewSdr || targetStops <= 1e-4f || displayStops <= 1e-4f) {
        outRgb = sdr;
    } else {
        // Exact ISO 21496-1 adaptive gain-map weight: w = clamp(H_display / H_alternate, 0, 1)
        float w = clamp(displayStops / max(targetStops, 1e-4f), 0.0f, 1.0f);
        if (w >= 0.9999f) {
            outRgb = hdr;
        } else {
            const float eps = 1.0f / 64.0f; // ISO 21496-1 standard offset k = 1/64
            float3 ratio = (hdr + float3(eps)) / (sdr + float3(eps));
            outRgb = (sdr + float3(eps)) * pow(max(ratio, float3(1e-5f)), float3(w)) - float3(eps);
            outRgb = max(outRgb, float3(0.0f));
        }
    }

    // Measure canonical HDR peak for overlays BEFORE adaptation so zone colors always show true edit stops!
    float3 inspectRgb = isHdrMode ? hdr : sdr;
    float peakVal = max(inspectRgb.x, max(inspectRgb.y, inspectRgb.z));
    float minVal  = min(inspectRgb.x, min(inspectRgb.y, inspectRgb.z));

    // Synchronized Lightroom HDR Zone Overlay (matches histogram +1/+2/+3/+4 zone bar colors!)
    if ((gParams.overlay_flags & kOverlayHdrZones) != 0u && isHdrMode && peakVal > 1.002f) {
        float stops = log2(peakVal);
        float3 zoneColor;
        if (stops < 1.0f) {
            zoneColor = float3(0.05f, 0.78f, 0.88f); // +0..+1 EV: Cyan
        } else if (stops < 2.0f) {
            zoneColor = float3(0.18f, 0.85f, 0.35f); // +1..+2 EV: Green
        } else if (stops < 3.0f) {
            zoneColor = float3(0.95f, 0.72f, 0.08f); // +2..+3 EV: Amber / Yellow
        } else if (stops < 4.0f) {
            zoneColor = float3(0.96f, 0.28f, 0.14f); // +3..+4 EV: Orange-Red
        } else {
            zoneColor = float3(0.92f, 0.14f, 0.72f); // > +4 EV: Magenta
        }

        // Diagonal stripe pattern when pixel exceeds active screen's live EDR headroom!
        bool exceedsDisplay = (stops > displayStops + 0.02f);
        float blendAmt = 0.72f;
        if (exceedsDisplay) {
            uint stripe = ((tid.x + tid.y) >> 2u) & 1u;
            zoneColor = (stripe == 0u) ? float3(1.0f, 0.12f, 0.55f) : (zoneColor * 0.45f);
            blendAmt = 0.85f;
        }
        // Composite cleanly in SDR luminance [0..1] so overlays stay readable without blinding glare
        outRgb = lerp(min(outRgb, float3(1.0f)), zoneColor, blendAmt);
    }

    // Classic Lightroom Shadow Clipping Overlay (blue tint on crushed blacks <= 0.0005)
    if ((gParams.overlay_flags & kOverlayShadowClip) != 0u && minVal <= 0.0005f) {
        outRgb = lerp(min(outRgb, float3(1.0f)), float3(0.10f, 0.32f, 1.0f), 0.82f);
    }

    // Classic Lightroom Highlight / HDR Clipping Overlay (red tint on clipped highlights)
    if ((gParams.overlay_flags & kOverlayHighlightClip) != 0u) {
        float clipThresh = isHdrMode
            ? min(exp2(targetStops) * 0.985f, (displayStops > 0.01f ? exp2(displayStops) * 1.005f : 1.005f))
            : 0.996f;
        if (peakVal >= clipThresh) {
            outRgb = lerp(min(outRgb, float3(1.0f)), float3(1.0f, 0.12f, 0.10f), 0.82f);
        }
    }

    if (encodeSrgb) {
        outRgb = linearToSRGB(clamp(outRgb, float3(0.0f), float3(1.0f)));
    }

    gOut.Store(tid.xy, float4(outRgb, hdrPx.w));
}
