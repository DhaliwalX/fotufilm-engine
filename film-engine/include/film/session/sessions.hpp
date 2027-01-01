#pragma once
// Phase 3 Runtime Lifecycle: RenderContext & Typed Sessions (StillSession, RollSession, StreamSession).
// Implements §10 of the Modular Film Simulation Engine architecture:
//   - RenderContext: single shared GPU device, mounted AssetPack, LUT cache, transient pool, and all pipelines
//   - StillSession:  canonical full-frame proxy (<= 1024 px) FilmStats shared identically between preview/ROI/export
//                    + scale+ROI content-hashed DevelopedFilm cache + unified Sim/Scan -> All 5 Mediums + Lens/Finishing
//   - RollSession:   Pass-1 cross-frame RollCalibration & roll-median FilmStats; Pass-2 roll-consistent frame printing
//   - StreamSession: pre-allocated GPU ring buffers (ZERO steady-state GPU texture/buffer allocs per frame!),
//                    temporal EMA FilmStats smoothing, and deterministic monotonic frame_seed advancement.

#include "film/assets/pack_loader.hpp"
#include "film/compute/backend.hpp"
#include "film/core/stats_and_solvers.hpp"
#include "film/core/types.hpp"
#include "film/finishing/film_finishing.hpp"
#include "film/graph/render_graph.hpp"
#include "film/lens/film_lens.hpp"
#include "film/print/optical_print.hpp"
#include "film/scanner/film_scanner.hpp"

#include <array>
#include <cstdint>
#include <memory>
#include <span>
#include <string>
#include <vector>

namespace film::session {

enum class ProducerKind : uint8_t {
    Simulate = 0, // SceneLinear Rec.2020 -> [optional FilmLens] -> FilmSimulator -> DevelopedFilm (KnownCalibrated)
    Scan     = 1, // Linear physical scan -> FilmScanner -> DevelopedFilm (UnknownUncalibrated)
};

enum class SessionMediumKind : uint8_t {
    DirectView           = 0,
    DigitalOutput        = 1,
    TransmissionPrint    = 2,
    ReflectionPaperColor = 3,
    ReflectionPaperVC    = 4,
    LabScan              = 5,
    Telecine             = 6,
};

// Where an input that is only part of the frame lies on it, in the input's pixels. A width or height of 0 means
// the input is the whole frame.
struct FrameWindow {
    uint32_t x = 0;
    uint32_t y = 0;
    uint32_t full_w = 0;
    uint32_t full_h = 0;
    bool isPart() const noexcept { return full_w > 0u && full_h > 0u; }
};

struct UnifiedGraphConfig {
    ProducerKind                 producer = ProducerKind::Simulate;
    lens::FilmLensConfig         lens{};      // Optional pre-gate lens pipeline (Simulate mode)
    graph::FilmSimulateParams    simulate{};  // Used when producer == Simulate
    scanner::ScannerConfig       scanner{};   // Used when producer == Scan

    SessionMediumKind                 medium = SessionMediumKind::DirectView;
    graph::DirectViewControls         direct_view{};
    graph::DigitalOutputControls      digital_output{};
    print::TransmissionPrintConfig    transmission_print{};
    print::ReflectionPaperColorConfig paper_color{};
    print::ReflectionPaperVcConfig    paper_vc{};
    std::vector<print::VcEnlargerPassConfig> vc_passes{};
    print::ScanPrintConfig            scan_print{};

    bool                         auto_expose = false; // Uses OutputSolvers::solveAutoExposure on canonical proxy FilmStats
    bool                         force_proxy_stats = false; // Always compute canonical proxy FilmStats (e.g. RollSession analysis)
    print::PrintToneControls     print_tone{}; // Stage 1 luminous print auto-timing + adaptive tone curve + viewing BPC
    graph::OutputGradeControls   output_grade{};
    graph::OutputEffectsControls output_effects{};
    graph::DisplayControls       display{};
    finishing::FilmFinishingConfig finishing{};
    FrameWindow                  frame_window{};
};

// Shared process-level GPU runtime hub borrowed by all sessions
class RenderContext {
public:
    RenderContext(std::unique_ptr<compute::IGpuDevice> device,
                  assets::AssetPackView pack,
                  size_t lut_cache_entries = 64,
                  uint64_t transient_pool_budget_bytes = 96ull * 1024 * 1024);

    // Non-owning device constructor for callers that manage IGpuDevice lifetime externally
    RenderContext(compute::IGpuDevice& device,
                  assets::AssetPackView pack,
                  size_t lut_cache_entries = 64,
                  uint64_t transient_pool_budget_bytes = 96ull * 1024 * 1024);

    ~RenderContext() = default;
    RenderContext(const RenderContext&) = delete;
    RenderContext& operator=(const RenderContext&) = delete;

    bool prewarmAllPipelines(bool fail_on_archive_miss = false);

    void setReflectancePrior(std::shared_ptr<const assets::ReflectancePriorRPR1> prior) noexcept {
        runtime_.lutCache().setReflectancePrior(std::move(prior));
    }

    compute::IGpuDevice&            device() noexcept { return device_; }
    const assets::AssetPackView&    pack() const noexcept { return pack_; }
    graph::FilmEngineRuntime&       runtime() noexcept { return runtime_; }
    print::OpticalPrintPipeline&    printPipeline() noexcept { return print_pipe_; }
    scanner::FilmScanner&           scannerPipeline() noexcept { return scanner_; }
    lens::FilmLensPipeline&         lensPipeline() noexcept { return lens_pipe_; }
    finishing::FilmFinishingPipeline& finishingPipeline() noexcept { return finish_pipe_; }

private:
    std::unique_ptr<compute::IGpuDevice> owned_device_;
    compute::IGpuDevice&                 device_;
    assets::AssetPackView                pack_;
    graph::FilmEngineRuntime             runtime_;
    print::OpticalPrintPipeline          print_pipe_;
    scanner::FilmScanner                 scanner_;
    lens::FilmLensPipeline               lens_pipe_;
    finishing::FilmFinishingPipeline     finish_pipe_;
    bool                                 pipelines_failed_ = false;
};

// ============================================================================
// StillSession: Canonical Full-Frame Proxy FilmStats + Scale/ROI Cache
// ============================================================================
struct StillRenderResult {
    bool                 ok                    = false;
    bool                 proxy_cache_hit       = false;
    bool                 developed_cache_hit   = false;
    double               total_gpu_ms          = 0.0;
    float                solved_exposure_ev    = 0.0f;
    core::FilmStats      canonical_proxy_stats{};
    print::PrintToneState print_tone_state{}; // Solved or supplied Stage 1 print tone + viewing BPC state
    core::DevelopedFilm  developed{}; // Non-owning reference valid until next upstream cache invalidation
    std::string          error;       // Non-empty diagnostic reason when ok == false
};

class StillSession {
public:
    explicit StillSession(RenderContext& ctx, uint32_t max_proxy_edge = 1024);
    ~StillSession();

