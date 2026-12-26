// UpstreamExpose.slang — Linear Rec.2020 scene -> AP0-D65 luminance-preserving walk
// -> 3x97x97 positive-spectrum max-entropy ExposureLUT -> RGBA32Float ExposureField.
// Supports `sample_stride > 1` box-averaging so the global halation base can be exposed directly
// at bounded <= 1024 px resolution (~10 MB VRAM even for 120 MP inputs, never allocating full-res!).
// Canonical bindings: buffer(0) Uniform, texture(0) SceneLinear, texture(1) ExposureLUT3D, texture(2) WTexture2D<float4>.
//
// Built twice from this one file (see manifest.json):
//   upstream_expose       entry upstreamExpose      the stage as it always was.
//   upstream_expose_leak  entry upstreamExposeLeak  (FILM_LIGHT_LEAK) the same stage plus a light leak,
//                         whose resolved block rides at the end of the uniform. Only dispatched when a
//                         leak is set, so renders without one run the first pipeline and cost nothing extra.

#include "common/spectral_math.slang"

struct UpstreamExposeParams {
    uint  width;
    uint  height;
    uint  lut_grid_n;     // 97
    int   roi_offset_x;
    int   roi_offset_y;
    uint  scene_width;
    uint  scene_height;
    float exposure_gain;  // 2^exposure_ev
    uint  sample_stride;  // 1 = 1:1 exact load; >1 = exact box average over stride x stride block (global halo base)
    float wb_r;           // Optional linear Rec.2020 WB multipliers (0 => 1.0 neutral)
    float wb_g;
    float wb_b;
    float camera_preflash;// Uniform additive pre-emulsion preflash relative to mid-grey (0..0.25)
    float hdr_headroom;   // Declared scene headroom linear multiple (> 1 enables HDR highlight compression)
    float hdr_range;      // Fraction of headroom stops kept [0..1]
    float hdr_rolloff;    // Highlight rolloff strength [0..2]
    float4 gate_rect;     // Camera aperture gate in full-frame pixels: (left, top, right, bottom)
    float4 gate_geom;     // x = gate shadow radius px (<0 disables gate), y = gate corner radius px, z = scene_tone_key (stops), w = gate tooth px (> 0: a movie camera's aperture plate)
    float4 scene_creative;// x = highlights [-1..1], y = shadows [-1..1], z = saturation offset (sat=1+z), w = vibrance [-1..1]
    uint   lut_albedo_slices; // <= 1 => legacy 2D 3xNxN LUT; >= 3 => RPR3 3D relative-ceiling LUT (depth = 3 * slices)
    uint   input_domain_mode; // 0 = Rec.2020 -> AP0-D65 (Tier 1A); 1 = Camera-Linear direct; 2 = Rec.2020 -> Camera-Linear (Tier 1B)
    float  lut_ceil_soft_band;// C1 soft-min half-width around y / ceiling == 1 (0 => default 0.16)
    float  lut_pad0;
    float4 luma_weights;      // xyz = input luminance weights (0 => Rec.2020 default)
    float4 rec2020_to_cam_r0; // xyz = row 0 of M_cam^-1 (mode 2), w = cam_luma_weights.x
    float4 rec2020_to_cam_r1; // xyz = row 1 of M_cam^-1 (mode 2), w = cam_luma_weights.y
    float4 rec2020_to_cam_r2; // xyz = row 2 of M_cam^-1 (mode 2), w = cam_luma_weights.z
#ifdef FILM_LIGHT_LEAK
    // The resolved leak, in the layout of ff_light_leak_t (film_capi.h): 27 float4, 432 bytes.
    float4 leak_weights;      // Each record's exposure where the leak is brightest: R, G, B, (donor, unused here)
    float4 leak_depths;       // Optical depth from the back per record; negative where nothing reaches it
    float4 leak_frame;        // Frame width mm, height mm, (mm per pixel, unused here), support refractive index
    float4 leak_gap;          // Side (0 top, 1 right, 2 bottom, 3 left), centre mm, half opening mm, distance mm
    uint4  leak_mode;         // Source (0 back, 1 front, 2 lips), film runs horizontally (1/0), stripe count
    float4 leak_lips;         // This frame's start along the roll mm, spread mm, first stripe's turn
    float4 leak_legendre[8];  // 16 Gauss-Legendre (node, weight) pairs, two pairs per element
    float4 leak_stripes[12];  // Up to 48 stripe positions along the roll, mm from frame 1's leading edge
    float4 leak_window;       // The input's rect on the frame as fractions (left, top, width, height); 0 => whole
#endif
};

