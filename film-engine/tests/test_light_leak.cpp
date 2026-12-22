// Light leak: Vogel's exposure-stage field against the Swift CPU reference, region/tile parity of a leaked
// frame through the C API, and "no leak = no change".
//
//   test_light_leak <pack.ffpack> <shader_dir> <light_leak_reference.txt> [<sweep.txt>]
//
// The reference file holds resolved blocks (ff_light_leak_t) and `LightLeak.exposure` at sample pixels of
// each case's frame; LightLeakTests.testVogelReferenceFixture in the Swift package writes it. The optional
// sweep file has the same format with more stocks, formats, cases and points.

#include "test_gpu.hpp"

#include "film/assets/pack_loader.hpp"
#include "film/capi/film_capi.h"
#include "film/compute/backend.hpp"
#include "film/graph/gpu_params.hpp"
#include "film/graph/light_leak.hpp"
#include "film/session/sessions.hpp"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iostream>
#include <map>
#include <optional>
#include <sstream>
#include <string>
#include <vector>

using namespace film::assets;
using namespace film::compute;
using namespace film::graph;
using namespace film::session;

namespace {

int g_failures = 0;

#define EXPECT_TRUE(cond, msg)                                                                  \
    do {                                                                                        \
        if (!(cond)) {                                                                          \
            std::cerr << "[FAIL] " << __FILE__ << ":" << __LINE__ << " (" << (msg)              \
                      << "): condition `" #cond "` failed\n";                                   \
            ++g_failures;                                                                       \
        }                                                                                       \
    } while (0)

struct Point {
    uint32_t x = 0, y = 0;
    float    ref[3] = {0.0f, 0.0f, 0.0f};
};

struct Case {
    std::string        name;
    std::string        stock;
    uint32_t           width = 0, height = 0;
    float              camera_ev = 0.0f;
    LightLeakParamsGPU block{};
    std::vector<Point> points;