    StillSession(const StillSession&) = delete;
    StillSession& operator=(const StillSession&) = delete;

    // Render any full frame, preview scale, or zoomed 1:1 ROI while sharing identical canonical proxy FilmStats.
    StillRenderResult render(compute::GpuTextureHandle input_tex,
                             uint64_t input_content_hash,
                             const UnifiedGraphConfig& graph,
                             compute::GpuTextureHandle target_tex,
                             graph::RoiRect optional_roi = {});

    // Explicitly access the cached canonical full-frame proxy FilmStats (valid after first render)
    const core::FilmStats& canonicalProxyStats() const noexcept { return proxy_stats_; }
    const print::PrintToneState& lastPrintToneState() const noexcept { return last_tone_state_; }
    // The Auto Levels shift the last render metered (log10 receiver exposure); zero where it metered none.
    const std::array<float, 3>& lastDigitalAutoShift() const noexcept { return last_auto_shift_; }
    void invalidateCache();

private:
    bool ensureCanonicalProxy(compute::GpuTextureHandle input_tex,
                              uint64_t input_content_hash,
                              const UnifiedGraphConfig& graph,
                              bool& out_hit,
                              double& accum_gpu_ms);

    bool ensureCanonicalMeterFilm(compute::GpuTextureHandle input_tex,
                                  uint64_t input_content_hash,
                                  const UnifiedGraphConfig& graph,
                                  double& accum_gpu_ms);

    bool ensureDevelopedForTarget(compute::GpuTextureHandle input_tex,
                                  uint64_t input_content_hash,
                                  const UnifiedGraphConfig& graph,
                                  uint32_t target_w,
                                  uint32_t target_h,
                                  graph::RoiRect roi,
                                  bool& out_hit,
                                  double& accum_gpu_ms);

    bool deliverDeveloped(const core::DevelopedFilm& dev,
                          const UnifiedGraphConfig& graph,
                          float solved_ev,
                          const std::array<float, 3>& digital_auto_shift,
                          const print::PrintToneState& tone_state,
                          compute::GpuTextureHandle target_tex,
                          graph::RoiRect roi,
                          uint32_t full_w,
                          uint32_t full_h,
                          const FrameWindow& window,
                          double& accum_gpu_ms);

    RenderContext&       ctx_;
    uint32_t             max_proxy_edge_ = 1024;
    // Run-time stock registry generation the caches below were built under. They are keyed on a
    // stock's id, so all of them are dropped when a registered stock is superseded or removed.
    uint64_t             seen_stock_generation_ = 0;

    uint64_t             proxy_key_ = 0;
    uint64_t             skipped_proxy_key_ = 0;
    core::FilmStats      proxy_stats_{};
    std::shared_ptr<const core::FilmMaterial> proxy_mat_;
    core::ExposureReference proxy_exp_ref_ = core::ExposureReference::KnownCalibrated;

    uint64_t             meter_key_ = 0;
    compute::GpuTextureHandle owned_meter_tex_{}; // Canonical <=1024px grain-off proxy for Stage 1 metering
    core::DevelopedFilm  meter_dev_{};
    uint32_t             meter_input_w_ = 0;
    uint32_t             meter_input_h_ = 0;
    uint64_t             tone_metrics_key_ = 0;
    print::PrintToneSceneMetrics cached_tone_metrics_{};
    print::PaperCalibration      cached_tone_cal_{};
    float                        cached_digital_k_per_stop_ = 0.18f;
    float                        cached_tone_surface_refl_  = 0.0f;
    bool                         cached_tone_is_mono_       = false;
    print::PrintToneState last_tone_state_{};
    std::array<float, 3>  last_auto_shift_{};

    uint64_t             dev_key_ = 0;
    uint32_t             dev_apron_x_ = 0;
    uint32_t             dev_apron_y_ = 0;
    compute::GpuTextureHandle owned_dev_tex_{}; // Always owned exclusively by this StillSession!
    core::DevelopedFilm  cached_dev_{};
};

// ============================================================================
// RollSession: Pass-1 Cross-Frame RollCalibration + Pass-2 Roll-Consistent Print
// ============================================================================
struct RollFrameInput {
    compute::GpuTextureHandle input_tex;
    uint64_t                  content_hash = 0;
    // Optional pre-measured clear rebate RGB & stray light per frame (for physical negative rolls)
    bool                      has_border_sample = false;
    std::array<float, 3>      border_rgb{1.0f, 1.0f, 1.0f};
    std::array<float, 3>      stray_light_rgb{0.0f, 0.0f, 0.0f};
};

struct RollCalibration {
    bool                 valid                = false;
    uint32_t             frame_count          = 0;
    core::FilmStats      roll_median_stats{};
    std::array<float, 3> median_border_rgb{1.0f, 1.0f, 1.0f};
    std::array<float, 3> median_stray_light_rgb{0.0f, 0.0f, 0.0f};
    float                roll_exposure_ev     = 0.0f;
    std::vector<core::FilmStats> per_frame_stats;
};

class RollSession {
public:
    explicit RollSession(RenderContext& ctx);
    ~RollSession() = default;

    // Pass 1: Analyze all frames in a roll and build a robust median RollCalibration
    RollCalibration analyzeRoll(std::span<const RollFrameInput> frames,
                                const UnifiedGraphConfig& base_graph);