[[vk::binding(0, 0)]] ConstantBuffer<UpstreamExposeParams>   gParams;
[[vk::binding(1, 0)]] Texture2D<float4>                      gSceneIn;
[[vk::binding(2, 0)]] Texture3D<float4>                      gExposureLut;
[[vk::binding(3, 0)]] [format("rgba16f")] WTexture2D<float4> gExposureOut;

#ifdef FILM_LIGHT_LEAK
// Light leak: light that reaches the film by a path other than the lens (a gap behind or in front of the
// film, or a 135 cassette's lips). The model and its CPU reference are LightLeak.swift in FotufilmCore
// (`LightLeak.exposure`); the host resolves stock, light and frame into the block above
// (`LightLeak.metalParameters`), and the functions below are that reference evaluated per pixel.
//
// Why it is added here. This stage turns the scene light that the lens stage has already filtered,
// diffused, vignetted and veiled into per-layer film exposure. Adding the leak to that result means:
//   - it never feeds the lens: filter, diffusion, vignetting and veiling glare are measured on the scene
//     texture before this stage, and the scene shaping below (white balance, highlight range, tone,
//     saturation) and exposure_gain only touch the scene term;
//   - it is in the exposure before anything the emulsion does to light: the same buffer feeds the MTF blur,
//     the halation pyramid (the strided path below builds its base), DIR couplers, the characteristic
//     curves and grain, so the leak halates, spreads and develops exactly like image light.
// The camera gate does not mask it: the gate shadows light that came through the lens.
//
// Units. The block's weights are record exposures in the model's units, where 1 is the exposure of
// metered mid-grey. This stage's output uses the same unit: an 18 % grey scene at exposure_gain 1 exposes
// each layer at 1 (the exposure table is normalised to the working white), which is log10 H = 0 on the
// characteristic curves. So the leak is added as it comes, factor 1, and is not multiplied by
// exposure_gain: the camera's exposure control does not reach it.
//
// Position. The field is a function of the pixel's place on the whole frame in millimetres, taken from the
// pixel's normalised whole-frame position and the block's frame size. A tile, a region and the whole frame
// therefore lay down identical values, and a reduced-size render of the same frame sees the same field. An
// input that is only part of the frame (a zoomed-in view) is placed on it by the block's window.
//
// Records. R, G, B of the block are this stage's three layers. A monochrome stock's single layer is the
// first record (the model resolves a monochrome stock's three records alike). Reversal stocks need nothing
// special: more exposure is less density on their curve. The donor record (4th weight) has no counterpart:
// this engine exposes three layers and has no donor capture layer for the leak to reach.

static const float kLeakGelatinIndex = 1.53f;

// Unpolarised Fresnel reflectance from index n1 into n2 at incidence cosine; 1 past the critical angle.
float leakFresnel(float cosIncidence, float n1, float n2)
{
    float ci = clamp(cosIncidence, 0.0f, 1.0f);
    float ratio = n1 / n2;
    float st2 = ratio * ratio * (1.0f - ci * ci);
    if (st2 >= 1.0f) return 1.0f;
    float ct = sqrt(1.0f - st2);
    float rs = (n1 * ci - n2 * ct) / (n1 * ci + n2 * ct);
    float rp = (n1 * ct - n2 * ci) / (n1 * ct + n2 * ci);
    return (rs * rs + rp * rp) * 0.5f;
}

// Back leak: what the rear surface admits, then each record's path lengthened by the refracted angle.
float3 leakBackReach(float cosIncidence)
{
    float index = gParams.leak_frame.w;
    float3 depths = gParams.leak_depths.xyz;
    float ci = clamp(cosIncidence, 0.0f, 1.0f);
    float admitted = 1.0f - leakFresnel(ci, 1.0f, index);
    float refracted = sqrt(1.0f - (1.0f - ci * ci) / (index * index));
    float3 reach = admitted * exp(-max(depths, float3(0.0f)) / refracted);
    return select(depths < float3(0.0f), float3(0.0f), reach);
}

// Front leak: what the emulsion admits relative to the near-normal image light.
float leakFrontReach(float cosIncidence)
{
    return (1.0f - leakFresnel(cosIncidence, 1.0f, kLeakGelatinIndex))
         / (1.0f - leakFresnel(1.0f, 1.0f, kLeakGelatinIndex));
}

