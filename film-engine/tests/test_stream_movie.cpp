// A playing movie's stream, read from the real-time tables and drawn linear into an sRGB target, against
// the exact stream encoding sRGB in its shaders. At the sizes a movie plays at, on every GPU backend.
//
//   test_stream_movie <full_catalog.ffpack> <shader_dir> [verbose]

#include "film/capi/film_capi.h"
#include "test_gpu.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <functional>
#include <string>
#include <vector>

namespace {

struct Look {
    const char*      stock;
    const char*      print;
    ff_medium_kind_t medium;
    uint32_t         digital_style;
    uint32_t         print_tone;
    bool             auto_levels;
};

const Look kScreen = {"portra400", nullptr, FF_MEDIUM_DIGITAL_OUTPUT, 1u, 0u, false};
const Look kPrint  = {"gold200", "vision2383", FF_MEDIUM_TRANSMISSION_PRINT, 0u, 1u, false};
const Look kPaper  = {"gold200", "ektacolor-edge", FF_MEDIUM_REFLECTION_PAPER_COLOR, 0u, 1u, false};
const Look kSlide  = {"provia100f", nullptr, FF_MEDIUM_DIRECT_VIEW, 0u, 0u, true};
const Look kMono   = {"hp5plus400", nullptr, FF_MEDIUM_DIGITAL_OUTPUT, 1u, 0u, false};

struct Case {
    std::string                            name;
    Look                                   look;
    bool                                   grain = false;
    std::function<void(ff_stream_desc_t&)> set;
};

/// Ramps from deep shadow to past white, hue sweeps, and small lights well over white.
std::vector<float> scene(uint32_t w, uint32_t h) {
    std::vector<float> out(size_t{w} * h * 4u, 1.0f);
    for (uint32_t y = 0; y < h; ++y) {
        for (uint32_t x = 0; x < w; ++x) {
            const float u = (float(x) + 0.5f) / float(w), v = (float(y) + 0.5f) / float(h);
            float* rgb = &out[(size_t{y} * w + x) * 4u];
            const int band = int(v * 9.0f);
            for (int c = 0; c < 3; ++c) rgb[c] = 0.004f * std::pow(2.0f, 9.0f * u);
            if (band % 3 != 0) {
                const float hue = 6.2831853f * (u * 2.0f + 0.13f * float(band));
                const float sat = 0.12f * float(band % 7), level = 0.05f + 0.22f * v;
                for (int c = 0; c < 3; ++c) rgb[c] = level * (1.0f + sat * std::cos(hue - 2.0943951f * float(c)));
            }
            const float cx = std::fmod(u * 11.0f, 1.0f) - 0.5f, cy = std::fmod(v * 6.0f, 1.0f) - 0.5f;
            if (cx * cx + cy * cy < 0.004f) { rgb[0] += 2.6f; rgb[1] += 2.2f; rgb[2] += 1.7f; }
        }
    }
    return out;
}

/// The sixth frame of a stream as RGBA8 codes; empty when it failed.
std::vector<uint8_t> render(ff_context_t ctx, const Case& c, bool playing, ff_surface_t in, uint32_t w, uint32_t h,
                            double& gpu_ms) {
    ff_stream_desc_t d;
    ff_stream_desc_init_default(&d);
    d.stock_id = c.look.stock;
    d.print_id = c.look.print;
    d.medium = c.look.medium;
    d.enable_grain = c.grain ? 1 : 0;
    d.digital_reference_style = c.look.digital_style;
    if (c.look.digital_style != 0u) { d.digital_paper_grade = 2.0f; d.digital_base_read = 0.62f; }
    d.print_tone_mode = c.look.print_tone;
    d.delivery_intent = FF_DELIVERY_SDR_BOUNDED;
    d.display_gamut = FF_GAMUT_DISPLAY_P3;
    d.enable_temporal_stats = c.look.auto_levels || c.look.print_tone ? 1 : 0;
    d.apply_ema_auto_exposure = c.look.auto_levels ? 1 : 0;
    d.ring_depth = 2;
    d.base_frame_seed = 7u;
    if (c.set) c.set(d);
    d.realtime = playing ? 1 : 0;
    d.display_transfer = playing ? FF_TRANSFER_LINEAR : FF_TRANSFER_SRGB;
    const ff_pixel_format_t format = playing ? FF_FMT_RGBA8_SRGB : FF_FMT_RGBA8_UNORM;

    ff_session_stream_t session = nullptr;
    ff_surface_t out = nullptr;
    std::vector<uint8_t> codes(size_t{w} * h * 4u);
    bool ok = ff_session_stream_create(ctx, &session) == FF_OK &&
              ff_surface_create(ctx, w, h, format, FF_USAGE_RENDER_TARGET | FF_USAGE_COPY_SRC | FF_USAGE_SAMPLED, &out) == FF_OK &&
              ff_stream_prepare(session, w, h, format, &d) == FF_OK;
    ff_stream_frame_result_t r{};
    for (int f = 0; f < 6 && ok; ++f) ok = ff_stream_render(session, in, &d, out, &r) == FF_OK;
    gpu_ms = r.gpu_ms;
    ff_host_buffer_view_t view{};
    view.data = codes.data();
    view.width = w;
    view.height = h;
    view.row_stride_bytes = w * 4u;
    view.pixel_format = format;
    ok = ok && ff_surface_readback_host(ctx, out, &view) == FF_OK;
    if (!ok) std::printf("  %s (%s): %s\n", c.name.c_str(), playing ? "playing" : "exact", ff_last_error_message());
    if (out) ff_surface_destroy(ctx, out);
    if (session) ff_session_stream_destroy(session);
    return ok ? codes : std::vector<uint8_t>{};
}

} // namespace

