// Single-source Emscripten WASM entrypoint for the Vogel GPU Film Simulation Engine.
// Links the exact C++ FilmCAPI -> FilmSession -> FilmGraph -> FilmCompute (WebGPU) + FilmAssets
// stack used on macOS, iOS, and DaVinci Resolve OFX — zero duplicated film science in JS.

#if defined(__EMSCRIPTEN__)

#include "film/assets/pack_loader.hpp"
#include "film/capi/film_capi.h"

#include <emscripten/emscripten.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <memory>
#include <string>
#include <string_view>
#include <vector>

namespace {

std::string g_wasm_error;

EM_JS(void, vogel_js_get_gpu_error, (char* outPtr, int maxLen), {
    const msg = (Module._vogelGpu && Module._vogelGpu.lastError) ? String(Module._vogelGpu.lastError) : "";
    stringToUTF8(msg, outPtr, maxLen);
});

EM_JS(void, vogel_js_clear_gpu_error, (), {
    if (Module._vogelGpu) Module._vogelGpu.lastError = "";
});

EM_JS(int, vogel_wasm_upload_tex_2d, (uint32_t id, uint32_t dataPtr, uint32_t bytesPerRow,
                                      uint32_t w, uint32_t h), {
    const g = Module._vogelGpu;
    const rec = g && g.textures && g.textures.get(id);
    if (!rec || !g.device) return 0;
    try {
        const total = bytesPerRow * h;
        g.device.queue.writeTexture(
            { texture: rec.tex },
            HEAPU8.subarray(dataPtr, dataPtr + total),
            { bytesPerRow, rowsPerImage: h },
            [w, h, 1]
        );
        return 1;
    } catch (e) {
        g.lastError = "vogel_wasm_upload_tex_2d failed: " + (e && e.message ? e.message : String(e));
        return 0;
    }
});

void captureError(const char* fallback) {
    char gpuErr[1024] = {};
    vogel_js_get_gpu_error(gpuErr, static_cast<int>(sizeof(gpuErr)));
    const char* capiErr = ff_last_error_message();
    if (gpuErr[0] != '\0' && capiErr && capiErr[0] != '\0') {
        g_wasm_error = std::string(capiErr) + " (" + gpuErr + ")";
    } else if (gpuErr[0] != '\0') {
        g_wasm_error = gpuErr;
    } else if (capiErr && capiErr[0] != '\0') {
        g_wasm_error = capiErr;
    } else {
        g_wasm_error = fallback ? fallback : "Unknown Vogel WebGPU error";
    }
}

// IEEE-754 float32 -> float16 (round-to-nearest-even, clamped safely to finite half range).
inline uint16_t float32ToFloat16(float value) noexcept {
    if (!std::isfinite(value)) return 0u;
    const float clamped = std::clamp(value, -65504.0f, 65504.0f);
    uint32_t bits = 0u;
    std::memcpy(&bits, &clamped, sizeof(bits));
    const uint32_t sign = (bits >> 16u) & 0x8000u;
    int32_t exp = static_cast<int32_t>((bits >> 23u) & 0xFFu) - 127 + 15;
    uint32_t mant = bits & 0x007FFFFFu;
    if (exp <= 0) {
        if (exp < -10) return static_cast<uint16_t>(sign);
        mant |= 0x00800000u;
        const uint32_t shift = static_cast<uint32_t>(14 - exp);
        uint32_t half = mant >> shift;
        if ((mant >> (shift - 1u)) & 1u) half += 1u;
        return static_cast<uint16_t>(sign | half);
    }
    if (exp >= 31) {
        return static_cast<uint16_t>(sign | 0x7BFFu);
    }
    uint32_t rounded = (mant + 0x00001000u) >> 13u;
    if (rounded >= 0x400u) {
        rounded = 0u;
        exp += 1;
        if (exp >= 31) return static_cast<uint16_t>(sign | 0x7BFFu);
    }
    return static_cast<uint16_t>(sign | (static_cast<uint32_t>(exp) << 10u) | rounded);
}

inline float float16ToFloat32(uint16_t h) noexcept {
    const uint32_t s = (static_cast<uint32_t>(h) & 0x8000u) >> 15u;
    const uint32_t e = (static_cast<uint32_t>(h) & 0x7C00u) >> 10u;
    const uint32_t f = static_cast<uint32_t>(h) & 0x03FFu;
    if (e == 0u) {
        const float v = std::ldexp(static_cast<float>(f), -24);
        return s ? -v : v;
    }
    if (e == 31u) return 0.0f;
    const float v = std::ldexp(1.0f + static_cast<float>(f) / 1024.0f, static_cast<int>(e) - 15);
    return s ? -v : v;
}

const std::array<float, 256>& srgbLut() noexcept {
    static const std::array<float, 256> lut = []() {
        std::array<float, 256> t{};
        for (int i = 0; i < 256; ++i) {
            const float x = static_cast<float>(i) / 255.0f;
            t[static_cast<size_t>(i)] = (x <= 0.04045f)
                ? (x / 12.92f)
                : std::pow((x + 0.055f) / 1.055f, 2.4f);
        }
        return t;
    }();
    return lut;
}

// Flat double-slot indices shared with web/src/vogel-webgpu-developer.js (zero struct-alignment risk).
enum ParamSlot : uint32_t {
    SLOT_MEDIUM = 0,
    SLOT_EXPOSURE_EV = 1,
    SLOT_PUSH_PULL_STOPS = 2,
    SLOT_ENABLE_MTF = 3,
    SLOT_ENABLE_HALATION = 4,
    SLOT_ENABLE_DIR = 5,
    SLOT_ENABLE_GRAIN = 6,
    SLOT_BLEACH_BYPASS = 7,
    SLOT_FRAME_SEED = 8,
    SLOT_PRINT_EXPOSURE_EV = 9,
    SLOT_PRINTER_LIGHTS_R = 10,
    SLOT_PRINTER_LIGHTS_G = 11,
    SLOT_PRINTER_LIGHTS_B = 12,
    SLOT_DICHROIC_C = 13,
    SLOT_DICHROIC_M = 14,
    SLOT_DICHROIC_Y = 15,
    SLOT_DIGITAL_PAPER_GRADE = 16,
    SLOT_AUTO_EXPOSE = 17,
    SLOT_ENABLE_OUTPUT_GRADE = 18,
    SLOT_GRADE_CONTRAST = 19,
    SLOT_GRADE_SATURATION = 20,
    SLOT_DISPLAY_GAMUT = 21,
    SLOT_DISPLAY_TRANSFER = 22,
    SLOT_DISPLAY_DITHER_BITS = 23,
    SLOT_GATE_WIDTH_MM = 24,
    SLOT_GATE_HEIGHT_MM = 25,
    SLOT_WB_R = 26,
    SLOT_WB_G = 27,
    SLOT_WB_B = 28,
    SLOT_GRAIN_SCALE = 29,
    SLOT_HALATION_SCALE = 30,
    SLOT_DIR_SCALE = 31,
    SLOT_DIGITAL_REF_STYLE = 32,
    SLOT_CAMERA_PREFLASH = 33,
    SLOT_HDR_HEADROOM = 34,
    SLOT_HDR_RANGE = 35,
    SLOT_HDR_ROLLOFF = 36,
    SLOT_GRAIN_MOTTLE_SHARE = 37,
    SLOT_GRAIN_MOTTLE_RATIO = 38,
    SLOT_GRAIN_SIZE_SCALE = 39,
    SLOT_GRAIN_LUMA_CORR = 40,
    SLOT_GRAIN_LAYER_R = 41,
    SLOT_GRAIN_LAYER_G = 42,
    SLOT_GRAIN_LAYER_B = 43,
    SLOT_GRAIN_SOFTNESS = 44,
    SLOT_GRAIN_COLOUR_SCALE = 45,
    SLOT_HALATION_RETURN_RATIO = 46,
    SLOT_HALATION_SOURCE_COLOUR = 47,
    SLOT_HALATION_HAZE_MM = 48,
    SLOT_HALATION_RGB_R = 49,
    SLOT_HALATION_RGB_G = 50,
    SLOT_HALATION_RGB_B = 51,
    SLOT_ANTI_HALATION_SCALE = 52,
    SLOT_BASE_THICKNESS_SCALE = 53,
    SLOT_PRESSURE_PLATE_REFL = 54,
    SLOT_COUPLER_SELF_SCALE = 55,
    SLOT_COUPLER_REACH_SCALE = 56,
    SLOT_COUPLER_RG_SCALE = 57,
    SLOT_COUPLER_GB_SCALE = 58,
    SLOT_CHROMATIC_FRINGE_AMT = 59,
    SLOT_CHROMATIC_FRINGE_MM = 60,
    SLOT_CURVE_SHIFT_R = 61,
    SLOT_CURVE_SHIFT_G = 62,
    SLOT_CURVE_SHIFT_B = 63,
    SLOT_CURVE_FOG_R = 64,
    SLOT_CURVE_FOG_G = 65,
    SLOT_CURVE_FOG_B = 66,
    SLOT_PRINT_CORRECTION = 67,
    SLOT_CALLIER_BLEND = 68,
    SLOT_ENLARGER_KELVIN = 69,
    SLOT_PRINT_VIEWING_KELVIN = 70,
    SLOT_PRINT_PREFLASH = 71,
    SLOT_VIEWING_FLARE = 72,
    SLOT_SHADOW_DETAIL = 73,
    SLOT_HIGHLIGHT_DETAIL = 74,
    SLOT_NEG_VIEWING_MODE = 75,
    SLOT_GRADE_MODE = 76,
    SLOT_GRADE_LIFT_R = 77,
    SLOT_GRADE_LIFT_G = 78,
    SLOT_GRADE_LIFT_B = 79,
    SLOT_GRADE_GAMMA_R = 80,
    SLOT_GRADE_GAMMA_G = 81,
    SLOT_GRADE_GAMMA_B = 82,
    SLOT_GRADE_GAIN_R = 83,
    SLOT_GRADE_GAIN_G = 84,
    SLOT_GRADE_GAIN_B = 85,
    SLOT_GATE_RECT_L = 86,
    SLOT_GATE_RECT_T = 87,
    SLOT_GATE_RECT_R = 88,
    SLOT_GATE_RECT_B = 89,
    SLOT_GATE_RADIUS_PX = 90,
    SLOT_GATE_CORNER_PX = 91,
    SLOT_CARRIER_RECT_L = 92,
    SLOT_CARRIER_RECT_T = 93,
    SLOT_CARRIER_RECT_R = 94,
    SLOT_CARRIER_RECT_B = 95,
    SLOT_CARRIER_CORNER_PX = 96,
    SLOT_CARRIER_SHADOW_PX = 97,
    SLOT_CARRIER_FILING_PX = 98,
    SLOT_CARRIER_CELL_PX = 99,
    SLOT_SCENE_HIGHLIGHTS = 100,
    SLOT_SCENE_SHADOWS = 101,
    SLOT_SCENE_SAT_OFFSET = 102,
    SLOT_SCENE_VIBRANCE = 103,
    SLOT_VC_MAGENTA = 104,
    SLOT_VC_YELLOW = 105,
    SLOT_LEGACY_COUNT = 106,
    SLOT_PRINTER_PROFILE_ENABLED = 106,
    SLOT_PRINTER_MAGENTA = 107,
    SLOT_PRINTER_YELLOW = 108,
    SLOT_PAPER_USE_SUBSTRATE = 109,
    SLOT_LAB_SCAN_LOOK = 110,
    SLOT_LAB_SCAN_SCALE_R = 111,
    SLOT_LAB_SCAN_SCALE_G = 112,
    SLOT_LAB_SCAN_SCALE_B = 113,
    SLOT_LAB_SCAN_SHIFT_R = 114,
    SLOT_LAB_SCAN_SHIFT_G = 115,
    SLOT_LAB_SCAN_SHIFT_B = 116,
    SLOT_RECEIVER_BANDS_R = 117,
    SLOT_RECEIVER_BANDS_G = 118,
    SLOT_RECEIVER_BANDS_B = 119,
    SLOT_DISPLAY_SHOULDER_KNEE = 120,
    SLOT_V2_COUNT = 121,
    SLOT_PRODUCER = 121,
    SLOT_SCANNER_TIER = 122,
    SLOT_SCANNER_ANCHOR_MODE = 123,
    SLOT_SCANNER_CLEAR_R = 124,
    SLOT_SCANNER_CLEAR_G = 125,
    SLOT_SCANNER_CLEAR_B = 126,
    SLOT_SCANNER_FLARE_R = 127,
    SLOT_SCANNER_FLARE_G = 128,
    SLOT_SCANNER_FLARE_B = 129,
    SLOT_SCANNER_SEPARATION = 130,
    SLOT_SCANNER_FORCE_LINEAR = 131,
    SLOT_SCANNER_UNIFORM_SEP = 132,
    SLOT_SCANNER_UNMIX_SCALE = 133,
    SLOT_SCANNER_GAINS_R = 134,
    SLOT_SCANNER_GAINS_G = 135,
    SLOT_SCANNER_GAINS_B = 136,
    SLOT_SCANNER_PEAKS_R = 137,
    SLOT_SCANNER_PEAKS_G = 138,
    SLOT_SCANNER_PEAKS_B = 139,
    SLOT_SCANNER_BALANCE_MAX_D = 140,
    SLOT_SCANNER_USE_BOUNDS = 141,
    SLOT_SCANNER_MIN_R = 142,
    SLOT_SCANNER_MIN_G = 143,
    SLOT_SCANNER_MIN_B = 144,
    SLOT_SCANNER_MAX_R = 145,
    SLOT_SCANNER_MAX_G = 146,
    SLOT_SCANNER_MAX_B = 147,
    SLOT_SCANNER_OPAQUE_D = 148,
    SLOT_DIGITAL_BASE_READ = 149,
    SLOT_DIGITAL_AUTO_SHIFT_R = 150,
    SLOT_DIGITAL_AUTO_SHIFT_G = 151,
    SLOT_DIGITAL_AUTO_SHIFT_B = 152,
    SLOT_DIGITAL_HAS_EXT_AUTO = 153,
    SLOT_V3_COUNT = 154,
    SLOT_SCANNER_CHROMA_DENOISE = 154,
    SLOT_SCANNER_LUMA_DENOISE = 155,
    SLOT_V4_COUNT = 156,
    SLOT_SCANNER_DENOISE_DETAIL = 156,
    SLOT_SCANNER_DENOISE_SIZE = 157,
    SLOT_V4B_COUNT = 158,
    SLOT_PRINT_TONE_MODE = 158,
    SLOT_PRINT_TONE_MIDTONE_BIAS_EV = 159,
    SLOT_PRINT_TONE_SHOULDER_PROTECT = 160,
    SLOT_PRINT_TONE_SHADOW_OPEN = 161,
    SLOT_PRINT_TONE_BPC_MODE = 162,
    SLOT_PRINT_USER_TRIM_EV = 163,
    SLOT_METER_RECT_X = 164,
    SLOT_METER_RECT_Y = 165,
    SLOT_METER_RECT_W = 166,
    SLOT_METER_RECT_H = 167,
    SLOT_DELIVERY_INTENT = 168,
    SLOT_DELIVERY_LIMIT_GAMUT = 169,
    SLOT_DELIVERY_FLAGS = 170,
    SLOT_DELIVERY_CODE_LO = 171,
    SLOT_DELIVERY_CODE_HI = 172,
    SLOT_PRINT_FINISH_ENABLE = 173,
    SLOT_PRINT_FINISH_GAIN_R = 174,
    SLOT_PRINT_FINISH_GAIN_G = 175,
    SLOT_PRINT_FINISH_GAIN_B = 176,
    SLOT_PRINT_FINISH_HIGHLIGHTS = 177,
    SLOT_PRINT_FINISH_SHADOWS = 178,
    SLOT_PRINT_FINISH_SATURATION = 179,
    SLOT_PRINT_FINISH_VIBRANCE = 180,
    SLOT_V5_COUNT = 181,
    SLOT_METER_RECT_EXPLICIT = 181,
    SLOT_V5B_COUNT = 182,
    SLOT_PRINT_HDR_HEADROOM_STOPS = 182,
    SLOT_PRINT_HDR_SHOULDER = 183,
    SLOT_PRINT_HDR_SPECULAR_EXPAND = 184,
    SLOT_PRINT_HDR_HIGHLIGHT_CHROMA = 185,
    SLOT_V6_COUNT = 186,
    SLOT_EMULSION_GLOW_SCALE = 186,
    SLOT_OUTPUT_SOFTNESS_SCALE = 187,
    SLOT_LENS_OPTICS_PRESET = 188,
    SLOT_V7_COUNT = 189,
    SLOT_BASE_THICKNESS_UM_OVERRIDE = 189,
    SLOT_BASE_REFRACTIVE_INDEX_OVERRIDE = 190,
    SLOT_BASE_SUPPORT_MODE = 191,
    SLOT_V8_COUNT = 192,
    SLOT_LENS_FILTER = 192,
    SLOT_LENS_FILTER_METERING = 193,
    SLOT_LENS_TRANSMITTANCE = 194, // 81 bands, 380 to 780 nm
    SLOT_COUNT = 275,
};

struct CachedInput {
    ff_surface_t surface = nullptr;
    uint32_t w = 0;
    uint32_t h = 0;
    uint64_t hash = 0;
    uint64_t last_used = 0;
    // Compact RGBA16F copy kept for preview-sized sources so scanned-negative bare-light
    // (`max_sample_rgb`) masking can run once in C++ WASM without re-reading pixels in JS.
    std::vector<uint16_t> f16_copy;
};

struct VogelWasmEngine {
    ff_context_t ctx = nullptr;
    ff_session_still_t still = nullptr;
    std::vector<uint8_t> pack_bytes;
    std::unique_ptr<film::assets::AssetPackView> pack_view;

