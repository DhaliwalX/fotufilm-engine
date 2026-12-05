#include "film/finishing/film_finishing.hpp"
#include "film/graph/gpu_params.hpp"

#include <algorithm>
#include <span>

namespace film::finishing {

namespace {

using namespace film::compute;
using namespace film::graph;

} // namespace

FilmFinishingPipeline::FilmFinishingPipeline(IGpuDevice& device)
    : device_(device)
{}

GpuRenderPipelineHandle FilmFinishingPipeline::getOrCreatePipeline(PixelFormat fmt, bool fail_on_archive_miss) {
    uint32_t key = static_cast<uint32_t>(fmt);
    auto it = psos_.find(key);
    if (it != psos_.end()) return it->second;
    auto pso = device_.createFullscreenRenderPipeline("fullscreen_vs", "fullscreenVS",
                                                      "print_finishing_frag", "printFinishingFrag",
                                                      fmt, fail_on_archive_miss);
    if (pso.valid()) psos_[key] = pso;
    return pso;
}

bool FilmFinishingPipeline::initPipelines(bool fail_on_archive_miss) {
    bool ok = true;
    for (PixelFormat fmt : {PixelFormat::RGBA8Unorm, PixelFormat::BGRA8Unorm,
                            PixelFormat::RGB10A2Unorm, PixelFormat::RGBA16Float}) {
        ok &= getOrCreatePipeline(fmt, fail_on_archive_miss).valid();
    }
    return ok;
}

bool FilmFinishingPipeline::apply(GpuTextureHandle display_in,
                                  const FilmFinishingConfig& cfg,
                                  GpuTextureHandle display_out,
                                  double* out_gpu_ms,
                                  uint32_t full_w,
                                  uint32_t full_h,
                                  uint32_t roi_x,
                                  uint32_t roi_y)
{
    if (!display_in.valid() || !display_out.valid() || display_in.id == display_out.id) return false;
    TextureDesc id = device_.textureDesc(display_in);
    TextureDesc od = device_.textureDesc(display_out);
    if (id.width == 0 || od.width == 0 || id.width != od.width || id.height != od.height) return false;

    auto pso = getOrCreatePipeline(od.format, false);
    if (!pso.valid()) return false;

    float matteLift = cfg.surface_matte_lift;
    float texAmp    = cfg.surface_texture_amp;
    if (matteLift < 0.0f) {
        switch (cfg.surface) {
            case PaperSurfaceFinish::Glossy:   matteLift = 0.0f;   break;
            case PaperSurfaceFinish::Lustre:   matteLift = 0.015f; break;
            case PaperSurfaceFinish::MatteRag: matteLift = 0.035f; break;
        }
    }
    if (texAmp < 0.0f) {
        switch (cfg.surface) {
            case PaperSurfaceFinish::Glossy:   texAmp = 0.0f;    break;
            case PaperSurfaceFinish::Lustre:   texAmp = 0.002f;  break;
            case PaperSurfaceFinish::MatteRag: texAmp = 0.006f;  break;
        }
    }

    PrintFinishingParamsGPU params{};
    params.width               = od.width;
    params.height              = od.height;
    params.border_fraction     = std::clamp(cfg.border_fraction, 0.0f, 0.25f);
    params.border_feather_px   = std::max(cfg.border_feather_px, 0.5f);
    params.surface_matte_lift  = std::clamp(matteLift, 0.0f, 0.25f);
    params.surface_texture_amp = std::clamp(texAmp, 0.0f, 0.05f);
    params.frame_seed          = cfg.frame_seed;
    params.border_color[0]     = cfg.border_color[0];
    params.border_color[1]     = cfg.border_color[1];
    params.border_color[2]     = cfg.border_color[2];
    params.border_color[3]     = 1.0f;
    params.full_width          = (full_w > 0) ? full_w : od.width;
    params.full_height         = (full_h > 0) ? full_h : od.height;
    params.roi_x               = roi_x;
    params.roi_y               = roi_y;

    auto ubo = device_.createBuffer({sizeof(params), BufferUsage::Uniform | BufferUsage::CopyDst, "PrintFinishUBO"});
    if (!ubo.valid()) return false;
    device_.uploadBuffer(ubo, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(&params), sizeof(params)));

    DispatchStats st{};
    bool ok = device_.submitAndWait([&](IGpuCommandEncoder& enc) {
        BufferBinding bufs[1] = {{ubo, 0}};
        TextureBinding texs[1] = {{display_in}};
        enc.drawFullscreenFragment(pso, display_out, {bufs, texs, {}});
    }, &st);

    if (out_gpu_ms) *out_gpu_ms = st.gpu_ms;
    device_.destroyBuffer(ubo);
    return ok;
}

} // namespace film::finishing