    // Pass 2: Render any frame on the roll anchored to the roll-wide RollCalibration & roll_exposure_ev
    StillRenderResult renderFrame(const RollFrameInput& frame,
                                  const UnifiedGraphConfig& base_graph,
                                  compute::GpuTextureHandle target_tex,
                                  graph::RoiRect optional_roi = {});

    const RollCalibration& calibration() const noexcept { return cal_; }

private:
    RenderContext&  ctx_;
    StillSession    frame_session_;
    RollCalibration cal_{};
};

// ============================================================================
// StreamSession: Zero-Alloc Steady-State GPU Ring Buffers + Temporal EMA + Monotonic Seed
// ============================================================================
// A cut of the pipeline a stream renders. Negative ends at the developed film and Print starts there; they
// hand each other optical density (shaders/PipelineStage.slang), and in series make Full. Texture lays what
// the film's spatial stages do over the frame itself, and leaves its colour alone.
enum class PipelineStage : uint8_t { Full = 0, Negative = 1, Print = 2, Texture = 3 };

// The spatial stages PipelineStage::Texture can carry.
namespace texture_stage {
inline constexpr uint32_t kEmulsionMtf = 1u << 0;  // the emulsion's own spread of light
inline constexpr uint32_t kHalation    = 1u << 1;
inline constexpr uint32_t kAdjacency   = 1u << 2;  // how far the DIR couplers reach
inline constexpr uint32_t kGrain       = 1u << 3;
inline constexpr uint32_t kEnlarger    = 1u << 4;  // the output medium's own softness
inline constexpr uint32_t kAll         = (1u << 5) - 1u;
}

struct StreamConfig {
    graph::FilmSimulateParams         simulate{};
    lens::FilmLensConfig              lens{};      // Optional pre-gate lens, in front of the film as in a still
    SessionMediumKind                 medium = SessionMediumKind::DirectView;
    graph::DirectViewControls         direct_view{};
    graph::DigitalOutputControls      digital_output{};
    print::TransmissionPrintConfig    transmission_print{};
    print::ReflectionPaperColorConfig paper_color{};
    // Variable-contrast black-and-white paper: one enlarger exposure through `vc_pass` (an all-zero
    // filter means unfiltered light). The paper's MTF blur and split-grade passes are still-only.
    print::ReflectionPaperVcConfig    paper_vc{};
    print::VcEnlargerPassConfig       vc_pass{};
    print::ScanPrintConfig            scan_print{};
    print::PrintToneControls          print_tone{}; // Stage 1 temporal luminous print tone + viewing BPC
    graph::OutputGradeControls        output_grade{};
    graph::DisplayControls            display{};

    uint32_t ring_depth               = 2;     // Pre-allocated GPU ring buffer slots [1..4]
    uint32_t base_frame_seed          = 1000u; // Monotonic seed: base_frame_seed + frame_index (or base_frame_seed if freeze_grain)
    bool     freeze_grain             = false; // True => keep grain seed fixed at base_frame_seed (no frame_index_ advance)
    bool     enable_temporal_stats    = true;  // Runs zero-alloc GPU FilmStats + temporal EMA each frame
    float    ema_alpha                = 0.20f; // Temporal EMA smoothing factor in (0, 1]
    bool     apply_ema_auto_exposure  = false; // Applies smoothed exposure offset (for uncalibrated/live camera)
    float    ema_target_ev_strength   = 1.0f;
    bool     enable_cholesky_gh       = true;  // Adaptive preview-scale grain expectation correction (when export_width_px > width)
    // Frames between two live print-tone meterings on the asynchronous path; 0 = 2, which is 30 a
    // second at 60 fps. A 120 fps camera should ask for 4.
    uint32_t meter_interval_frames    = 0u;
    bool     realtime                 = false;   // read at prepare: table-driven shaders for a live camera
    bool     still_quality            = false;   // read at prepare: the still's develop and grain at any frame size
    uint32_t ofx_io_flags             = 0u;    // OFX Metal buffer flags: bit 0 = premultiplied alpha, bit 1 = fit gamut
    PipelineStage        stage          = PipelineStage::Full;  // read at prepare; any cut develops at still quality
    uint32_t             texture_stages = texture_stage::kAll;  // what PipelineStage::Texture carries
    std::array<float, 3> interchange_base_d{0.0f, 0.0f, 0.0f};  // density of the clear film, which the interchange includes
};

struct StreamFrameResult {
    bool            ok                  = false;
    uint32_t        frame_index         = 0;
    uint32_t        ring_slot           = 0;
    uint32_t        effective_seed      = 0;
    double          gpu_ms              = 0.0;
    float           smoothed_ev_offset  = 0.0f;
    core::FilmStats       current_stats{};
    core::FilmStats       ema_stats{};
    print::PrintToneState print_tone_state{};
    std::string           error;              // Non-empty diagnostic reason when ok == false
};

struct StreamYCbCrInput {
    compute::GpuTextureHandle luma_tex{};
    compute::GpuTextureHandle chroma_tex{};
    uint32_t                  mode = 0u;        // 0 = 10-bit x420 (BT.2020 video + HLG/AppleLog), 1 = 8-bit NV12 (BT.709 + sRGB)
    uint32_t                  source_a = 0u;    // x420: 0=HLG, 1=AppleLog; NV12: 0=video range, 1=full range
    float                     scene_scale = 1.0f;
    float                     chroma_offset_x = 0.0f;
    float                     chroma_offset_y = 0.0f;
    float                     input_gain = 1.0f;
    std::array<float, 9>      mat_to_rec2020 = {1.0f, 0.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f, 0.0f, 1.0f};
};

class StreamSession {
public:
    explicit StreamSession(RenderContext& ctx);
    ~StreamSession();

    StreamSession(const StreamSession&) = delete;
    StreamSession& operator=(const StreamSession&) = delete;

    // Pre-allocate all ring-slot GPU textures, UBOs, curve buffers, and prewarm LUTs for (width x height).
    // After prepare() returns true, renderFrame() performs ZERO GPU texture or buffer allocations!
    bool prepare(uint32_t width,
                 uint32_t height,
                 compute::PixelFormat target_format,
                 const StreamConfig& cfg);