    static constexpr size_t kMaxCachedInputs = 4;
    static constexpr size_t kMaxCachedF16Pixels = 4u * 1024u * 1024u;
    std::vector<CachedInput> input_cache;
    uint64_t cache_clock = 0;

    ff_surface_t in_surface = nullptr;
    uint32_t in_w = 0;
    uint32_t in_h = 0;
    uint64_t in_hash = 0;

    // Cached bare-light invalid-pixel mask for the active scanned negative input.
    uint64_t invalid_mask_hash = 0;
    uint32_t invalid_mask_w = 0;
    uint32_t invalid_mask_h = 0;
    std::array<float, 3> invalid_mask_flare{0, 0, 0};
    std::array<float, 3> invalid_mask_max{1e30f, 1e30f, 1e30f};
    bool invalid_mask_valid = false;
    bool invalid_mask_has_any = false;
    std::vector<uint8_t> invalid_mask;

    ff_surface_t out_surface = nullptr;
    uint32_t out_w = 0;
    uint32_t out_h = 0;
    ff_pixel_format_t out_fmt = FF_FMT_RGBA8_UNORM;

    // Two persistent HDR surface slots (0 = preview whole-frame, 1 = zoomed detail ROI)
    // so overlays, Preview SDR, live EDR headroom changes, and 384-bin GPU histograms
    // operate directly on GPU-resident linear Display P3 masters without re-developing.
    static constexpr size_t kHdrSlots = 2u;
    std::array<ff_surface_t, kHdrSlots> hdr_master_surface{nullptr, nullptr};
    std::array<uint32_t, kHdrSlots> hdr_master_w{0u, 0u};
    std::array<uint32_t, kHdrSlots> hdr_master_h{0u, 0u};
    std::array<ff_surface_t, kHdrSlots> hdr_composite_surface{nullptr, nullptr};
    std::array<uint32_t, kHdrSlots> hdr_composite_w{0u, 0u};
    std::array<uint32_t, kHdrSlots> hdr_composite_h{0u, 0u};

    ff_graph_desc_t desc{};
    std::string stock_id;
    std::string print_or_paper_id;
    std::vector<float> scanner_resp;
    std::vector<float> scanner_unmix;
    std::vector<float> scanner_balance;
    std::vector<float> camera_ssf;
    std::vector<float> camera_to_rec2020;

    std::vector<uint16_t> f16_scratch;

    ~VogelWasmEngine() {
        for (size_t s = 0; s < kHdrSlots; ++s) {
            releaseHdrSlot(static_cast<uint32_t>(s));
        }
        if (out_surface) ff_surface_destroy(ctx, out_surface);
        for (auto& entry : input_cache) {
            if (entry.surface) ff_surface_destroy(ctx, entry.surface);
        }
        input_cache.clear();
        in_surface = nullptr;
        if (still) ff_session_still_destroy(still);
        if (ctx) ff_context_destroy(ctx);
    }

    void releaseHdrSlot(uint32_t slot) {
        if (slot >= kHdrSlots) return;
        if (hdr_master_surface[slot]) {
            ff_surface_destroy(ctx, hdr_master_surface[slot]);
            hdr_master_surface[slot] = nullptr;
        }
        hdr_master_w[slot] = 0u;
        hdr_master_h[slot] = 0u;
        if (hdr_composite_surface[slot]) {
            ff_surface_destroy(ctx, hdr_composite_surface[slot]);
            hdr_composite_surface[slot] = nullptr;
        }
        hdr_composite_w[slot] = 0u;
        hdr_composite_h[slot] = 0u;
    }