    std::string source() const {
        for (const char* s : {"cameraBack", "cameraFront", "cassetteLips"}) {
            if (name.find(s) != std::string::npos) return s;
        }
        return "?";
    }
};

std::vector<Case> loadCases(const std::string& path) {
    std::vector<Case> cases;
    std::ifstream f(path);
    std::string line;
    Case cur;
    while (std::getline(f, line)) {
        if (line.empty() || line[0] == '#') continue;
        std::istringstream in(line);
        std::string tag;
        in >> tag;
        if (tag == "case") {
            cur = Case{};
            in >> cur.name >> cur.stock >> cur.width >> cur.height >> cur.camera_ev;
        } else if (tag == "block") {
            float* fl = reinterpret_cast<float*>(&cur.block);
            for (int i = 0; i < 104; ++i) {
                if (i >= 16 && i < 20) {
                    uint32_t u = 0;
                    in >> u;
                    std::memcpy(fl + i, &u, 4);
                } else {
                    std::string tok;
                    in >> tok;
                    fl[i] = std::strtof(tok.c_str(), nullptr);
                }
            }
        } else if (tag == "point") {
            Point p;
            in >> p.x >> p.y >> p.ref[0] >> p.ref[1] >> p.ref[2];
            cur.points.push_back(p);
        } else if (tag == "end") {
            cases.push_back(cur);
        }
    }
    return cases;
}

float halfToFloat(uint16_t h) {
    const uint32_t sign = (h >> 15) & 1u, exp = (h >> 10) & 0x1Fu, man = h & 0x3FFu;
    float v;
    if (exp == 0) v = std::ldexp(static_cast<float>(man), -24);
    else if (exp == 31) v = man ? NAN : INFINITY;
    else v = std::ldexp(static_cast<float>(man | 0x400u), static_cast<int>(exp) - 25);
    return sign ? -v : v;
}

GpuTextureHandle uploadScene(IGpuDevice& dev, uint32_t w, uint32_t h, const std::vector<float>& rgba) {
    auto tex = dev.createTexture({w, h, 1, PixelFormat::RGBA32Float, TextureDim::Tex2D,
                                  TextureUsage::Sampled | TextureUsage::CopyDst, "LeakTestScene"});
    dev.uploadTexture2D(tex, {reinterpret_cast<const uint8_t*>(rgba.data()), rgba.size() * sizeof(float)}, w * 16);
    return tex;
}

// The exposure stage over a whole w x h frame, read back as float RGB per pixel.
bool exposeFrame(RenderContext& ctx, GpuTextureHandle scene, GpuTextureHandle lut, uint32_t w, uint32_t h,
                 float camera_ev, const LightLeakParamsGPU* leak, uint32_t stride, std::vector<float>& out) {
    IGpuDevice& dev = ctx.device();
    const uint32_t ow = (w + stride - 1u) / stride, oh = (h + stride - 1u) / stride;
    auto exp = dev.createTexture({ow, oh, 1, PixelFormat::RGBA16Float, TextureDim::Tex2D,
                                  TextureUsage::Sampled | TextureUsage::Storage | TextureUsage::CopySrc, "LeakTestExpose"});
    if (!exp.valid()) return false;
    static GpuComputePipelineHandle plain{};
    if (!plain.valid()) plain = dev.createComputePipeline("upstream_expose", "upstreamExpose", false);

    const auto lutDesc = dev.textureDesc(lut);
    UpstreamExposeParamsGPU up{};
    up.width = ow;
    up.height = oh;
    up.lut_grid_n = std::max(lutDesc.width, 2u);
    up.lut_albedo_slices = (lutDesc.depth >= 9u && (lutDesc.depth % 3u) == 0u) ? (lutDesc.depth / 3u) : 1u;
    const auto& reflPrior = ctx.runtime().lutCache().reflectancePrior();
    up.lut_ceil_soft_band = (reflPrior && reflPrior->isRPR3()) ? reflPrior->ceilSoftBand() : 0.16f;
    up.scene_width = w;
    up.scene_height = h;
    up.exposure_gain = std::exp2(camera_ev);
    up.sample_stride = stride;

    LightLeakStage::Pass pass;
    std::optional<LightLeakParamsGPU> opt;
    if (leak) opt = *leak;
    bool ok = ctx.runtime().lightLeak().prepare(opt, pass) && plain.valid();
    ok = ok && dev.submitAndWait([&](IGpuCommandEncoder& enc) {
        if (pass.active()) {
            pass.dispatch(enc, up, scene, lut, exp);
        } else {
            BufferBinding b[1] = {BufferBinding::inlineBytes(&up, sizeof(up))};
            TextureBinding t[3] = {{scene}, {lut}, {exp}};
            enc.dispatchCompute(plain, {b, t, {}}, ow, oh, 1, 16, 16, 1);
        }
    });
    std::vector<uint16_t> raw(static_cast<size_t>(ow) * oh * 4u);
    ok = ok && dev.readbackTexture2D(exp, {reinterpret_cast<uint8_t*>(raw.data()), raw.size() * 2u}, ow * 8u);
    dev.destroyTexture(exp);
    out.assign(static_cast<size_t>(ow) * oh * 3u, 0.0f);
    for (size_t i = 0; i < static_cast<size_t>(ow) * oh; ++i) {
        for (int c = 0; c < 3; ++c) out[i * 3 + c] = halfToFloat(raw[i * 4 + c]);
    }
    return ok;
}

struct Stats {
    double max = 0.0, sumSq = 0.0;
    size_t n = 0;
    void add(double e) { max = std::max(max, std::abs(e)); sumSq += e * e; ++n; }
    double rms() const { return n ? std::sqrt(sumSq / static_cast<double>(n)) : 0.0; }
};

// A. Added exposure in stops on a uniform mid-grey scene, Vogel against the reference, wherever the leak is
// above 1/64 of the case's peak on that record.
void testUnitsAndShape(RenderContext& ctx, const std::vector<Case>& cases, const char* label) {
    std::cout << "--- Light leak A (" << label << "): added stops over mid-grey, Vogel vs LightLeak.exposure ---\n";
    IGpuDevice& dev = ctx.device();
    std::map<std::string, Stats> bySource, byStock;
    Stats all, strided;
    for (const auto& c : cases) {
        auto stock = ctx.pack().resolveFilmStock(c.stock, 0.0f);
        EXPECT_TRUE(stock.has_value(), "stock in pack: " + c.stock);
        if (!stock) continue;
        const bool mono = (stock->material->layout == DensityLayout::MonoSilver);
        auto lut = ctx.runtime().lutCache().getOrBuildExposureLUT(*stock, true);
        std::vector<float> grey(static_cast<size_t>(c.width) * c.height * 4u, 0.18f);
        for (size_t i = 0; i < static_cast<size_t>(c.width) * c.height; ++i) grey[i * 4 + 3] = 1.0f;
        auto scene = uploadScene(dev, c.width, c.height, grey);
        std::vector<float> without, with;
        const bool ok = exposeFrame(ctx, scene, lut, c.width, c.height, c.camera_ev, nullptr, 1u, without) &&
                        exposeFrame(ctx, scene, lut, c.width, c.height, c.camera_ev, &c.block, 1u, with);
        EXPECT_TRUE(ok, "expose " + c.name);

        // The halation base takes the leak once per block; compare it with the block's mean.
        std::vector<float> withS, withoutS;
        const uint32_t s = 4u;
        if (ok && exposeFrame(ctx, scene, lut, c.width, c.height, c.camera_ev, &c.block, s, withS) &&
            exposeFrame(ctx, scene, lut, c.width, c.height, c.camera_ev, nullptr, s, withoutS)) {
            const uint32_t ow = (c.width + s - 1u) / s, oh = (c.height + s - 1u) / s;
            for (uint32_t by = 0; by < oh; ++by) {
                for (uint32_t bx = 0; bx < ow; ++bx) {
                    for (int ch = 0; ch < (mono ? 1 : 3); ++ch) {
                        double mean = 0.0, cnt = 0.0;
                        for (uint32_t y = by * s; y < std::min(c.height, by * s + s); ++y) {
                            for (uint32_t x = bx * s; x < std::min(c.width, bx * s + s); ++x) {
                                mean += with[(static_cast<size_t>(y) * c.width + x) * 3 + ch];
                                cnt += 1.0;
                            }
                        }
                        const size_t bi = (static_cast<size_t>(by) * ow + bx) * 3 + ch;
                        strided.add(std::log2(withS[bi] / (mean / cnt)));
                    }
                }
            }
        }
        dev.destroyTexture(scene);
        if (!ok) continue;

        float peak[3] = {0.0f, 0.0f, 0.0f};
        for (const auto& p : c.points) for (int ch = 0; ch < 3; ++ch) peak[ch] = std::max(peak[ch], p.ref[ch]);
        const double grey0 = std::exp2(static_cast<double>(c.camera_ev)); // Mid-grey at this camera exposure
        Stats cs;
        for (const auto& p : c.points) {
            const size_t i = (static_cast<size_t>(p.y) * c.width + p.x) * 3;
            for (int ch = 0; ch < (mono ? 1 : 3); ++ch) {
                if (!(peak[ch] > 0.0f) || p.ref[ch] < peak[ch] / 64.0f) continue;
                const double vogel = std::log2(static_cast<double>(with[i + ch]) / without[i + ch]);
                const double ref   = std::log2((grey0 + p.ref[ch]) / grey0);
                const double e = vogel - ref;
                cs.add(e); all.add(e); bySource[c.source()].add(e); byStock[c.stock].add(e);
            }
        }
        if (cs.max >= 0.02) {
            std::printf("  case %-70s n=%4zu max=%.4f rms=%.4f stops\n", c.name.c_str(), cs.n, cs.max, cs.rms());
        }
    }
    for (const auto& [k, s] : bySource) {
        std::printf("  source %-13s samples=%6zu  max=%.4f  rms=%.4f stops\n", k.c_str(), s.n, s.max, s.rms());
    }
    for (const auto& [k, s] : byStock) {
        std::printf("  stock  %-13s samples=%6zu  max=%.4f  rms=%.4f stops\n", k.c_str(), s.n, s.max, s.rms());
    }
    std::printf("  all    %zu cases      samples=%6zu  max=%.4f  rms=%.4f stops\n", cases.size(), all.n, all.max, all.rms());
    std::printf("  halation base (stride 4, block centre vs block mean): max=%.4f rms=%.4f stops\n",
                strided.max, strided.rms());
    EXPECT_TRUE(all.n > 0, "samples compared");
    EXPECT_TRUE(all.max < 0.02, "Vogel within 0.02 stop of the reference wherever the leak is above 1/64 of its peak");
    EXPECT_TRUE(strided.max < 0.25, "halation base block-centre leak close to the block mean");
}

// D. An input that is only part of the frame (a zoomed-in view, at the frame's density or higher), placed by the
// block's window, takes the whole frame's field at the same places on the film.
void testWindow(RenderContext& ctx, const std::vector<Case>& cases) {
    std::cout << "--- Light leak D: part of the frame as the input, placed by window ---\n";
    IGpuDevice& dev = ctx.device();
    auto greyScene = [&](uint32_t w, uint32_t h) {
        std::vector<float> grey(static_cast<size_t>(w) * h * 4u, 0.18f);
        for (size_t i = 0; i < static_cast<size_t>(w) * h; ++i) grey[i * 4 + 3] = 1.0f;
        return uploadScene(dev, w, h, grey);
    };
    Stats all;
    for (const auto& c : cases) {
        auto stock = ctx.pack().resolveFilmStock(c.stock, 0.0f);
        if (!stock) continue;
        const bool mono = (stock->material->layout == DensityLayout::MonoSilver);
        auto lut = ctx.runtime().lutCache().getOrBuildExposureLUT(*stock, true);
        auto whole = greyScene(c.width, c.height);
        std::vector<float> wholeWith, wholeWithout;
        bool ok = exposeFrame(ctx, whole, lut, c.width, c.height, c.camera_ev, nullptr, 1u, wholeWithout) &&
                  exposeFrame(ctx, whole, lut, c.width, c.height, c.camera_ev, &c.block, 1u, wholeWith);
        dev.destroyTexture(whole);
        EXPECT_TRUE(ok, "expose whole " + c.name);
        if (!ok) continue;
        // Rects of the frame in its pixels, and the density they are rendered at. At an odd density the middle
        // input pixel of each group of density x density sits at the centre of a whole-frame pixel.
        struct Zoom { uint32_t x0, y0, w, h, density; };
        const Zoom zooms[] = {
            {0, 0, c.width / 3, c.height / 3, 1},
            {c.width / 4, c.height / 3, c.width / 3, c.height / 4, 3},
            {c.width - c.width / 3, c.height - c.height / 3, c.width / 3, c.height / 3, 3},
        };
        for (const auto& z : zooms) {
            const uint32_t pw = z.w * z.density, ph = z.h * z.density;
            LightLeakParamsGPU block = c.block;
            block.window[0] = static_cast<float>(z.x0) / static_cast<float>(c.width);
            block.window[1] = static_cast<float>(z.y0) / static_cast<float>(c.height);
            block.window[2] = static_cast<float>(z.w) / static_cast<float>(c.width);
            block.window[3] = static_cast<float>(z.h) / static_cast<float>(c.height);
            auto part = greyScene(pw, ph);
            std::vector<float> partWith, partWithout;
            ok = exposeFrame(ctx, part, lut, pw, ph, c.camera_ev, nullptr, 1u, partWithout) &&
                 exposeFrame(ctx, part, lut, pw, ph, c.camera_ev, &block, 1u, partWith);
            dev.destroyTexture(part);
            EXPECT_TRUE(ok, "expose part " + c.name);
            if (!ok) continue;
            const uint32_t mid = z.density / 2u;
            for (uint32_t y = 0; y < z.h; ++y) {
                for (uint32_t x = 0; x < z.w; ++x) {
                    const size_t wi = (static_cast<size_t>(z.y0 + y) * c.width + (z.x0 + x)) * 3u;
                    const size_t pi = (static_cast<size_t>(y * z.density + mid) * pw + (x * z.density + mid)) * 3u;
                    for (int ch = 0; ch < (mono ? 1 : 3); ++ch) {
                        const double a = std::log2(static_cast<double>(wholeWith[wi + ch]) / wholeWithout[wi + ch]);
                        const double b = std::log2(static_cast<double>(partWith[pi + ch]) / partWithout[pi + ch]);
                        all.add(a - b);
                    }
                }
            }
        }
    }
    std::printf("  %zu cases, 1x and 3x parts: samples=%zu  max=%.4f  rms=%.4f stops against the whole frame\n",
                cases.size(), all.n, all.max, all.rms());
    EXPECT_TRUE(all.n > 0, "window samples compared");
    // Both sides are half floats; a misplaced field is off by far more than their rounding.
    EXPECT_TRUE(all.max < 0.005, "a part of the frame placed by window takes the whole frame's field");
}

std::vector<float> makeScene(uint32_t w, uint32_t h) {
    std::vector<float> pix(static_cast<size_t>(w) * h * 4u, 1.0f);
    for (uint32_t y = 0; y < h; ++y) {
        for (uint32_t x = 0; x < w; ++x) {
            const float u = (x + 0.5f) / w, v = (y + 0.5f) / h;
            const size_t o = (static_cast<size_t>(y) * w + x) * 4u;
            const float base = 0.18f * std::exp2(4.0f * (u - 0.5f));
            const bool patch = ((x / 97u) + (y / 89u)) % 3u == 0u;
            pix[o + 0] = base * (patch ? 1.6f : 1.0f) * (0.8f + 0.4f * v);
            pix[o + 1] = base * (patch ? 0.7f : 1.0f);
            pix[o + 2] = base * (patch ? 0.5f : 1.0f) * (1.2f - 0.4f * v);
        }
    }
    return pix;
}

std::vector<uint16_t> renderStill(ff_context_t ctx, ff_session_still_t still, ff_surface_t in, uint64_t hash,
                                  const ff_graph_desc_t& d, const ff_roi_rect_t* roi, uint32_t w, uint32_t h,
                                  ff_status_t* status = nullptr) {
    ff_surface_t out = nullptr;
    std::vector<uint16_t> px(static_cast<size_t>(w) * h * 4u, 0u);
    if (ff_surface_create(ctx, w, h, FF_FMT_RGBA16_UNORM, FF_USAGE_RENDER_TARGET | FF_USAGE_COPY_SRC, &out) != FF_OK) {
        if (status) *status = FF_ERR_GPU_FAILURE;
        return {};
    }
    const ff_status_t st = ff_still_render(still, in, hash, &d, roi, out, nullptr);
    if (status) *status = st;
    ff_host_buffer_view_t view{px.data(), w, h, w * 8u, FF_FMT_RGBA16_UNORM, 1};
    if (st != FF_OK || ff_surface_readback_host(ctx, out, &view) != FF_OK) px.clear();
    ff_surface_destroy(ctx, out);
    return px;
}

int maxDiffCrop(const std::vector<uint16_t>& full, uint32_t fw, const std::vector<uint16_t>& crop,
                const ff_roi_rect_t& r) {
    if (full.empty() || crop.empty()) return 65535;
    int m = 0;
    for (uint32_t y = 0; y < r.h; ++y) {
        for (uint32_t x = 0; x < r.w; ++x) {
            const size_t ci = (static_cast<size_t>(y) * r.w + x) * 4u;
            const size_t fi = (static_cast<size_t>(r.y + y) * fw + (r.x + x)) * 4u;
            for (int c = 0; c < 3; ++c) m = std::max(m, std::abs(int(crop[ci + c]) - int(full[fi + c])));
        }
    }
    return m;
}

// B and C through the C API: regions of a leaked frame equal the whole frame; NULL = no change; validation.
void testCapi(const std::string& pack, const std::string& shaders, const LightLeakParamsGPU& backBlock,
              const LightLeakParamsGPU& lipsBlock) {
    std::cout << "--- Light leak B/C: C API regions vs whole frame, no-leak identity, validation ---\n";
    ff_context_desc_t cd{};
    cd.backend = test_gpu_backend(shaders.c_str());
    cd.compiled_shader_dir = shaders.c_str();
    cd.initial_pack_path = pack.c_str();
    ff_context_t ctx = nullptr;
    EXPECT_TRUE(ff_context_create(&cd, &ctx) == FF_OK && ctx, "ff_context_create");
    if (!ctx) return;
    ff_session_still_t still = nullptr;
    EXPECT_TRUE(ff_session_still_create(ctx, 1024u, &still) == FF_OK && still, "still session");

    // 3000 x 2000 is over the 2.6 MP single-tile limit: the whole frame develops in 1536 px tiles.
    const uint32_t W = 3000, H = 2000;
    auto pix = makeScene(W, H);
    ff_host_buffer_view_t hv{pix.data(), W, H, W * 16u, FF_FMT_RGBA32_FLOAT, 0};
    ff_surface_t in = nullptr;
    EXPECT_TRUE(ff_surface_upload_host(ctx, &hv, &in) == FF_OK, "upload");

    ff_light_leak_t back{}, lips{};
    std::memcpy(&back, &backBlock, sizeof(back));
    std::memcpy(&lips, &lipsBlock, sizeof(lips));

    const ff_roi_rect_t rois[] = {
        {0, 0, 512, 384},       // At the gap's edge
        {1400, 900, 400, 300},  // Across the internal tile boundaries at 1536
        {1530, 0, 20, 2000},    // A thin column through a tile seam, whole height
        {2600, 1700, 400, 300}, // Far corner
        {7, 5, 1, 1},           // One pixel
    };
    struct Medium { ff_medium_kind_t kind; const char* print; const char* name; };
    const Medium media[] = {
        {FF_MEDIUM_DIRECT_VIEW, nullptr, "direct"},
        {FF_MEDIUM_DIGITAL_OUTPUT, nullptr, "digital"},
        {FF_MEDIUM_TRANSMISSION_PRINT, "vision2383", "print"},
        {FF_MEDIUM_REFLECTION_PAPER_COLOR, "ra4_color_paper", "ra4"},
    };
    const char* stocks[] = {"portra400", "provia100f", "hp5plus400"};
    uint64_t hash = 0x1EA4000ull;
    for (const char* stock : stocks) {
        for (const auto& m : media) {
            if (std::strcmp(stock, "hp5plus400") == 0 && m.kind == FF_MEDIUM_REFLECTION_PAPER_COLOR) continue;
            for (int which = 0; which < 3; ++which) { // 0 none, 1 back, 2 lips
                ff_graph_desc_t d{};
                ff_graph_desc_init_default(&d);
                d.stock_id = stock;
                d.medium = m.kind;
                if (m.print) d.print_or_paper_id = m.print;
                d.light_leak = (which == 1) ? &back : (which == 2) ? &lips : nullptr;
                ++hash;
                ff_status_t st = FF_OK;
                auto full = renderStill(ctx, still, in, hash, d, nullptr, W, H, &st);
                EXPECT_TRUE(st == FF_OK && !full.empty(), std::string("full render ") + stock + " " + m.name);
                int worst = 0;
                for (const auto& r : rois) {
                    // Drop the developed whole frame so the region develops on its own.
                    ff_session_still_invalidate_cache(still);
                    auto crop = renderStill(ctx, still, in, hash, d, &r, r.w, r.h, &st);
                    worst = std::max(worst, maxDiffCrop(full, W, crop, r));
                }
                std::printf("  %-11s %-8s leak=%-4s regions vs whole frame: max %d / 65535\n", stock, m.name,
                            which == 0 ? "none" : which == 1 ? "back" : "lips", worst);
                EXPECT_TRUE(worst <= 1, std::string("regions equal the whole frame: ") + stock + " " + m.name);
            }
        }
    }

    // The leak is there, where the model puts it: a negative gets denser (darker in direct view) and a
    // reversal stock lighter at the gap's edge; far from it nothing moves.
    {
        const uint32_t w = 360, h = 240;
        std::vector<float> grey(static_cast<size_t>(w) * h * 4u, 0.18f);
        ff_host_buffer_view_t gv{grey.data(), w, h, w * 16u, FF_FMT_RGBA32_FLOAT, 0};
        ff_surface_t gin = nullptr;
        EXPECT_TRUE(ff_surface_upload_host(ctx, &gv, &gin) == FF_OK, "upload grey");
        for (const char* stock : stocks) {
            ff_graph_desc_t d{};
            ff_graph_desc_init_default(&d);
            d.stock_id = stock;
            d.medium = FF_MEDIUM_DIRECT_VIEW;
            d.enable_grain = 0;
            auto plain = renderStill(ctx, still, gin, 0x9001ull, d, nullptr, w, h);
            d.light_leak = &back;
            auto leaked = renderStill(ctx, still, gin, 0x9001ull, d, nullptr, w, h);
            if (plain.empty() || leaked.empty()) { EXPECT_TRUE(false, "grey renders"); continue; }
            // backBlock is a back leak on the top edge (gap side 0) around x = gap centre.
            const uint32_t cx = std::min(w - 1u, static_cast<uint32_t>(back.gap[1] / back.frame[0] * w));
            const size_t edge = (static_cast<size_t>(1) * w + cx) * 4u, far = (static_cast<size_t>(h - 2) * w + cx) * 4u;
            const int dEdge = int(leaked[edge + 0]) - int(plain[edge + 0]);
            const int dFar  = std::abs(int(leaked[far + 0]) - int(plain[far + 0]));
            const bool reversal = (std::strcmp(stock, "provia100f") == 0);
            std::printf("  %-11s direct view, red channel at the gap edge: %+d codes; at the far edge: %d\n",
                        stock, dEdge, dFar);
            EXPECT_TRUE(reversal ? dEdge > 64 : dEdge < -64, std::string("leak shows at the gap edge: ") + stock);
            EXPECT_TRUE(dFar < std::abs(dEdge) / 8, std::string("leak fades away from the gap: ") + stock);
        }
        ff_surface_destroy(ctx, gin);
    }

    // C. NULL, an old struct_size and an all-zero-weight block render bit-identically to no leak.
    {
        ff_graph_desc_t d{};
        ff_graph_desc_init_default(&d);
        d.stock_id = "portra400";
        d.medium = FF_MEDIUM_TRANSMISSION_PRINT;
        d.print_or_paper_id = "vision2383";
        const ff_roi_rect_t r{1000, 600, 256, 256};
        auto ref = renderStill(ctx, still, in, 0x7001ull, d, &r, r.w, r.h);
        ff_graph_desc_t old = d;
        old.struct_size = static_cast<uint32_t>(offsetof(ff_graph_desc_t, light_leak));
        old.light_leak = &back; // Past struct_size: must be ignored
        auto oldPx = renderStill(ctx, still, in, 0x7001ull, old, &r, r.w, r.h);
        ff_light_leak_t dark = back;
        dark.weights[0] = dark.weights[1] = dark.weights[2] = 0.0f;
        ff_graph_desc_t zero = d;
        zero.light_leak = &dark;
        auto zeroPx = renderStill(ctx, still, in, 0x7001ull, zero, &r, r.w, r.h);
        EXPECT_TRUE(!ref.empty() && ref == oldPx, "old struct_size ignores light_leak");
        EXPECT_TRUE(!ref.empty() && ref == zeroPx, "zero-weight leak is no leak");

        // Validation.
        ff_status_t st = FF_OK;
        auto bad = [&](auto mutate, const char* what) {
            ff_light_leak_t b = back;
            mutate(b);
            ff_graph_desc_t bd = d;
            bd.light_leak = &b;
            renderStill(ctx, still, in, 0x7001ull, bd, &r, r.w, r.h, &st);
            EXPECT_TRUE(st == FF_ERR_INVALID_ARG, what);
        };
        bad([](ff_light_leak_t& b) { b.weights[0] = NAN; }, "NaN weight rejected");
        bad([](ff_light_leak_t& b) { b.weights[1] = -1.0f; }, "negative weight rejected");
        bad([](ff_light_leak_t& b) { b.mode[0] = 3u; }, "unknown source rejected");
        bad([](ff_light_leak_t& b) { b.mode[2] = 49u; }, "too many stripes rejected");
        bad([](ff_light_leak_t& b) { b.frame[0] = 0.0f; }, "empty frame rejected");
        bad([](ff_light_leak_t& b) { b.gap[0] = 1.5f; }, "unknown side rejected");
        bad([](ff_light_leak_t& b) { b.gap[3] = 0.0f; }, "zero distance rejected");
        bad([](ff_light_leak_t& b) { b.window[2] = -0.5f; }, "negative window rejected");

        // Changing the leak invalidates the developed cache (the key holds the block).
        ff_graph_desc_t a = d, b = d;
        a.light_leak = &back;
        ff_light_leak_t brighter = back;
        brighter.weights[0] *= 4.0f;
        b.light_leak = &brighter;
        auto pa = renderStill(ctx, still, in, 0x7001ull, a, &r, r.w, r.h);
        auto pb = renderStill(ctx, still, in, 0x7001ull, b, &r, r.w, r.h);
        auto pa2 = renderStill(ctx, still, in, 0x7001ull, a, &r, r.w, r.h);
        EXPECT_TRUE(!pa.empty() && pa != ref, "a leak changes the render");
        EXPECT_TRUE(!pb.empty() && pb != pa && pa2 == pa, "the block is part of the cache key");
    }

    // Metering ignores the leak: a frame with a strong leak solves the same print timing (auto exposure, or the print
    // tone's own timing) as the same frame without one.
    {
        ff_light_leak_t strong = back;
        for (int i = 0; i < 3; ++i) strong.weights[i] *= 16.0f;
        struct Meter { const char* stock; ff_medium_kind_t medium; const char* print; uint32_t tone; int32_t autoExpose; const char* name; };
        const Meter meters[] = {
            {"portra400", FF_MEDIUM_TRANSMISSION_PRINT, "vision2383", FF_PRINT_TONE_OFF, 1, "auto exposure, print film"},
            {"provia100f", FF_MEDIUM_DIRECT_VIEW, nullptr, FF_PRINT_TONE_OFF, 1, "auto exposure, slide"},
            {"portra400", FF_MEDIUM_REFLECTION_PAPER_COLOR, "ra4_color_paper", FF_PRINT_TONE_GLOBAL, 0, "print tone, paper"},
        };
        const uint32_t w = 600, h = 400; // Small enough that the render is its own metering proxy without a leak
        auto sp = makeScene(w, h);
        ff_host_buffer_view_t sv{sp.data(), w, h, w * 16u, FF_FMT_RGBA32_FLOAT, 0};
        ff_surface_t sin = nullptr;
        EXPECT_TRUE(ff_surface_upload_host(ctx, &sv, &sin) == FF_OK, "meter upload");
        for (const auto& m : meters) {
            ff_graph_desc_t d{};
            ff_graph_desc_init_default(&d);
            d.stock_id = m.stock;
            d.medium = m.medium;
            if (m.print) d.print_or_paper_id = m.print;
            d.print_tone_mode = m.tone;
            d.auto_expose = m.autoExpose;
            d.enable_grain = 0;
            auto render = [&](const ff_light_leak_t* leak, ff_still_render_result_t& r) {
                ff_graph_desc_t dd = d;
                dd.light_leak = leak;
                ff_session_still_invalidate_cache(still);
                ff_surface_t out = nullptr;
                std::vector<uint16_t> px(static_cast<size_t>(w) * h * 4u, 0u);
                r = ff_still_render_result_t{};
                if (ff_surface_create(ctx, w, h, FF_FMT_RGBA16_UNORM, FF_USAGE_RENDER_TARGET | FF_USAGE_COPY_SRC, &out) != FF_OK) return std::vector<uint16_t>{};
                ff_host_buffer_view_t view{px.data(), w, h, w * 8u, FF_FMT_RGBA16_UNORM, 1};
                const bool ok = ff_still_render(still, sin, 0x5EED0001ull, &dd, nullptr, out, &r) == FF_OK &&
                                ff_surface_readback_host(ctx, out, &view) == FF_OK;
                ff_surface_destroy(ctx, out);
                return ok ? px : std::vector<uint16_t>{};
            };
            ff_still_render_result_t r0{}, r1{};
            auto plain = render(nullptr, r0);
            auto leaked = render(&strong, r1);
            if (plain.empty() || leaked.empty()) { EXPECT_TRUE(false, std::string("meter renders: ") + m.name); continue; }
            const size_t edge = (static_cast<size_t>(1) * w + w / 2u) * 4u;
            const int dEdge = std::abs(int(leaked[edge]) - int(plain[edge]));
            std::printf("  meter %-27s solved EV %+.4f without the leak, %+.4f with it; gap edge moves %d codes\n",
                        m.name, r0.solved_exposure_ev, r1.solved_exposure_ev, dEdge);
            EXPECT_TRUE(r0.solved_exposure_ev == r1.solved_exposure_ev, std::string("the leak does not move the meter: ") + m.name);
            EXPECT_TRUE(dEdge > 1000, std::string("the strong leak shows: ") + m.name);
        }
        ff_surface_destroy(ctx, sin);
    }

    // The stream path takes the same leak.
    {
        ff_session_stream_t stream = nullptr;
        EXPECT_TRUE(ff_session_stream_create(ctx, &stream) == FF_OK && stream, "stream session");
        const uint32_t w = 640, h = 426;
        auto sp = makeScene(w, h);
        ff_host_buffer_view_t sv{sp.data(), w, h, w * 16u, FF_FMT_RGBA32_FLOAT, 0};
        ff_surface_t sin = nullptr, sout = nullptr;
        EXPECT_TRUE(ff_surface_upload_host(ctx, &sv, &sin) == FF_OK, "stream upload");
        EXPECT_TRUE(ff_surface_create(ctx, w, h, FF_FMT_RGBA16_FLOAT, FF_USAGE_RENDER_TARGET | FF_USAGE_COPY_SRC, &sout) == FF_OK,
                    "stream out");
        ff_stream_desc_t s{};
        ff_stream_desc_init_default(&s);
        s.stock_id = "portra400";
        s.medium = FF_MEDIUM_DIRECT_VIEW;
        s.enable_grain = 0;
        EXPECT_TRUE(ff_stream_prepare(stream, w, h, FF_FMT_RGBA16_FLOAT, &s) == FF_OK, "stream prepare");
        std::vector<uint16_t> a(static_cast<size_t>(w) * h * 4u), b(a.size()), c(a.size());
        ff_host_buffer_view_t va{a.data(), w, h, w * 8u, FF_FMT_RGBA16_FLOAT, 0};
        ff_host_buffer_view_t vb{b.data(), w, h, w * 8u, FF_FMT_RGBA16_FLOAT, 0};
        ff_host_buffer_view_t vc{c.data(), w, h, w * 8u, FF_FMT_RGBA16_FLOAT, 0};
        EXPECT_TRUE(ff_stream_render(stream, sin, &s, sout, nullptr) == FF_OK && ff_surface_readback_host(ctx, sout, &va) == FF_OK,
                    "stream plain");
        s.light_leak = &back;
        EXPECT_TRUE(ff_stream_render(stream, sin, &s, sout, nullptr) == FF_OK && ff_surface_readback_host(ctx, sout, &vb) == FF_OK,
                    "stream leak");
        s.light_leak = nullptr;
        EXPECT_TRUE(ff_stream_render(stream, sin, &s, sout, nullptr) == FF_OK && ff_surface_readback_host(ctx, sout, &vc) == FF_OK,
                    "stream plain again");
        EXPECT_TRUE(a != b && a == c, "stream: the leak changes the frame and goes away when unset");
        ff_light_leak_t badLeak = back;
        badLeak.weights[0] = INFINITY;
        s.light_leak = &badLeak;
        EXPECT_TRUE(ff_stream_render(stream, sin, &s, sout, nullptr) == FF_ERR_INVALID_ARG, "stream validates the block");
        ff_surface_destroy(ctx, sout);
        ff_surface_destroy(ctx, sin);
        ff_session_stream_destroy(stream);
    }

    ff_surface_destroy(ctx, in);
    ff_session_still_destroy(still);
    ff_context_destroy(ctx);
}

} // namespace