int main(int argc, char** argv) {
    if (argc < 3) return 2;
    const bool verbose = argc > 3;
    ff_context_desc_t cd{};
    cd.backend = test_gpu_backend(argv[2]);
    cd.initial_pack_path = argv[1];
    cd.compiled_shader_dir = argv[2];
    cd.lut_cache_entries = 8;
    ff_context_t ctx = nullptr;
    if (ff_context_create(&cd, &ctx) != FF_OK) {
        std::printf("[FAIL] context: %s\n", ff_last_error_message());
        return 1;
    }
    const std::vector<Case> cases = {
        {"screen", kScreen, false, {}}, {"print", kPrint, false, {}}, {"paper", kPaper, false, {}},
        {"slide", kSlide, false, {}}, {"mono", kMono, false, {}},
        {"screen grain", kScreen, true, {}}, {"print grain", kPrint, true, {}}, {"slide grain", kSlide, true, {}},
        {"mono grain", kMono, true, {}},
        {"screen, exposure +2", kScreen, false, [](ff_stream_desc_t& d) { d.exposure_ev = 2.0f; }},
        {"screen, halation x2", kScreen, false, [](ff_stream_desc_t& d) { d.halation_scale = 2.0f; }},
        {"screen, 16 mm", kScreen, false, [](ff_stream_desc_t& d) { d.gate_width_mm = 10.26f; d.gate_height_mm = 7.49f; }},
        {"print, softness x3", kPrint, false, [](ff_stream_desc_t& d) { d.output_softness_scale = 3.0f; }},
        // What the tables leave to the exact shaders still has to come out encoded by the target.
        {"screen, output grade", kScreen, false, [](ff_stream_desc_t& d) {
            d.enable_output_grade = 1; d.grade_exposure_ev = 0.4f; d.grade_contrast = 1.2f; d.grade_saturation = 1.3f; }},
        {"print, scene colour", kPrint, false, [](ff_stream_desc_t& d) { d.scene_saturation_offset = 0.4f; d.scene_vibrance = 0.5f; }},
    };
    int failures = 0;
    for (const auto& [w, h] : {std::pair{975u, 549u}, std::pair{497u, 882u}, std::pair{1920u, 1080u}}) {
        const std::vector<float> light = scene(w, h);
        ff_surface_t in = nullptr;
        ff_host_buffer_view_t src{};
        src.data = const_cast<float*>(light.data());
        src.width = w;
        src.height = h;
        src.row_stride_bytes = w * 16u;
        src.pixel_format = FF_FMT_RGBA32_FLOAT;
        if (ff_surface_upload_host(ctx, &src, &in) != FF_OK) {
            std::printf("[FAIL] %ux%u scene: %s\n", w, h, ff_last_error_message());
            return 1;
        }
        for (const Case& c : cases) {
            double exact_ms = 0.0, playing_ms = 0.0;
            const std::vector<uint8_t> a = render(ctx, c, false, in, w, h, exact_ms);
            const std::vector<uint8_t> b = render(ctx, c, true, in, w, h, playing_ms);
            if (a.empty() || b.empty()) {
                std::printf("[FAIL] %ux%u %s: did not render\n", w, h, c.name.c_str());
                ++failures;
                continue;
            }
            std::vector<size_t> steps(256, 0u);
            double sum = 0.0, sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0;
            for (size_t i = 0; i < a.size(); ++i) {
                if (i % 4u == 3u) continue;
                const int e = std::abs(int(a[i]) - int(b[i]));
                ++steps[size_t(e)];
                sum += e;
                sa += a[i]; sb += b[i]; saa += double(a[i]) * a[i]; sbb += double(b[i]) * b[i];
            }
            const double n = double(a.size() / 4u * 3u);
            const double spread = std::sqrt((sbb / n - (sb / n) * (sb / n)) / (saa / n - (sa / n) * (sa / n)));
            size_t left = size_t(n * 0.001);
            int p999 = 255;
            while (p999 > 0 && steps[size_t(p999)] <= left) left -= steps[size_t(p999--)];
            // Grain draws other crystals on the tables: only its strength and the picture under it can agree.
            const bool edited = c.set && (c.name.find("grade") != std::string::npos || c.name.find("colour") != std::string::npos);
            const bool ok = c.grain ? std::abs(sa - sb) / n < 0.5 && std::abs(spread - 1.0) < 0.02
                                    : sum / n < (c.look.print ? 0.8 : 0.5) && p999 <= (edited ? 8 : c.look.print ? 5 : 3);
            if (!ok || verbose) {
                std::printf("[%s] %ux%u %-24s mean %.3f p99.9 %d bias %+.3f spread %.4f  gpu %.2f -> %.2f ms\n",
                            ok ? "PASS" : "FAIL", w, h, c.name.c_str(), sum / n, p999, (sb - sa) / n, spread, exact_ms, playing_ms);
            }
            failures += ok ? 0 : 1;
        }
        ff_surface_destroy(ctx, in);
    }
    ff_context_destroy(ctx);
    std::printf("[STREAM MOVIE] %zu settings at three sizes, %d failure(s)\n", cases.size(), failures);
    return failures ? 1 : 0;
}