    bool ensureHdrMasterSurface(uint32_t slot, uint32_t w, uint32_t h) {
        if (slot >= kHdrSlots || w == 0u || h == 0u) return false;
        if (hdr_master_surface[slot] && hdr_master_w[slot] == w && hdr_master_h[slot] == h) return true;
        if (hdr_master_surface[slot]) {
            ff_surface_destroy(ctx, hdr_master_surface[slot]);
            hdr_master_surface[slot] = nullptr;
        }
        hdr_master_w[slot] = 0u;
        hdr_master_h[slot] = 0u;
        if (ff_surface_create(ctx, w, h, FF_FMT_RGBA16_FLOAT,
                              FF_USAGE_RENDER_TARGET | FF_USAGE_SAMPLED | FF_USAGE_COPY_SRC | FF_USAGE_COPY_DST,
                              &hdr_master_surface[slot]) != FF_OK) {
            captureError("Failed to allocate WebGPU HDR master surface");
            return false;
        }
        hdr_master_w[slot] = w;
        hdr_master_h[slot] = h;
        return true;
    }

    bool ensureHdrCompositeSurface(uint32_t slot, uint32_t w, uint32_t h) {
        if (slot >= kHdrSlots || w == 0u || h == 0u) return false;
        if (hdr_composite_surface[slot] && hdr_composite_w[slot] == w && hdr_composite_h[slot] == h) return true;
        if (hdr_composite_surface[slot]) {
            ff_surface_destroy(ctx, hdr_composite_surface[slot]);
            hdr_composite_surface[slot] = nullptr;
        }
        hdr_composite_w[slot] = 0u;
        hdr_composite_h[slot] = 0u;
        if (ff_surface_create(ctx, w, h, FF_FMT_RGBA16_FLOAT,
                              FF_USAGE_STORAGE | FF_USAGE_SAMPLED | FF_USAGE_COPY_SRC,
                              &hdr_composite_surface[slot]) != FF_OK) {
            captureError("Failed to allocate WebGPU HDR composite surface");
            return false;
        }
        hdr_composite_w[slot] = w;
        hdr_composite_h[slot] = h;
        return true;
    }

    CachedInput* findCachedInput(uint32_t w, uint32_t h, uint64_t hash) {
        for (auto& entry : input_cache) {
            if (entry.w == w && entry.h == h && entry.hash == hash && entry.surface) {
                entry.last_used = ++cache_clock;
                return &entry;
            }
        }
        return nullptr;
    }

    bool selectCachedInput(uint32_t w, uint32_t h, uint64_t hash) {
        if (auto* hit = findCachedInput(w, h, hash)) {
            in_surface = hit->surface;
            in_w = hit->w;
            in_h = hit->h;
            in_hash = hit->hash;
            return true;
        }
        return false;
    }

    bool replaceInputFromHost(const ff_host_buffer_view_t& hv, uint64_t hash,
                              const std::vector<uint16_t>* f16_source) {
        if (selectCachedInput(hv.width, hv.height, hash)) return true;
        ff_surface_t nextSurf = nullptr;
        if (ff_surface_upload_host(ctx, &hv, &nextSurf) != FF_OK || !nextSurf) {
            captureError("ff_surface_upload_host failed");
            return false;
        }
        // Evict LRU entry (or oversized cache) before inserting so VRAM stays tightly bounded.
        const uint64_t maxCacheBytes = 48ull * 1024ull * 1024ull;
        auto totalBytes = [&]() {
            uint64_t sum = 0;
            for (const auto& e : input_cache) sum += uint64_t(e.w) * uint64_t(e.h) * 8ull;
            return sum;
        };
        const uint64_t newBytes = uint64_t(hv.width) * uint64_t(hv.height) * 8ull;
        while (!input_cache.empty() &&
               (input_cache.size() >= kMaxCachedInputs || totalBytes() + newBytes > maxCacheBytes)) {
            auto victim = std::min_element(
                input_cache.begin(), input_cache.end(),
                [](const CachedInput& a, const CachedInput& b) { return a.last_used < b.last_used; });
            if (victim->surface) ff_surface_destroy(ctx, victim->surface);
            input_cache.erase(victim);
        }
        CachedInput entry;
        entry.surface = nextSurf;
        entry.w = hv.width;
        entry.h = hv.height;
        entry.hash = hash;
        entry.last_used = ++cache_clock;
        if (f16_source && uint64_t(hv.width) * uint64_t(hv.height) <= kMaxCachedF16Pixels) {
            entry.f16_copy = *f16_source;
        }
        input_cache.push_back(std::move(entry));
        in_surface = nextSurf;
        in_w = hv.width;
        in_h = hv.height;
        in_hash = hash;
        return true;
    }

    void updateInvalidMaskForActiveDesc() {
        const bool isScan = (desc.producer == FF_PRODUCER_SCAN);
        const bool bounded = isScan && (desc.scanner_max_sample_rgb[0] < 1e29f ||
                                        desc.scanner_max_sample_rgb[1] < 1e29f ||
                                        desc.scanner_max_sample_rgb[2] < 1e29f);
        if (!bounded) {
            invalid_mask_has_any = false;
            return;
        }
        if (invalid_mask_valid &&
            invalid_mask_hash == in_hash &&
            invalid_mask_w == in_w &&
            invalid_mask_h == in_h &&
            invalid_mask_flare[0] == desc.scanner_stray_light_rgb[0] &&
            invalid_mask_flare[1] == desc.scanner_stray_light_rgb[1] &&
            invalid_mask_flare[2] == desc.scanner_stray_light_rgb[2] &&
            invalid_mask_max[0] == desc.scanner_max_sample_rgb[0] &&
            invalid_mask_max[1] == desc.scanner_max_sample_rgb[1] &&
            invalid_mask_max[2] == desc.scanner_max_sample_rgb[2]) {
            return;
        }
        invalid_mask_hash = in_hash;
        invalid_mask_w = in_w;
        invalid_mask_h = in_h;
        invalid_mask_flare = {desc.scanner_stray_light_rgb[0],
                              desc.scanner_stray_light_rgb[1],
                              desc.scanner_stray_light_rgb[2]};
        invalid_mask_max = {desc.scanner_max_sample_rgb[0],
                            desc.scanner_max_sample_rgb[1],
                            desc.scanner_max_sample_rgb[2]};
        invalid_mask_valid = true;
        invalid_mask_has_any = false;

        auto* cached = findCachedInput(in_w, in_h, in_hash);
        if (!cached || cached->f16_copy.empty()) return;
        const size_t nPix = static_cast<size_t>(in_w) * static_cast<size_t>(in_h);
        const uint16_t* src = cached->f16_copy.data();
        const float f0 = invalid_mask_flare[0], f1 = invalid_mask_flare[1], f2 = invalid_mask_flare[2];
        const float m0 = invalid_mask_max[0], m1 = invalid_mask_max[1], m2 = invalid_mask_max[2];
        for (size_t i = 0; i < nPix; ++i) {
            const float r = float16ToFloat32(src[i * 4u + 0u]) - f0;
            const float g = float16ToFloat32(src[i * 4u + 1u]) - f1;
            const float b = float16ToFloat32(src[i * 4u + 2u]) - f2;
            if (!(r < m0) || !(g < m1) || !(b < m2) ||
                !std::isfinite(r) || !std::isfinite(g) || !std::isfinite(b)) {
                if (!invalid_mask_has_any) {
                    invalid_mask.assign(nPix, 0u);
                    invalid_mask_has_any = true;
                }
                invalid_mask[i] = 1u;
            }
        }
        if (!invalid_mask_has_any) {
            invalid_mask.clear();
        }
    }

    bool ensureOutputSurface(uint32_t w, uint32_t h, ff_pixel_format_t fmt) {
        if (out_surface && out_w == w && out_h == h && out_fmt == fmt) return true;
        if (out_surface) {
            ff_surface_destroy(ctx, out_surface);
            out_surface = nullptr;
        }
        out_w = 0;
        out_h = 0;
        if (ff_surface_create(ctx, w, h, fmt,
                              FF_USAGE_RENDER_TARGET | FF_USAGE_COPY_SRC | FF_USAGE_SAMPLED,
                              &out_surface) != FF_OK) {
            captureError("Failed to allocate WebGPU output surface");
            return false;
        }
        out_w = w;
        out_h = h;
        out_fmt = fmt;
        return true;
    }
};

} // namespace

extern "C" {

EMSCRIPTEN_KEEPALIVE
const char* vogel_last_error() {
    return g_wasm_error.c_str();
}

EMSCRIPTEN_KEEPALIVE
void* vogel_create(const uint8_t* pack_data, uint32_t pack_len) {
    vogel_js_clear_gpu_error();
    g_wasm_error.clear();
    if (!pack_data || pack_len == 0) {
        g_wasm_error = "vogel_create: empty AssetPack buffer";
        return nullptr;
    }
    auto eng = std::make_unique<VogelWasmEngine>();
    eng->pack_bytes.assign(pack_data, pack_data + pack_len);
    auto pv = film::assets::AssetPackView::mountBuffer(eng->pack_bytes);
    if (!pv) {
        g_wasm_error = "vogel_create: FlatBuffers AssetPack verification failed";
        return nullptr;
    }
    eng->pack_view = std::make_unique<film::assets::AssetPackView>(std::move(*pv));

    ff_context_desc_t cdesc{};
    cdesc.backend = FF_GPU_WEBGPU;
    cdesc.compiled_shader_dir = "wgsl";
    cdesc.initial_pack_path = nullptr;
    cdesc.lut_cache_entries = 64;
    cdesc.transient_pool_bytes = 96ull * 1024 * 1024;
    if (ff_context_create(&cdesc, &eng->ctx) != FF_OK) {
        captureError("ff_context_create(WebGPU) failed");
        return nullptr;
    }
    if (ff_pack_mount_mmap(eng->ctx, eng->pack_bytes.data(), eng->pack_bytes.size()) != FF_OK) {
        captureError("ff_pack_mount_mmap failed");
        return nullptr;
    }
    if (ff_session_still_create(eng->ctx, 1024u, &eng->still) != FF_OK) {
        captureError("ff_session_still_create failed");
        return nullptr;
    }
    ff_graph_desc_init_default(&eng->desc);
    return eng.release();
}

EMSCRIPTEN_KEEPALIVE
int vogel_load_reflectance_prior(void* handle, const uint8_t* data, uint32_t len) {
    vogel_js_clear_gpu_error();
    g_wasm_error.clear();
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng || !eng->ctx || !data || len == 0) {
        g_wasm_error = "vogel_load_reflectance_prior: invalid arguments";
        return 0;
    }
    if (ff_context_load_reflectance_prior_memory(eng->ctx, data, len) != FF_OK) {
        captureError("ff_context_load_reflectance_prior_memory failed");
        return 0;
    }
    return 1;
}

EMSCRIPTEN_KEEPALIVE
void vogel_destroy(void* handle) {
    delete static_cast<VogelWasmEngine*>(handle);
}

