// The table-driven real-time stream against the fused shaders it stands in for. Every setting a live
// stream can carry is rendered both ways, at 4K and at 1080p, from the same camera planes: a setting
// the tables miss, or hold on to after it changed, shows here as a different picture.
//
//   test_stream_realtime_tables <full_catalog.ffpack> <metal shader dir>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "film/capi/film_capi.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <functional>
#include <string>
#include <vector>

namespace {

int gFailures = 0;
float gW = 0.0f, gH = 0.0f;   // the frame being tested, for settings in pixels

struct Look {
    const char*      stock;
    const char*      print;
    ff_medium_kind_t medium;
    uint32_t         digitalStyle;
    uint32_t         printTone;
};

const Look kScreen = {"portra400", nullptr, FF_MEDIUM_DIGITAL_OUTPUT, 1u, 0u};
const Look kPrint  = {"gold200", "vision2383", FF_MEDIUM_TRANSMISSION_PRINT, 0u, 1u};
const Look kPaper  = {"gold200", "ektacolor-edge", FF_MEDIUM_REFLECTION_PAPER_COLOR, 0u, 1u};
const Look kSlide  = {"provia100f", nullptr, FF_MEDIUM_DIRECT_VIEW, 0u, 0u};
const Look kMono   = {"hp5plus400", nullptr, FF_MEDIUM_DIGITAL_OUTPUT, 1u, 0u};
const Look kTung   = {"cinestill800t", "vision2383", FF_MEDIUM_TRANSMISSION_PRINT, 0u, 1u};

enum class Input { X420, NV12, Scene };

struct Case {
    std::string                            name;
    Look                                   look;
    std::function<void(ff_stream_desc_t&)> set;      // applied from frame `changeAt`
    Input                                  input = Input::X420;
    uint32_t                               changeAt = 0;
    bool                                   grain = false;
};

struct Planes {
    id<MTLTexture> x420Luma, x420Chroma, nv12Luma, nv12Chroma, scene;
};

constexpr float kHeadroom = 3.7743f;

float hlgEncode(float e) {
    const float a = 0.17883277f, b = 0.28466892f, c = 0.55991073f;
    e = std::clamp(e, 0.0f, 1.0f);
    return e <= 1.0f / 12.0f ? std::sqrt(3.0f * e) : a * std::log(12.0f * e - b) + c;
}

float srgbEncode(float v) {
    v = std::clamp(v, 0.0f, 1.0f);
    return v <= 0.0031308f ? 12.92f * v : 1.055f * std::pow(v, 1.0f / 2.4f) - 0.055f;
}

uint16_t half(float f) { __fp16 h = f; uint16_t u; memcpy(&u, &h, 2); return u; }
float    full(uint16_t u) { __fp16 h; memcpy(&h, &u, 2); return h; }

// Ramps from deep shadow to past white, hue sweeps, and small lights well over white.
void scenePixel(float u, float v, float rgb[3]) {
    const float ramp = 0.004f * std::pow(2.0f, 9.0f * u);
    const int   band = static_cast<int>(v * 9.0f);
    rgb[0] = rgb[1] = rgb[2] = ramp;
    if (band % 3 != 0) {
        const float hue = 6.2831853f * (u * 2.0f + 0.13f * static_cast<float>(band));
        const float sat = 0.12f * static_cast<float>(band % 7), level = 0.05f + 0.22f * v;
        for (int c = 0; c < 3; ++c) rgb[c] = level * (1.0f + sat * std::cos(hue - 2.0943951f * static_cast<float>(c)));
    }
    const float cx = std::fmod(u * 11.0f, 1.0f) - 0.5f, cy = std::fmod(v * 6.0f, 1.0f) - 0.5f;
    if (cx * cx + cy * cy < 0.004f) { rgb[0] += 2.6f; rgb[1] += 2.2f; rgb[2] += 1.7f; }
}

Planes makePlanes(id<MTLDevice> device, uint32_t w, uint32_t h) {
    std::vector<uint16_t> y10(size_t(w) * h), c10(size_t(w / 2) * (h / 2) * 2), lin(size_t(w) * h * 4);
    std::vector<uint8_t>  y8(y10.size()), c8(c10.size());
    std::vector<float>    acc(size_t(w / 2) * (h / 2) * 4, 0.0f);
    for (uint32_t y = 0; y < h; ++y) {
        for (uint32_t x = 0; x < w; ++x) {
            float rgb[3], s[3], d[3];
            scenePixel((x + 0.5f) / w, (y + 0.5f) / h, rgb);
            const size_t i = size_t(y) * w + x, ci = (size_t(y / 2) * (w / 2) + x / 2) * 4;
            for (int c = 0; c < 3; ++c) {
                s[c] = hlgEncode(rgb[c] / kHeadroom);
                d[c] = srgbEncode(rgb[c]);
                lin[i * 4 + c] = half(rgb[c]);
            }
            lin[i * 4 + 3] = half(1.0f);
            const float yh = 0.2627f * s[0] + 0.6780f * s[1] + 0.0593f * s[2];
            const float ys = 0.2126f * d[0] + 0.7152f * d[1] + 0.0722f * d[2];
            y10[i] = static_cast<uint16_t>(std::lround(64.0f + 876.0f * yh)) << 6;
            y8[i]  = static_cast<uint8_t>(std::lround(255.0f * ys));
            acc[ci] += 0.25f * (s[2] - yh) / 1.8814f;     acc[ci + 1] += 0.25f * (s[0] - yh) / 1.4746f;
            acc[ci + 2] += 0.25f * (d[2] - ys) / 1.8556f; acc[ci + 3] += 0.25f * (d[0] - ys) / 1.5748f;
        }
    }
    for (size_t i = 0; i < acc.size() / 4; ++i) {
        for (int c = 0; c < 2; ++c) {
            c10[2 * i + c] = static_cast<uint16_t>(std::lround(512.0f + 896.0f * acc[4 * i + c])) << 6;
            c8[2 * i + c]  = static_cast<uint8_t>(std::clamp(std::lround(128.0f + 255.0f * acc[4 * i + 2 + c]), 0l, 255l));
        }
    }
    auto make = [&](MTLPixelFormat f, uint32_t tw, uint32_t th, const void* bytes, size_t row) {
        MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:tw height:th mipmapped:NO];
        d.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> t = [device newTextureWithDescriptor:d];
        [t replaceRegion:MTLRegionMake2D(0, 0, tw, th) mipmapLevel:0 withBytes:bytes bytesPerRow:row];
        return t;
    };
    return {make(MTLPixelFormatR16Unorm, w, h, y10.data(), size_t(w) * 2),
            make(MTLPixelFormatRG16Unorm, w / 2, h / 2, c10.data(), size_t(w / 2) * 4),
            make(MTLPixelFormatR8Unorm, w, h, y8.data(), w),
            make(MTLPixelFormatRG8Unorm, w / 2, h / 2, c8.data(), size_t(w / 2) * 2),
            make(MTLPixelFormatRGBA16Float, w, h, lin.data(), size_t(w) * 8)};
}