    // Execute one stream frame strictly using pre-allocated ring buffers (0 GPU allocs in steady state!).
    StreamFrameResult renderFrame(compute::GpuTextureHandle scene_tex,
                                  const StreamConfig& cfg,
                                  compute::GpuTextureHandle target_tex);

    // Encode one stream frame directly into a caller-owned, not-yet-committed MTLCommandBuffer
    // (zero waitUntilCompleted; if ycbcr != nullptr, decodes camera planes directly inside UpstreamExpose
    // with zero intermediate full-res RGBA16F scene texture!).
    StreamFrameResult encodeMetalCommandBuffer(void* external_mtl_cmd_buf,
                                               compute::GpuTextureHandle scene_tex,
                                               const StreamYCbCrInput* ycbcr,
                                               const StreamConfig& cfg,
                                               compute::GpuTextureHandle target_tex);

    // Zero-copy Resolve OFX Metal buffer path: encodes bottom-up/color-space ingest + StreamSession +
    // color-space/bottom-up egress in ONE single MTLCommandBuffer on Resolve's own MTLCommandQueue!
    StreamFrameResult renderMetalBuffers(void* external_mtl_queue,
                                         void* src_mtl_buffer,
                                         uint32_t src_row_stride_bytes,
                                         void* dst_mtl_buffer,
                                         uint32_t dst_row_stride_bytes,
                                         bool flip_y,
                                         uint32_t input_transfer_mode,
                                         const float* input_mat3x3,
                                         uint32_t output_transfer_mode,
                                         const float* output_mat3x3,
                                         bool wait_for_completion,
                                         const StreamConfig& cfg);

    // A host's Metal buffer as linear scene light, halved until its long edge is at most `max_edge`, for a
    // host that meters the frame before rendering it. Waits for the GPU. Empty on failure.
    std::vector<float> readMetalScene(void* external_mtl_queue,
                                      void* src_mtl_buffer,
                                      uint32_t src_row_stride_bytes,
                                      bool flip_y,
                                      uint32_t input_transfer_mode,
                                      const float* input_mat3x3,
                                      uint32_t ofx_io_flags,
                                      uint32_t max_edge,
                                      uint32_t& out_width,
                                      uint32_t& out_height);

    void resetTemporalState() noexcept;
    void releaseResources(bool keep_textures = false);
    // Frame textures kept across a prepare of the same size, until its first frame has taken what it needs.
    compute::GpuTextureHandle frameTexture(const compute::TextureDesc& desc);
    void retireTexture(compute::GpuTextureHandle texture, bool keep);
    void dropSpareTextures();

    bool     isPrepared() const noexcept { return prepared_; }
    uint32_t preparedWidth() const noexcept { return width_; }
    uint32_t preparedHeight() const noexcept { return height_; }
    compute::PixelFormat preparedTargetFormat() const noexcept { return target_format_; }
    uint32_t frameCount() const noexcept { return frame_index_; }
    uint32_t ringDepth() const noexcept { return static_cast<uint32_t>(slots_.size()); }
    const print::PrintToneState& lastPrintToneState() const noexcept { return last_stream_tone_state_; }
    const std::string& lastError() const noexcept { return last_error_; }

private:
    struct RingSlot {
        compute::GpuTextureHandle tex_dev{};

        compute::GpuBufferHandle  ubo_expose{};
        compute::GpuBufferHandle  ubo_donor_expose{};
        compute::GpuBufferHandle  ubo_halo_expose{};
        compute::GpuBufferHandle  ubo_mtf_h{};
        compute::GpuBufferHandle  ubo_mtf_v{};
        compute::GpuBufferHandle  ubo_mtf_h2{};   // second emulsion MTF scale, horizontal
        compute::GpuBufferHandle  ubo_mtf_mix{};  // vertical blur + blend that finishes a two-scale MTF
        compute::GpuBufferHandle  ubo_halo_h{};
        compute::GpuBufferHandle  ubo_halo_v{};
        compute::GpuBufferHandle  ubo_scatter_tn_h{};
        compute::GpuBufferHandle  ubo_scatter_tn_v{};
        compute::GpuBufferHandle  ubo_scatter_tw_h{};
        compute::GpuBufferHandle  ubo_scatter_tw_v{};
        compute::GpuBufferHandle  ubo_scatter_hn_h{};
        compute::GpuBufferHandle  ubo_scatter_hn_v{};
        compute::GpuBufferHandle  ubo_scatter_combine{};
        compute::GpuBufferHandle  ubo_pre_dir{};
        compute::GpuBufferHandle  ubo_dir_h{};
        compute::GpuBufferHandle  ubo_dir_v{};
        compute::GpuBufferHandle  ubo_finalize{};
        compute::GpuBufferHandle  ubo_medium_mtf{};
        compute::GpuBufferHandle  ubo_deliver{};
        compute::GpuBufferHandle  ubo_stats{};
        compute::GpuBufferHandle  buf_stats_hist{};
        compute::GpuBufferHandle  ubo_meter_dev{};
        compute::GpuBufferHandle  ubo_meter_grid{};
        compute::GpuBufferHandle  buf_meter_grid{};
        compute::GpuBufferHandle  buf_grain_cells{};   // per-cell grain draws of this slot's frame
        uint64_t                  grain_cells_bytes = 0;
        uint64_t                  grain_cells_hash = 0;
        bool                      has_pending_stats = false;
        bool                      has_pending_meter = false;
        uint32_t                  pending_meter_w = 64u;
        uint32_t                  pending_meter_h = 64u;
    };

    struct OfxMetalIoParams {
        void*        external_mtl_queue = nullptr;
        void*        src_mtl_buffer = nullptr;
        uint32_t     src_row_stride_bytes = 0;
        void*        dst_mtl_buffer = nullptr;
        uint32_t     dst_row_stride_bytes = 0;
        bool         flip_y = true;
        uint32_t     input_transfer_mode = 0;
        const float* input_mat3x3 = nullptr;
        uint32_t     output_transfer_mode = 0;
        const float* output_mat3x3 = nullptr;
        bool         wait_for_completion = true;
        uint32_t     flags = 0u;
    };