// An isotropic slit `distance` off the film, `depth` in from its edge and `lateral` along it from its
// centre, each ray weighted by its reach; relative to the bare irradiance at the edge in front of the
// slit's centre. With u = rho tan(phi) along the slit: E = h / rho^2 * integral cos(phi) reach dphi.
float3 leakSlit(float depth, float lateral, float halfOpening, float distance, bool back)
{
    float h = max(distance, 1.0e-4f);
    float a = max(halfOpening, 1.0e-4f);
    float rho2 = depth * depth + h * h;
    float rho = sqrt(rho2);
    float lower = atan((-a - lateral) / rho);
    float upper = atan((a - lateral) / rho);
    float middle = (upper + lower) * 0.5f;
    float halfSpan = (upper - lower) * 0.5f;
    float3 sum = float3(0.0f);
    for (uint i = 0u; i < 16u; ++i) {
        float4 pair = gParams.leak_legendre[i >> 1u];
        float2 node = ((i & 1u) != 0u) ? pair.zw : pair.xy;
        float c = cos(middle + halfSpan * node.x);
        float ci = h / rho * c;
        float3 reach = back ? leakBackReach(ci) : float3(leakFrontReach(ci));
        sum += node.y * c * reach;
    }
    float edge = 2.0f * a / (h * sqrt(h * h + a * a));
    return h / rho2 * halfSpan * sum / edge;
}

// The pixel's whole-frame position in pixels (centres at integer + 0.5): its own for the 1:1 path, its
// block's centre for the strided halation base. The halation base is a low-pass copy of the frame that is
// blurred far beyond one of its blocks, so the leak is taken once per block rather than averaged over it.
float2 leakFramePx(uint3 tid)
{
    uint stride = max(gParams.sample_stride, 1u);
    float2 origin = float2(float(int(tid.x * stride) + gParams.roi_offset_x),
                           float(int(tid.y * stride) + gParams.roi_offset_y));
    return origin + float2(0.5f * float(stride));
}

// Millimetres on the frame. Positions outside the input (tile aprons) repeat its edge, as the scene does.
// An input that is only part of the frame is placed on it by the window; past the frame its edge repeats.
float2 leakFrameMM(float2 framePx)
{
    float2 size = float2(float(gParams.scene_width), float(gParams.scene_height));
    float2 uv = clamp(framePx, float2(0.5f), size - float2(0.5f)) / size;
    float4 window = gParams.leak_window;
    if (window.z > 0.0f && window.w > 0.0f) {
        uv = clamp(window.xy + uv * window.zw, float2(0.0f), float2(1.0f));
    }
    return uv * gParams.leak_frame.xy;
}

// A camera gap (sources 0 back, 1 front): the slit by the frame edge `gap.x`.
float3 leakGapExposure(float2 mm)
{
    uint side = uint(gParams.leak_gap.x);
    float depth = mm.x;                         // 3: left
    float lateral = mm.y - gParams.leak_gap.y;
    if (side == 0u)      { depth = mm.y;                        lateral = mm.x - gParams.leak_gap.y; }
    else if (side == 1u) { depth = gParams.leak_frame.x - mm.x; lateral = mm.y - gParams.leak_gap.y; }
    else if (side == 2u) { depth = gParams.leak_frame.y - mm.y; lateral = mm.x - gParams.leak_gap.y; }
    return leakSlit(depth, lateral, gParams.leak_gap.z, gParams.leak_gap.w, gParams.leak_mode.x == 0u);
}

// Cassette lips (source 2): a stripe across the film on each turn of the wound roll. The outer turn takes
// the light through its base; each turn beneath takes what crossed the turns above it.
float3 leakLipsExposure(float along)
{
    float spread = gParams.leak_lips.y;
    float3 depths = gParams.leak_depths.xyz;
    float3 exposure = float3(0.0f);
    uint count = min(gParams.leak_mode.z, 48u);
    for (uint k = 0u; k < count; ++k) {
        float4 quad = gParams.leak_stripes[k >> 2u];
        uint lane = k & 3u;
        float stripe = (lane == 0u) ? quad.x : ((lane == 1u) ? quad.y : ((lane == 2u) ? quad.z : quad.w));
        float offset = along - (stripe - gParams.leak_lips.x);
        if (abs(offset) >= 20.0f * spread) continue;
        float turn = gParams.leak_lips.z + float(k);
        float3 above = select(depths < float3(0.0f), float3(0.0f), exp(-turn * max(depths, float3(0.0f))));
        exposure += above * leakSlit(abs(offset), 0.0f, 1000.0f, spread, true);
    }
    return exposure;
}