// The seventh frame of a stream, sRGB-encoded in 8-bit steps, RGB. Empty when the stream failed.
std::vector<float> render(const Case& c, bool tables, uint32_t w, uint32_t h, const Planes& planes,
                          id<MTLDevice> device, id<MTLCommandQueue> queue, ff_context_t ctx) {
    ff_stream_desc_t d;
    ff_stream_desc_init_default(&d);
    d.stock_id = c.look.stock;
    d.print_id = c.look.print;
    d.medium = c.look.medium;
    d.enable_grain = c.grain ? 1 : 0;
    d.digital_reference_style = c.look.digitalStyle;
    if (c.look.digitalStyle != 0u) { d.digital_paper_grade = 2.0f; d.digital_base_read = 0.62f; }
    d.print_tone_mode = c.look.printTone;
    d.delivery_intent = c.look.printTone ? FF_DELIVERY_SDR_BOUNDED : FF_DELIVERY_LEGACY;
    d.display_gamut = FF_GAMUT_DISPLAY_P3;
    d.display_transfer = FF_TRANSFER_LINEAR;
    d.enable_temporal_stats = c.look.printTone ? 1 : 0;
    d.apply_ema_auto_exposure = 0;
    d.ring_depth = 3;
    d.base_frame_seed = 7u;
    d.realtime = tables ? 1 : 0;
    if (c.changeAt == 0u && c.set) c.set(d);

    ff_session_stream_t session = nullptr;
    if (ff_session_stream_create(ctx, &session) != FF_OK) return {};
    MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                 width:w height:h mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModeShared;
    id<MTLTexture> out = [device newTextureWithDescriptor:td];
    bool ok = ff_stream_prepare(session, w, h, FF_FMT_RGBA16_FLOAT, &d) == FF_OK;

    const bool nv12 = c.input == Input::NV12;
    ff_ycbcr_input_desc_t in{};
    in.luma   = {FF_GPU_METAL, (__bridge void*)(nv12 ? planes.nv12Luma : planes.x420Luma), w, h,
                 nv12 ? FF_FMT_R8_UNORM : FF_FMT_R16_UNORM, 0};
    in.chroma = {FF_GPU_METAL, (__bridge void*)(nv12 ? planes.nv12Chroma : planes.x420Chroma), w / 2, h / 2,
                 nv12 ? FF_FMT_RG8_UNORM : FF_FMT_RG16_UNORM, 0};
    in.mode = nv12 ? 1u : 0u;
    in.source_a = nv12 ? 1u : 0u;
    in.scene_scale = nv12 ? 1.0f : kHeadroom;
    in.input_gain = 1.0f;
    in.mat_to_rec2020[0] = in.mat_to_rec2020[4] = in.mat_to_rec2020[8] = 1.0f;
    const ff_external_gpu_surface_t scene{FF_GPU_METAL, (__bridge void*)planes.scene, w, h, FF_FMT_RGBA16_FLOAT, 0};
    const ff_external_gpu_surface_t target{FF_GPU_METAL, (__bridge void*)out, w, h, FF_FMT_RGBA16_FLOAT, 2};
    for (uint32_t f = 0; f < 7u && ok; ++f) {
        if (f == c.changeAt && f > 0u && c.set) {
            c.set(d);
            // As a camera does on an edit: prepared again when the engine asks for it, or carried on with.
            ok = ff_stream_prepare(session, w, h, FF_FMT_RGBA16_FLOAT, &d) == FF_OK;
        }
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        ff_stream_frame_result_t r{};
        ok = ok && (c.input == Input::Scene
            ? ff_stream_encode_metal_command_buffer(session, (__bridge void*)cb, &scene, &d, &target, &r)
            : ff_stream_encode_metal_ycbcr_command_buffer(session, (__bridge void*)cb, &in, &d, &target, &r)) == FF_OK;
        if (!ok) break;
        [cb commit];
        [cb waitUntilCompleted];   // one at a time, so both ways meter the same frames
        ok = cb.status == MTLCommandBufferStatusCompleted;
    }
    if (!ok) std::printf("  %s (%s): %s\n", c.name.c_str(), tables ? "tables" : "fused", ff_last_error_message());
    ff_session_stream_destroy(session);
    if (!ok) return {};
    std::vector<uint16_t> px(size_t(w) * h * 4);
    [out getBytes:px.data() bytesPerRow:size_t(w) * 8 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    std::vector<float> rgb(size_t(w) * h * 3);
    for (size_t i = 0; i < size_t(w) * h; ++i)
        for (int k = 0; k < 3; ++k) {
            const float v = full(px[i * 4 + k]);
            // Past white the curve carries on, so that an HDR picture is compared over all of its range.
            rgb[i * 3 + k] = 255.0f * (v <= 1.0f ? srgbEncode(v) : 1.055f * std::pow(v, 1.0f / 2.4f) - 0.055f);
            if (!std::isfinite(rgb[i * 3 + k])) rgb[i * 3 + k] = 1e6f;
        }
    return rgb;
}

void check(const Case& c, uint32_t w, uint32_t h, const Planes& planes, id<MTLDevice> device,
           id<MTLCommandQueue> queue, ff_context_t ctx, bool verbose) {
    @autoreleasepool {
        const std::vector<float> a = render(c, false, w, h, planes, device, queue, ctx);
        const std::vector<float> b = render(c, true, w, h, planes, device, queue, ctx);
        if (a.empty() || b.empty()) {
            std::printf("[FAIL] %ux%u %s: did not render\n", w, h, c.name.c_str());
            ++gFailures;
            return;
        }
        std::vector<float> d(a.size());
        double mean = 0.0, sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0;
        for (size_t i = 0; i < a.size(); ++i) {
            d[i] = std::abs(a[i] - b[i]);
            mean += d[i];
            sa += a[i]; sb += b[i]; saa += double(a[i]) * a[i]; sbb += double(b[i]) * b[i];
        }
        const double n = static_cast<double>(a.size());
        const size_t worst = static_cast<size_t>(std::max_element(d.begin(), d.end()) - d.begin());
        const float  most = d[worst];
        const size_t at = static_cast<size_t>(0.999 * n);
        std::nth_element(d.begin(), d.begin() + static_cast<long>(at), d.end());
        const float  p999 = d[at];
        const double sdA = std::sqrt(saa / n - (sa / n) * (sa / n)), sdB = std::sqrt(sbb / n - (sb / n) * (sb / n));
        // Grain draws other crystals on the tables, so only its strength and the picture under it can agree.
        // Prints get more room: below 4K the older route read their colour tables tetrahedrally, where
        // every fused stream reads them trilinearly, and at 4K they are metered on an eighth-size frame.
        // Settings no live camera sends leave the tables, but not the packed light and the tapped blurs.
        const bool edited = c.name.find("grade") != std::string::npos || c.name.find("srgb") != std::string::npos ||
                            c.name.find("scene colour") != std::string::npos;
        const float room = c.look.print ? (edited ? 8.0f : 4.0f) : 2.0f;
        const bool ok = c.grain ? std::abs(sa - sb) / n < 0.35 && std::abs(sdA / sdB - 1.0) < 0.01
                                : mean / n < (c.look.print ? 0.55 : 0.35) && p999 < room;
        if (!ok || verbose)
            std::printf("[%s] %ux%u %-28s mean %.3f p99.9 %.2f max %.1f bias %+.3f spread %.4f"
                        "  worst at %zu,%zu/%zu %.1f for %.1f\n", ok ? "PASS" : "FAIL", w, h,
                        c.name.c_str(), mean / n, p999, most, (sb - sa) / n, sdB / sdA, worst / 3 % w, worst / 3 / w, worst % 3, b[worst], a[worst]);
        if (!ok) ++gFailures;
    }
}

std::vector<Case> cases() {
    using D = ff_stream_desc_t;
    std::vector<Case> all = {
        {"screen", kScreen, {}}, {"print", kPrint, {}}, {"paper", kPaper, {}}, {"slide", kSlide, {}},
        {"mono", kMono, {}}, {"tungsten print", kTung, {}},
        {"screen grain", kScreen, {}, Input::X420, 0u, true}, {"print grain", kPrint, {}, Input::X420, 0u, true},
        {"slide grain", kSlide, {}, Input::X420, 0u, true}, {"mono grain", kMono, {}, Input::X420, 0u, true},
        {"8-bit planes", kScreen, {}, Input::NV12}, {"8-bit planes print", kPrint, {}, Input::NV12},
        {"scene texture", kScreen, {}, Input::Scene}, {"scene texture print", kPrint, {}, Input::Scene},
        {"8-bit planes grain", kScreen, {}, Input::NV12, 0u, true}, {"scene texture grain", kScreen, {}, Input::Scene, 0u, true},
    };
    const std::vector<std::pair<const char*, std::function<void(D&)>>> settings = {
        {"exposure +2", [](D& d) { d.exposure_ev = 2.0f; }},
        {"exposure -2", [](D& d) { d.exposure_ev = -2.0f; }},
        {"push 1.5", [](D& d) { d.push_pull_stops = 1.5f; }},
        {"bleach bypass", [](D& d) { d.bleach_bypass = 0.7f; }},
        {"no halation", [](D& d) { d.enable_halation = 0; }},
        {"halation x2", [](D& d) { d.halation_scale = 2.0f; }},
        {"no couplers", [](D& d) { d.enable_dir = 0; }},
        {"couplers x1.6", [](D& d) { d.dir_scale = 1.6f; }},
        {"no mtf", [](D& d) { d.enable_mtf = 0; }},
        {"glow x2", [](D& d) { d.emulsion_glow_scale = 2.0f; }},
        {"softness x3", [](D& d) { d.output_softness_scale = 3.0f; }},
        {"16 mm", [](D& d) { d.gate_width_mm = 10.26f; d.gate_height_mm = 7.49f; }},
        {"6x7", [](D& d) { d.gate_width_mm = 69.5f; d.gate_height_mm = 56.0f; }},
        {"highlights and shadows", [](D& d) { d.scene_highlights = -0.8f; d.scene_shadows = 0.6f; }},
        {"scene colour", [](D& d) { d.scene_saturation_offset = 0.4f; d.scene_vibrance = 0.5f; }},
        {"white balance", [](D& d) { d.wb_gains[0] = 1.3f; d.wb_gains[2] = 0.75f; }},
        {"preflash", [](D& d) { d.camera_preflash = 0.05f; }},
        {"output grade", [](D& d) { d.enable_output_grade = 1; d.grade_exposure_ev = 0.4f; d.grade_contrast = 1.2f;
                                    d.grade_saturation = 1.3f; d.grade_highlights = -0.3f; }},
        {"print exposure", [](D& d) { d.print_exposure_ev = 0.5f; }},
        {"print hdr", [](D& d) { d.print_hdr_headroom_stops = 2.0f; d.print_hdr_shoulder = 0.5f; }},
        {"srgb out", [](D& d) { d.display_transfer = FF_TRANSFER_SRGB; d.display_gamut = FF_GAMUT_SRGB; }},
        {"dither", [](D& d) { d.display_dither_bits = 10u; }},
        {"gate", [](D& d) { d.gate_rect_px[0] = 0.04f * gW; d.gate_rect_px[1] = 0.05f * gH; d.gate_rect_px[2] = 0.95f * gW;
                            d.gate_rect_px[3] = 0.96f * gH; d.gate_radius_px = 6.0f; d.gate_corner_px = 20.0f; }},
        {"movie gate", [](D& d) { d.gate_rect_px[0] = 0.04f * gW; d.gate_rect_px[1] = 0.05f * gH; d.gate_rect_px[2] = 0.95f * gW;
                                  d.gate_rect_px[3] = 0.96f * gH; d.gate_radius_px = 2.0f; d.gate_corner_px = 30.0f;
                                  d.gate_tooth_px = 2.0f; }},
    };
    for (const Look& look : {kScreen, kPrint})
        for (const auto& [name, set] : settings)
            all.push_back({std::string(look.print ? "print, " : "screen, ") + name, look, set});
    // A control moved while the stream runs: the tables have to follow it.
    for (const auto& [name, set] : settings)
        all.push_back({std::string("moved, ") + name, kScreen, set, Input::X420, 4u});
    all.push_back({"screen grain, 16 mm", kScreen, settings[11].second, Input::X420, 0u, true});
    all.push_back({"screen grain, 6x7", kScreen, settings[12].second, Input::X420, 0u, true});
    all.push_back({"screen grain, bleach bypass", kScreen, settings[3].second, Input::X420, 0u, true});
    all.push_back({"screen grain x2", kScreen, [](D& d) { d.grain_scale = 2.0f; }, Input::X420, 0u, true});
    all.push_back({"screen grain size x3", kScreen, [](D& d) { d.grain_size_scale = 3.0f; }, Input::X420, 0u, true});
    all.push_back({"screen grain, one colour", kScreen, [](D& d) { d.grain_colour_scale = 0.0f; }, Input::X420, 0u, true});
    return all;
}

} // namespace