    StreamFrameResult renderFrameImpl(compute::GpuTextureHandle scene_tex,
                                      const StreamConfig& cfg,
                                      compute::GpuTextureHandle target_tex,
                                      const OfxMetalIoParams* ofx_io,
                                      void* external_mtl_cmd_buf = nullptr,
                                      const StreamYCbCrInput* ycbcr = nullptr);

    void updateNeutralInhibIfNeeded(const graph::ResolvedDirParams& dir_eff, bool enable_dir);
    bool updateDigitalCurveLutIfNeeded(uint32_t style_code,
                                       float grade,
                                       float base_g,
                                       bool use_shadow_toe,
                                       bool is_print_hdr,
                                       float hdr_headroom_stops,
                                       float hdr_spec_expand,
                                       float& out_r_min,
                                       float& out_r_scale);

    RenderContext&             ctx_;
    bool                       prepared_ = false;
    bool                       precise_fp32_ = false;
    bool                       use_fused_stream_ = false;
    bool                       still_quality_ = false;  // develop and grain through the still's shaders
    PipelineStage              prepared_stage_ = PipelineStage::Full;
    bool                       prepared_medium_mtf_capable_ = false;
    float                      prepared_paper_mtf_mm_ = 0.0f;
    uint32_t                   width_ = 0;
    uint32_t                   height_ = 0;
    uint32_t                   half_w_ = 0;
    uint32_t                   half_h_ = 0;
    uint32_t                   qtr_w_ = 0;
    uint32_t                   qtr_h_ = 0;
    uint32_t                   meter_w_ = 0;
    uint32_t                   meter_h_ = 0;
    uint32_t                   scatter_stride_a_ = 1;
    uint32_t                   scatter_a_w_ = 0;
    uint32_t                   scatter_a_h_ = 0;
    bool                       scatter_has_b_ds_ = false;
    uint32_t                   halo_stride_ = 1;
    uint32_t                   halo_base_w_ = 0;
    uint32_t                   halo_base_h_ = 0;
    uint32_t                   scatter_stride_c_ = 1;
    uint32_t                   halo_w_ = 0;
    uint32_t                   halo_h_ = 0;
    struct HaloDsLevel {
        uint32_t src_w = 0, src_h = 0, dst_w = 0, dst_h = 0;
    };
    std::vector<HaloDsLevel>   halo_ds_levels_;
    compute::PixelFormat       target_format_ = compute::PixelFormat::RGBA8Unorm;
    SessionMediumKind          prepared_medium_ = SessionMediumKind::DirectView;
    std::string                prepared_stock_id_;
    // Registry revision of the stock definition resolved at prepare (0 for a pack stock) and the
    // registry generation at which it was last confirmed current.
    uint64_t                   prepared_stock_revision_   = 0;
    uint64_t                   prepared_stock_generation_ = 0;
    float                      prepared_push_pull_ = 0.0f;
    bool                       prepared_match_wb_ = true;
    uint64_t                   prepared_camera_sensor_hash_ = 0;
    graph::LensFilterSpectrum    prepared_lens_filter_{};
    std::string                prepared_print_id_;
    std::string                prepared_paper_id_;
    bool                       prepared_use_additive_ = true;
    bool                       prepared_use_custom_lamp_ = false;
    uint64_t                   prepared_custom_lamp_hash_ = 0;
    bool                       prepared_use_xenon_ = true;
    float                      prepared_viewing_kelvin_ = 6504.0f;
    float                      prepared_enlarger_kelvin_ = 3200.0f;
    bool                       prepared_adapt_lad_ = true;
    float                      prepared_backlight_kelvin_ = 0.0f;
    bool                       prepared_norm_clear_base_ = true;
    bool                       prepared_adapt_d65_ = true;
    bool                       prepared_adapt_midgrey_ = false;
    uint32_t                   prepared_neg_view_mode_ = 0u;
    bool                       prepared_paper_substrate_ = false;
    float                      prepared_surface_refl_ = 0.0f;
    bool                       prepared_printer_profile_ = false;
    float                      prepared_printer_magenta_ = 0.4f;
    float                      prepared_printer_yellow_ = 0.5f;
    std::array<float, 3>       prepared_printer_lights_{25.0f, 25.0f, 25.0f};
    graph::DigitalReferenceStyle prepared_digital_style_ = graph::DigitalReferenceStyle::Legacy;
    float                      prepared_callier_blend_ = 0.0f;
    std::array<float, 3>       prepared_curve_logh_shift_{0.0f, 0.0f, 0.0f};
    std::array<float, 3>       prepared_curve_fog_d_{0.0f, 0.0f, 0.0f};
    float                      prepared_print_correction_ = 0.0f;
    bool                       prepared_print_pos_working_ = false;
    float                      prepared_paper_mid_logh_ = 0.0f;
    uint64_t                   prepared_vc_filter_hash_ = 0;    // 0 = unfiltered VC enlarger light
    print::PrintToneState      vc_tone_state_{};                // VC paper viewing BPC / white (no print tone)
    float                      prepared_lab_scan_look_ = 1.0f;
    std::array<float, 3>       prepared_lab_scan_scale_{1.0f, 1.0f, 1.0f};
    float                      prepared_scan_curve_range_ = 3.6f;
    std::array<float, 3>       prepared_receiver_bands_{0.0f, 0.0f, 0.0f};
    graph::ScreenShadowToeTable prepared_shadow_toe_{};
    bool                       is_mono_ = false;
    uint64_t                   prepared_grain_key_ = 0;
    std::optional<grain::PitchGrainAtlas> prepared_grain_atlas_{};
    grain::EmulsionGrainEngine::ScopedPitchPin pin_grain_atlas_{};