EMSCRIPTEN_KEEPALIVE
int vogel_stock_query(void* handle, const char* stock_id, int32_t* out_info5) {
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng || !eng->pack_view || !stock_id) return 0;
    auto sOpt = eng->pack_view->resolveFilmStock(stock_id, 0.0f);
    if (!sOpt || !sOpt->material) return 0;
    if (out_info5) {
        out_info5[0] = (sOpt->material->polarity == film::core::FilmPolarity::Positive) ? 1 : 0;
        out_info5[1] = (sOpt->material->layout == film::core::DensityLayout::MonoSilver) ? 1 : 0;
        out_info5[2] = static_cast<int32_t>(std::lround(sOpt->default_gauge_mm_w * 100.0f));
        out_info5[3] = static_cast<int32_t>(std::lround(sOpt->default_gauge_mm_h * 100.0f));
        out_info5[4] = static_cast<int32_t>(std::lround(sOpt->reference_illuminant_kelvin));
    }
    return 1;
}

// Registers a film stock from its stock JSON document (see ff_pack_add_stock_json); `replace`
// non-zero supersedes a stock already registered under the id. Returns 1 on success, else 0 with
// the reason in vogel_last_error().
EMSCRIPTEN_KEEPALIVE
int vogel_add_stock_json(void* handle, const char* json_utf8, uint32_t json_len, const char* id_override, int replace) {
    vogel_js_clear_gpu_error();
    g_wasm_error.clear();
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng || !eng->ctx || !eng->pack_view || !json_utf8 || json_len == 0) {
        g_wasm_error = "vogel_add_stock_json: invalid arguments";
        return 0;
    }
    const ff_status_t st = replace
        ? ff_pack_replace_stock_json(eng->ctx, json_utf8, json_len, id_override)
        : ff_pack_add_stock_json(eng->ctx, json_utf8, json_len, id_override);
    if (st != FF_OK) {
        captureError("ff_pack_add_stock_json failed");
        return 0;
    }
    // vogel_stock_query reads this engine's own view of the pack, which keeps its own registry:
    // register the same definition there so both agree.
    const auto mirrored = eng->pack_view->addFilmStockJson(std::string_view(json_utf8, json_len),
                                                           id_override ? std::string_view(id_override) : std::string_view(),
                                                           true);
    if (!mirrored.ok) {
        g_wasm_error = "vogel_add_stock_json: " + mirrored.error;
        if (!mirrored.stock_id.empty()) ff_pack_remove_stock(eng->ctx, mirrored.stock_id.c_str());
        return 0;
    }
    return 1;
}

// Removes a stock registered with vogel_add_stock_json. Returns 1 on success.
EMSCRIPTEN_KEEPALIVE
int vogel_remove_stock(void* handle, const char* stock_id) {
    vogel_js_clear_gpu_error();
    g_wasm_error.clear();
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng || !eng->ctx || !eng->pack_view || !stock_id) {
        g_wasm_error = "vogel_remove_stock: invalid arguments";
        return 0;
    }
    eng->pack_view->removeFilmStock(stock_id);
    if (ff_pack_remove_stock(eng->ctx, stock_id) != FF_OK) {
        captureError("ff_pack_remove_stock failed");
        return 0;
    }
    return 1;
}

EMSCRIPTEN_KEEPALIVE
int vogel_has_print(void* handle, const char* print_id) {
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng || !eng->pack_view || !print_id) return 0;
    return eng->pack_view->resolveTransmissionPrint(print_id).has_value() ? 1 : 0;
}

EMSCRIPTEN_KEEPALIVE
int vogel_has_paper(void* handle, const char* paper_id) {
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng || !eng->pack_view || !paper_id) return 0;
    auto p = eng->pack_view->resolveReflectionPaper(paper_id);
    return (p && !p->is_monochrome && !p->components.empty()) ? 1 : 0;
}

EMSCRIPTEN_KEEPALIVE
int vogel_has_vc_paper(void* handle, const char* paper_id) {
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng || !eng->pack_view || !paper_id) return 0;
    auto p = eng->pack_view->resolveReflectionPaper(paper_id);
    return (p && p->is_monochrome && !p->components.empty()) ? 1 : 0;
}

EMSCRIPTEN_KEEPALIVE
int vogel_select_input(void* handle, uint32_t w, uint32_t h, uint32_t hash_lo, uint32_t hash_hi) {
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng || w == 0 || h == 0) return 0;
    const uint64_t hash = (static_cast<uint64_t>(hash_hi) << 32u) | static_cast<uint64_t>(hash_lo);
    return eng->selectCachedInput(w, h, hash) ? 1 : 0;
}

EMSCRIPTEN_KEEPALIVE
int vogel_set_input_rgba8(void* handle, const uint8_t* rgba8,
                          uint32_t w, uint32_t h, uint32_t hash_lo, uint32_t hash_hi) {
    vogel_js_clear_gpu_error();
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng || !rgba8 || w == 0 || h == 0) {
        g_wasm_error = "vogel_set_input_rgba8: invalid arguments";
        return 0;
    }
    const uint64_t hash = (static_cast<uint64_t>(hash_hi) << 32u) | static_cast<uint64_t>(hash_lo);
    if (eng->selectCachedInput(w, h, hash)) {
        return 1;
    }

    const size_t nPix = static_cast<size_t>(w) * static_cast<size_t>(h);
    eng->f16_scratch.resize(nPix * 4u);
    const auto& lut = srgbLut();
    const uint16_t oneHalf = float32ToFloat16(1.0f);

    // Exact sRGB -> Linear Rec.2020 matrix matching web/src/engine.js (SRGB_TO_2020).
    for (size_t i = 0; i < nPix; ++i) {
        const float r = lut[rgba8[i * 4u + 0u]];
        const float g = lut[rgba8[i * 4u + 1u]];
        const float b = lut[rgba8[i * 4u + 2u]];
        const float r2020 = 0.6274039f * r + 0.3292830f * g + 0.0433131f * b;
        const float g2020 = 0.0690973f * r + 0.9195404f * g + 0.0113623f * b;
        const float b2020 = 0.0163914f * r + 0.0880133f * g + 0.8955953f * b;
        eng->f16_scratch[i * 4u + 0u] = float32ToFloat16(r2020);
        eng->f16_scratch[i * 4u + 1u] = float32ToFloat16(g2020);
        eng->f16_scratch[i * 4u + 2u] = float32ToFloat16(b2020);
        eng->f16_scratch[i * 4u + 3u] = oneHalf;
    }

    ff_host_buffer_view_t hv{};
    hv.data = eng->f16_scratch.data();
    hv.width = w;
    hv.height = h;
    hv.row_stride_bytes = w * 8u;
    hv.pixel_format = FF_FMT_RGBA16_FLOAT;
    const bool ok = eng->replaceInputFromHost(hv, hash, &eng->f16_scratch);
    if (eng->f16_scratch.capacity() > 4u * 1024u * 1024u) {
        std::vector<uint16_t>().swap(eng->f16_scratch);
    }
    return ok ? 1 : 0;
}

EMSCRIPTEN_KEEPALIVE
int vogel_set_input_rgba32f(void* handle, const float* rgba32f,
                            uint32_t w, uint32_t h, uint32_t hash_lo, uint32_t hash_hi) {
    vogel_js_clear_gpu_error();
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng || !rgba32f || w == 0 || h == 0) {
        g_wasm_error = "vogel_set_input_rgba32f: invalid arguments";
        return 0;
    }
    const uint64_t hash = (static_cast<uint64_t>(hash_hi) << 32u) | static_cast<uint64_t>(hash_lo);
    if (eng->selectCachedInput(w, h, hash)) {
        return 1;
    }

    const size_t nPix = static_cast<size_t>(w) * static_cast<size_t>(h);
    eng->f16_scratch.resize(nPix * 4u);
    const uint16_t oneHalf = float32ToFloat16(1.0f);
    for (size_t i = 0; i < nPix; ++i) {
        eng->f16_scratch[i * 4u + 0u] = float32ToFloat16(rgba32f[i * 4u + 0u]);
        eng->f16_scratch[i * 4u + 1u] = float32ToFloat16(rgba32f[i * 4u + 1u]);
        eng->f16_scratch[i * 4u + 2u] = float32ToFloat16(rgba32f[i * 4u + 2u]);
        eng->f16_scratch[i * 4u + 3u] = oneHalf;
    }

    ff_host_buffer_view_t hv{};
    hv.data = eng->f16_scratch.data();
    hv.width = w;
    hv.height = h;
    hv.row_stride_bytes = w * 8u;
    hv.pixel_format = FF_FMT_RGBA16_FLOAT;
    const bool ok = eng->replaceInputFromHost(hv, hash, &eng->f16_scratch);
    if (eng->f16_scratch.capacity() > 4u * 1024u * 1024u) {
        std::vector<uint16_t>().swap(eng->f16_scratch);
    }
    return ok ? 1 : 0;
}

EMSCRIPTEN_KEEPALIVE
void vogel_desc_reset(void* handle) {
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng) return;
    ff_graph_desc_init_default(&eng->desc);
    eng->stock_id.clear();
    eng->print_or_paper_id.clear();
    eng->scanner_resp.clear();
    eng->scanner_unmix.clear();
    eng->scanner_balance.clear();
    eng->camera_ssf.clear();
    eng->camera_to_rec2020.clear();
}

EMSCRIPTEN_KEEPALIVE
void vogel_desc_set_scanner_arrays(void* handle,
                                   const float* resp243, int has_resp,
                                   const float* unmix9, int has_unmix,
                                   const float* bal195, int has_bal) {
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng) return;
    if (has_resp && resp243) {
        eng->scanner_resp.assign(resp243, resp243 + 243u);
        eng->desc.scanner_custom_response_3x81 = eng->scanner_resp.data();
    } else {
        eng->scanner_resp.clear();
        eng->desc.scanner_custom_response_3x81 = nullptr;
    }
    if (has_unmix && unmix9) {
        eng->scanner_unmix.assign(unmix9, unmix9 + 9u);
        eng->desc.scanner_custom_unmix_3x3 = eng->scanner_unmix.data();
    } else {
        eng->scanner_unmix.clear();
        eng->desc.scanner_custom_unmix_3x3 = nullptr;
    }
    if (has_bal && bal195) {
        eng->scanner_balance.assign(bal195, bal195 + 195u);
        eng->desc.scanner_balance_lut_3x65 = eng->scanner_balance.data();
    } else {
        eng->scanner_balance.clear();
        eng->desc.scanner_balance_lut_3x65 = nullptr;
    }
}