int main(int argc, char** argv) {
    @autoreleasepool {
        if (argc < 3) return 2;
        const bool verbose = argc > 3;             // any third argument: print every setting; it is also a name to look for
        const std::string only = argc > 3 ? argv[3] : "";
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> queue = [device newCommandQueue];
        ff_context_desc_t cd{};
        cd.backend = FF_GPU_METAL;
        cd.initial_pack_path = argv[1];
        cd.compiled_shader_dir = argv[2];
        cd.lut_cache_entries = 8;
        cd.transient_pool_bytes = 48u * 1024u * 1024u;
        ff_context_t ctx = nullptr;
        if (ff_context_create_metal(&cd, (__bridge void*)device, (__bridge void*)queue, &ctx) != FF_OK) {
            std::printf("[FAIL] context: %s\n", ff_last_error_message());
            return 1;
        }
        const std::vector<Case> all = cases();
        for (const auto& [w, h] : {std::pair{3840u, 2160u}, std::pair{1920u, 1080u}}) {
            gW = static_cast<float>(w);
            gH = static_cast<float>(h);
            const Planes planes = makePlanes(device, w, h);
            for (const Case& c : all) if (c.name.find(only) != std::string::npos) check(c, w, h, planes, device, queue, ctx, verbose);
        }
        ff_context_destroy(ctx);
        std::printf("[STREAM REAL-TIME TABLES] %zu settings at two sizes, %d failure(s)\n", all.size(), gFailures);
        return gFailures ? 1 : 0;
    }
}