    // Shared 100% WebGPU-valid RGBA32Float scratch textures (0 steady-state allocs, zero FP16 clipping!)
    compute::GpuTextureHandle  tex_exp_{};
    compute::GpuTextureHandle  tex_donor_exp_{};
    compute::GpuTextureHandle  tex_donor_half_{};
    compute::GpuTextureHandle  tex_donor_qtr_{};
    compute::GpuTextureHandle  tex_tmp_a_{};
    compute::GpuTextureHandle  tex_tmp_b_{};
    compute::GpuTextureHandle  tex_mtf_half_{};
    compute::GpuTextureHandle  tex_dir_half_a_{};
    compute::GpuTextureHandle  tex_dir_half_b_{};
    compute::GpuTextureHandle  tex_dir_qtr_a_{};
    compute::GpuTextureHandle  tex_dir_qtr_b_{};
    compute::GpuTextureHandle  tex_dev_meter_{};
    compute::GpuTextureHandle  tex_dev_shared_{};
    compute::GpuTextureHandle  tex_dev_mtf_{};
    compute::GpuTextureHandle  tex_flat_dir_{};          // Texture's second develop, without the spatial stages
    compute::GpuTextureHandle  tex_flat_dev_{};
    compute::GpuComputePipelineHandle pso_stage_in_{};   // interchange -> developed density
    compute::GpuRenderPipelineHandle  pso_stage_out_{};  // what Negative and Texture deliver
    compute::GpuTextureHandle  tex_halo_base_{};
    compute::GpuTextureHandle  tex_scatter_a_src_{};
    compute::GpuTextureHandle  tex_scatter_a_tmp_{};
    compute::GpuTextureHandle  tex_scatter_a_tn_{};
    compute::GpuTextureHandle  tex_scatter_b_tmp_{};
    compute::GpuTextureHandle  tex_scatter_b_tw_{};
    compute::GpuTextureHandle  tex_scatter_b_hn_{};
    compute::GpuTextureHandle  tex_halo_spec_b_{};
    compute::GpuTextureHandle  tex_halo_ring_b_{};
    compute::GpuBufferHandle   ubo_scatter_ab_ds_{};
    std::vector<compute::GpuTextureHandle> tex_halo_pyr_;
    std::vector<compute::GpuBufferHandle>  halo_ds_ubos_;
    compute::GpuTextureHandle  tex_halo_a_{};
    compute::GpuTextureHandle  tex_halo_b_{};

    std::vector<RingSlot>      slots_;
    compute::GpuBufferHandle   buf_film_hd_{};
    std::vector<graph::Float4> film_curve_cpu_;
    uint64_t                   prepared_neutral_dir_hash_ = 0;
    uint64_t                   prepared_digital_lut_hash_ = 0;
    float                      digital_lut_r_min_ = -1.80f;
    float                      digital_lut_r_scale_ = 511.0f / 3.00f;
    uint64_t                   prepared_inline_mtf_hash_ = 0;
    bool                       cached_inline_mtf_valid_ = false;
    std::array<float, 4>       cached_inline_mtf_{0.0f, 0.0f, 0.0f, 0.0f};
    graph::WideMtfTierASplit   cached_wide_mtf_split_{};
    compute::GpuBufferHandle   buf_print_hd_{};
    compute::GpuSamplerHandle  linear_sampler_{};
    float                      film_lh_min_ = -3.5f, film_lh_max_ = 2.5f;
    float                      print_lh_min_ = -1.5f, print_lh_max_ = 1.5f;

    compute::GpuTextureHandle  tex_ofx_in_{};
    std::vector<compute::GpuTextureHandle> spare_textures_;
    compute::GpuTextureHandle  tex_lens_{};              // the scene behind the lens, where the frame has one
    compute::GpuComputePipelineHandle pso_scene_downsample_{};
    compute::GpuTextureHandle  tex_ofx_out_{};

    // Real-time tables (Metal): every function of a pixel's own value is read from a table that is
    // rebuilt on the GPU, inside the frame that needs it, only when its inputs change. A hash of 0
    // means the table's content is unknown.
    compute::GpuTextureHandle  tex_exp_packed_{};      // full-size layer exposure, shared exponent
    compute::GpuTextureHandle  tex_baked_exposure_{};  // camera code value -> sqrt(layer exposure)
    compute::GpuTextureHandle  tex_baked_curves_{};    // film curves, grain amplitude, neutral DIR
    compute::GpuTextureHandle  tex_baked_deliver_{};   // film density -> display value
    compute::GpuTextureHandle  tex_baked_release_{};   // coupler release over exposure
    compute::GpuTextureHandle  tex_grain_packed_{};    // grain atlas in the order the frame reads it
    uint64_t                   packed_grain_hash_ = 0;
    graph::PackGrainParamsGPU  packed_grain_{};
    compute::GpuTextureHandle  tex_scatter_c_hn_{};    // near halo on the smallest tier, when it is wide
    uint64_t                   baked_exposure_hash_ = 0;
    uint64_t                   baked_release_hash_ = 0;
    uint64_t                   baked_curves_hash_ = 0;
    uint64_t                   baked_deliver_hash_ = 0;
    compute::GpuComputePipelineHandle pso_bake_exposure_{};
    compute::GpuComputePipelineHandle pso_expose_baked_{};
    compute::GpuComputePipelineHandle pso_bake_curves_{};
    compute::GpuComputePipelineHandle pso_bake_deliver_{};
    compute::GpuComputePipelineHandle pso_bake_release_{};
    compute::GpuComputePipelineHandle pso_pre_dir_baked_{};
    compute::GpuComputePipelineHandle pso_grain_cells_{};
    compute::GpuComputePipelineHandle pso_pack_grain_{};
    compute::GpuComputePipelineHandle pso_scatter_taps_{};
    compute::GpuComputePipelineHandle pso_blur_taps_{};
    compute::GpuComputePipelineHandle pso_grain_axes_{};
    compute::GpuComputePipelineHandle pso_bake_grain_levels_{};
    compute::GpuBufferHandle  buf_grain_axes_{};     // lattice coordinate terms per column and row
    compute::GpuBufferHandle  buf_grain_levels_{};   // 1 / RMS and skewness over grain level
    compute::GpuRenderPipelineHandle pso_baked_density_{};        // the baked fragments, drawing density
    compute::GpuRenderPipelineHandle pso_baked_density_grain_{};
    compute::GpuRenderPipelineHandle pso_deliver_medium_{};
    compute::GpuTextureHandle tex_baked_density_{};
    compute::GpuTextureHandle tex_scatter_d_a_{};    // the widest base halos, half of tier C
    compute::GpuTextureHandle tex_scatter_d_b_{};
    compute::GpuTextureHandle tex_dir_eighth_a_{};   // wide DIR diffusion
    compute::GpuTextureHandle tex_dir_eighth_b_{};
    uint64_t grain_axes_hash_ = 0;
    compute::GpuRenderPipelineHandle  pso_baked_deliver_{};
    compute::GpuRenderPipelineHandle  pso_baked_deliver_grain_{};

