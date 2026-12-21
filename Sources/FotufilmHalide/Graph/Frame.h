#ifndef FOTUFILM_HALIDE_GRAPH_FRAME_H
#define FOTUFILM_HALIDE_GRAPH_FRAME_H

#include "FotufilmHalide.h"
#include "../FotufilmHalideShared.h"
#include "../FotufilmHalideFrameParams.h"

#include <Halide.h>
#include <array>
#include <functional>
#include <set>
#include <string>
#include <vector>

namespace fotufilm {
namespace graph {

using Halide::Expr;
using Halide::Func;
using Halide::Var;

/// The points at which the frame sequence materialises a Func. A backend decides at each one
/// whether to store at all and in which precision; the sequence never schedules anything itself.
enum class Store {
    Exposure,
    Diffused,
    Light,
    TextureLight,
    MtfMixed,
    MtfLumaDirect,
    MtfSeparated,
    MtfSelected,
    HalationReturned,
    LogExposure,
    Activation,
    Released,
    DonorLog,
    DonorActivation,
    DonorReleased,
    FlatLog,
    FlatActivation,
    FlatReleased,
    FlatDensity,
    Density,
    Noise,
    MottleNoise,
    Inhibition,
    FilmDensity,
    FilmGrainDensity,
    FilmGrain,
    Transmittance,
    FlatTransmittance,
    Printed,
    FlatPrinted,
    PrintMtfInput,
    PrintActivation,
    PaperActivation,
    DetailHold,
    Display,
    Output,
};

struct GrainFields {
    Func grain;
    Func mottle;
    int channels = 3;
};

struct Backend {
    virtual ~Backend() = default;

    virtual bool approximate() const { return false; }
    virtual bool half_lut_math() const { return false; }
    virtual bool tabulated_curves() const { return true; }
    virtual bool realtime() const { return false; }
    virtual bool windowed() const { return false; }
    virtual bool merged_luma() const { return false; }
    virtual bool grain_on_density_input() const { return false; }
    virtual Halide::DeviceAPI device() const { return Halide::DeviceAPI::None; }

    /// `branch` is the gate of a stage select the values read; a backend may compile the pass
    /// once per side of it.
    virtual Func store(Func values, Store point, int channels, Expr branch) = 0;
    Func store(Func values, Store point, int channels = 3) {
        return store(std::move(values), point, channels, Expr());
    }

    virtual Func gaussian(Func source, Expr sigma0, Expr sigma1, Expr sigma2, Expr radius,
                          Expr width, Expr height, const std::string &name,
                          int channels = 3, Expr luma_sigma = Expr(),
                          Expr luma_radius = Expr()) = 0;

    virtual Func fused_mtf_luma(Func pre_mtf, Func raw_pre_mtf,
                                Halide::ImageParam &configuration,
                                FrameParams &p, Expr mtf_radius,
                                const std::string &prefix, const std::string &suffix) {
        (void)pre_mtf;
        (void)raw_pre_mtf;
        (void)configuration;
        (void)p;
        (void)mtf_radius;
        (void)prefix;
        (void)suffix;
        return Func();
    }

    virtual Func gaussian_decimated(Func source, Expr sigma, Expr radius, Expr origin_x,
                                    Expr origin_y, Expr width, Expr height,
                                    const std::string &name, int channels = 3) = 0;

    virtual bool can_fuse_log_and_released() const { return false; }
    virtual void store_log_and_released(Func pair, Func log_helper, Func rel_helper,
                                        Expr branch = Expr()) {
        (void)pair;
        (void)log_helper;
        (void)rel_helper;
        (void)branch;
    }

    virtual std::array<Expr, 3> scattered(Func light, std::array<Expr, 3> strides,
                                          std::array<Expr, 3> strided_radii,
                                          Expr width, Expr height, Expr origin_x, Expr origin_y,
                                          Var x, Var y, Var c, int ring_config_base,
                                          bool annular, const std::string &name,
                                          int channels) = 0;

    virtual Func frame_mean(Func light, int channels, Expr width, Expr height,
                            const std::string &name) = 0;

    virtual Expr film_curve(Halide::ImageParam &configuration, Func table, Expr channel,
                            Expr log_exposure) {
        return sample_film_curve(configuration, table, log_exposure, channel);
    }

    virtual Expr donor_curve(Halide::ImageParam &configuration, Func table,
                             Expr donor_index, Expr log_exposure) {
        return sample_curve(table, log_exposure, donor_index);
    }

    virtual GrainFields grain_fields(Halide::ImageParam &configuration, FrameParams &p,
                                     Expr monochrome, bool use_mottle, Var x, Var y, Var c,
                                     Expr width, Expr height, const std::string &prefix,
                                     const std::string &suffix) = 0;