EMSCRIPTEN_KEEPALIVE
void vogel_desc_set_camera_sensor(void* handle,
                                  const float* ssf243, int has_ssf,
                                  float capture_kelvin,
                                  int input_is_camera_linear,
                                  const float* cam_to_rec2020_9, int has_matrix) {
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng) return;
    if (has_ssf && ssf243) {
        eng->camera_ssf.assign(ssf243, ssf243 + 243u);
        eng->desc.camera_ssf_3x81 = eng->camera_ssf.data();
        eng->desc.capture_illuminant_kelvin = (std::isfinite(capture_kelvin) && capture_kelvin >= 1000.0f)
            ? capture_kelvin : 0.0f;
        eng->desc.input_is_camera_linear = input_is_camera_linear ? 1 : 0;
        if (!input_is_camera_linear && has_matrix && cam_to_rec2020_9) {
            eng->camera_to_rec2020.assign(cam_to_rec2020_9, cam_to_rec2020_9 + 9u);
            eng->desc.camera_to_rec2020_3x3 = eng->camera_to_rec2020.data();
        } else {
            eng->camera_to_rec2020.clear();
            eng->desc.camera_to_rec2020_3x3 = nullptr;
        }
    } else {
        eng->camera_ssf.clear();
        eng->camera_to_rec2020.clear();
        eng->desc.camera_ssf_3x81 = nullptr;
        eng->desc.capture_illuminant_kelvin = 0.0f;
        eng->desc.input_is_camera_linear = 0;
        eng->desc.camera_to_rec2020_3x3 = nullptr;
    }
}

EMSCRIPTEN_KEEPALIVE
int vogel_scanner_unmix_point(void* handle,
                              const char* stock_id,
                              const float* resp243,
                              const float* raw_neutral3,
                              float* out_anal3) {
    vogel_js_clear_gpu_error();
    g_wasm_error.clear();
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng || !eng->ctx || !stock_id || !resp243 || !raw_neutral3 || !out_anal3) {
        g_wasm_error = "vogel_scanner_unmix_point: invalid arguments";
        return 0;
    }
    if (ff_scanner_unmix_point(eng->ctx, stock_id, resp243, raw_neutral3, out_anal3) != FF_OK) {
        captureError("ff_scanner_unmix_point failed");
        return 0;
    }
    return 1;
}

EMSCRIPTEN_KEEPALIVE
void vogel_desc_set_strings(void* handle, const char* stock_id, const char* print_or_paper_id) {
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng) return;
    eng->stock_id = stock_id ? stock_id : "";
    eng->print_or_paper_id = print_or_paper_id ? print_or_paper_id : "";
    eng->desc.stock_id = eng->stock_id.empty() ? nullptr : eng->stock_id.c_str();
    eng->desc.print_or_paper_id = eng->print_or_paper_id.empty() ? nullptr : eng->print_or_paper_id.c_str();
}