    // Pre-resolved pipelines & PINNED LUTs cached at prepare() time
    compute::GpuComputePipelineHandle pso_expose_{};
    compute::GpuComputePipelineHandle pso_copy_lut3d_f16_{};
    compute::GpuComputePipelineHandle pso_expose_stream_{};
    compute::GpuComputePipelineHandle pso_expose_stream_ycbcr_{};
    compute::GpuComputePipelineHandle pso_mtf_2d_fast_{};
    compute::GpuComputePipelineHandle pso_blur_linear_1d_{};
    compute::GpuComputePipelineHandle pso_meter_dev_color_{};
    compute::GpuComputePipelineHandle pso_meter_dev_mono_{};
    compute::GpuComputePipelineHandle pso_downsample_{};
    compute::GpuComputePipelineHandle pso_blur_{};
    compute::GpuComputePipelineHandle pso_blur_h16_{};
    compute::GpuComputePipelineHandle pso_blur_v16_{};
    compute::GpuComputePipelineHandle pso_blur_v16_mix_{};
    compute::GpuComputePipelineHandle pso_halation_ring_{};
    compute::GpuComputePipelineHandle pso_scatter_combine_{};
    compute::GpuComputePipelineHandle pso_stream_scatter_combine_{};
    compute::GpuComputePipelineHandle pso_pre_dir_{};
    compute::GpuComputePipelineHandle pso_dev_emulsion_u16_{};
    compute::GpuComputePipelineHandle pso_dev_emulsion_mono_{};
    compute::GpuComputePipelineHandle pso_medium_mtf_u16_{};
    compute::GpuComputePipelineHandle pso_medium_mtf_mono_{};
    compute::GpuComputePipelineHandle pso_stats_u16_{};
    compute::GpuComputePipelineHandle pso_stats_mono_{};
    compute::GpuComputePipelineHandle pso_meter_grid_{};
    compute::GpuComputePipelineHandle pso_meter_grid_mono_{};
    compute::GpuRenderPipelineHandle  pso_deliver_{};
    compute::GpuRenderPipelineHandle  pso_fused_deliver_{};
    compute::GpuRenderPipelineHandle  pso_fused_deliver_fast_{};
    compute::GpuRenderPipelineHandle  pso_fused_deliver_grain_{};

    compute::GpuTextureHandle  lut_exposure_{};
    compute::GpuTextureHandle  lut_halo_exposure_{};
    compute::GpuTextureHandle  lut_donor_exposure_{};
    compute::GpuTextureHandle  lut_film_to_recv_{};
    compute::GpuTextureHandle  lut_print_to_xyz_{};
    compute::GpuTextureHandle  lut_exposure_f16_{};
    compute::GpuTextureHandle  lut_halo_exposure_f16_{};
    compute::GpuTextureHandle  lut_donor_exposure_f16_{};
    compute::GpuTextureHandle  lut_film_to_recv_f16_{};
    compute::GpuTextureHandle  lut_print_to_xyz_f16_{};
    graph::SpectralLUTCache::ScopedPin pin_exposure_{};
    graph::SpectralLUTCache::ScopedPin pin_halo_exposure_{};
    graph::SpectralLUTCache::ScopedPin pin_donor_exposure_{};
    graph::SpectralLUTCache::ScopedPin pin_film_to_recv_{};
    graph::SpectralLUTCache::ScopedPin pin_print_to_xyz_{};
    uint64_t                   prepared_halo_sens_hash_ = 0;

    assets::ResolvedFilmStock  stock_{};
    std::optional<assets::ResolvedFilmStock> unpushed_stock_{};
    std::shared_ptr<const core::FilmMaterial> print_mat_;
    core::SolverMediumProfile  prepared_solver_profile_{};
    std::array<float, 3>       silver_attn_{0.0f, 0.0f, 0.0f};
    std::array<float, 3>       digital_anchor_lh_{0.0f, 0.0f, 0.0f};
    float                      digital_gamma_ = 0.65f;
    bool                       prepared_digital_lab_tone_ = false;
    float                      prepared_digital_k_per_stop_ = 0.18f;

    uint32_t                   frame_index_ = 0;
    bool                       has_ema_ = false;
    core::FilmStats            ema_stats_{};
    float                      ema_ev_offset_ = 0.0f;
    std::array<float, 3>       ema_digital_shift_{0.0f, 0.0f, 0.0f};
    print::PaperCalibration    stream_paper_cal_{};
    print::PrintToneTemporalSmoother tone_smoother_{};
    print::PrintToneState      last_stream_tone_state_{};
    std::array<graph::Float4, 64u * 64u + 1u> meter_grid_scratch_{};
    std::string                last_error_;
};

// ============================================================================
// LiveScanSession: Zero-Alloc Real-Time Negative/Scan Live Preview
// ============================================================================
struct LiveScanResult {
    bool                  ok                 = false;
    uint32_t              frame_index        = 0;
    double                gpu_ms             = 0.0;
    float                 solved_exposure_ev = 0.0f;
    print::PrintToneState print_tone_state{};
    std::string           error;
};

class LiveScanSession {
public:
    explicit LiveScanSession(RenderContext& ctx);
    ~LiveScanSession();

    LiveScanSession(const LiveScanSession&) = delete;
    LiveScanSession& operator=(const LiveScanSession&) = delete;

    // Pre-allocate persistent UMA HostVisible input/output textures, developed ping-pong textures,
    // UBOs, and pinned delivery LUTs for (width x height).
    // Calling prepare() with matching dimensions, formats, and immutable delivery config is an O(1)
    // no-op that preserves all GPU allocations and temporal PrintTone state.
    bool prepare(uint32_t width,
                 uint32_t height,
                 compute::PixelFormat input_format,
                 compute::PixelFormat output_format,
                 const UnifiedGraphConfig& graph);