int main(int argc, char** argv) {
    if (argc < 4) {
        std::cerr << "usage: test_light_leak <pack.ffpack> <shader_dir> <light_leak_reference.txt> [<sweep.txt>]\n";
        return 2;
    }
    const std::string packPath = argv[1], shaderDir = argv[2];
    auto cases = loadCases(argv[3]);
    EXPECT_TRUE(!cases.empty(), "reference cases loaded");
    if (cases.empty()) return 1;

    auto pack = AssetPackView::loadFile(packPath);
    auto dev = createTestDevice(shaderDir);
    if (!pack || !dev) {
        std::cerr << "[FAIL] pack or Metal device unavailable\n";
        return 1;
    }
    {
        RenderContext ctx(std::move(dev), std::move(*pack));
        testUnitsAndShape(ctx, cases, "committed reference");
        testWindow(ctx, cases);
        if (argc >= 5) {
            auto sweep = loadCases(argv[4]);
            EXPECT_TRUE(!sweep.empty(), "sweep cases loaded");
            testUnitsAndShape(ctx, sweep, argv[4]);
        }
    }

    const Case* back = nullptr;
    const Case* lips = nullptr;
    for (const auto& c : cases) {
        if (!back && c.stock == "portra400" && c.source() == "cameraBack" && c.block.gap[0] == 0.0f) back = &c;
        if (!lips && c.stock == "portra400" && c.source() == "cassetteLips") lips = &c;
    }
    EXPECT_TRUE(back && lips, "reference holds a top-edge back leak and a lips leak for portra400");
    if (back && lips) testCapi(packPath, shaderDir, back->block, lips->block);

    if (g_failures == 0) {
        std::cout << "[PASS] light leak\n";
        return 0;
    }
    std::cerr << g_failures << " failure(s)\n";
    return 1;
}