EMSCRIPTEN_KEEPALIVE
void vogel_desc_apply_slots(void* handle, const double* s, uint32_t count) {
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng || !s || count < SLOT_LEGACY_COUNT) return;
    auto& d = eng->desc;
    auto f = [&](uint32_t i) -> float { return static_cast<float>(s[i]); };
    auto u = [&](uint32_t i) -> uint32_t { return static_cast<uint32_t>(std::max(0.0, s[i])); };
    auto b = [&](uint32_t i) -> int32_t { return s[i] != 0.0 ? 1 : 0; };

    d.medium                      = static_cast<ff_medium_kind_t>(u(SLOT_MEDIUM));
    d.exposure_ev                 = f(SLOT_EXPOSURE_EV);
    d.push_pull_stops             = f(SLOT_PUSH_PULL_STOPS);
    d.enable_mtf                  = b(SLOT_ENABLE_MTF);
    d.enable_halation             = b(SLOT_ENABLE_HALATION);
    d.enable_dir                  = b(SLOT_ENABLE_DIR);
    d.enable_grain                = b(SLOT_ENABLE_GRAIN);
    d.bleach_bypass               = f(SLOT_BLEACH_BYPASS);
    d.frame_seed                  = static_cast<uint32_t>(static_cast<uint64_t>(s[SLOT_FRAME_SEED]) & 0xFFFFFFFFull);
    d.print_exposure_ev           = f(SLOT_PRINT_EXPOSURE_EV);
    d.printer_lights_rgb[0]       = f(SLOT_PRINTER_LIGHTS_R);
    d.printer_lights_rgb[1]       = f(SLOT_PRINTER_LIGHTS_G);
    d.printer_lights_rgb[2]       = f(SLOT_PRINTER_LIGHTS_B);
    d.dichroic_cmy[0]             = f(SLOT_DICHROIC_C);
    d.dichroic_cmy[1]             = f(SLOT_DICHROIC_M);
    d.dichroic_cmy[2]             = f(SLOT_DICHROIC_Y);
    d.digital_paper_grade         = f(SLOT_DIGITAL_PAPER_GRADE);
    d.auto_expose                 = b(SLOT_AUTO_EXPOSE);
    d.enable_output_grade         = b(SLOT_ENABLE_OUTPUT_GRADE);
    d.grade_contrast              = f(SLOT_GRADE_CONTRAST);
    d.grade_saturation            = f(SLOT_GRADE_SATURATION);
    d.display_gamut               = static_cast<ff_display_gamut_t>(u(SLOT_DISPLAY_GAMUT));
    d.display_transfer            = static_cast<ff_display_transfer_t>(u(SLOT_DISPLAY_TRANSFER));
    d.display_dither_bits         = u(SLOT_DISPLAY_DITHER_BITS);
    d.gate_width_mm               = f(SLOT_GATE_WIDTH_MM);
    d.gate_height_mm              = f(SLOT_GATE_HEIGHT_MM);
    d.wb_gains[0]                 = f(SLOT_WB_R);
    d.wb_gains[1]                 = f(SLOT_WB_G);
    d.wb_gains[2]                 = f(SLOT_WB_B);
    d.grain_scale                 = f(SLOT_GRAIN_SCALE);
    d.halation_scale              = f(SLOT_HALATION_SCALE);
    d.dir_scale                   = f(SLOT_DIR_SCALE);
    d.digital_reference_style     = u(SLOT_DIGITAL_REF_STYLE);
    d.camera_preflash             = f(SLOT_CAMERA_PREFLASH);
    d.hdr_headroom                = f(SLOT_HDR_HEADROOM);
    d.hdr_range                   = f(SLOT_HDR_RANGE);
    d.hdr_rolloff                 = f(SLOT_HDR_ROLLOFF);
    d.grain_mottle_share_override = f(SLOT_GRAIN_MOTTLE_SHARE);
    d.grain_mottle_ratio_override = f(SLOT_GRAIN_MOTTLE_RATIO);
    d.grain_size_scale            = f(SLOT_GRAIN_SIZE_SCALE);
    d.grain_luma_corr_override    = f(SLOT_GRAIN_LUMA_CORR);
    d.grain_layer_weights_scale[0]= f(SLOT_GRAIN_LAYER_R);
    d.grain_layer_weights_scale[1]= f(SLOT_GRAIN_LAYER_G);
    d.grain_layer_weights_scale[2]= f(SLOT_GRAIN_LAYER_B);
    d.grain_softness              = f(SLOT_GRAIN_SOFTNESS);
    d.grain_colour_scale          = f(SLOT_GRAIN_COLOUR_SCALE);
    d.halation_return_ratio       = f(SLOT_HALATION_RETURN_RATIO);
    d.halation_source_colour      = f(SLOT_HALATION_SOURCE_COLOUR);
    d.halation_haze_mm            = f(SLOT_HALATION_HAZE_MM);
    d.halation_rgb_gain[0]        = f(SLOT_HALATION_RGB_R);
    d.halation_rgb_gain[1]        = f(SLOT_HALATION_RGB_G);
    d.halation_rgb_gain[2]        = f(SLOT_HALATION_RGB_B);
    d.anti_halation_scale         = f(SLOT_ANTI_HALATION_SCALE);
    d.base_thickness_scale        = f(SLOT_BASE_THICKNESS_SCALE);
    d.pressure_plate_reflectance  = f(SLOT_PRESSURE_PLATE_REFL);
    d.coupler_self_scale          = f(SLOT_COUPLER_SELF_SCALE);
    d.coupler_reach_scale         = f(SLOT_COUPLER_REACH_SCALE);
    d.coupler_rg_scale            = f(SLOT_COUPLER_RG_SCALE);
    d.coupler_gb_scale            = f(SLOT_COUPLER_GB_SCALE);
    d.chromatic_fringe_amount     = f(SLOT_CHROMATIC_FRINGE_AMT);
    d.chromatic_fringe_radius_mm  = f(SLOT_CHROMATIC_FRINGE_MM);
    d.curve_logh_shift[0]         = f(SLOT_CURVE_SHIFT_R);
    d.curve_logh_shift[1]         = f(SLOT_CURVE_SHIFT_G);
    d.curve_logh_shift[2]         = f(SLOT_CURVE_SHIFT_B);
    d.curve_fog_d[0]              = f(SLOT_CURVE_FOG_R);
    d.curve_fog_d[1]              = f(SLOT_CURVE_FOG_G);
    d.curve_fog_d[2]              = f(SLOT_CURVE_FOG_B);
    d.print_correction            = f(SLOT_PRINT_CORRECTION);
    d.callier_blend               = f(SLOT_CALLIER_BLEND);
    d.enlarger_kelvin             = f(SLOT_ENLARGER_KELVIN);
    d.print_viewing_kelvin        = f(SLOT_PRINT_VIEWING_KELVIN);
    d.print_preflash              = f(SLOT_PRINT_PREFLASH);
    d.viewing_flare               = f(SLOT_VIEWING_FLARE);
    d.shadow_detail               = f(SLOT_SHADOW_DETAIL);
    d.highlight_detail            = f(SLOT_HIGHLIGHT_DETAIL);
    d.negative_viewing_mode       = u(SLOT_NEG_VIEWING_MODE);
    d.grade_mode                  = u(SLOT_GRADE_MODE);
    d.grade_lift_rgb[0]           = f(SLOT_GRADE_LIFT_R);
    d.grade_lift_rgb[1]           = f(SLOT_GRADE_LIFT_G);
    d.grade_lift_rgb[2]           = f(SLOT_GRADE_LIFT_B);
    d.grade_gamma_rgb[0]          = f(SLOT_GRADE_GAMMA_R);
    d.grade_gamma_rgb[1]          = f(SLOT_GRADE_GAMMA_G);
    d.grade_gamma_rgb[2]          = f(SLOT_GRADE_GAMMA_B);
    d.grade_gain_rgb[0]           = f(SLOT_GRADE_GAIN_R);
    d.grade_gain_rgb[1]           = f(SLOT_GRADE_GAIN_G);
    d.grade_gain_rgb[2]           = f(SLOT_GRADE_GAIN_B);
    d.gate_rect_px[0]             = f(SLOT_GATE_RECT_L);
    d.gate_rect_px[1]             = f(SLOT_GATE_RECT_T);
    d.gate_rect_px[2]             = f(SLOT_GATE_RECT_R);
    d.gate_rect_px[3]             = f(SLOT_GATE_RECT_B);
    d.gate_radius_px              = f(SLOT_GATE_RADIUS_PX);
    d.gate_corner_px              = f(SLOT_GATE_CORNER_PX);
    d.carrier_rect_px[0]          = f(SLOT_CARRIER_RECT_L);
    d.carrier_rect_px[1]          = f(SLOT_CARRIER_RECT_T);
    d.carrier_rect_px[2]          = f(SLOT_CARRIER_RECT_R);
    d.carrier_rect_px[3]          = f(SLOT_CARRIER_RECT_B);
    d.carrier_corner_px           = f(SLOT_CARRIER_CORNER_PX);
    d.carrier_shadow_radius_px    = f(SLOT_CARRIER_SHADOW_PX);
    d.carrier_filing_depth_px     = f(SLOT_CARRIER_FILING_PX);
    d.carrier_filing_cell_px      = f(SLOT_CARRIER_CELL_PX);
    d.scene_highlights            = f(SLOT_SCENE_HIGHLIGHTS);
    d.scene_shadows               = f(SLOT_SCENE_SHADOWS);
    d.scene_saturation_offset     = f(SLOT_SCENE_SAT_OFFSET);
    d.scene_vibrance              = f(SLOT_SCENE_VIBRANCE);
    d.vc_magenta                  = f(SLOT_VC_MAGENTA);
    d.vc_yellow                   = f(SLOT_VC_YELLOW);
    if (count >= SLOT_V2_COUNT) {
        d.printer_profile_enabled = b(SLOT_PRINTER_PROFILE_ENABLED);
        d.printer_magenta         = f(SLOT_PRINTER_MAGENTA);
        d.printer_yellow          = f(SLOT_PRINTER_YELLOW);
        d.paper_use_substrate     = b(SLOT_PAPER_USE_SUBSTRATE);
        d.lab_scan_look           = f(SLOT_LAB_SCAN_LOOK);
        d.lab_scan_scale[0]       = f(SLOT_LAB_SCAN_SCALE_R);
        d.lab_scan_scale[1]       = f(SLOT_LAB_SCAN_SCALE_G);
        d.lab_scan_scale[2]       = f(SLOT_LAB_SCAN_SCALE_B);
        d.lab_scan_shift[0]       = f(SLOT_LAB_SCAN_SHIFT_R);
        d.lab_scan_shift[1]       = f(SLOT_LAB_SCAN_SHIFT_G);
        d.lab_scan_shift[2]       = f(SLOT_LAB_SCAN_SHIFT_B);
        d.receiver_bands_nm[0]    = f(SLOT_RECEIVER_BANDS_R);
        d.receiver_bands_nm[1]    = f(SLOT_RECEIVER_BANDS_G);
        d.receiver_bands_nm[2]    = f(SLOT_RECEIVER_BANDS_B);
        d.display_shoulder_knee   = f(SLOT_DISPLAY_SHOULDER_KNEE);
    }
    if (count >= SLOT_V3_COUNT) {
        d.producer                    = static_cast<ff_producer_kind_t>(u(SLOT_PRODUCER));
        d.scanner_tier                = u(SLOT_SCANNER_TIER);
        d.scanner_anchor_mode         = u(SLOT_SCANNER_ANCHOR_MODE);
        d.scanner_clear_base_rgb[0]   = f(SLOT_SCANNER_CLEAR_R);
        d.scanner_clear_base_rgb[1]   = f(SLOT_SCANNER_CLEAR_G);
        d.scanner_clear_base_rgb[2]   = f(SLOT_SCANNER_CLEAR_B);
        d.scanner_stray_light_rgb[0]  = f(SLOT_SCANNER_FLARE_R);
        d.scanner_stray_light_rgb[1]  = f(SLOT_SCANNER_FLARE_G);
        d.scanner_stray_light_rgb[2]  = f(SLOT_SCANNER_FLARE_B);
        d.scanner_color_separation    = f(SLOT_SCANNER_SEPARATION);
        d.scanner_force_linear        = b(SLOT_SCANNER_FORCE_LINEAR);
        d.scanner_uniform_separation  = b(SLOT_SCANNER_UNIFORM_SEP);
        d.scanner_unmix_density_scale = f(SLOT_SCANNER_UNMIX_SCALE);
        d.scanner_record_gains[0]     = f(SLOT_SCANNER_GAINS_R);
        d.scanner_record_gains[1]     = f(SLOT_SCANNER_GAINS_G);
        d.scanner_record_gains[2]     = f(SLOT_SCANNER_GAINS_B);
        d.scanner_dye_peaks[0]        = f(SLOT_SCANNER_PEAKS_R);
        d.scanner_dye_peaks[1]        = f(SLOT_SCANNER_PEAKS_G);
        d.scanner_dye_peaks[2]        = f(SLOT_SCANNER_PEAKS_B);
        d.scanner_balance_max_d       = f(SLOT_SCANNER_BALANCE_MAX_D);
        d.scanner_use_sample_bounds   = b(SLOT_SCANNER_USE_BOUNDS);
        d.scanner_min_sample_rgb[0]   = f(SLOT_SCANNER_MIN_R);
        d.scanner_min_sample_rgb[1]   = f(SLOT_SCANNER_MIN_G);
        d.scanner_min_sample_rgb[2]   = f(SLOT_SCANNER_MIN_B);
        d.scanner_max_sample_rgb[0]   = f(SLOT_SCANNER_MAX_R);
        d.scanner_max_sample_rgb[1]   = f(SLOT_SCANNER_MAX_G);
        d.scanner_max_sample_rgb[2]   = f(SLOT_SCANNER_MAX_B);
        d.scanner_opaque_density      = f(SLOT_SCANNER_OPAQUE_D);
        d.digital_base_read           = f(SLOT_DIGITAL_BASE_READ);
        d.digital_auto_shift[0]       = f(SLOT_DIGITAL_AUTO_SHIFT_R);
        d.digital_auto_shift[1]       = f(SLOT_DIGITAL_AUTO_SHIFT_G);
        d.digital_auto_shift[2]       = f(SLOT_DIGITAL_AUTO_SHIFT_B);
        d.digital_has_external_auto   = b(SLOT_DIGITAL_HAS_EXT_AUTO);
    }
    if (count >= SLOT_V4_COUNT) {
        d.scanner_chroma_denoise      = f(SLOT_SCANNER_CHROMA_DENOISE);
        d.scanner_luma_denoise        = f(SLOT_SCANNER_LUMA_DENOISE);
    }
    if (count >= SLOT_V4B_COUNT) {
        d.scanner_denoise_detail      = f(SLOT_SCANNER_DENOISE_DETAIL);
        d.scanner_denoise_size        = f(SLOT_SCANNER_DENOISE_SIZE);
    }
    if (count >= SLOT_V5_COUNT) {
        d.print_tone_mode             = u(SLOT_PRINT_TONE_MODE);
        d.print_tone_midtone_bias_ev  = f(SLOT_PRINT_TONE_MIDTONE_BIAS_EV);
        d.print_tone_shoulder_protect = f(SLOT_PRINT_TONE_SHOULDER_PROTECT);
        d.print_tone_shadow_open      = f(SLOT_PRINT_TONE_SHADOW_OPEN);
        d.print_tone_bpc_mode         = static_cast<int32_t>(std::lround(s[SLOT_PRINT_TONE_BPC_MODE]));
        d.print_user_trim_ev          = f(SLOT_PRINT_USER_TRIM_EV);
        d.meter_rect_px[0]            = f(SLOT_METER_RECT_X);
        d.meter_rect_px[1]            = f(SLOT_METER_RECT_Y);
        d.meter_rect_px[2]            = f(SLOT_METER_RECT_W);
        d.meter_rect_px[3]            = f(SLOT_METER_RECT_H);
        d.delivery_intent             = u(SLOT_DELIVERY_INTENT);
        d.delivery_limit_gamut        = u(SLOT_DELIVERY_LIMIT_GAMUT);
        d.delivery_flags              = u(SLOT_DELIVERY_FLAGS);
        d.delivery_code_lo            = f(SLOT_DELIVERY_CODE_LO);
        d.delivery_code_hi            = f(SLOT_DELIVERY_CODE_HI);
        d.print_finish_enable         = b(SLOT_PRINT_FINISH_ENABLE);
        d.print_finish_gains[0]       = f(SLOT_PRINT_FINISH_GAIN_R);
        d.print_finish_gains[1]       = f(SLOT_PRINT_FINISH_GAIN_G);
        d.print_finish_gains[2]       = f(SLOT_PRINT_FINISH_GAIN_B);
        d.print_finish_highlights     = f(SLOT_PRINT_FINISH_HIGHLIGHTS);
        d.print_finish_shadows        = f(SLOT_PRINT_FINISH_SHADOWS);
        d.print_finish_saturation     = f(SLOT_PRINT_FINISH_SATURATION);
        d.print_finish_vibrance       = f(SLOT_PRINT_FINISH_VIBRANCE);
    }
    if (count >= SLOT_V5B_COUNT) {
        d.meter_rect_explicit = b(SLOT_METER_RECT_EXPLICIT);
    }
    if (count >= SLOT_V6_COUNT) {
        d.print_hdr_headroom_stops   = f(SLOT_PRINT_HDR_HEADROOM_STOPS);
        d.print_hdr_shoulder         = f(SLOT_PRINT_HDR_SHOULDER);
        d.print_hdr_specular_expand  = f(SLOT_PRINT_HDR_SPECULAR_EXPAND);
        d.print_hdr_highlight_chroma = f(SLOT_PRINT_HDR_HIGHLIGHT_CHROMA);
    }
    if (count >= SLOT_V7_COUNT) {
        d.emulsion_glow_scale   = f(SLOT_EMULSION_GLOW_SCALE);
        d.output_softness_scale = f(SLOT_OUTPUT_SOFTNESS_SCALE);
        d.lens_optics_preset    = std::min(u(SLOT_LENS_OPTICS_PRESET), 3u);
    }
    if (count >= SLOT_V8_COUNT) {
        d.base_thickness_um_override     = f(SLOT_BASE_THICKNESS_UM_OVERRIDE);
        d.base_refractive_index_override = f(SLOT_BASE_REFRACTIVE_INDEX_OVERRIDE);
        d.base_support_mode              = std::min(u(SLOT_BASE_SUPPORT_MODE), 2u);
    }
    if (count >= SLOT_COUNT) {
        d.lens_use_custom_filter = b(SLOT_LENS_FILTER);
        d.lens_filter_metering   = std::min(u(SLOT_LENS_FILTER_METERING), 2u);
        for (uint32_t i = 0; i < 81u; ++i) d.lens_custom_filter_trans[i] = f(SLOT_LENS_TRANSMITTANCE + i);
    }
}