    // Execute one live scan frame directly from/to host pixel buffers (ZERO steady-state GPU allocs!).
    // When input_format is RGBA8Unorm or BGRA8Unorm, ScanUnmix converts sRGB -> linear Rec.2020 on GPU.
    // ema_alpha == 0.0f locks Stage 1 PrintToneState after initial solve (skips per-frame metering);
    // ema_alpha in (0, 0.999) smoothly updates PrintToneState for frame N+1 inside the SAME single
    // command buffer while holding state across empty-backlight / sprocket-gap frames;
    // ema_alpha >= 0.999 solves exact same-frame Stage 1 PrintToneState (matches StillSession).
    LiveScanResult renderHostFrame(std::span<const uint8_t> input_bytes,
                                   uint32_t input_row_stride,
                                   const UnifiedGraphConfig& graph,
                                   float ema_alpha,
                                   std::span<uint8_t> output_bytes,
                                   uint32_t output_row_stride);

    void resetToneState() noexcept;
    void releaseResources();

    bool                 isPrepared() const noexcept { return prepared_; }
    uint32_t             preparedWidth() const noexcept { return width_; }
    uint32_t             preparedHeight() const noexcept { return height_; }
    compute::PixelFormat preparedInputFormat() const noexcept { return input_format_; }
    compute::PixelFormat preparedOutputFormat() const noexcept { return output_format_; }
    uint32_t             frameCount() const noexcept { return frame_index_; }
    const print::PrintToneState& lastPrintToneState() const noexcept { return last_tone_state_; }
    const std::string&   lastError() const noexcept { return last_error_; }

private:
    RenderContext&       ctx_;
    bool                 prepared_ = false;
    uint64_t             prep_key_ = 0;
    // Registry revision of the target stock at prepare (0 for a pack or generic stock) and the
    // registry generation at which it was last confirmed current.
    uint64_t             prep_stock_revision_   = 0;
    uint64_t             prep_stock_generation_ = 0;
    uint32_t             width_ = 0;
    uint32_t             height_ = 0;
    compute::PixelFormat input_format_ = compute::PixelFormat::RGBA8Unorm;
    compute::PixelFormat output_format_ = compute::PixelFormat::RGBA8Unorm;
    SessionMediumKind    prepared_medium_ = SessionMediumKind::DigitalOutput;
    bool                 is_mono_ = false;

    std::shared_ptr<core::FilmMaterial>       material_;
    std::optional<assets::ResolvedFilmStock>  resolved_stock_;
    std::shared_ptr<const core::FilmMaterial> print_mat_;

    std::array<float, 3>         silver_attn_{0.0f, 0.0f, 0.0f};
    std::array<float, 3>         digital_anchor_lh_{0.0f, 0.0f, 0.0f};
    float                        digital_gamma_ = 0.65f;
    bool                         prepared_digital_lab_tone_ = false;
    float                        prepared_digital_k_per_stop_ = 0.18f;
    graph::ScreenShadowToeTable  prepared_shadow_toe_{};
    bool                         prepared_use_additive_ = true;
    bool                         prepared_use_custom_lamp_ = false;
    std::array<float, 3>         prepared_printer_lights_{25.0f, 25.0f, 25.0f};
    bool                         prepared_printer_profile_ = false;
    float                        prepared_surface_refl_ = 0.0f;
    bool                         prepared_print_pos_working_ = false;
    float                        prepared_paper_mid_logh_ = 0.0f;
    float                        prepared_paper_mtf_mm_ = 0.0f;
    float                        prepared_scan_curve_range_ = 3.6f;
    float                        print_lh_min_ = -1.5f;
    float                        print_lh_max_ = 1.5f;

    // Persistent GPU resources (0 steady-state allocations!)
    compute::GpuTextureHandle              tex_in_{};
    compute::GpuTextureHandle              tex_dev_a_{};
    compute::GpuTextureHandle              tex_dev_b_{};
    compute::GpuTextureHandle              tex_out_{};
    compute::GpuBufferHandle               ubo_unmix_{};
    compute::GpuBufferHandle               buf_mono_lut_{};
    std::array<compute::GpuBufferHandle, 6> ubo_denoise_{};
    compute::GpuBufferHandle               ubo_meter_grid_{};
    compute::GpuBufferHandle               buf_meter_grid_{};
    compute::GpuBufferHandle               ubo_medium_mtf_{};
    compute::GpuBufferHandle               ubo_deliver_{};
    compute::GpuBufferHandle               buf_print_hd_{};

    // Cached pipelines & pinned LUTs
    compute::GpuComputePipelineHandle pso_medium_mtf_u16_{};
    compute::GpuComputePipelineHandle pso_medium_mtf_mono_{};
    compute::GpuComputePipelineHandle pso_meter_grid_{};
    compute::GpuComputePipelineHandle pso_meter_grid_mono_{};
    compute::GpuRenderPipelineHandle  pso_deliver_{};

    compute::GpuTextureHandle            lut_film_to_recv_{};
    compute::GpuTextureHandle            lut_print_to_xyz_{};
    compute::GpuTextureHandle            lut_gamut_hull_{};
    graph::SpectralLUTCache::ScopedPin   pin_film_to_recv_{};
    graph::SpectralLUTCache::ScopedPin   pin_print_to_xyz_{};
    graph::SpectralLUTCache::ScopedPin   pin_gamut_hull_{};

    // Cached CPU scan unmix setup (re-uploaded only when scanner params change!)
    uint64_t                    cached_scan_key_ = 0;
    scanner::PreparedScanUnmix  cached_scan_{};

    // Stage 1 temporal tone state
    uint32_t                                  frame_index_ = 0;
    bool                                      has_tone_state_ = false;
    print::PaperCalibration                   paper_cal_{};
    print::PrintToneTemporalSmoother          tone_smoother_{};
    print::PrintToneSceneMetrics              last_smooth_metrics_{};
    print::PrintToneState                     last_tone_state_{};
    std::array<graph::Float4, 64u * 64u + 1u> meter_grid_scratch_{};
    std::string                               last_error_;
};

} // namespace film::session