// The lips' field depends only on the position along the roll, which a 16 x 16 group shares along one of
// its axes, so one row (or column) of the group evaluates it and the rest read it back.
groupshared float3 sLeakLips[16];

// The leak's exposure on the three records for this thread. Every thread of the group must call it (it
// holds a group barrier), so it runs before the bounds check.
float3 lightLeakExposure(uint3 tid, uint3 gtid)
{
    float2 mm = leakFrameMM(leakFramePx(tid));
    bool lips = (gParams.leak_mode.x == 2u);
    bool alongX = (gParams.leak_mode.y != 0u);
    uint lane = alongX ? gtid.x : gtid.y;
    if (lips && (alongX ? gtid.y : gtid.x) == 0u) {
        sLeakLips[lane] = leakLipsExposure(alongX ? mm.x : mm.y);
    }
    GroupMemoryBarrierWithGroupSync();
    float3 field = lips ? sLeakLips[lane] : leakGapExposure(mm);
    return max(gParams.leak_weights.xyz, float3(0.0f)) * field;
}

[shader("compute")]
[numthreads(16, 16, 1)]
void upstreamExposeLeak(uint3 tid : SV_DispatchThreadID, uint3 gtid : SV_GroupThreadID)
#else
[shader("compute")]
[numthreads(16, 16, 1)]
void upstreamExpose(uint3 tid : SV_DispatchThreadID)
#endif
{
#ifdef FILM_LIGHT_LEAK
    float3 leakE = lightLeakExposure(tid, gtid); // Added to every store below, gate or no gate
#endif
    if (tid.x >= gParams.width || tid.y >= gParams.height) return;

    float3 rec2020 = float3(0.0f);
    float gatePass = 1.0f;
    float preflashGate = 1.0f;
    uint stride = max(gParams.sample_stride, 1u);
    if (stride == 1u) {
        int gx = int(tid.x) + gParams.roi_offset_x;
        int gy = int(tid.y) + gParams.roi_offset_y;
        gatePass = evalGateTransmission(float(gx), float(gy), gParams.gate_rect, gParams.gate_geom.x, gParams.gate_geom.y, gParams.gate_geom.w);
#ifdef FILM_LIGHT_LEAK
        if (gatePass <= 0.0f) {
            gExposureOut.Store(tid.xy, float4(min(leakE, float3(65000.0f)), 1.0f));
            return;
        }
#else
        if (gatePass <= 0.0f) {
            gExposureOut.Store(tid.xy, float4(0.0f, 0.0f, 0.0f, 1.0f));
            return;
        }
#endif
        preflashGate = gatePass;
        int sx = clamp(gx, 0, int(gParams.scene_width) - 1);
        int sy = clamp(gy, 0, int(gParams.scene_height) - 1);
        rec2020 = gSceneIn.Load(int3(sx, sy, 0)).xyz;
    } else {
        int bx0 = int(tid.x * stride) + gParams.roi_offset_x;
        int by0 = int(tid.y * stride) + gParams.roi_offset_y;
        float3 sum = float3(0.0f);
        float gateSum = 0.0f;
        float cnt = 0.0f;
        for (uint dy = 0u; dy < stride; ++dy) {
            int gy = by0 + int(dy);
            int sy = clamp(gy, 0, int(gParams.scene_height) - 1);
            for (uint dx = 0u; dx < stride; ++dx) {
                int gx = bx0 + int(dx);
                int sx = clamp(gx, 0, int(gParams.scene_width) - 1);
                float gp = evalGateTransmission(float(gx), float(gy), gParams.gate_rect, gParams.gate_geom.x, gParams.gate_geom.y, gParams.gate_geom.w);
                sum += max(gSceneIn.Load(int3(sx, sy, 0)).xyz, float3(0.0f)) * gp;
                gateSum += gp;
                cnt += 1.0f;
            }
        }
#ifdef FILM_LIGHT_LEAK
        if (gateSum <= 0.0f) {
            gExposureOut.Store(tid.xy, float4(min(leakE, float3(65000.0f)), 1.0f));
            return;
        }
#else
        if (gateSum <= 0.0f) {
            gExposureOut.Store(tid.xy, float4(0.0f, 0.0f, 0.0f, 1.0f));
            return;
        }
#endif
        rec2020 = sum / max(cnt, 1.0f);
        preflashGate = gateSum / max(cnt, 1.0f);
    }

    // 1. Continuous scene-referred HDR highlight range compression (HDRHighlightRange):
    // Compresses stops above knee=0.75 via s' = s / (1 + c * s) so declared peak lands on H^range.
    // Smooth and C1-continuous all the way to range = 1.0 (c = 0 => exact identity).
    float keptHeadroom = 1.0f;
    if (gParams.hdr_headroom > 1.0f) {
        const float kKnee = 0.75f;
        float rClamp = clamp(gParams.hdr_range, 0.0f, 1.0f);
        keptHeadroom = exp2(rClamp * log2(gParams.hdr_headroom));
        float fullStops = log2(gParams.hdr_headroom / kKnee);
        float keptStops = log2(keptHeadroom / kKnee);
        float curvature = (fullStops > keptStops && keptStops > 0.0f)
            ? ((fullStops - keptStops) / (fullStops * keptStops))
            : 0.0f;
        float srcPeak = max(rec2020.x, max(rec2020.y, rec2020.z));
        if (curvature > 0.0f && srcPeak > kKnee) {
            float over = log2(srcPeak / kKnee);
            float rangeEv = over / (1.0f + curvature * over) - over;
            rec2020 *= exp2(rangeEv);
        }
    }

    // 2. White balance adaptation (before creative tone/chroma so grey cards stay neutral)
    float3 wb = float3(
        (gParams.wb_r > 0.0f) ? gParams.wb_r : 1.0f,
        (gParams.wb_g > 0.0f) ? gParams.wb_g : 1.0f,
        (gParams.wb_b > 0.0f) ? gParams.wb_b : 1.0f
    );
    rec2020 *= wb;

    // 3. Pre-emulsion creative scene shaping (matches Exposure.h creative_exposure):
    // +/-3 EV smoothstep highlight/shadow masks over +/-6 stops around 18% mid-grey,
    // plus HDR roll-off highlight hold and pre-emulsion saturation/vibrance.
    float effHighlights = gParams.scene_creative.x;
    if (keptHeadroom > 1.0f && gParams.hdr_rolloff > 0.0f) {
        const float kDiffuseWhiteStops = 2.4739312f; // log2(1 / 0.18)
        float topStops = kDiffuseWhiteStops + log2(keptHeadroom);
        float tTop = clamp(topStops / 6.0f, 0.0f, 1.0f);
        float maskTop = tTop * tTop * (3.0f - 2.0f * tTop);
        float excess = max(log2(keptHeadroom), 0.0f);
        float hdrHold = -min(1.0f, excess / max(3.0f * maskTop, 1e-3f));
        effHighlights = clamp(effHighlights + clamp(gParams.hdr_rolloff, 0.0f, 2.0f) * hdrHold, -1.0f, 1.0f);
    }
    float3 lumaW = (gParams.luma_weights.x + gParams.luma_weights.y + gParams.luma_weights.z > 1e-5f)
        ? gParams.luma_weights.xyz
        : float3(0.2627002120f, 0.6779980715f, 0.0593017165f);
    float effShadows = gParams.scene_creative.y;
    float toneEv = 0.0f;
    if (abs(effHighlights) > 1e-5f || abs(effShadows) > 1e-5f) {
        float metered = dot(rec2020, lumaW)
                      * gParams.exposure_gain * (1.0f / 0.18f);
        float shadowMetered = sceneShadowMeter(rec2020, lumaW)
                            * gParams.exposure_gain * (1.0f / 0.18f);
        float stops = log2(max(metered, 1e-6f)) - gParams.gate_geom.z;
        float shadowStops = log2(max(shadowMetered, 1e-6f)) - gParams.gate_geom.z;
        float hi = clamp(stops * (1.0f / 6.0f), 0.0f, 1.0f);
        float lo = clamp(-shadowStops * (1.0f / 6.0f), 0.0f, 1.0f);
        float hiMask = hi * hi * (3.0f - 2.0f * hi);
        float loMask = lo * lo * (3.0f - 2.0f * lo);
        toneEv = 3.0f * (effHighlights * hiMask + effShadows * loMask);
        rec2020 *= exp2(toneEv);
    }
    float satOffset = gParams.scene_creative.z;
    float vib = gParams.scene_creative.w;
    if (abs(satOffset) > 1e-5f || abs(vib) > 1e-5f) {
        float luma = dot(rec2020, lumaW);
        float peakC = max(rec2020.x, max(rec2020.y, rec2020.z));
        float minC  = min(rec2020.x, min(rec2020.y, rec2020.z));
        float colourfulness = clamp((peakC - minC) / max(peakC, 1e-6f), 0.0f, 1.0f);
        float chroma = max(1.0f + satOffset, 0.0f) * (1.0f + vib * (1.0f - colourfulness));
        rec2020 = float3(luma) + chroma * (rec2020 - float3(luma));
    }

    float preflash = max(gParams.camera_preflash, 0.0f) * preflashGate;
    float y = dot(rec2020, lumaW);
    if (y <= 0.0f) {
#ifdef FILM_LIGHT_LEAK
        gExposureOut.Store(tid.xy, float4(min(float3(preflash) + leakE, float3(65000.0f)), 1.0f));
#else
        gExposureOut.Store(tid.xy, float4(preflash, preflash, preflash, 1.0f));
#endif
        return;
    }

    float3 d;
    float yLut = y;
    if (gParams.input_domain_mode == 0u) {
        d = rec2020ToAP0D65(rec2020);
    } else if (gParams.input_domain_mode == 1u) {
        d = rec2020;
    } else {
        d = float3(
            dot(gParams.rec2020_to_cam_r0.xyz, rec2020),
            dot(gParams.rec2020_to_cam_r1.xyz, rec2020),
            dot(gParams.rec2020_to_cam_r2.xyz, rec2020)
        );
        float3 camLumaW = float3(gParams.rec2020_to_cam_r0.w, gParams.rec2020_to_cam_r1.w, gParams.rec2020_to_cam_r2.w);
        yLut = dot(d, camLumaW);
        if (yLut <= 0.0f) {
#ifdef FILM_LIGHT_LEAK
            gExposureOut.Store(tid.xy, float4(min(float3(preflash) + leakE, float3(65000.0f)), 1.0f));
#else
            gExposureOut.Store(tid.xy, float4(preflash, preflash, preflash, 1.0f));
#endif
            return;
        }
    }
    bool outside = (d.x < 0.0f || d.y < 0.0f || d.z < 0.0f);
    float3 w = d;
    if (outside) {
        float tr = (d.x < 0.0f) ? (yLut / (yLut - d.x)) : 1.0f;
        float tg = (d.y < 0.0f) ? (yLut / (yLut - d.y)) : 1.0f;
        float tb = (d.z < 0.0f) ? (yLut / (yLut - d.z)) : 1.0f;
        float sWalk = min(tr, min(tg, tb));
        w = max(float3(yLut) + sWalk * (d - float3(yLut)), float3(0.0f));
    }

    float radiance = max(w.x, max(w.y, w.z));
    if (radiance <= 1e-12f) {
#ifdef FILM_LIGHT_LEAK
        gExposureOut.Store(tid.xy, float4(min(float3(preflash) + leakE, float3(65000.0f)), 1.0f));
#else
        gExposureOut.Store(tid.xy, float4(preflash, preflash, preflash, 1.0f));
#endif
        return;
    }

    float3 domUnit = w / radiance;
    // The table's brightness axis asks what the light is: a surface, or a source brighter than any
    // surface of its colour can be. That is a fact about the scene, so it is read at the luminance the
    // scene had before Highlights and Shadows; those, like exposure_gain, only scale the exposure.
    float yScene = yLut * exp2(-toneEv);
    float3 unitExp;
    if (gParams.lut_albedo_slices >= 3u) {
        float softBand = (gParams.lut_ceil_soft_band > 1e-5f) ? gParams.lut_ceil_soft_band : 0.16f;
        unitExp = sampleExposureLUT3D(gExposureLut, domUnit, yScene, int(gParams.lut_grid_n),
                                      int(gParams.lut_albedo_slices), softBand);
    } else {
        unitExp = sampleExposureLUT3x97(gExposureLut, domUnit, int(gParams.lut_grid_n));
    }
    float scale = (radiance * gParams.exposure_gain) / 0.18f;
    float3 exposed = unitExp * (scale * gatePass) + float3(preflash);
#ifdef FILM_LIGHT_LEAK
    exposed += leakE;
#endif
    gExposureOut.Store(tid.xy, float4(clamp(exposed, float3(0.0f), float3(65000.0f)), 1.0f));
}