EMSCRIPTEN_KEEPALIVE
uint32_t vogel_slot_count() {
    return static_cast<uint32_t>(SLOT_COUNT);
}

EMSCRIPTEN_KEEPALIVE
int vogel_render_still(void* handle,
                       uint32_t roi_x, uint32_t roi_y, uint32_t roi_w, uint32_t roi_h,
                       uint32_t bit_depth, uint8_t* out_ptr) {
    vogel_js_clear_gpu_error();
    g_wasm_error.clear();
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng || !eng->still || !eng->in_surface || !out_ptr || roi_w == 0 || roi_h == 0) {
        g_wasm_error = "vogel_render_still: invalid state or arguments";
        return 0;
    }

    const bool is16 = (bit_depth == 16u);
    const bool is32f = (bit_depth == 32u);
    const ff_pixel_format_t fmt = (is16 || is32f) ? FF_FMT_RGBA16_FLOAT : FF_FMT_RGBA8_UNORM;
    if (!eng->ensureOutputSurface(roi_w, roi_h, fmt)) return 0;

    ff_roi_rect_t roi{roi_x, roi_y, roi_w, roi_h};
    const bool isFull = (roi_x == 0u && roi_y == 0u && roi_w == eng->in_w && roi_h == eng->in_h);

    ff_still_render_result_t rr{};
    if (ff_still_render(eng->still, eng->in_surface, eng->in_hash,
                        &eng->desc, isFull ? nullptr : &roi,
                        eng->out_surface, &rr) != FF_OK) {
        captureError("ff_still_render failed");
        return 0;
    }

    if (!is16 && !is32f) {
        ff_host_buffer_view_t hv{};
        hv.data = out_ptr;
        hv.width = roi_w;
        hv.height = roi_h;
        hv.row_stride_bytes = roi_w * 4u;
        hv.pixel_format = FF_FMT_RGBA8_UNORM;
        if (ff_surface_readback_host(eng->ctx, eng->out_surface, &hv) != FF_OK) {
            captureError("ff_surface_readback_host(rgba8) failed");
            return 0;
        }
        eng->updateInvalidMaskForActiveDesc();
        if (eng->invalid_mask_has_any && eng->invalid_mask.size() == size_t(eng->in_w) * eng->in_h) {
            const uint8_t* mask = eng->invalid_mask.data();
            for (uint32_t y = 0; y < roi_h; ++y) {
                const size_t srcRow = size_t(roi_y + y) * eng->in_w + roi_x;
                uint8_t* dstRow = out_ptr + size_t(y) * roi_w * 4u;
                for (uint32_t x = 0; x < roi_w; ++x) {
                    if (mask[srcRow + x]) {
                        dstRow[x * 4u + 0u] = 0u;
                        dstRow[x * 4u + 1u] = 0u;
                        dstRow[x * 4u + 2u] = 0u;
                        dstRow[x * 4u + 3u] = 255u;
                    }
                }
            }
        }
        return 1;
    }

    const size_t nVals = static_cast<size_t>(roi_w) * static_cast<size_t>(roi_h) * 4u;
    eng->f16_scratch.resize(nVals);
    ff_host_buffer_view_t hv{};
    hv.data = eng->f16_scratch.data();
    hv.width = roi_w;
    hv.height = roi_h;
    hv.row_stride_bytes = roi_w * 8u;
    hv.pixel_format = FF_FMT_RGBA16_FLOAT;
    if (ff_surface_readback_host(eng->ctx, eng->out_surface, &hv) != FF_OK) {
        captureError("ff_surface_readback_host(rgba16f) failed");
        return 0;
    }
    eng->updateInvalidMaskForActiveDesc();
    const bool applyMask = eng->invalid_mask_has_any &&
                           eng->invalid_mask.size() == size_t(eng->in_w) * eng->in_h;
    if (is32f) {
        auto* dst32 = reinterpret_cast<float*>(out_ptr);
        for (size_t i = 0; i < nVals; ++i) {
            dst32[i] = float16ToFloat32(eng->f16_scratch[i]);
        }
        if (applyMask) {
            const uint8_t* mask = eng->invalid_mask.data();
            for (uint32_t y = 0; y < roi_h; ++y) {
                const size_t srcRow = size_t(roi_y + y) * eng->in_w + roi_x;
                float* dstRow = dst32 + size_t(y) * roi_w * 4u;
                for (uint32_t x = 0; x < roi_w; ++x) {
                    if (mask[srcRow + x]) {
                        dstRow[x * 4u + 0u] = 0.0f;
                        dstRow[x * 4u + 1u] = 0.0f;
                        dstRow[x * 4u + 2u] = 0.0f;
                        dstRow[x * 4u + 3u] = 1.0f;
                    }
                }
            }
        }
    } else {
        auto* dst16 = reinterpret_cast<uint16_t*>(out_ptr);
        for (size_t i = 0; i < nVals; ++i) {
            const float v = std::clamp(float16ToFloat32(eng->f16_scratch[i]), 0.0f, 1.0f);
            dst16[i] = static_cast<uint16_t>(std::lround(v * 65535.0f));
        }
        if (applyMask) {
            const uint8_t* mask = eng->invalid_mask.data();
            for (uint32_t y = 0; y < roi_h; ++y) {
                const size_t srcRow = size_t(roi_y + y) * eng->in_w + roi_x;
                uint16_t* dstRow = dst16 + size_t(y) * roi_w * 4u;
                for (uint32_t x = 0; x < roi_w; ++x) {
                    if (mask[srcRow + x]) {
                        dstRow[x * 4u + 0u] = 0u;
                        dstRow[x * 4u + 1u] = 0u;
                        dstRow[x * 4u + 2u] = 0u;
                        dstRow[x * 4u + 3u] = 65535u;
                    }
                }
            }
        }
    }
    if (eng->f16_scratch.capacity() > 4u * 1024u * 1024u) {
        std::vector<uint16_t>().swap(eng->f16_scratch);
    }
    return 1;
}

EMSCRIPTEN_KEEPALIVE
void vogel_release_hdr_slot(void* handle, uint32_t slot) {
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng) return;
    eng->releaseHdrSlot(slot);
}

// Zero-readback GPU render into either hdr_master_surface[slot] (RGBA16Float linear Display P3)
// or out_surface (RGBA8Unorm). Returns the WebGPU texture handle ID in Module._vogelGpu.textures,
// or 0 on error.
EMSCRIPTEN_KEEPALIVE
uint32_t vogel_render_still_gpu(void* handle,
                                uint32_t slot,
                                uint32_t roi_x, uint32_t roi_y, uint32_t roi_w, uint32_t roi_h,
                                int is_linear_f16) {
    vogel_js_clear_gpu_error();
    g_wasm_error.clear();
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng || !eng->still || !eng->in_surface || roi_w == 0u || roi_h == 0u ||
        slot >= VogelWasmEngine::kHdrSlots) {
        g_wasm_error = "vogel_render_still_gpu: invalid state or arguments";
        return 0u;
    }

    ff_surface_t target = nullptr;
    if (is_linear_f16) {
        if (!eng->ensureHdrMasterSurface(slot, roi_w, roi_h)) return 0u;
        target = eng->hdr_master_surface[slot];
    } else {
        if (!eng->ensureOutputSurface(roi_w, roi_h, FF_FMT_RGBA8_UNORM)) return 0u;
        target = eng->out_surface;
    }

    ff_roi_rect_t roi{roi_x, roi_y, roi_w, roi_h};
    const bool isFull = (roi_x == 0u && roi_y == 0u && roi_w == eng->in_w && roi_h == eng->in_h);

    ff_still_render_result_t rr{};
    if (ff_still_render(eng->still, eng->in_surface, eng->in_hash,
                        &eng->desc, isFull ? nullptr : &roi,
                        target, &rr) != FF_OK) {
        captureError("ff_still_render failed");
        return 0u;
    }

    const uint32_t texId = static_cast<uint32_t>(ff_surface_gpu_handle_id(target));
    if (texId == 0u) {
        g_wasm_error = "vogel_render_still_gpu: invalid target GPU handle";
        return 0u;
    }

    // Apply scanned-negative bare-light invalid-pixel mask only when present on the active scan.
    eng->updateInvalidMaskForActiveDesc();
    if (eng->invalid_mask_has_any && eng->invalid_mask.size() == size_t(eng->in_w) * eng->in_h) {
        const uint8_t* mask = eng->invalid_mask.data();
        if (is_linear_f16) {
            const size_t nVals = static_cast<size_t>(roi_w) * static_cast<size_t>(roi_h) * 4u;
            eng->f16_scratch.resize(nVals);
            ff_host_buffer_view_t hv{};
            hv.data = eng->f16_scratch.data();
            hv.width = roi_w;
            hv.height = roi_h;
            hv.row_stride_bytes = roi_w * 8u;
            hv.pixel_format = FF_FMT_RGBA16_FLOAT;
            if (ff_surface_readback_host(eng->ctx, target, &hv) == FF_OK) {
                const uint16_t oneHalf = float32ToFloat16(1.0f);
                for (uint32_t y = 0u; y < roi_h; ++y) {
                    const size_t srcRow = size_t(roi_y + y) * eng->in_w + roi_x;
                    uint16_t* dstRow = eng->f16_scratch.data() + size_t(y) * roi_w * 4u;
                    for (uint32_t x = 0u; x < roi_w; ++x) {
                        if (mask[srcRow + x]) {
                            dstRow[x * 4u + 0u] = 0u;
                            dstRow[x * 4u + 1u] = 0u;
                            dstRow[x * 4u + 2u] = 0u;
                            dstRow[x * 4u + 3u] = oneHalf;
                        }
                    }
                }
                vogel_wasm_upload_tex_2d(
                    texId,
                    static_cast<uint32_t>(reinterpret_cast<uintptr_t>(eng->f16_scratch.data())),
                    roi_w * 8u, roi_w, roi_h);
            }
            if (eng->f16_scratch.capacity() > 4u * 1024u * 1024u) {
                std::vector<uint16_t>().swap(eng->f16_scratch);
            }
        } else {
            std::vector<uint8_t> tmp(size_t(roi_w) * size_t(roi_h) * 4u);
            ff_host_buffer_view_t hv{};
            hv.data = tmp.data();
            hv.width = roi_w;
            hv.height = roi_h;
            hv.row_stride_bytes = roi_w * 4u;
            hv.pixel_format = FF_FMT_RGBA8_UNORM;
            if (ff_surface_readback_host(eng->ctx, target, &hv) == FF_OK) {
                for (uint32_t y = 0u; y < roi_h; ++y) {
                    const size_t srcRow = size_t(roi_y + y) * eng->in_w + roi_x;
                    uint8_t* dstRow = tmp.data() + size_t(y) * roi_w * 4u;
                    for (uint32_t x = 0u; x < roi_w; ++x) {
                        if (mask[srcRow + x]) {
                            dstRow[x * 4u + 0u] = 0u;
                            dstRow[x * 4u + 1u] = 0u;
                            dstRow[x * 4u + 2u] = 0u;
                            dstRow[x * 4u + 3u] = 255u;
                        }
                    }
                }
                vogel_wasm_upload_tex_2d(
                    texId,
                    static_cast<uint32_t>(reinterpret_cast<uintptr_t>(tmp.data())),
                    roi_w * 4u, roi_w, roi_h);
            }
        }
    }
    return texId;
}