    virtual Expr film_lut_sample(Expr ar, Expr ag, Expr ab, Expr channel) = 0;
    virtual Expr paper_lut_sample(Expr ax, Expr ay, Expr az, Expr channel) = 0;
};

struct Inputs {
    Halide::ImageParam &configuration;
    Halide::ImageParam &exposure_lut;
    FrameParams &p;
    Halide::Param<int32_t> &features;
    int32_t compiled;
    std::function<Expr(int)> decoded;
    std::function<Expr(Expr)> density_source;
    std::function<Expr(Expr)> texture_source;
    Expr monochrome;
    Expr grain_mode;
    bool texture;
    bool density_in;
    bool record_in;
    bool light_out;
    bool runtime_gates;
    std::string prefix;
    std::string suffix;
    bool gated_parity = false;
    /// The film grain model's tiles (grain mode 1), when this pipeline carries them, and whether
    /// this frame lays them — a scalar, so the grain stages either side are skipped rather than
    /// computed and discarded.
    Halide::ImageParam *film_tiles = nullptr;
    Expr film_on = Expr();
    /// Optional 33^3 RGBA spectral exposure cube for extra donor capture layers (`donors[1..2]`),
    /// bound on JIT CPU/GPU pipelines and omitted on AOT generators.
    Halide::ImageParam *extra_donor_lut = nullptr;
    Expr extra_donor_on = Halide::Internal::const_false();
    /// Optional photographic record exposure arriving behind the camera gate (RGB records + donor).
    /// Coordinates are local to this tile. This light is excluded from lens-glare measurement.
    std::function<Expr(Expr, Expr, Expr)> additional_record_exposure;

};

struct Developed {
    Func light;
    Func developed;
    Func flat_density;
};

inline Expr gate(const Inputs &in, int32_t bit) {
    if ((in.compiled & bit) == 0) return Halide::Internal::const_false();
    if (!in.runtime_gates) return Halide::Internal::const_true();
    return (in.features & bit) != 0;
}

inline Expr math_gate(const Inputs &in, int32_t bit) {
    if ((in.compiled & bit) == 0) return Halide::Internal::const_false();
    if (!in.runtime_gates && !in.gated_parity) return Halide::Internal::const_true();
    return (in.features & bit) != 0;
}

// Every read of a gated stage's field sits directly under a select on that stage's gate, and
// the gate of a stage nested in another carries the outer gate too: common-subexpression
// elimination lifts a repeated read out to a let, and only the select it is lifted with tells
// the skip-stages pass when the field is needed.
inline Expr gated(Expr on, Expr staged, Expr bypass) {
    if (Halide::Internal::is_const_one(on)) return staged;
    if (Halide::Internal::is_const_zero(on)) return bypass;
    return Halide::select(std::move(on), std::move(staged), std::move(bypass));
}

inline Func select_stage(Expr on, Func staged, Func bypass, Var x, Var y, Var c,
                         const std::string &name, Expr fma_barrier = Expr()) {
    if (Halide::Internal::is_const_one(on)) {
        if (!fma_barrier.defined()) return staged;
        Func guarded(name);
        guarded(x, y, c) = Halide::reinterpret<float>(
            Halide::select(std::move(fma_barrier),
                           Halide::reinterpret<uint32_t>(staged(x, y, c)),
                           Halide::Expr(uint32_t(1))));
        return guarded;
    }
    if (Halide::Internal::is_const_zero(on)) return bypass;
    Func selected(name);
    selected(x, y, c) = gated(on, staged(x, y, c), bypass(x, y, c));
    return selected;
}

inline Func widen_with_luminance(Func planes, Var x, Var y, Var c, const std::string &name) {
    Func wide(name);
    wide(x, y, c) = Halide::select(c == 3, record_neutral(planes, x, y),
                                   planes(x, y, Halide::min(c, 2)));
    return wide;
}

inline Developed build_develop(Backend &b, const Inputs &in, Var x, Var y, Var c) {
    Halide::ImageParam &configuration = in.configuration;
    FrameParams &p = in.p;
    const std::string &suffix = in.suffix;
    auto name = [&](const char *stage) { return in.prefix + stage + suffix; };
    const bool approximate = b.approximate();

    const bool density_in = in.density_in;
    const int32_t compiled = in.compiled;
    const bool use_flare = !density_in && (compiled & FOTUFILM_FRAME_FLARE);
    const bool use_mtf = !density_in && (compiled & FOTUFILM_FRAME_MTF);
    const bool use_mtf_luma = use_mtf && (compiled & FOTUFILM_FRAME_MTF_LUMA);
    const bool use_diffusion = !density_in && (compiled & FOTUFILM_FRAME_DIFFUSION);
    const bool use_halation = !density_in && (compiled & FOTUFILM_FRAME_HALATION);
    const bool use_annular = use_halation && (compiled & FOTUFILM_FRAME_HALATION_ANNULAR);
    const bool use_couplers = !density_in && (compiled & FOTUFILM_FRAME_COUPLERS);
    const bool use_donor = !density_in && (compiled & FOTUFILM_FRAME_DONOR_LAYER);
    const bool use_coupler_diffusion =
        !density_in && (compiled & FOTUFILM_FRAME_COUPLER_DIFFUSION);
    const bool use_adjacency = !density_in && (compiled & FOTUFILM_FRAME_ADJACENCY);
    const bool use_grain = (compiled & FOTUFILM_FRAME_GRAIN)
        && (!density_in || b.grain_on_density_input());
    const bool use_mottle = use_grain && (compiled & FOTUFILM_FRAME_GRAIN_MOTTLE);
    const bool use_print_mtf = compiled & FOTUFILM_FRAME_PRINT_MTF;

    Expr on_flare = math_gate(in, FOTUFILM_FRAME_FLARE);
    Expr on_mtf = gate(in, FOTUFILM_FRAME_MTF);
    Expr on_mtf_luma = Halide::Internal::is_const_one(on_mtf)
        ? gate(in, FOTUFILM_FRAME_MTF_LUMA)
        : (on_mtf && gate(in, FOTUFILM_FRAME_MTF_LUMA));
    Expr on_diffusion = gate(in, FOTUFILM_FRAME_DIFFUSION);
    Expr on_halation = gate(in, FOTUFILM_FRAME_HALATION);
    Expr on_couplers = math_gate(in, FOTUFILM_FRAME_COUPLERS);
    Expr on_donor = math_gate(in, FOTUFILM_FRAME_DONOR_LAYER);
    Expr on_coupler_diffusion =
        (on_couplers || on_donor) && math_gate(in, FOTUFILM_FRAME_COUPLER_DIFFUSION);
    Expr on_adjacency = math_gate(in, FOTUFILM_FRAME_ADJACENCY);
    Expr on_grain = gate(in, FOTUFILM_FRAME_GRAIN);
    Expr on_mottle = on_grain && math_gate(in, FOTUFILM_FRAME_GRAIN_MOTTLE);
    Expr on_print_mtf = gate(in, FOTUFILM_FRAME_PRINT_MTF);
    const bool preserve_windowed_fma = in.gated_parity && !in.runtime_gates && b.windowed()
        && b.device() == Halide::DeviceAPI::Metal;
    auto barrier = [&](int32_t mask) -> Expr {
        return preserve_windowed_fma ? Expr((in.features & mask) != 0) : Expr();
    };

    const int max_donors = use_donor ? (in.extra_donor_lut && !in.record_in ? 3 : 1) : 0;
    Func curves;
    // With a donor layer the donor curves follow the film's in the same table (layer 3 + m), so
    // a kernel that develops both reads one table.
    int donor_table_layer = 0;
    if (b.tabulated_curves()) {
        if (use_donor) {
            curves = film_and_donor_curve_table(configuration, max_donors, name("curve_table"),
                                                b.device(), approximate);
            donor_table_layer = 3;
        } else {
            curves = film_curve_table(configuration, name("curve_table"), b.device(), approximate);
        }
    }
    auto film_curve = [&](Expr channel, Expr log_exposure) {
        return b.film_curve(configuration, curves, channel, log_exposure);
    };

    // A record input's fourth channel is a donor stock's fourth record.
    Expr donor_record = use_donor ? in.decoded(3) : Expr();
    Func exposure(name("exposure"));
    exposure(x, y, c) = in.record_in
        ? (use_donor ? Halide::mux(c, {in.decoded(0), in.decoded(1), in.decoded(2), donor_record})
                     : Halide::mux(c, {in.decoded(0), in.decoded(1), in.decoded(2)}))
        : scene_exposure(configuration, in.exposure_lut, in.decoded(0), in.decoded(1),
                         in.decoded(2), c, x + p.origin_x_, y + p.origin_y_,
                         approximate, b.half_lut_math(), donor_record);

    const int exposure_channels = use_donor ? 4 : 3;
    Func light = exposure;
    Expr light_branch;
    auto store_light = [&](Func values, Store point, int channels) {
        Func view = b.store(values, point, channels, light_branch);
        light_branch = Expr();
        return view;
    };
    if (use_diffusion) {
        Func base = b.store(exposure, Store::Exposure, exposure_channels);
        std::array<Expr, 3> scattered = b.scattered(
            base,
            {p.diffusion_stride_0_, p.diffusion_stride_1_, p.diffusion_stride_2_},
            {p.diffusion_strided_radius_0_, p.diffusion_strided_radius_1_,
             p.diffusion_strided_radius_2_},
            p.width_, p.height_, p.origin_x_, p.origin_y_, x, y, c, -1, false,
            name("diffusion_"), exposure_channels);
        Func diffused(name("diffused"));
        diffused(x, y, c) = diffusion_mix(configuration, c, base(x, y, c),
                                          scattered[0], scattered[1], scattered[2]);
        Func diffused_view = b.store(diffused, Store::Diffused, exposure_channels);
        // The bypass recomputes the exposure where the next pass stores it, so the exposure
        // pass exists only for the diffusion that reads it.
        light = select_stage(on_diffusion, diffused_view, exposure, x, y, c,
                             name("diffusion_selected"));
        light_branch = on_diffusion;
    }

    Func donor_exposure(name("donor_exposure"));
    if (use_donor) {
        if (use_diffusion) {
            donor_exposure(x, y, c) = light(x, y, 3);
            // The donor still reads the fourth diffused record. Give subsequent RGB
            // materialisations their own function, so scheduling them with three
            // channels cannot narrow the shared donor exposure to three as well.
            Func rgb(name("diffusion_rgb"));
            rgb(x, y, c) = light(x, y, Halide::min(c, 2));
            light = rgb;
        } else {
            donor_exposure(x, y, c) = scene_exposure(
                configuration, in.exposure_lut, in.decoded(0), in.decoded(1),
                in.decoded(2), 3, x + p.origin_x_, y + p.origin_y_, approximate,
                b.half_lut_math(), donor_record);
        }
    }

    // The light the lens formed — the image, a diffusion filter's halo, a preflash, and veiling
    // glare below — reaches the film only through the camera gate. Everything after it is the
    // film's own and runs over the whole frame, the part the gate shades included.
    Expr gate_pass = gate_transmission(configuration, x + p.origin_x_, y + p.origin_y_);
    auto through_gate = [&](Func planes, const char *stage, bool donor = false, bool luma = false) {
        Func gated(name(stage));
        Expr value = planes(x, y, c) * gate_pass;
        if (in.additional_record_exposure) {
            auto &extra = in.additional_record_exposure;
            Expr added = extra(x, y, donor ? Expr(3) : Halide::min(c, 2));
            if (luma) added = Halide::select(c == 3,
                (extra(x, y, 0) + extra(x, y, 1) + extra(x, y, 2)) / 3.0f, added);
            value += added;
        }
        gated(x, y, c) = value;
        return gated;
    };
    // Glare is metered on the lens's image as formed, before the gate.
    Func lens_light = light;
    light = through_gate(lens_light, "through_gate");
    Func gated_rgb = light;
    if (use_donor) donor_exposure = through_gate(donor_exposure, "donor_through_gate", true);

    const bool merged_luma = use_mtf_luma && b.merged_luma();
    const int light_channels = merged_luma ? 4 : 3;
    auto widened = [&](Func planes, const char *stage) {
        return merged_luma ? widen_with_luminance(planes, x, y, c, name(stage)) : planes;
    };
    // The gated light with its neutral: the lens's neutral through the gate, so that no sum
    // takes the gate's products, which a GPU compiler may fuse differently in each kernel.
    auto widened_light = [&](const char *stage, const char *gate_stage) {
        return merged_luma ? through_gate(widened(lens_light, stage), gate_stage, false, true) : light;
    };

    bool materialised = false;
    Func flare_mean;
    if (use_flare) {
        Func exposure_view = store_light(widened_light("exposure_luma", "exposure_gate"), Store::Light,
                                         light_channels);
        flare_mean = b.frame_mean(widened(lens_light, "lens_luma"), light_channels, p.width_,
                                  p.height_, name("flare"));
        // Gated through its fraction: the blur behind reads this per tap, and with the
        // fraction and mean both zero a tap is the exposure exactly.
        Func flared(name("flared"));
        flared(x, y, c) = veiling_glare(exposure_view(x, y, c),
                                        gate_pass * gated(on_flare, flare_mean(c), 0.0f),
                                        gated(on_flare, configuration(FOTUFILM_CONFIG_FLARE), 0.0f));
        light = flared;
        materialised = true;
    }

    if (in.texture && !materialised) {
        light = store_light(widened_light("texture_light_luma", "texture_light_gate"), Store::TextureLight,
                            light_channels);
        materialised = true;
    }
    Func flat_light = light;

    if (use_mtf) {
        Func raw_pre_mtf = materialised
            ? Func() : widened_light("light_luma_sh", "light_gate_sh");
        Func pre_mtf = materialised
            ? light : store_light(widened_light("light_luma", "light_gate"), Store::Light, light_channels);
        materialised = true;
        Expr mtf_radius = Halide::max(
            p.mtf_radius_0_, Halide::max(p.mtf_radius_1_, p.mtf_radius_2_));
        Func fused_mtf = (!in.runtime_gates && use_mtf_luma && merged_luma)
            ? b.fused_mtf_luma(pre_mtf, raw_pre_mtf, configuration, p, mtf_radius, in.prefix, suffix)
            : Func();
        if (fused_mtf.defined()) {
            light = b.store(fused_mtf, Store::MtfSelected, 3);
        } else {
            Func per_layer = b.gaussian(
                pre_mtf, p.mtf_sigma_0_, p.mtf_sigma_1_, p.mtf_sigma_2_, mtf_radius,
                p.width_, p.height_, name("mtf"), light_channels,
                merged_luma ? Expr(p.mtf_luma_sigma_) : Expr(),
                merged_luma ? Expr(p.mtf_luma_radius_) : Expr());
            Func combined = per_layer;
            if (use_mtf_luma) {
                Func secondary = b.gaussian(
                    pre_mtf,
                    Halide::max(configuration(FOTUFILM_CONFIG_MTF_SECONDARY_SIGMA), 0.151f),
                    Halide::max(configuration(FOTUFILM_CONFIG_MTF_SECONDARY_SIGMA + 1), 0.151f),
                    Halide::max(configuration(FOTUFILM_CONFIG_MTF_SECONDARY_SIGMA + 2), 0.151f),
                    p.mtf_luma_radius_, p.width_, p.height_, name("mtf_secondary"), 3);
                Func mixed(name("mtf_mixed"));
                Expr primary_share = configuration(FOTUFILM_CONFIG_MTF_PRIMARY_SHARE + c);
                mixed(x, y, c) = primary_share * per_layer(x, y, c)
                    + (1.0f - primary_share) * secondary(x, y, c);
                Func mixed_view = b.store(mixed, Store::MtfMixed, 3);
                Expr luma_blurred;
                if (merged_luma) {
                    luma_blurred = per_layer(x, y, 3);
                } else {
                    Func luma_direct(name("mtf_luma_direct"));
                    luma_direct(x, y, c) = record_neutral(pre_mtf, x, y);
                    Func luma_view = b.store(luma_direct, Store::MtfLumaDirect, 1);
                    Func blurred = b.gaussian(
                        luma_view, p.mtf_luma_sigma_, p.mtf_luma_sigma_, p.mtf_luma_sigma_,
                        p.mtf_luma_radius_, p.width_, p.height_, name("mtf_luma"), 1);
                    luma_blurred = blurred(x, y, 0);
                }
                Func separated(name("mtf_separated"));
                separated(x, y, c) = mtf_luma_mix(
                    configuration, mixed_view(x, y, c), record_neutral(mixed_view, x, y),
                    luma_blurred);
                Func separated_view = b.store(separated, Store::MtfSeparated, 3);
                combined = select_stage(on_mtf_luma, separated_view, per_layer, x, y, c,
                                        name("mtf_luma_selected"));
            }
            Func selected = select_stage(on_mtf, combined, pre_mtf, x, y, c,
                                         name("mtf_selected"));
            light = b.store(selected, Store::MtfSelected, 3);
        }
    }

    if (in.light_out) {
        return {light, Func(), Func()};
    }

    if (use_halation) {
        Func light_view = materialised ? light : store_light(light, Store::Light, 3);
        materialised = true;
        std::array<Expr, 3> scattered = b.scattered(
            light_view,
            {p.halation_stride_0_, p.halation_stride_1_, p.halation_stride_2_},
            {p.halation_strided_radius_0_, p.halation_strided_radius_1_,
             p.halation_strided_radius_2_},
            p.width_, p.height_, p.origin_x_, p.origin_y_, x, y, c,
            FOTUFILM_CONFIG_HALATION_RING_RADIUS, use_annular, name("halation_"), 3);
        Func returned(name("halation_returned"));
        returned(x, y, c) = halation_returned(
            configuration, c, light_view(x, y, c), scattered[0], scattered[1], scattered[2]);
        Func returned_view = b.store(returned, Store::HalationReturned, 3);
        Func halated(name("halated"));
        halated(x, y, c) = halation_mix(
            configuration, c, light_view(x, y, c),
            [&](int source) { return returned_view(x, y, source); });
        light = select_stage(on_halation, halated, light_view, x, y, c,
                             name("halation_selected"), barrier(FOTUFILM_FRAME_HALATION));
    }

    Func log_exposure(name("log_exposure"));
    log_exposure(x, y, c) = fs_log10(Halide::max(light(x, y, c), 1.0e-6f), approximate);

    Func effective_log = log_exposure;
    Expr adjacency_residual = 0.0f;
    Expr forward_model = configuration(FOTUFILM_CONFIG_COUPLER_MODEL) > 0.5f;
    Func log_view;
    Func donor_curve_tbl = curves;
    Func donor_log_view;
    Func donor_released(name("donor_released"));
    Func donor_pointwise = donor_released;
    auto donor_curve_at = [&](Expr donor_index, Expr log_exp) {
        return b.donor_curve(configuration, donor_curve_tbl, donor_index + donor_table_layer,
                             log_exp);
    };
    if (use_couplers || use_adjacency || use_donor) {
        const bool fuse_log_released = !in.runtime_gates && (use_couplers || use_donor)
            && b.can_fuse_log_and_released() && !in.texture;
        Expr pair_branch;
        if (fuse_log_released) {
            pair_branch = light_branch;
            light_branch = Expr();
        } else {
            log_view = store_light(log_exposure, Store::LogExposure, 3);
        }
        // A single donor's released value travels as a fourth channel of `released`, which
        // computes it inline, rather than as a frame of its own: inhibition, which reads both,
        // binds one buffer for them (WebGPU allows eight per kernel).
        const bool donor_in_released =
            use_donor && max_donors == 1 && !fuse_log_released && !in.texture;
        // The donor's released value, decimated and diffused as the couplers' is.
        auto diffuse_donor = [&](Func donor_released_view) {
            if (!use_coupler_diffusion) return donor_released_view;
            Func diffused = b.gaussian_decimated(
                donor_released_view, p.coupler_sigma_, p.coupler_radius_, p.origin_x_,
                p.origin_y_, p.width_, p.height_, name("donor_diffused"), 1);
            Func selected(name("donor_diffused_selected"));
            selected(x, y, c) = gated(
                on_donor && on_coupler_diffusion && !forward_model,
                diffused(x, y, c),
                gated(on_donor, donor_released_view(x, y, c), 0.0f));
            return selected;
        };

        Func donor_diffused;
        if (use_donor) {
            Expr donor_count = Halide::clamp(
                Halide::cast<int32_t>(configuration(FOTUFILM_CONFIG_DONOR_COUNT)), 0, max_donors);
            auto gate_ratio = [&](int m) -> Expr {
                Expr rm = donor_receiver_channel(configuration, m);
                if (m == 0) {
                    Expr e_rgb = Halide::mux(
                        rm, {gated_rgb(x, y, 0), gated_rgb(x, y, 1), gated_rgb(x, y, 2)});
                    Expr e_d0 = donor_exposure(x, y, 0);
                    return fs_log10(Halide::max(e_d0, 1.0e-6f), approximate)
                        - fs_log10(Halide::max(e_rgb, 1.0e-6f), approximate);
                }
                if (in.record_in) return Expr(0.0f);
                Expr e_base = Halide::mux(
                    rm, {exposure(x, y, 0), exposure(x, y, 1), exposure(x, y, 2)}) * gate_pass;
                Expr e_extra = extra_donor_scene_exposure(
                    configuration, *in.extra_donor_lut,
                    in.decoded(0), in.decoded(1), in.decoded(2),
                    m - 1, rm, x + p.origin_x_, y + p.origin_y_,
                    in.extra_donor_on, approximate, b.half_lut_math()) * gate_pass;
                if (in.additional_record_exposure) {
                    auto &extra = in.additional_record_exposure;
                    Expr added = Halide::mux(rm, {extra(x, y, 0), extra(x, y, 1), extra(x, y, 2)});
                    e_base += added;
                    e_extra += added;
                }
                return Halide::select(
                    in.extra_donor_on && m < donor_count,
                    fs_log10(Halide::max(e_extra, 1.0e-6f), approximate)
                        - fs_log10(Halide::max(e_base, 1.0e-6f), approximate),
                    0.0f);
            };
            auto donor_log_base = [&](int ch) -> Expr {
                if (!fuse_log_released) return log_view(x, y, ch);
                return Halide::reinterpret<float>(
                    Halide::select(p.width_ > 0,
                                   Halide::reinterpret<uint32_t>(log_exposure(x, y, ch)),
                                   Halide::Expr(uint32_t(1))));
            };
            auto forward_donor_log = [&](int m) -> Expr {
                Expr rm = donor_receiver_channel(configuration, m);
                Expr l_base = Halide::mux(
                    rm, {donor_log_base(0), donor_log_base(1), donor_log_base(2)});
                return l_base + gate_ratio(m);
            };
            Func donor_log(name("donor_log"));
            Expr legacy_log0 = fs_log10(
                Halide::max(donor_exposure(x, y, 0), 1.0e-6f), approximate);
            Expr log0 = Halide::select(forward_model, forward_donor_log(0), legacy_log0);
            if (max_donors == 1) {
                donor_log(x, y, c) = log0;
            } else {
                Expr log1 = Halide::select(
                    forward_model && 1 < donor_count, forward_donor_log(1), 0.0f);
                Expr log2 = Halide::select(
                    forward_model && 2 < donor_count, forward_donor_log(2), 0.0f);
                donor_log(x, y, c) = Halide::mux(c, {log0, log1, log2});
            }
            donor_log_view = b.store(donor_log, Store::DonorLog, max_donors);
            Func donor_act(name("donor_activation"));
            Expr d_idx = max_donors == 1 ? Expr(0) : Halide::clamp(c, 0, max_donors - 1);
            donor_act(x, y, c) = donor_activation(
                configuration, d_idx, donor_curve_at(d_idx, donor_log_view(x, y, d_idx)));
            Func donor_view = b.store(donor_act, Store::DonorActivation, max_donors);
            donor_released(x, y, c) = donor_release(
                configuration, d_idx, donor_view(x, y, d_idx));
            if (donor_in_released) {
                // `released`'s channel 3, diffused once `released` is defined (below).
                donor_pointwise = donor_released;
            } else {
                Func donor_released_view =
                    b.store(donor_released, Store::DonorReleased, max_donors);
                donor_pointwise = donor_released_view;
                donor_diffused = diffuse_donor(donor_released_view);
            }
        }

        const bool can_diffuse_couplers = use_coupler_diffusion && (use_couplers || use_donor);
        const bool fringe_compiled = use_coupler_diffusion && use_couplers && !b.windowed();
        Expr effective_fringe = fringe_compiled
            ? gated(on_coupler_diffusion,
                    Halide::select(p.fringe_radius_ > 0,
                                   configuration(FOTUFILM_CONFIG_CHROMATIC_FRINGE_AMOUNT),
                                   0.0f),
                    0.0f)
            : Expr(0.0f);

        auto release_expr_from = [&](Func raw_rel_fn) -> Expr {
            Expr u_coupler = 0.0f;
            if (use_couplers) {
                Expr k0 = configuration(FOTUFILM_CONFIG_COUPLER + c * 3);
                Expr k1 = configuration(FOTUFILM_CONFIG_COUPLER + c * 3 + 1);
                Expr k2 = configuration(FOTUFILM_CONFIG_COUPLER + c * 3 + 2);
                Expr cross_blur = Halide::select(
                    forward_model,
                    (1.0f - configuration(FOTUFILM_CONFIG_COUPLER_CROSS_POINTWISE_SHARE))
                        * (1.0f - effective_fringe),
                    1.0f - effective_fringe);
                Expr w0 = Halide::select(c == 0, k0, cross_blur * k0);
                Expr w1 = Halide::select(c == 1, k1, cross_blur * k1);
                Expr w2 = Halide::select(c == 2, k2, cross_blur * k2);
                u_coupler = gated(
                    on_couplers,
                    w0 * raw_rel_fn(x, y, 0) + w1 * raw_rel_fn(x, y, 1) + w2 * raw_rel_fn(x, y, 2),
                    0.0f);
            }
            Expr u_donor = 0.0f;
            if (use_donor) {
                Expr donor_count = Halide::clamp(
                    Halide::cast<int32_t>(configuration(FOTUFILM_CONFIG_DONOR_COUNT)), 0, max_donors);
                Expr d_sum = 0.0f;
                for (int m = 0; m < max_donors; ++m) {
                    d_sum = d_sum + Halide::select(
                        m < donor_count,
                        donor_release_amplitude(configuration, c, m)
                            * gated(on_donor, donor_pointwise(x, y, m), 0.0f),
                        0.0f);
                }
                u_donor = gated(on_donor, d_sum, 0.0f);
            }
            Expr u_norm = Halide::max(configuration(FOTUFILM_CONFIG_COUPLER_ROW_NORM + c), 1.0e-6f);
            return Halide::select(
                forward_model, (u_coupler + u_donor) / u_norm, raw_rel_fn(x, y, c));
        };

        Func activation_view;
        Func raw_release(name("raw_release"));
        Func released_view;
        if (fuse_log_released) {
            Func log_reg(name("log_reg"));
            log_reg(x, y, c) = log_exposure(x, y, c);
            Func raw_rel_reg(name("raw_release_reg"));
            Expr guarded_log = Halide::reinterpret<float>(
                Halide::select(p.width_ > 0,
                               Halide::reinterpret<uint32_t>(log_reg(x, y, c)),
                               Halide::Expr(uint32_t(1))));
            raw_rel_reg(x, y, c) = coupler_release(
                configuration, c, film_activation(configuration, c, film_curve(c, guarded_log)));
            Func log_and_released(name("log_and_released"));
            log_and_released(x, y, c) = Halide::Tuple(log_reg(x, y, c), release_expr_from(raw_rel_reg));
            b.store_log_and_released(log_and_released, log_reg, raw_rel_reg, pair_branch);

            Func pair_log(name("log_exposure_view"));
            pair_log(x, y, c) = log_and_released(x, y, c)[0];
            log_view = pair_log;
            Func pair_rel(name("released_view"));
            pair_rel(x, y, c) = log_and_released(x, y, c)[1];
            released_view = pair_rel;

            Func activation(name("activation"));
            activation(x, y, c) = film_activation(configuration, c, film_curve(c, log_view(x, y, c)));
            activation_view = b.store(activation, Store::Activation, 3);
            raw_release(x, y, c) = coupler_release(configuration, c, activation_view(x, y, c));
        } else {
            Func activation(name("activation"));
            activation(x, y, c) = film_activation(configuration, c, film_curve(c, log_view(x, y, c)));
            activation_view = b.store(activation, Store::Activation, 3);
            raw_release(x, y, c) = coupler_release(configuration, c, activation_view(x, y, c));
            Func released(name("released"));
            if (donor_in_released) {
                // Channels 0-2 as before and the donor's in 3; the unrolled channel folds each
                // select, so every channel is the expression it was.
                Func released_rgb(name("released_rgb"));
                released_rgb(x, y, c) = release_expr_from(raw_release);
                released(x, y, c) = Halide::select(
                    c < 3, released_rgb(x, y, Halide::min(c, 2)), donor_released(x, y, 0));
            } else {
                released(x, y, c) = release_expr_from(raw_release);
            }
            released_view = (use_couplers || use_donor)
                ? b.store(released, Store::Released, donor_in_released ? 4 : 3) : released;
            if (donor_in_released) {
                Func donor_carried(name("donor_carried"));
                donor_carried(x, y, c) = released_view(x, y, 3);
                donor_diffused = diffuse_donor(donor_carried);
            }
        }
        Expr u_norm = Halide::max(configuration(FOTUFILM_CONFIG_COUPLER_ROW_NORM + c), 1.0e-6f);

        Func coupler_diffused = released_view;
        Func fringe_diffused = released_view;
        Func adjacency_diffused = activation_view;
        if (can_diffuse_couplers) {
            Func diffused = b.gaussian_decimated(
                released_view, p.coupler_sigma_, p.coupler_radius_, p.origin_x_, p.origin_y_,
                p.width_, p.height_, name("coupler_diffused"), 3);
            Expr active_release = Halide::select(forward_model, on_couplers || on_donor, on_couplers);
            Func selected(name("coupler_diffused_selected"));
            selected(x, y, c) = gated(active_release && on_coupler_diffusion, diffused(x, y, c),
                                      gated(active_release, released_view(x, y, c), 0.0f));
            coupler_diffused = selected;
            if (fringe_compiled) {
                Func fringe_source(name("fringe_source"));
                Expr k0 = configuration(FOTUFILM_CONFIG_COUPLER + c * 3);
                Expr k1 = configuration(FOTUFILM_CONFIG_COUPLER + c * 3 + 1);
                Expr k2 = configuration(FOTUFILM_CONFIG_COUPLER + c * 3 + 2);
                Expr v_raw = gated(
                    on_couplers,
                    effective_fringe * (Halide::select(c != 0, k0 * raw_release(x, y, 0), 0.0f)
                                      + Halide::select(c != 1, k1 * raw_release(x, y, 1), 0.0f)
                                      + Halide::select(c != 2, k2 * raw_release(x, y, 2), 0.0f)),
                    0.0f);
                Expr v_norm = Halide::max(
                    configuration(FOTUFILM_CONFIG_COUPLER_ROW_NORM + 3 + c), 1.0e-6f);
                fringe_source(x, y, c) = Halide::select(
                    forward_model, v_raw / v_norm, released_view(x, y, c));
                Func fringe = b.gaussian_decimated(
                    fringe_source, p.fringe_sigma_, p.fringe_radius_, p.origin_x_,
                    p.origin_y_, p.width_, p.height_, name("fringe_diffused"), 3);
                Func fringe_selected(name("fringe_diffused_selected"));
                fringe_selected(x, y, c) = gated(
                    on_couplers && on_coupler_diffusion, fringe(x, y, c),
                    gated(on_couplers, fringe_source(x, y, c), 0.0f));
                fringe_diffused = fringe_selected;
            }
        }
        if (use_adjacency) {
            adjacency_diffused = b.gaussian_decimated(
                activation_view, p.adjacency_sigma_, p.adjacency_radius_, p.origin_x_,
                p.origin_y_, p.width_, p.height_, name("adjacency_diffused"), 3);
            Func secondary = adjacency_diffused;
            if (!b.windowed()) {
                secondary = b.gaussian_decimated(
                    activation_view, p.adjacency_secondary_sigma_,
                    p.adjacency_secondary_radius_, p.origin_x_, p.origin_y_, p.width_,
                    p.height_, name("adjacency_secondary"), 3);
            }
            adjacency_residual = gated(
                on_adjacency,
                activation_view(x, y, c) - adjacency_transport(
                    configuration, gated(on_adjacency, adjacency_diffused(x, y, c), 0.0f),
                    gated(on_adjacency, secondary(x, y, c), 0.0f)),
                0.0f);
        }
        auto make_inhibited = [&](Func coupler_src, const char *inh_tag, const char *shift_tag) {
            Expr inhibited = log_view(x, y, c);
            if (use_couplers || use_donor) {
                Expr legacy_inhibition = 0.0f;
                if (use_couplers) {
                    Expr coupler_term = coupler_inhibition(
                        configuration, c, coupler_src(x, y, 0), coupler_src(x, y, 1),
                        coupler_src(x, y, 2));
                    if (fringe_compiled) {
                        Expr fringed = fringe_inhibition(
                            configuration, c, coupler_term, p.fringe_radius_,
                            fringe_diffused(x, y, 0) - coupler_src(x, y, 0),
                            fringe_diffused(x, y, 1) - coupler_src(x, y, 1),
                            fringe_diffused(x, y, 2) - coupler_src(x, y, 2));
                        coupler_term = gated(on_coupler_diffusion, fringed, coupler_term);
                    }
                    legacy_inhibition = gated(on_couplers, coupler_term, 0.0f);
                }
                if (use_donor) {
                    legacy_inhibition = legacy_inhibition + gated(
                        on_donor && !forward_model,
                        donor_inhibition(configuration, c, donor_diffused(x, y, 0)),
                        0.0f);
                }

                Expr v_norm = Halide::max(
                    configuration(FOTUFILM_CONFIG_COUPLER_ROW_NORM + 3 + c), 1.0e-6f);
                Expr v_blurred = fringe_compiled
                    ? Halide::select(p.fringe_radius_ > 0,
                                     gated(on_couplers, fringe_diffused(x, y, c), 0.0f),
                                     0.0f)
                    : Expr(0.0f);
                Expr u_cross_pointwise = 0.0f;
                if (use_couplers) {
                    Expr k0 = configuration(FOTUFILM_CONFIG_COUPLER + c * 3);
                    Expr k1 = configuration(FOTUFILM_CONFIG_COUPLER + c * 3 + 1);
                    Expr k2 = configuration(FOTUFILM_CONFIG_COUPLER + c * 3 + 2);
                    Expr cross_pt = configuration(FOTUFILM_CONFIG_COUPLER_CROSS_POINTWISE_SHARE)
                        * (1.0f - effective_fringe);
                    u_cross_pointwise = gated(
                        on_couplers,
                        cross_pt * (Halide::select(c != 0, k0 * raw_release(x, y, 0), 0.0f)
                                  + Halide::select(c != 1, k1 * raw_release(x, y, 1), 0.0f)
                                  + Halide::select(c != 2, k2 * raw_release(x, y, 2), 0.0f)),
                        0.0f);
                }
                Expr forward_spatial = configuration(FOTUFILM_CONFIG_COUPLER_EFFECTIVE_SCALE + c)
                    * (u_norm * coupler_src(x, y, c) + u_cross_pointwise + v_norm * v_blurred);
                Expr neutral_comp = forward_neutral_compensation(
                    configuration, c, log_view(x, y, c), film_curve, donor_curve_at,
                    on_couplers, on_donor, max_donors);

                Func inhibition_field(name(inh_tag));
                inhibition_field(x, y, c) = Halide::select(
                    forward_model, forward_spatial - neutral_comp, legacy_inhibition);
                Func inhibition_view = b.store(inhibition_field, Store::Inhibition, 3);
                Expr legacy_inhibited = inhibited_log_exposure(
                    configuration, c, log_view(x, y, c), inhibition_view(x, y, c));
                inhibited = Halide::select(
                    forward_model, log_view(x, y, c) - inhibition_view(x, y, c), legacy_inhibited);
            }
            Expr shift = 0.0f;
            if (use_adjacency) shift = adjacency_shift(configuration, adjacency_residual);
            Func shifted_fn(name(shift_tag));
            shifted_fn(x, y, c) = inhibited - shift;
            return shifted_fn;
        };
        Func shifted = make_inhibited(coupler_diffused, "inhibition", "inhibited");
        Expr on_inhibited_stage = gate(in, FOTUFILM_FRAME_COUPLERS)
            || gate(in, FOTUFILM_FRAME_ADJACENCY) || gate(in, FOTUFILM_FRAME_DONOR_LAYER);
        effective_log = select_stage(
            on_inhibited_stage, shifted, log_view, x, y, c, name("inhibited_selected"),
            barrier(FOTUFILM_FRAME_COUPLERS | FOTUFILM_FRAME_ADJACENCY | FOTUFILM_FRAME_DONOR_LAYER));
    }

    Func density(name("density"));
    auto developed_from = [&](Func log_source, bool spatial) {
        Expr formed = film_curve(c, log_source(x, y, c));
        if (use_adjacency && spatial) {
            formed = gated(
                on_adjacency, adjacency_density(configuration, c, formed, adjacency_residual),
                formed);
        }
        return developed_density(configuration, c, formed);
    };
    if (density_in) {
        density(x, y, c) = in.density_source(c);
    } else {
        density(x, y, c) = developed_from(effective_log, true);
    }

    Func flat_density(name("flat_density"));
    if (in.texture) {
        Func flat_log(name("flat_log_exposure"));
        flat_log(x, y, c) = fs_log10(Halide::max(flat_light(x, y, c), 1.0e-6f), approximate);
        Func flat_effective = flat_log;
        if (use_couplers || use_donor) {
            Func flat_log_view = b.store(flat_log, Store::FlatLog, 3);
            Func flat_shifted(name("flat_inhibited"));
            Expr legacy_inhibition = 0.0f;
            Expr forward_sum = 0.0f;
            if (use_couplers) {
                Func flat_activation(name("flat_activation"));
                flat_activation(x, y, c) = film_activation(
                    configuration, c, film_curve(c, flat_log_view(x, y, c)));
                Func flat_activation_view = b.store(flat_activation, Store::FlatActivation, 3);
                Func flat_released(name("flat_released"));
                flat_released(x, y, c) = coupler_release(
                    configuration, c, flat_activation_view(x, y, c));
                Func flat_released_view = b.store(flat_released, Store::FlatReleased, 3);
                legacy_inhibition = gated(
                    on_couplers,
                    coupler_inhibition(configuration, c, flat_released_view(x, y, 0),
                                       flat_released_view(x, y, 1),
                                       flat_released_view(x, y, 2)),
                    0.0f);
                Expr base = FOTUFILM_CONFIG_COUPLER + c * 3;
                forward_sum = gated(
                    on_couplers,
                    configuration(base) * flat_released_view(x, y, 0)
                        + configuration(base + 1) * flat_released_view(x, y, 1)
                        + configuration(base + 2) * flat_released_view(x, y, 2),
                    0.0f);
            }
            if (use_donor) {
                legacy_inhibition = legacy_inhibition + gated(
                    on_donor,
                    donor_inhibition(configuration, c,
                                     gated(on_donor, donor_pointwise(x, y, 0), 0.0f)),
                    0.0f);
                Expr donor_count = Halide::clamp(
                    Halide::cast<int32_t>(configuration(FOTUFILM_CONFIG_DONOR_COUNT)),
                    0, max_donors);
                Expr flat_donor_sum = 0.0f;
                for (int m = 0; m < max_donors; ++m) {
                    Expr rm = donor_receiver_channel(configuration, m);
                    Expr l_flat_base = Halide::mux(
                        rm, {flat_log_view(x, y, 0), flat_log_view(x, y, 1), flat_log_view(x, y, 2)});
                    Expr l_opt_base = Halide::mux(
                        rm, {log_view(x, y, 0), log_view(x, y, 1), log_view(x, y, 2)});
                    Expr lambda_m = gated(on_donor, donor_log_view(x, y, m), l_opt_base)
                        - l_opt_base;
                    Expr flat_d_act = donor_activation(
                        configuration, m, donor_curve_at(m, l_flat_base + lambda_m));
                    Expr flat_d_rel = donor_release(configuration, m, flat_d_act);
                    flat_donor_sum = flat_donor_sum + Halide::select(
                        m < donor_count,
                        donor_release_amplitude(configuration, c, m) * flat_d_rel,
                        0.0f);
                }
                forward_sum = forward_sum + gated(on_donor, flat_donor_sum, 0.0f);
            }
            Expr flat_w = forward_neutral_compensation(
                configuration, c, flat_log_view(x, y, c), film_curve, donor_curve_at,
                on_couplers, on_donor, max_donors);
            Expr forward_flat = flat_log_view(x, y, c) + flat_w
                - configuration(FOTUFILM_CONFIG_COUPLER_EFFECTIVE_SCALE + c) * forward_sum;
            Expr legacy_flat = inhibited_log_exposure(
                configuration, c, flat_log_view(x, y, c), legacy_inhibition);
            flat_shifted(x, y, c) = Halide::select(forward_model, forward_flat, legacy_flat);
            flat_effective = select_stage(on_couplers || on_donor, flat_shifted, flat_log_view,
                                          x, y, c, name("flat_inhibited_selected"));
        }
        flat_density(x, y, c) = developed_from(flat_effective, false);
        flat_density = b.store(flat_density, Store::FlatDensity, 3);
    }

    Func developed = density;
    if (use_grain) {
        // The film grain model reads the developed density at every pixel of a whole frame, so
        // where it is compiled in the density is kept whole for every grain model alike.
        Func density_view = b.store(density, in.film_tiles ? Store::FilmDensity : Store::Density, 3);
        GrainFields fields = b.grain_fields(configuration, p, in.monochrome, use_mottle,
                                            x, y, c, p.width_, p.height_, in.prefix, suffix);
        Expr layer = Halide::min(c, fields.channels - 1);
        DensityPosition position = density_position(configuration, c, density_view(x, y, c));
        Expr modulation = grain_density_modulation(configuration, c, position.net);
        Expr mottle;
        if (use_mottle) {
            mottle = gated(on_mottle, fields.mottle(x, y, layer), 0.0f);
        }
        Expr clump = clump_grain(configuration, c, modulation, fields.grain(x, y, layer), mottle);
        Func grained(name("grained"));
        grained(x, y, c) = selected_developed_density(density_view(x, y, c), clump);
        developed = grained;
        if (in.film_tiles) {
            // Film grain (mode 1) replaces the other models' grain outright: it is the film's
            // own fluctuation about the curve, sampled from the host-rendered tiles. When
            // `FilmDensity` stays in registers for Standard grain, materialize it here only on
            // the `film_on` path so `film_grain` does not inline-recompute density and spill.
            Expr film_on = on_grain && in.film_on;
            Expr record = Halide::select(in.monochrome != 0, 1, c);
            Func film_density(name("film_density"));
            film_density(x, y, c) = gated(film_on, density_view(x, y, c), 0.0f);
            Func film_density_view = b.store(film_density, Store::FilmGrainDensity, 3, film_on);
            Func film(name("film_grain"));
            film(x, y, c) = gated(film_on,
                                  film_tile_grain(configuration, *in.film_tiles,
                                                  film_density_view(x, y, c),
                                                  x + p.origin_x_, y + p.origin_y_, record,
                                                  Expr(p.seed_), film_on),
                                  0.0f);
            Func film_view = b.store(film, Store::FilmGrain, 3, film_on);
            // Colour grain: each record's grain mixed toward the three records' mean, keeping
            // their total variance — independent records at 1, one shared grain at 0.
            Expr colour = Halide::clamp(
                configuration(FOTUFILM_CONFIG_FILM_TILE + kFilmTileColour), 0.0f, 1.0f);
            Expr shared = Halide::sqrt(3.0f - 2.0f * colour * colour) - colour;
            Expr mean = (film_view(x, y, 0) + film_view(x, y, 1) + film_view(x, y, 2)) / 3.0f;
            Expr mixed = Halide::select(in.monochrome != 0, film_view(x, y, c),
                                        colour * film_view(x, y, c) + shared * mean);
            Func filmed(name("filmed"));
            filmed(x, y, c) = gated(film_on, density_view(x, y, c) + mixed,
                                    developed(x, y, c));
            developed = filmed;
        }
        developed = select_stage(on_grain, developed, density_view, x, y, c,
                                 name("grain_selected"), barrier(FOTUFILM_FRAME_GRAIN));
    }

    // The developed film is printed through the enlarger's carrier, which holds the light off
    // the paper beyond its opening; its edge then spreads with the enlarger's own.
    {
        Expr carried = carrier_density(configuration, x + p.origin_x_, y + p.origin_y_);
        Func in_carrier(name("in_carrier"));
        in_carrier(x, y, c) = developed(x, y, c) + carried;
        developed = in_carrier;
        if (in.texture) {
            Func flat_in_carrier(name("flat_in_carrier"));
            flat_in_carrier(x, y, c) = flat_density(x, y, c) + carried;
            flat_density = flat_in_carrier;
        }
    }

    if (use_print_mtf) {
        Func source = b.store(developed, Store::PrintMtfInput, 3);
        Func transmittance(name("print_mtf_transmittance"));
        transmittance(x, y, c) = transmittance_of(source(x, y, c), approximate);
        Func transmittance_view = b.store(transmittance, Store::Transmittance, 3);
        Expr sigma = configuration(FOTUFILM_CONFIG_PRINT_MTF_SIGMA);
        Func spread = b.gaussian(transmittance_view, sigma, sigma, sigma, p.print_mtf_radius_,
                                 p.width_, p.height_, name("print_mtf"), 3);
        Func printed(name("printed"));
        printed(x, y, c) = density_of(
            print_mtf_read(configuration, transmittance_view(x, y, c), spread(x, y, c)),
            approximate);
        Func printed_view = b.store(printed, Store::Printed, 3);
        developed = select_stage(on_print_mtf, printed_view, source, x, y, c,
                                 name("print_mtf_selected"), barrier(FOTUFILM_FRAME_PRINT_MTF));
        if (in.texture) {
            Func flat_transmittance(name("flat_print_mtf_transmittance"));
            flat_transmittance(x, y, c) = transmittance_of(flat_density(x, y, c), approximate);
            Func flat_stored = b.store(flat_transmittance, Store::FlatTransmittance, 3);
            Func flat_printed(name("flat_printed"));
            flat_printed(x, y, c) = density_of(flat_stored(x, y, c), approximate);
            Func flat_printed_view = b.store(flat_printed, Store::FlatPrinted, 3);
            flat_density = select_stage(on_print_mtf, flat_printed_view, flat_density,
                                        x, y, c, name("flat_print_mtf_selected"));
        }
    }

    return {light, developed, flat_density};
}

struct PrintInputs {
    Halide::ImageParam &configuration;
    Expr reversal;
    bool monochrome;
    /// Whether the print takes FOTUFILM_CONFIG_PRINT_FINISH before the grade: a scanned
    /// negative's light controls. The fused pipeline compiles it into its density-in variants
    /// alone; the standalone CPU print always does, and neutral slots leave its print untouched.
    bool finish;
    /// Whether the print takes Shadow and Highlight Detail (FOTUFILM_FRAME_PRINT_DETAIL).
    bool detail;
    std::string prefix;
    std::string suffix;
    Expr zero_hold = Expr();
};

inline Func build_print(Backend &b, const PrintInputs &in, Func developed, Var x, Var y, Var c) {
    Halide::ImageParam &configuration = in.configuration;
    auto name = [&](const char *stage) { return in.prefix + stage + in.suffix; };
    const bool approximate = b.approximate();

    Func activation(name("print_activation"));
    activation(x, y, c) = film_activation(configuration, c, developed(x, y, c));
    Func activation_view = b.store(activation, Store::PrintActivation, 3);
    auto relative = [&](Expr channel) {
        return b.film_lut_sample(activation_view(x, y, 0), activation_view(x, y, 1),
                                 activation_view(x, y, 2), channel);
    };

    Func paper_curve = paper_curve_table(configuration, name("print_paper_curve"), b.device(),
                                         approximate);
    // Shadow and Highlight Detail move the same log exposure on every record. Through a paper
    // they are keyed on the luminance-weighted paper exposure and placed by what the film's
    // mid-grey (relative zero) would print and by whichever extreme, clear (every activation
    // zero) or densest (every activation one), prints darker: the clear base for a negative, the
    // densest slide for a positive. A transparency viewed directly is keyed on its own displayed
    // density instead, between its densest and its clear film.
    // Without FOTUFILM_FRAME_PRINT_DETAIL the print compiles exactly as it did before the hold.
    Func hold_view;
    if (in.detail) {
        Func hold(name("print_detail_hold"));
        Expr exposure[3], grey[3], clear[3], dense[3], shown[3], darkest[3], lightest[3];
        for (int record = 0; record < 3; ++record) {
            // The film cube's corners, packed once (`PrintDetail.corners`).
            Expr clear_read = configuration(FOTUFILM_CONFIG_PRINT_DETAIL + 4 + record);
            Expr dense_read = configuration(FOTUFILM_CONFIG_PRINT_DETAIL + 7 + record);
            exposure[record] = paper_exposure(configuration, record, relative(record),
                                              approximate);
            grey[record] = paper_exposure(configuration, record, Expr(0.0f), approximate);
            clear[record] = paper_exposure(configuration, record, clear_read, approximate);
            dense[record] = paper_exposure(configuration, record, dense_read, approximate);
            shown[record] = relative(record);
            darkest[record] = dense_read;
            lightest[record] = clear_read;
        }
        auto key = [](const Expr (&records)[3]) {
            return print_detail_key(records[0], records[1], records[2]);
        };
        auto view_key = [&](const Expr (&records)[3]) {
            return view_detail_key(records[0], records[1], records[2], approximate);
        };
        Expr through_paper_hold = print_detail_hold(
            configuration, key(exposure), key(grey), Halide::max(key(clear), key(dense)),
            configuration(FOTUFILM_CONFIG_PRINT_DETAIL + 2),
            configuration(FOTUFILM_CONFIG_PRINT_DETAIL + 3));
        // PrintDetail.viewGrey and .whiteDensity: a display mid-grey, a stop above it, and the
        // clear film a hair short of its own white.
        constexpr float kViewGrey = 0.7447275f, kStop = 0.30103f, kWhiteDensity = 0.03f;
        Expr viewed_hold = print_detail_hold(
            configuration, view_key(shown), Expr(kViewGrey), view_key(darkest),
            Expr(kViewGrey - kStop), view_key(lightest) + kWhiteDensity);
        hold(x, y, c) = Halide::select(in.reversal != 0, viewed_hold, through_paper_hold);
        hold_view = b.store(hold, Store::DetailHold, 1);
    } else if (in.zero_hold.defined()) {
        Func hold(name("print_detail_hold"));
        hold(x, y, c) = in.zero_hold;
        hold_view = b.store(hold, Store::DetailHold, 1);
    }
    const bool has_hold = in.detail || in.zero_hold.defined();
    Func activated(name("print_paper_activation"));
    activated(x, y, c) = has_hold
        ? paper_activation(configuration, paper_curve, c, relative(c), approximate,
                           hold_view(x, y, 0))
        : paper_activation(configuration, paper_curve, c, relative(c), approximate);
    Func activated_view = b.store(activated, Store::PaperActivation, 3);

    Func display(name("print_display"));
    Expr through_paper = b.paper_lut_sample(activated_view(x, y, 0), activated_view(x, y, 1),
                                            activated_view(x, y, 2), c);
    // A directly viewed transparency takes its detail hold as light: the same factor on every
    // channel, so its hue holds.
    Expr viewed = relative(c);
    if (in.detail) {
        Expr held = hold_view(x, y, 0);
        viewed = Halide::select(held == 0.0f, relative(c),
                                relative(c) * fs_pow10(held, approximate));
    } else if (in.zero_hold.defined()) {
        viewed = Halide::select(hold_view(x, y, 0) == 0.0f, relative(c), 0.0f);
    }
    display(x, y, c) = Halide::select(in.reversal != 0, viewed, through_paper);
    // Both read every channel of the display, so it is held once rather than recomputed per
    // channel through the paper's cube.
    Func display_view = in.monochrome || in.finish ? b.store(display, Store::Display, 3) : display;
    if (in.finish) {
        Func finished(name("print_finished"));
        finished(x, y, c) = print_finish(configuration, c, display_view(x, y, 0),
                                         display_view(x, y, 1), display_view(x, y, 2),
                                         approximate);
        display_view = finished;
    }

    Func printed(name("print_graded"));
    Expr composed = in.monochrome
        ? (display_view(x, y, 0) + display_view(x, y, 1) + display_view(x, y, 2)) / 3.0f
        : display_view(x, y, c);
    printed(x, y, c) = color_grade(configuration, c, composed);
    return printed;
}

}
}

#endif