// Uploads CPU-computed linear Display P3 RGBA32F pixels (e.g. No Film) into hdr_master_surface[slot]
// so ISO 21496-1 adaptive compositing, overlays, and the 384-bin GPU histogram work uniformly.
EMSCRIPTEN_KEEPALIVE
uint32_t vogel_upload_linear_master_f32(void* handle,
                                        uint32_t slot,
                                        const float* rgba32f,
                                        uint32_t w, uint32_t h) {
    vogel_js_clear_gpu_error();
    g_wasm_error.clear();
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng || !eng->ctx || !rgba32f || w == 0u || h == 0u ||
        slot >= VogelWasmEngine::kHdrSlots) {
        g_wasm_error = "vogel_upload_linear_master_f32: invalid arguments";
        return 0u;
    }
    if (!eng->ensureHdrMasterSurface(slot, w, h)) return 0u;
    const uint32_t texId = static_cast<uint32_t>(ff_surface_gpu_handle_id(eng->hdr_master_surface[slot]));
    if (texId == 0u) return 0u;

    const size_t nPix = static_cast<size_t>(w) * static_cast<size_t>(h);
    eng->f16_scratch.resize(nPix * 4u);
    for (size_t i = 0; i < nPix; ++i) {
        eng->f16_scratch[i * 4u + 0u] = float32ToFloat16(rgba32f[i * 4u + 0u]);
        eng->f16_scratch[i * 4u + 1u] = float32ToFloat16(rgba32f[i * 4u + 1u]);
        eng->f16_scratch[i * 4u + 2u] = float32ToFloat16(rgba32f[i * 4u + 2u]);
        eng->f16_scratch[i * 4u + 3u] = float32ToFloat16(rgba32f[i * 4u + 3u]);
    }
    const int ok = vogel_wasm_upload_tex_2d(
        texId,
        static_cast<uint32_t>(reinterpret_cast<uintptr_t>(eng->f16_scratch.data())),
        w * 8u, w, h);
    if (eng->f16_scratch.capacity() > 4u * 1024u * 1024u) {
        std::vector<uint16_t>().swap(eng->f16_scratch);
    }
    if (!ok) {
        captureError("vogel_upload_linear_master_f32: texture upload failed");
        return 0u;
    }
    return texId;
}

// Dispatches HdrPreviewComposite.slang on hdr_master_surface[slot] -> hdr_composite_surface[slot].
// Returns the WebGPU texture handle ID of hdr_composite_surface[slot], or 0 on failure.
EMSCRIPTEN_KEEPALIVE
uint32_t vogel_hdr_composite_gpu(void* handle,
                                 uint32_t slot,
                                 uint32_t overlay_flags,
                                 int preview_sdr,
                                 int encode_srgb,
                                 int is_hdr_mode,
                                 float target_stops,
                                 float display_stops,
                                 float sdr_trim_ev,
                                 float sdr_rolloff) {
    vogel_js_clear_gpu_error();
    g_wasm_error.clear();
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng || !eng->ctx || slot >= VogelWasmEngine::kHdrSlots ||
        !eng->hdr_master_surface[slot] || eng->hdr_master_w[slot] == 0u || eng->hdr_master_h[slot] == 0u) {
        g_wasm_error = "vogel_hdr_composite_gpu: missing HDR master surface";
        return 0u;
    }
    const uint32_t w = eng->hdr_master_w[slot];
    const uint32_t h = eng->hdr_master_h[slot];
    if (!eng->ensureHdrCompositeSurface(slot, w, h)) return 0u;

    ff_hdr_composite_desc_t cd{};
    cd.overlay_flags          = preview_sdr
        ? (overlay_flags & ~static_cast<uint32_t>(FF_HDR_OVERLAY_HDR_ZONES))
        : overlay_flags;
    cd.preview_sdr            = preview_sdr ? 1 : 0;
    cd.encode_srgb            = encode_srgb ? 1 : 0;
    cd.is_hdr_mode            = is_hdr_mode ? 1 : 0;
    cd.target_headroom_stops  = target_stops;
    cd.display_headroom_stops = display_stops;
    cd.sdr_trim_ev            = sdr_trim_ev;
    cd.sdr_rolloff            = sdr_rolloff;

    if (ff_hdr_composite_preview(eng->ctx,
                                 eng->hdr_master_surface[slot],
                                 eng->hdr_master_surface[slot],
                                 &cd,
                                 eng->hdr_composite_surface[slot],
                                 nullptr) != FF_OK) {
        captureError("ff_hdr_composite_preview failed");
        return 0u;
    }
    return static_cast<uint32_t>(ff_surface_gpu_handle_id(eng->hdr_composite_surface[slot]));
}

// Dispatches HdrHistogramReduce.slang on hdr_master_surface[slot] and packs the exact 2816 uint32
// bins (4*384 + 5*256) and 16 scalar metadata values expected by Flutter HistogramData.
EMSCRIPTEN_KEEPALIVE
int vogel_hdr_compute_histogram(void* handle,
                                uint32_t slot,
                                uint32_t gamut,
                                float target_stops,
                                float display_stops,
                                int is_hdr,
                                uint32_t* out_bins_2816,
                                double* out_meta_16) {
    vogel_js_clear_gpu_error();
    g_wasm_error.clear();
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng || !eng->ctx || slot >= VogelWasmEngine::kHdrSlots ||
        !eng->hdr_master_surface[slot] || !out_bins_2816 || !out_meta_16) {
        g_wasm_error = "vogel_hdr_compute_histogram: invalid state or arguments";
        return 0;
    }
    ff_hdr_histogram_t hist{};
    if (ff_hdr_compute_histogram(eng->ctx,
                                 eng->hdr_master_surface[slot],
                                 static_cast<ff_display_gamut_t>(gamut),
                                 target_stops,
                                 display_stops,
                                 is_hdr ? 1 : 0,
                                 1024u,
                                 &hist) != FF_OK) {
        captureError("ff_hdr_compute_histogram failed");
        return 0;
    }
    std::memcpy(out_bins_2816 +    0u, hist.red,       384u * sizeof(uint32_t));
    std::memcpy(out_bins_2816 +  384u, hist.green,     384u * sizeof(uint32_t));
    std::memcpy(out_bins_2816 +  768u, hist.blue,      384u * sizeof(uint32_t));
    std::memcpy(out_bins_2816 + 1152u, hist.luma,      384u * sizeof(uint32_t));
    std::memcpy(out_bins_2816 + 1536u, hist.chroma_cb, 256u * sizeof(uint32_t));
    std::memcpy(out_bins_2816 + 1792u, hist.chroma_cr, 256u * sizeof(uint32_t));
    std::memcpy(out_bins_2816 + 2048u, hist.oklab_l,   256u * sizeof(uint32_t));
    std::memcpy(out_bins_2816 + 2304u, hist.oklab_a,   256u * sizeof(uint32_t));
    std::memcpy(out_bins_2816 + 2560u, hist.oklab_b,   256u * sizeof(uint32_t));

    out_meta_16[0]  = static_cast<double>(hist.valid_pixel_count);
    out_meta_16[1]  = static_cast<double>(hist.shadow_clip_rgb[0]);
    out_meta_16[2]  = static_cast<double>(hist.shadow_clip_rgb[1]);
    out_meta_16[3]  = static_cast<double>(hist.shadow_clip_rgb[2]);
    out_meta_16[4]  = static_cast<double>(hist.sdr_clip_rgb[0]);
    out_meta_16[5]  = static_cast<double>(hist.sdr_clip_rgb[1]);
    out_meta_16[6]  = static_cast<double>(hist.sdr_clip_rgb[2]);
    out_meta_16[7]  = static_cast<double>(hist.hdr_target_clip_rgb[0]);
    out_meta_16[8]  = static_cast<double>(hist.hdr_target_clip_rgb[1]);
    out_meta_16[9]  = static_cast<double>(hist.hdr_target_clip_rgb[2]);
    out_meta_16[10] = static_cast<double>(hist.display_clip_rgb[0]);
    out_meta_16[11] = static_cast<double>(hist.display_clip_rgb[1]);
    out_meta_16[12] = static_cast<double>(hist.display_clip_rgb[2]);
    out_meta_16[13] = static_cast<double>(hist.hdr_pixel_count);
    out_meta_16[14] = static_cast<double>(hist.max_peak_linear);
    out_meta_16[15] = hist.gpu_ms;
    return 1;
}

// Fallback readback of hdr_composite_surface[slot] (encoded [0..1]) into RGBA8 bytes.
EMSCRIPTEN_KEEPALIVE
int vogel_readback_composite_rgba8(void* handle,
                                   uint32_t slot,
                                   uint8_t* out_rgba8,
                                   uint32_t w, uint32_t h) {
    vogel_js_clear_gpu_error();
    g_wasm_error.clear();
    auto* eng = static_cast<VogelWasmEngine*>(handle);
    if (!eng || !eng->ctx || !out_rgba8 || slot >= VogelWasmEngine::kHdrSlots ||
        !eng->hdr_composite_surface[slot] ||
        eng->hdr_composite_w[slot] != w || eng->hdr_composite_h[slot] != h) {
        g_wasm_error = "vogel_readback_composite_rgba8: invalid state or dimensions";
        return 0;
    }
    const size_t nVals = static_cast<size_t>(w) * static_cast<size_t>(h) * 4u;
    eng->f16_scratch.resize(nVals);
    ff_host_buffer_view_t hv{};
    hv.data = eng->f16_scratch.data();
    hv.width = w;
    hv.height = h;
    hv.row_stride_bytes = w * 8u;
    hv.pixel_format = FF_FMT_RGBA16_FLOAT;
    if (ff_surface_readback_host(eng->ctx, eng->hdr_composite_surface[slot], &hv) != FF_OK) {
        captureError("ff_surface_readback_host(hdr_composite) failed");
        return 0;
    }
    for (size_t i = 0; i < nVals; ++i) {
        const float v = std::clamp(float16ToFloat32(eng->f16_scratch[i]), 0.0f, 1.0f);
        out_rgba8[i] = static_cast<uint8_t>(std::lround(v * 255.0f));
    }
    if (eng->f16_scratch.capacity() > 4u * 1024u * 1024u) {
        std::vector<uint16_t>().swap(eng->f16_scratch);
    }
    return 1;
}

} // extern "C"

#endif // defined(__EMSCRIPTEN__)
