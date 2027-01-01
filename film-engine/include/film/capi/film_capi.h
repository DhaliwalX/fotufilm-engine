#ifndef FILM_CAPI_H
#define FILM_CAPI_H

/*
 * FilmCAPI: Stable flat C99 ABI & zero-copy GPU interop for the Modular Film Simulation Engine.
 * Consumed by Swift, Kotlin, Dart/Flutter, Emscripten/WebGPU, DaVinci Resolve OFX, and Final Cut Pro FxPlug.
 * Pure C99 header — zero C++ dependencies, opaque handles, explicit struct defaults, no exceptions across ABI.
 */

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define FF_CAPI_VERSION 2u

typedef struct ff_context_s*        ff_context_t;
typedef struct ff_surface_s*        ff_surface_t;
typedef struct ff_session_still_s*     ff_session_still_t;
typedef struct ff_session_stream_s*    ff_session_stream_t;
typedef struct ff_session_live_scan_s* ff_session_live_scan_t;

typedef enum ff_status {
    FF_OK               = 0,
    FF_ERR_INVALID_ARG  = 1,
    FF_ERR_UNSUPPORTED  = 2,
    FF_ERR_PACK_INVALID = 3,
    FF_ERR_GPU_FAILURE  = 4,
    FF_ERR_NOT_READY    = 5,
    FF_ERR_INTERNAL     = 6
} ff_status_t;

typedef enum ff_gpu_backend {
    FF_GPU_METAL  = 0,
    FF_GPU_VULKAN = 1,
    FF_GPU_WEBGPU = 2
} ff_gpu_backend_t;

typedef enum ff_pixel_format {
    FF_FMT_RGBA16_UINT   = 0, /* Canonical scaled color DevelopedFilm density (core baseline) */
    FF_FMT_R32_FLOAT     = 1, /* Canonical MonoSilver DevelopedFilm density (core baseline) */
    FF_FMT_RGBA16_FLOAT  = 2, /* SceneLinear / OutputLinear HDR */
    FF_FMT_RGBA32_FLOAT  = 3, /* ExposureField / Scientific mastering density */
    FF_FMT_RGBA8_UNORM   = 4, /* Core baseline compute & fragment delivery */
    FF_FMT_BGRA8_UNORM   = 5, /* Fragment render-target delivery */
    FF_FMT_RGB10A2_UNORM = 6, /* Fragment render-target 10-bit delivery */
    FF_FMT_RGBA16_UNORM  = 7, /* Fragment render-target 16-bit unorm delivery */
    FF_FMT_R8_UNORM      = 8, /* 8-bit single-plane camera luma (NV12) */
    FF_FMT_RG8_UNORM     = 9, /* 8-bit bi-planar camera chroma (NV12) */
    FF_FMT_R16_UNORM     = 10, /* 10/16-bit single-plane camera luma (x420) */
    FF_FMT_RG16_UNORM    = 11, /* 10/16-bit bi-planar camera chroma (x420) */
    FF_FMT_RGBA8_SRGB    = 12  /* Stream render target only: draw linear (FF_TRANSFER_LINEAR), the GPU stores sRGB codes */
} ff_pixel_format_t;

typedef enum ff_surface_usage {
    FF_USAGE_SAMPLED       = 1u << 0,
    FF_USAGE_STORAGE       = 1u << 1,
    FF_USAGE_RENDER_TARGET = 1u << 2,
    FF_USAGE_COPY_SRC      = 1u << 3,
    FF_USAGE_COPY_DST      = 1u << 4
} ff_surface_usage_t;

typedef enum ff_producer_kind {
    FF_PRODUCER_SIMULATE = 0,
    FF_PRODUCER_SCAN     = 1
} ff_producer_kind_t;

typedef enum ff_medium_kind {
    FF_MEDIUM_DIRECT_VIEW            = 0,
    FF_MEDIUM_DIGITAL_OUTPUT         = 1,
    FF_MEDIUM_TRANSMISSION_PRINT     = 2,
    FF_MEDIUM_REFLECTION_PAPER_COLOR = 3,
    FF_MEDIUM_REFLECTION_PAPER_VC    = 4,
    FF_MEDIUM_LAB_SCAN               = 5,
    FF_MEDIUM_TELECINE               = 6
} ff_medium_kind_t;

typedef enum ff_display_gamut {
    FF_GAMUT_SRGB       = 0,
    FF_GAMUT_DISPLAY_P3 = 1,
    FF_GAMUT_REC2020    = 2
} ff_display_gamut_t;

typedef enum ff_display_transfer {
    FF_TRANSFER_SRGB    = 0,
    FF_TRANSFER_LINEAR  = 1,
    FF_TRANSFER_GAMMA22 = 2,
    FF_TRANSFER_PQ      = 3,
    FF_TRANSFER_HLG     = 4
} ff_display_transfer_t;

typedef enum ff_wratten_filter {
    FF_FILTER_NONE           = 0,
    FF_FILTER_WRATTEN_85B    = 1,
    FF_FILTER_WRATTEN_80A    = 2,
    FF_FILTER_WRATTEN_25_RED = 3,
    FF_FILTER_WRATTEN_8_YEL  = 4,
    FF_FILTER_WRATTEN_11_GRN = 5
} ff_wratten_filter_t;

/* How the exposure was set behind a lens filter */
typedef enum ff_lens_filter_metering {
    FF_FILTER_METERING_NONE             = 0, /* The film gets only the light the filter lets through */
    FF_FILTER_METERING_THROUGH_THE_LENS = 1, /* A meter cell behind the filter gives back the brightness it loses */
    FF_FILTER_METERING_FILM_SPEED       = 2  /* The film's own filter factor */
} ff_lens_filter_metering_t;

typedef enum ff_lens_optics_preset {
    FF_LENS_OPTICS_NONE         = 0, /* Pure film emulsion only (default — no taking-lens softness or glare) */
    FF_LENS_OPTICS_MODERN_35MM  = 1, /* Sharp multi-coated 35mm prime */
    FF_LENS_OPTICS_CLASSIC_35MM = 2, /* Classic 1970s-90s 35mm lens / compact */
    FF_LENS_OPTICS_VINTAGE_SOFT = 3  /* Older single-coated / wide-open 35mm glass */
} ff_lens_optics_preset_t;

typedef enum ff_digital_reference_style {
    FF_DIGITAL_STYLE_LEGACY             = 0,
    FF_DIGITAL_STYLE_REFERENCE_EXPOSURE = 1,
    FF_DIGITAL_STYLE_GRADED_PRINT       = 2,
    FF_DIGITAL_STYLE_AUTO_LEVELS        = 3,
    FF_DIGITAL_STYLE_CINEON_LOG         = 4
} ff_digital_reference_style_t;

typedef enum ff_surface_finish {
    FF_FINISH_GLOSSY    = 0,
    FF_FINISH_LUSTRE    = 1,
    FF_FINISH_MATTE_RAG = 2
} ff_surface_finish_t;

typedef enum ff_print_tone_mode {
    FF_PRINT_TONE_OFF      = 0, /* Legacy physical print timing / auto_expose */
    FF_PRINT_TONE_GLOBAL   = 1, /* Luminous key-aware print auto-timing + clip-proof shoulder + shadow curve */
    FF_PRINT_TONE_REGIONAL = 2, /* Reserved for future regional dodge/burn */
    FF_PRINT_TONE_FIXED    = 3  /* Lab-grade curve + BPC with 0 EV auto-shift (honors manual Dmin/Dmax window) */
} ff_print_tone_mode_t;

typedef enum ff_delivery_intent {
    FF_DELIVERY_LEGACY      = 0, /* Bit-exact legacy display transform */
    FF_DELIVERY_SDR_BOUNDED = 1, /* Stage 2 Oklab ceiling + cusp hull compression + monotonic safety floor */
    FF_DELIVERY_HDR         = 2  /* Unbounded HDR passthrough (Stage 2 bypassed) */
} ff_delivery_intent_t;

typedef enum ff_delivery_limit_gamut {
    FF_LIMIT_GAMUT_MATCH_CONTAINER = 0,
    FF_LIMIT_GAMUT_SRGB            = 1,
    FF_LIMIT_GAMUT_DISPLAY_P3      = 2,
    FF_LIMIT_GAMUT_REC2020         = 3
} ff_delivery_limit_gamut_t;

typedef enum ff_base_support_mode {
    FF_BASE_SUPPORT_STOCK_NATIVE  = 0, /* Use the stock's calibrated native support architecture */
    FF_BASE_SUPPORT_CLEAR_REAR_AH = 1, /* Clear support (120 roll / 4x5 sheet) with rear washable anti-halation dye */
    FF_BASE_SUPPORT_GREY_BULK     = 2  /* Grey-dyed bulk support (35mm monochrome) */
} ff_base_support_mode_t;

/* Serializable print tone + viewing BPC state (preview <-> export, tiled, roll & video parity) */
typedef struct ff_print_tone_state {
    uint32_t valid;                 /* Non-zero => populated state */
    uint32_t flags;                 /* bit0=curve, bit1=merged_detail, bit2=regional_dodge */
    float    shift_k;               /* Solved auto print-light shift in log10(H) */
    float    sign_dir;              /* +1 neg-working print, -1 pos-working print */
    float    k_mid;
    float    k_origin;
    float    hi_knee_k;
    float    hi_room_k;
    float    hi_power;
    float    k_per_stop;
    float    sh_open_amt;
    float    sh_span_k;
    float    sh_slope_g;
    float    sh_black_k;
    float    sh_floor_k;
    float    bpc_white_xyz[3];
    float    bpc_scale_xyz[3];
    float    bpc_glare_xyz[3];
    float    bpc_strength;
    float    medium_white_oklab[2]; /* Oklab (a_w, b_w) of active paper/medium white */
    float    solved_shift_ev;
    float    sky_bias;
    float    scene_key_stops;
    float    scene_p01_stops;
    float    scene_p995_stops;
    float    digital_k_per_stop;
    uint32_t is_digital_ref_lab;
} ff_print_tone_state_t;

typedef struct ff_roi_rect {
    uint32_t x;
    uint32_t y;
    uint32_t w; /* 0 => full width */
    uint32_t h; /* 0 => full height */
} ff_roi_rect_t;

/* Zero-copy native GPU texture descriptor (MTLTexture*, VkImage, or WGPUTexture) */
typedef struct ff_external_gpu_surface {
    ff_gpu_backend_t  backend;
    void*             native_texture;
    uint32_t          width;
    uint32_t          height;
    ff_pixel_format_t pixel_format;
    uint32_t          color_space; /* 0 = Rec2020 linear, 1 = sRGB, 2 = DisplayP3 */
} ff_external_gpu_surface_t;

/* Host-memory pixel buffer descriptor for file codecs and CPU-buffer plugin hosts */
typedef struct ff_host_buffer_view {
    void*             data;
    uint32_t          width;
    uint32_t          height;
    uint32_t          row_stride_bytes; /* 0 => tightly packed */
    ff_pixel_format_t pixel_format;
    uint32_t          color_space;
} ff_host_buffer_view_t;

typedef struct ff_context_desc {
    ff_gpu_backend_t backend;
    const char*      compiled_shader_dir; /* Path to compiled .metallib/.air/.wgsl directory */
    const char*      initial_pack_path;   /* Optional .ffpack file path to mount immediately */
    size_t           lut_cache_entries;   /* 0 => default (64) */
    uint64_t         transient_pool_bytes;/* 0 => default (128 MB) */
} ff_context_desc_t;

/*
 * Light leak
 * ----------
 * Light that reaches the film by a path other than the lens: a gap in the camera back, a gap in front of
 * the film (lens mount, bellows), or the lips of a 135 cassette. The engine does not resolve leaks itself:
 * the host resolves a leak for a stock, a scene light and a frame with the Swift model
 * (FotufilmCore `LightLeak.vogelBlock`; its CPU reference is `LightLeak.exposure`) and passes the resolved block here. The engine evaluates the same field per
 * pixel in its exposure stage (UpstreamExpose.slang).
 *
 * Units. weights[0..2] are the R, G and B records' exposure where the leak is brightest, in the model's
 * unit: each layer's exposure from metered mid-grey is 1. That is this engine's exposure unit as it is:
 * an 18 % grey scene (linear Rec.2020 0.18, 0.18, 0.18) at exposure_ev 0 exposes every layer at 1
 * (log10 H = 0 on the stock's characteristic curves; the exposure table is normalised to the working
 * white). The block is therefore added unscaled: a leak value v on a layer over metered mid-grey gives
 * that layer log2(1 + v) stops more exposure, exactly as in the reference. The leak is light the camera's
 * exposure does not control, so exposure_ev does not scale it (at exposure_ev e, grey exposes at 2^e and the
 * leak adds v). Nor does metering: a still render solves auto_expose, auto levels and print tone on the frame
 * without its leak, as a camera's meter and a print's timing would, so the leak adds light instead of being
 * timed away and the rest of the frame prints as it would without it. A stream's live meter reads the frame it
 * renders and does see the leak. A fixed print exposure and grading act on it like on image light.
 *
 * Where it enters. After the lens stage (filter, diffusion, vignette and veiling glare are measured on the
 * scene light only) and inside the exposure stage, before the emulsion does anything with the light: it is
 * blurred by the film MTF, halates, drives the DIR couplers, is developed and gets grain like image light.
 * The camera gate (gate_rect_px) does not mask it. camera_preflash is separate and unchanged.
 *
 * Position. The field is a function of each pixel's place on the whole frame. By default the input IS the
 * whole frame: pixel (x, y) of a W x H input lies at ((x + 0.5) / W * frame[0], (y + 0.5) / H * frame[1])
 * millimetres. A region (optional_roi), the engine's internal tiles and the whole frame therefore lay down
 * identical values, and a reduced-size preview of the same input sees the same field at its own pixels. An
 * input that is only part of the frame (a zoomed-in view rendered at a higher density) states where it lies in
 * window: its left and top edges and its width and height, as fractions of the frame, so pixel (x, y) lies
 * (window[0] + (x + 0.5) / W * window[2]) * frame[0] millimetres across, and likewise down. A window whose
 * width or height is 0 is the whole frame. Resolve the block for the whole frame; frame[2], the pitch, is
 * informational.
 *
 * Records. A monochrome stock's single layer is record R (the model resolves its three records alike).
 * Reversal stocks need nothing special: more exposure gives less density. The 4th weight and depth (the
 * donor record) are ignored: this engine renders three exposure layers and no separate donor layer, for
 * image light as for the leak. FF_PRODUCER_SCAN has no exposure stage and ignores the leak.
 *
 * Validation. With a non-NULL light_leak the call returns FF_ERR_INVALID_ARG for a NaN or infinite value,
 * mode[0] above 2, mode[1] above 1, mode[2] above 48, a frame size that is not positive, frame[3] below 1,
 * a negative weight, a negative window width or height, a gap side other than 0..3 or a gap half opening or
 * distance that is not positive (sources 0 and 1), or a lips spread that is not positive (source 2). A block whose R, G and B weights are
 * all 0, or lips without stripes, adds nothing and is the same as NULL.
 *
 * Cost. NULL (the default) renders bit-identically to, and as fast as, an engine without the feature: the
 * ordinary exposure pipeline runs and nothing is allocated. With a leak the exposure stage runs a variant
 * that evaluates the field at every pixel it exposes.
 */
typedef struct ff_light_leak {
    float    weights[4];   /* Exposure where the leak is brightest: R, G, B, donor (ignored) */
    float    depths[4];    /* Optical depth from the back, R, G, B, donor (ignored); < 0 => the light never reaches it */
    float    frame[4];     /* Frame width mm, height mm, mm per pixel (informational), support refractive index */
    float    gap[4];       /* Gap side (0 top, 1 right, 2 bottom, 3 left), centre mm along it, half opening mm, distance mm */
    uint32_t mode[4];      /* Source (0 back, 1 front, 2 cassette lips), film runs horizontally (1/0), stripe count, 0 */
    float    lips[4];      /* This frame's start along the roll mm, spread mm, the first stripe's turn of the roll, 0 */
    float    legendre[32]; /* 16 Gauss-Legendre (node, weight) pairs on [-1, 1] */
    float    stripes[48];  /* Lip stripe positions along the roll, mm from frame 1's leading edge; mode[2] used */
    float    window[4];    /* The input's rect on the frame as fractions: left, top, width, height; 0 width => whole */
} ff_light_leak_t;         /* 432 bytes */

typedef struct ff_graph_desc {
    uint32_t           struct_size;
    ff_producer_kind_t producer;

    /* FilmLens (pre-gate) */
    ff_wratten_filter_t lens_filter;
    uint32_t            lens_filter_metering;  /* ff_lens_filter_metering_t */
    float               lens_bloom_strength;
    float               lens_bloom_sigma_px;
    float               lens_veiling_glare;
    float               lens_vignette_cos4;

    /* FilmSimulator upstream */
    const char*        stock_id;
    float              exposure_ev;
    float              push_pull_stops;
    int32_t            enable_mtf;
    int32_t            enable_halation;
    int32_t            enable_dir;
    int32_t            enable_grain;
    float              bleach_bypass;
    uint32_t           frame_seed;

    /* FilmScanner upstream (used when producer == FF_PRODUCER_SCAN) */
    uint32_t           scanner_tier;         /* 1, 2, or 3 */
    uint32_t           scanner_backlight;    /* 0=WhiteLED, 1=RGB_LED, 2=Halogen3200K */
    uint32_t           scanner_sensor;       /* 0=GenericBayerCMOS, 1=Narrowband */
    uint32_t           scanner_anchor_mode;  /* 0=FilmBorderRebate, 1=ClearBacklight, 2=PreCalibratedNetDensity */
    float              scanner_clear_base_rgb[3];
    float              scanner_stray_light_rgb[3];
    float              scanner_color_separation;

    /* Output Medium */
    ff_medium_kind_t   medium;
    const char*        print_or_paper_id;    /* e.g. "vision2383", "ra4_color_paper", "vc_bw_multigrade" */
    float              print_exposure_ev;
    float              printer_lights_rgb[3];/* Default [25, 25, 25] */
    float              dichroic_cmy[3];      /* Default [0, 0, 0] */
    float              digital_paper_grade;  /* Default 1.0 */
    float              digital_hdr_headroom_stops;
    int32_t            auto_expose;          /* Solves against canonical full-frame proxy FilmStats */

    /* Universal OutputGrade */
    int32_t            enable_output_grade;
    float              grade_exposure_ev;
    float              grade_contrast;
    float              grade_saturation;

    /* Display delivery */
    ff_display_gamut_t    display_gamut;
    ff_display_transfer_t display_transfer;
    uint32_t              display_dither_bits;

    /* FilmFinishing (post-display) */
    ff_surface_finish_t   finishing_surface;
    float                 finishing_border_fraction;
    float                 finishing_border_rgb[3];

    /* Extended controls (appended for ABI clarity; initialized by ff_graph_desc_init_default) */
    float                 gate_width_mm;         /* 0 => stock default gauge */
    float                 gate_height_mm;        /* 0 => stock default gauge */
    float                 wb_gains[3];           /* Default [1, 1, 1] linear Rec.2020 WB multipliers */
    float                 grain_scale;           /* Default 1.0 */
    float                 halation_scale;        /* Default 1.0 */
    float                 dir_scale;             /* Default 1.0 */
    float                 grade_highlights;      /* Default 0.0 */
    float                 grade_shadows;         /* Default 0.0 */
    float                 grade_vibrance;        /* Default 0.0 */
    float                 effects_sharpen;       /* Default 0.0 */
    float                 effects_clarity;       /* Default 0.0 */
    float                 effects_vignette;      /* Default 0.0 */
    uint32_t              digital_reference_style; /* ff_digital_reference_style_t (default 0 = Legacy) */

    /* Extended physical & grading controls (initialized by ff_graph_desc_init_default) */
    int32_t               lens_use_custom_filter;       /* Non-zero => use lens_custom_filter_trans[81], applied to the light band by band */
    float                 lens_custom_filter_trans[81]; /* 380..780 nm @ 5 nm transmittance in [0, 1] */
    float                 camera_preflash;              /* [0..0.25] uniform additive film preflash */
    float                 hdr_headroom;                 /* >= 1.0 declared scene headroom */
    float                 hdr_range;                    /* [0..1] fraction of headroom above white kept */
    float                 hdr_rolloff;                  /* [0..2] scene highlight compression strength */
    float                 grain_mottle_share_override;  /* < 0 => stock default, else [0..0.9] */
    float                 grain_mottle_ratio_override;  /* <= 0 => stock default, else [1..8] */
    float                 grain_size_scale;             /* Default 1.0 */
    float                 grain_luma_corr_override;     /* < 0 => stock default, else [0..0.999] */
    float                 grain_layer_weights_scale[3]; /* Default [1, 1, 1] */
    float                 halation_return_ratio;        /* < 0 => stock default, else [0..1] */
    float                 halation_source_colour;       /* [0..1] blends G/B halo toward R */
    float                 halation_haze_mm;             /* <= 0 => stock default */
    float                 halation_rgb_gain[3];         /* Default [1, 1, 1] */
    float                 anti_halation_scale;          /* Default 1.0 */
    float                 base_thickness_scale;         /* Default 1.0 */
    float                 pressure_plate_reflectance;   /* Default 0.0 */
    float                 coupler_self_scale;           /* Default 1.0 */
    float                 coupler_reach_scale;          /* Default 1.0 */
    float                 coupler_rg_scale;             /* Default 1.0 */
    float                 coupler_gb_scale;             /* Default 1.0 */
    float                 chromatic_fringe_amount;      /* Default 0.0 */
    float                 chromatic_fringe_radius_mm;   /* <= 0 => stock default */
    float                 curve_logh_shift[3];          /* Default [0, 0, 0] */
    float                 curve_fog_d[3];               /* Default [0, 0, 0] */
    float                 print_correction;             /* Default 0.0 */
    float                 callier_blend;                /* 0 = diffuser, 1 = condenser */
    float                 enlarger_kelvin;              /* <= 0 => 3200K */
    float                 print_viewing_kelvin;         /* <= 0 => medium default */
    float                 print_preflash;               /* [0..0.10] optical print preflash */
    float                 viewing_flare;                /* [0..0.2] surface viewing scatter glare */
    float                 shadow_detail;                /* [0..1] PrintDetail shadow hold-back */
    float                 highlight_detail;             /* [0..1] PrintDetail highlight burn-in */
    uint32_t              negative_viewing_mode;        /* 0 = default, 1 = lightBox, 2 = scanner */
    float                 vc_magenta;                   /* VC enlarger magenta density [0..1.2] */
    float                 vc_yellow;                    /* VC enlarger yellow density [0..1.2] */
    uint32_t              grade_mode;                   /* 0 = legacy, 1 = ColorGrade linear, 2 = ColorGrade encoded */
    float                 grade_lift_rgb[3];            /* Default [0, 0, 0] */
    float                 grade_gamma_rgb[3];           /* Default [0, 0, 0] (legacy) or [1, 1, 1] (mode > 0) */
    float                 grade_gain_rgb[3];            /* Default [0, 0, 0] (legacy) or [1, 1, 1] (mode > 0) */
    float                 grade_whites;                 /* Default 0.0 */
    float                 grade_blacks;                 /* Default 0.0 */
    float                 grade_temperature;            /* Default 0.0 */
    float                 grade_tint;                   /* Default 0.0 */
    float                 gate_rect_px[4];              /* Full-frame aperture rect: left, top, right, bottom */
    float                 gate_radius_px;               /* < 0 disables camera gate (default -1.0) */
    float                 gate_corner_px;               /* Camera gate corner rounding radius in px */
    float                 carrier_rect_px[4];           /* Enlarger carrier rect: left, top, right, bottom */
    float                 carrier_corner_px;            /* Enlarger carrier corner radius in px */
    float                 carrier_shadow_radius_px;     /* < 0 disables carrier (default -1.0) */
    float                 carrier_filing_depth_px;      /* Hand-filed carrier wobble depth in px */
    float                 carrier_filing_cell_px;       /* Hand-filed carrier noise cell in px (default 1.0) */
    float                 scene_highlights;             /* [-1..1] pre-emulsion highlight tone (+/-3 EV smoothstep) */
    float                 scene_shadows;                /* [-1..1] pre-emulsion shadow tone (+/-3 EV smoothstep) */
    float                 scene_saturation_offset;      /* [-1..1] pre-emulsion chroma offset (sat = 1 + offset) */
    float                 scene_vibrance;               /* [-1..1] pre-emulsion selective chroma boost */
    float                 grain_softness;               /* Optical scanner/enlarger PSF softness [0..3], default 1.0 */
    float                 grain_colour_scale;           /* Chromatic grain independence [0..1], default 1.0 (physical C/M/Y dye clouds) */
    int32_t               printer_profile_enabled;      /* Non-zero => exact spectral PrinterProfile enlarger filtration */
    float                 printer_magenta;              /* PrinterProfile synthetic M density [0..1.2], default 0.4 */
    float                 printer_yellow;               /* PrinterProfile synthetic Y density [0..1.2], default 0.5 */
    int32_t               paper_use_substrate;          /* Non-zero => include physical paper substrate reflectance (non-clean surface) */
    float                 lab_scan_look;                /* Lab Scan Oklab minilab finish strength [0..1], default 1.0 */
    float                 lab_scan_scale[3];            /* LabScanTiming per-record contrast scale, default {1,1,1} */
    float                 lab_scan_shift[3];            /* LabScanTiming per-record log10 receiver shift, default {0,0,0} */
    float                 scene_tone_key;               /* Stops pivot for pre-emulsion highlight/shadow masks (default 0) */
    float                 digital_base_read;            /* >0 => stock green baseRead (d(0)-dMin) for Digital Reference */
    float                 digital_auto_shift[3];        /* Optional host-metered Auto Levels log10 receiver shift */
    int32_t               digital_has_external_auto;    /* Non-zero => use digital_auto_shift directly (skip density solver) */
    float                 receiver_bands_nm[3];         /* Optional custom Digital Reference ReceiverBands peaks (nm; 0 = default) */
    float                 display_shoulder_knee;        /* >0 and <1 => rational SDR display shoulder knee (e.g. 0.7 for slides) */

    /* Extended FilmScanner nonlinear signed-lobe & calibrated scan reading controls */
    const float*          scanner_custom_response_3x81; /* Optional 3*81 signed channel spectral response (NULL = preset) */
    const float*          scanner_custom_unmix_3x3;     /* Optional 3*3 linear unmix matrix in caller units (NULL = unused) */
    const float*          scanner_balance_lut_3x65;     /* Optional 3*65 curve-based exposure balance LUT (NULL = none) */
    int32_t               scanner_force_linear;         /* Non-zero => linear 3x3 GPU unmix instead of 33^3 nonlinear LUT */
    int32_t               scanner_uniform_separation;   /* Non-zero => uniform [0..1] blend; 0 => density-adaptive high-D reg */
    float                 scanner_unmix_density_scale;  /* Scalar multiplier on unmixed density (default 1.0) */
    float                 scanner_record_gains[3];      /* Per-record density gains (default [1, 1, 1]) */
    float                 scanner_dye_peaks[3];         /* Caller->Vogel dye peak scale (default [1, 1, 1]) */
    float                 scanner_balance_max_d;        /* Upper density bound of scanner_balance_lut_3x65 (default 4.0) */
    int32_t               scanner_use_sample_bounds;    /* Non-zero => classify opaque holder vs bare light on GPU */
    float                 scanner_min_sample_rgb[3];    /* Lower usable sample bound net of flare (default [0, 0, 0]) */
    float                 scanner_max_sample_rgb[3];    /* Upper usable sample bound net of flare (default [1e30, 1e30, 1e30]) */
    float                 scanner_opaque_density;       /* Opaque holder net density above base (default 4.0) */
    float                 scanner_chroma_denoise;       /* Density-space chroma/color grain noise reduction [0..1] (default 0.0) */
    float                 scanner_luma_denoise;         /* Density-space edge-preserving luminance grain smoothing [0..1] (default 0.0) */
    float                 scanner_denoise_detail;       /* Edge & texture protection [0..1] (default 0.5) */
    float                 scanner_denoise_size;         /* Spatial grain/blotch reach [0..1] (default 0.5) */

    /* ---- CAPI v2 appended fields (prefix-copy backward compatible with v1 struct_size) ---- */
    uint32_t              print_tone_mode;              /* ff_print_tone_mode_t (0 = Off/Legacy, 1 = Global) */
    float                 print_tone_midtone_bias_ev;   /* User brightness trim around luminous target (default 0.0) */
    float                 print_tone_shoulder_protect;  /* Highlight shoulder protection [0..1] (default 1.0) */
    float                 print_tone_shadow_open;       /* Shadow opener strength [0..1] (default 1.0) */
    int32_t               print_tone_bpc_mode;          /* -1 = auto by surface, 0 = off, 1 = force on */
    float                 print_user_trim_ev;           /* User manual print exposure trim added after solver */
    float                 meter_rect_px[4];             /* Optional metering rect [x, y, w, h] in input px (0 => full) */

    uint32_t              delivery_intent;              /* ff_delivery_intent_t (0 = Legacy, 1 = SDRBounded, 2 = HDR) */
    uint32_t              delivery_limit_gamut;         /* ff_delivery_limit_gamut_t (soft-proof / compression target) */
    uint32_t              delivery_flags;               /* 0 => default 7 (hull|ceiling|floor) when SDRBounded */
    float                 delivery_code_lo;             /* Inner SDR linear box lower bound (< 0 => default 0.0020) */
    float                 delivery_code_hi;             /* Inner SDR linear box upper bound (<= 0 => default 0.990) */
    float                 delivery_ceiling_knee_l;      /* Oklab L ceiling knee (<= 0 => default 0.965) */
    float                 delivery_ceiling_max_l;       /* Oklab L ceiling max (<= 0 => default 0.995) */
    float                 delivery_black_floor_l;       /* Monotonic power-norm floor L (< 0 => default 0.126) */
    float                 delivery_gamut_knee;          /* Soft hull knee fraction (<= 0 => default 0.80) */

    int32_t               print_finish_enable;          /* Non-zero => run scanned-negative PrintFinish before grade */
    float                 print_finish_gains[3];        /* Linear Display P3 gains (default [1, 1, 1]) */
    float                 print_finish_highlights;      /* [-1..1] highlight luminance curve */
    float                 print_finish_shadows;         /* [-1..1] shadow luminance curve */
    float                 print_finish_saturation;      /* Chroma multiplier (default 1.0) */
    float                 print_finish_vibrance;        /* [-1..1] selective vibrance */

    int32_t               use_supplied_tone_state;      /* Non-zero => reuse supplied_tone_state (preview->export/tiled) */
    ff_print_tone_state_t supplied_tone_state;
    int32_t               meter_rect_explicit;          /* Non-zero => user-selected meter region (0% inset, no sky heuristic) */

    /* ---- Appended; a smaller struct_size leaves it NULL ---- */
    const ff_light_leak_t* light_leak;                  /* NULL (default) = none; see "Light leak" above. Copied by the call */

    /* ---- Print HDR appended fields (prefix-copy backward compatible via struct_size) ---- */
    float                 print_hdr_headroom_stops;     /* > 0 => Print HDR peak = 2^stops (default 0.0 = SDR) */
    float                 print_hdr_shoulder;           /* [0..1] per-channel filmic HDR shoulder (default 0.5) */
    float                 print_hdr_specular_expand;    /* [-1..+2 EV] highlight & halation lift into HDR (default 0.0) */
    float                 print_hdr_highlight_chroma;   /* [0..1] highlight dye chroma retention (default 0.65) */

    /* ---- RPR3 Tier 1B Sensor-Native Direct Inversion appended fields (struct_size compatible) ---- */
    const float*          camera_ssf_3x81;              /* Optional 3*81 measured camera SSFs (NULL = Tier 1A Rec.2020) */
    const float*          capture_illuminant_81;        /* Optional 81-band capture illuminant (NULL => kelvin or scene illum) */
    float                 capture_illuminant_kelvin;    /* > 0 => daylight/Planckian capture light when capture_illuminant_81 is NULL */
    int32_t               input_is_camera_linear;       /* Non-zero => Mode 1 camera-linear direct; 0 => Mode 2 Rec.2020 -> camera recovery */
    const float*          camera_to_rec2020_3x3;        /* Optional row-major 3x3 white-preserving camera->Rec.2020 matrix for Mode 2 (NULL = auto-fit) */

    /* ---- Optional 35mm taking-lens optics in FilmLens (off by default; struct_size compatible) ---- */
    uint32_t              lens_optics_preset;           /* ff_lens_optics_preset_t (0 = None / pure film emulsion default) */
    float                 lens_mtf_sigma_mm;            /* > 0 overrides preset taking-lens blur PSF in film-plane mm (0 = preset/off) */
    float                 lens_glare_strength;          /* > 0 overrides preset local lens highlight glare [0..0.5] (0 = preset/off) */
    float                 lens_glare_sigma_mm;          /* > 0 overrides preset local lens glare radius in film-plane mm (0 = preset/0.22) */

    /* ---- Glow and output softness (struct_size compatible) ---- */
    float                 emulsion_glow_scale;          /* [0..2] multiple of the stock's emulsion scatter, default 1.0 (0 = off) */
    float                 output_softness_scale;        /* [0..4] multiple of the output medium's own blur, default 1.0 (0 = off) */

    /* ---- Place on the whole frame (struct_size compatible) ----
     * For an input that is only part of the frame, as a zoomed-in view is: the input's left and top pixel on
     * the whole frame, then the whole frame's width and height, all at the input's own scale. Grain, paper
     * texture, borders and the print vignette are then laid down where the whole frame has them. A width or
     * height of 0 (the default) means the input is the whole frame. The light leak has its own window. */
    uint32_t              frame_window_px[4];

    /* ---- Format support overrides (0 = stock native; struct_size compatible) ---- */
    float                 base_thickness_um_override;     /* > 0 overrides support thickness in um (e.g. 100 for 120, 190 for 4x5) */
    float                 base_refractive_index_override; /* > 1 overrides support refractive index at 589 nm (e.g. 1.48 acetate, 1.64 ESTAR) */
    uint32_t              base_support_mode;              /* ff_base_support_mode_t (0 = stock native, 1 = clear + rear AH, 2 = grey bulk) */
} ff_graph_desc_t;

typedef struct ff_still_render_result {
    int32_t  proxy_cache_hit;
    int32_t  developed_cache_hit;
    double   total_gpu_ms;
    float    solved_exposure_ev;
    float    proxy_p50_d[3];
} ff_still_render_result_t;

/* A cut of the pipeline. The negative stage ends at the developed film and the print stage starts there: the
 * frame between them holds base-10 optical density of the red-, green- and blue-sensitive records in RGB, with
 * no colour space or transfer, and the two in series make the full picture. The texture stage lays the film's
 * spatial character over the frame it is given, in that frame's own light, and leaves its colour alone. */
typedef enum ff_pipeline_stage {
    FF_STAGE_FULL     = 0,
    FF_STAGE_NEGATIVE = 1,
    FF_STAGE_PRINT    = 2,
    FF_STAGE_TEXTURE  = 3
} ff_pipeline_stage_t;

typedef enum ff_texture_stage {
    FF_TEXTURE_EMULSION_MTF = 1 << 0,
    FF_TEXTURE_HALATION     = 1 << 1,
    FF_TEXTURE_ADJACENCY    = 1 << 2,
    FF_TEXTURE_GRAIN        = 1 << 3,
    FF_TEXTURE_ENLARGER     = 1 << 4,
    FF_TEXTURE_ALL          = (1 << 5) - 1
} ff_texture_stage_t;

typedef struct ff_stream_desc {
    uint32_t              struct_size;
    const char*           stock_id;
    const char*           print_id;       /* Used when medium == FF_MEDIUM_TRANSMISSION_PRINT */
    ff_medium_kind_t      medium;
    float                 exposure_ev;
    float                 print_exposure_ev;
    float                 printer_lights_rgb[3];
    int32_t               enable_mtf;
    int32_t               enable_halation;
    int32_t               enable_dir;
    int32_t               enable_grain;
    float                 bleach_bypass;
    uint32_t              ring_depth;     /* [1..4], default 2 */
    uint32_t              base_frame_seed;
    int32_t               enable_temporal_stats;
    float                 ema_alpha;
    int32_t               apply_ema_auto_exposure;
    ff_display_gamut_t    display_gamut;
    ff_display_transfer_t display_transfer;

    /* Extended stream controls (initialized by ff_stream_desc_init_default) */
    float                 push_pull_stops;
    float                 gate_width_mm;
    float                 gate_height_mm;
    float                 wb_gains[3];
    float                 grain_scale;
    float                 halation_scale;
    float                 dir_scale;
    float                 dichroic_cmy[3];
    float                 digital_paper_grade;
    int32_t               enable_output_grade;
    float                 grade_exposure_ev;
    float                 grade_contrast;
    float                 grade_highlights;
    float                 grade_shadows;
    float                 grade_saturation;
    float                 grade_vibrance;
    uint32_t              digital_reference_style; /* ff_digital_reference_style_t (default 0 = Legacy) */

    /* Extended physical & grading stream controls (initialized by ff_stream_desc_init_default) */
    float                 camera_preflash;
    float                 hdr_headroom;
    float                 hdr_range;
    float                 hdr_rolloff;
    float                 grain_mottle_share_override;
    float                 grain_mottle_ratio_override;
    float                 grain_size_scale;
    float                 grain_luma_corr_override;
    float                 grain_layer_weights_scale[3];
    float                 halation_return_ratio;
    float                 halation_source_colour;
    float                 halation_haze_mm;
    float                 halation_rgb_gain[3];
    float                 anti_halation_scale;
    float                 base_thickness_scale;
    float                 pressure_plate_reflectance;
    float                 coupler_self_scale;
    float                 coupler_reach_scale;
    float                 coupler_rg_scale;
    float                 coupler_gb_scale;
    float                 chromatic_fringe_amount;
    float                 chromatic_fringe_radius_mm;
    float                 curve_logh_shift[3];
    float                 curve_fog_d[3];
    float                 print_correction;
    float                 callier_blend;
    float                 enlarger_kelvin;
    float                 print_viewing_kelvin;
    float                 print_preflash;
    float                 viewing_flare;
    float                 shadow_detail;
    float                 highlight_detail;
    uint32_t              negative_viewing_mode;
    uint32_t              grade_mode;
    float                 grade_lift_rgb[3];
    float                 grade_gamma_rgb[3];
    float                 grade_gain_rgb[3];
    float                 grade_whites;
    float                 grade_blacks;
    float                 grade_temperature;
    float                 grade_tint;
    float                 gate_rect_px[4];
    float                 gate_radius_px;
    float                 gate_corner_px;
    float                 carrier_rect_px[4];
    float                 carrier_corner_px;
    float                 carrier_shadow_radius_px;
    float                 carrier_filing_depth_px;
    float                 carrier_filing_cell_px;
    int32_t               freeze_grain;                 /* Non-zero => hold grain seed at base_frame_seed */
    uint32_t              export_width_px;              /* > stream width enables preview Cholesky GH correction */
    uint32_t              display_dither_bits;          /* 0 = off, 8 = 8-bit, 10 = 10-bit */
    float                 scene_highlights;             /* [-1..1] pre-emulsion highlight tone (+/-3 EV smoothstep) */
    float                 scene_shadows;                /* [-1..1] pre-emulsion shadow tone (+/-3 EV smoothstep) */
    float                 scene_saturation_offset;      /* [-1..1] pre-emulsion chroma offset (sat = 1 + offset) */
    float                 scene_vibrance;               /* [-1..1] pre-emulsion selective chroma boost */
    int32_t               ofx_premultiplied;            /* Non-zero => unpremultiply OFX input & re-premultiply output */
    int32_t               ofx_fit_gamut;                /* Non-zero => luminance-preserving gamut fit on OFX output */
    float                 grain_softness;               /* Optical scanner/enlarger PSF softness [0..3], default 1.0 */
    float                 grain_colour_scale;           /* Chromatic grain independence [0..1], default 1.0 (physical C/M/Y dye clouds) */
    int32_t               printer_profile_enabled;      /* Non-zero => exact spectral PrinterProfile enlarger filtration */
    float                 printer_magenta;              /* PrinterProfile synthetic M density [0..1.2], default 0.4 */
    float                 printer_yellow;               /* PrinterProfile synthetic Y density [0..1.2], default 0.5 */
    int32_t               paper_use_substrate;          /* Non-zero => include physical paper substrate reflectance (non-clean surface) */
    float                 lab_scan_look;                /* Lab Scan Oklab minilab finish strength [0..1], default 1.0 */
    float                 lab_scan_scale[3];            /* LabScanTiming per-record contrast scale, default {1,1,1} */
    float                 lab_scan_shift[3];            /* LabScanTiming per-record log10 receiver shift, default {0,0,0} */
    float                 scene_tone_key;               /* Stops pivot for pre-emulsion highlight/shadow masks (default 0) */
    float                 digital_base_read;            /* >0 => stock green baseRead (d(0)-dMin) for Digital Reference */
    float                 digital_auto_shift[3];        /* Optional host-metered Auto Levels log10 receiver shift */
    int32_t               digital_has_external_auto;    /* Non-zero => use digital_auto_shift directly (skip density solver) */
    float                 receiver_bands_nm[3];         /* Optional custom Digital Reference ReceiverBands peaks (nm; 0 = default) */
    float                 display_shoulder_knee;        /* >0 and <1 => rational SDR display shoulder knee (e.g. 0.7 for slides) */

    /* ---- CAPI v2 appended fields (prefix-copy backward compatible with v1 struct_size) ---- */
    uint32_t              print_tone_mode;              /* ff_print_tone_mode_t (0 = Off/Legacy, 1 = Global) */
    float                 print_tone_midtone_bias_ev;
    float                 print_tone_shoulder_protect;
    float                 print_tone_shadow_open;
    int32_t               print_tone_bpc_mode;          /* -1 = auto, 0 = off, 1 = on */
    float                 print_user_trim_ev;
    float                 meter_rect_px[4];

    uint32_t              delivery_intent;              /* ff_delivery_intent_t */
    uint32_t              delivery_limit_gamut;         /* ff_delivery_limit_gamut_t */
    uint32_t              delivery_flags;
    float                 delivery_code_lo;
    float                 delivery_code_hi;
    float                 delivery_ceiling_knee_l;
    float                 delivery_ceiling_max_l;
    float                 delivery_black_floor_l;
    float                 delivery_gamut_knee;

    int32_t               print_finish_enable;
    float                 print_finish_gains[3];
    float                 print_finish_highlights;
    float                 print_finish_shadows;
    float                 print_finish_saturation;
    float                 print_finish_vibrance;

    int32_t               use_supplied_tone_state;
    ff_print_tone_state_t supplied_tone_state;
    int32_t               meter_rect_explicit;

    /* ---- Appended; a smaller struct_size leaves it NULL ---- */
    const ff_light_leak_t* light_leak;                  /* NULL (default) = none; same meaning as in ff_graph_desc_t */

    /* ---- Appended; a smaller struct_size leaves them 0 (white light) ----
     * Variable-contrast paper (FF_MEDIUM_REFLECTION_PAPER_VC, print_id = the paper): the enlarger's
     * magenta and yellow filtration, as in ff_graph_desc_t. The stream prints one exposure. */
    float                 vc_magenta;                   /* VC enlarger magenta density [0..1.5] */
    float                 vc_yellow;                    /* VC enlarger yellow density [0..1.5] */

    /* ---- Print HDR appended fields (prefix-copy backward compatible via struct_size) ---- */
    float                 print_hdr_headroom_stops;
    float                 print_hdr_shoulder;
    float                 print_hdr_specular_expand;
    float                 print_hdr_highlight_chroma;

    /* ---- RPR3 Tier 1B Sensor-Native Direct Inversion appended fields (struct_size compatible) ---- */
    const float*          camera_ssf_3x81;
    const float*          capture_illuminant_81;
    float                 capture_illuminant_kelvin;
    int32_t               input_is_camera_linear;
    const float*          camera_to_rec2020_3x3;

    /* ---- Glow and output softness (struct_size compatible) ---- */
    float                 emulsion_glow_scale;          /* [0..2] multiple of the stock's emulsion scatter, default 1.0 (0 = off) */
    float                 output_softness_scale;        /* [0..4] multiple of the output medium's own blur, default 1.0 (0 = off) */

    /* ---- Metering rate (struct_size compatible) ---- */
    uint32_t              meter_interval_frames;        /* frames between live print-tone meterings when encoding into the
                                                           host's command buffer; 0 = 2. Ask for 4 at 120 fps. */
    int32_t               realtime;                     /* Non-zero => a live camera or a playing movie: read the film from tables, for a
                                                           third of the GPU work or less, within a step or two of 255 of the exact
                                                           picture (Metal, Vulkan). Read by ff_stream_prepare. Default 0 = exact. */

    /* ---- Movie camera gate (struct_size compatible) ---- */
    float                 gate_tooth_px;                /* > 0 => the gate is a movie camera's aperture plate: straight rails and round
                                                           corners of gate_corner_px, its cut edge uneven by this much (px, rms).
                                                           Default 0 = a still camera's rails, which bow and ease into the corners. */

    /* ---- Finishing quality (struct_size compatible) ---- */
    int32_t               still_quality;                /* Non-zero => develop each frame as a still is developed: the still's two-layer
                                                           grain, full-size blurs. Large frames otherwise use a faster develop whose grain
                                                           repeats within a few hundred microns of film. Overrides realtime. Read by
                                                           ff_stream_prepare. Default 0. */

    /* ---- Taking lens, as on ff_graph_desc_t (struct_size compatible) ---- */
    int32_t               lens_use_custom_filter;       /* Non-zero => use lens_custom_filter_trans, applied to the light band by band. Read by ff_stream_prepare */
    float                 lens_custom_filter_trans[81]; /* 81-band transmittance in [0, 1], default 1 */
    uint32_t              lens_filter_metering;         /* ff_lens_filter_metering_t */
    float                 lens_bloom_strength;
    float                 lens_bloom_sigma_px;
    float                 lens_veiling_glare;
    uint32_t              lens_optics_preset;           /* ff_lens_optics_preset_t (0 = none) */

    /* ---- Split pipeline (struct_size compatible) ---- */
    ff_pipeline_stage_t   pipeline_stage;               /* Read by ff_stream_prepare. Default 0 = FF_STAGE_FULL. Any other stage takes and
                                                           gives float frames, and develops as still_quality does. */
    uint32_t              texture_stages;               /* ff_texture_stage_t bits FF_STAGE_TEXTURE carries. Default all. */
    float                 interchange_base_d[3];        /* The clear film's density by record, which the density one stage hands the next
                                                           includes. Give both stages the same. Default 0 = density over the base. */

    /* ---- Format support overrides (0 = stock native; struct_size compatible) ---- */
    float                 base_thickness_um_override;     /* > 0 overrides support thickness in um (e.g. 100 for 120, 190 for 4x5) */
    float                 base_refractive_index_override; /* > 1 overrides support refractive index at 589 nm (e.g. 1.48 acetate, 1.64 ESTAR) */
    uint32_t              base_support_mode;              /* ff_base_support_mode_t (0 = stock native, 1 = clear + rear AH, 2 = grey bulk) */
} ff_stream_desc_t;

typedef struct ff_stream_frame_result {
    uint32_t frame_index;
    uint32_t ring_slot;
    uint32_t effective_seed;
    double   gpu_ms;
    float    smoothed_ev_offset;
    float    ema_p50_d[3];
} ff_stream_frame_result_t;

typedef struct ff_live_scan_result {
    uint32_t frame_index;
    double   gpu_ms;
    float    solved_exposure_ev;
} ff_live_scan_result_t;

/* Version & thread-local last error diagnostic */
uint32_t    ff_capi_version(void);
const char* ff_last_error_message(void);

/* Struct default initializers */
void ff_graph_desc_init_default(ff_graph_desc_t* desc);
void ff_stream_desc_init_default(ff_stream_desc_t* desc);

/* Context & Pack Lifecycle */
ff_status_t ff_context_create(const ff_context_desc_t* desc, ff_context_t* out_ctx);
ff_status_t ff_context_create_metal(const ff_context_desc_t* desc,
                                    void* external_mtl_device,
                                    void* external_mtl_queue,
                                    ff_context_t* out_ctx);
void        ff_context_destroy(ff_context_t ctx);
ff_status_t ff_context_prewarm_pipelines(ff_context_t ctx,
                                         const char* binary_archive_path,
                                         int32_t fail_on_archive_miss);
ff_status_t ff_context_save_binary_archive(ff_context_t ctx, const char* binary_archive_path);
ff_status_t ff_pack_mount_file(ff_context_t ctx, const char* ffpack_path);
ff_status_t ff_pack_mount_mmap(ff_context_t ctx, const void* mmap_bytes, size_t len);
ff_status_t ff_context_load_reflectance_prior(ff_context_t ctx, const char* rpr1_path);
ff_status_t ff_context_load_reflectance_prior_memory(ff_context_t ctx, const void* rpr1_bytes, size_t len);
void        ff_context_trim_memory(ff_context_t ctx);
int32_t     ff_pack_has_stock(ff_context_t ctx, const char* stock_id);
int32_t     ff_pack_has_print(ff_context_t ctx, const char* print_id);
int32_t     ff_pack_has_paper(ff_context_t ctx, const char* paper_id);

/* Run-time film stocks.
 *
 * Registers a film stock from a stock JSON document: the same document the offline pack importer
 * compiles (the JSON a FilmStockDefinition encodes to). Afterwards the stock's id is used in
 * ff_graph_desc_t / ff_stream_desc_t exactly like the id of a stock in the mounted pack, and
 * ff_pack_has_stock reports it. Only film stocks can be registered; print films and papers
 * come from the pack.
 *
 *   json_utf8 / json_len   The document, UTF-8; it is copied and need not be NUL-terminated.
 *   stock_id_override      NULL or "" registers the stock under the document's own "id".
 *                          Otherwise the stock is registered under this id instead (for example a
 *                          pack-qualified id). The result does not otherwise depend on it.
 *
 * ff_pack_add_stock_json fails if the id is already registered; ff_pack_replace_stock_json
 * registers the id or supersedes the definition already registered under it. Neither can replace a
 * stock of the mounted pack, and ids beginning with "generic-" or "generic_" are reserved. An id
 * is 1 to 160 bytes of UTF-8 with no control characters.
 *
 * Errors (ff_last_error_message names the field or the reason):
 *   FF_ERR_INVALID_ARG   NULL arguments, or the id is taken / reserved / malformed.
 *   FF_ERR_PACK_INVALID  The document is not valid JSON, lacks a required field, or holds values
 *                        the engine cannot render. Nothing is registered or changed.
 *
 * Registered stocks belong to the context: they survive ff_pack_mount_file / ff_pack_mount_mmap and
 * may be registered before a pack is mounted. A stock of the mounted pack always takes precedence
 * over a registered stock with the same id.
 *
 * Replacing or removing a stock while sessions exist is safe:
 *   - A still session renders the new definition from its next ff_still_render (its caches for
 *     the stock are discarded); after a removal that render fails cleanly.
 *   - A stream or live-scan session resolved its stock at prepare time. Rendering a stock that was
 *     replaced or removed since then fails with FF_ERR_GPU_FAILURE until the session is prepared
 *     again; sessions using other stocks are unaffected.
 * Like the mount calls, these must not run concurrently with a render on the same context. */
ff_status_t ff_pack_add_stock_json(ff_context_t ctx,
                                   const char* json_utf8,
                                   size_t json_len,
                                   const char* stock_id_override);
ff_status_t ff_pack_replace_stock_json(ff_context_t ctx,
                                       const char* json_utf8,
                                       size_t json_len,
                                       const char* stock_id_override);
/* Removes a stock registered at run time. FF_ERR_INVALID_ARG if stock_id is not one. */
ff_status_t ff_pack_remove_stock(ff_context_t ctx, const char* stock_id);
/* 1 if stock_id resolves to a stock registered at run time, 0 for a pack stock or an unknown id. */
int32_t     ff_pack_stock_is_runtime(ff_context_t ctx, const char* stock_id);

/* GPU Surfaces & Explicit Host <-> GPU Transfers + Zero-Copy Native Wrapping */
ff_status_t ff_surface_create(ff_context_t ctx,
                              uint32_t width,
                              uint32_t height,
                              ff_pixel_format_t fmt,
                              uint32_t usage_flags,
                              ff_surface_t* out_surface);
ff_status_t ff_surface_wrap_external(ff_context_t ctx,
                                     const ff_external_gpu_surface_t* ext_desc,
                                     ff_surface_t* out_surface);
void        ff_surface_destroy(ff_context_t ctx, ff_surface_t surface);
uint64_t    ff_surface_gpu_handle_id(ff_surface_t surface);
ff_status_t ff_surface_upload_host(ff_context_t ctx,
                                   const ff_host_buffer_view_t* src,
                                   ff_surface_t* out_gpu_surface);
ff_status_t ff_surface_readback_host(ff_context_t ctx,
                                     ff_surface_t src_gpu_surface,
                                     ff_host_buffer_view_t* dst);

/* A movie decoder's frame, read on the GPU: 8 to 16-bit Y'CbCr planes at any subsampling, or packed
 * 8-bit R'G'B'A codes. The caller names the source's own matrix, transfer curve and primaries.
 */
typedef struct ff_movie_frame {
    const void* planes[3];         /* luma, then Cb/Cr interleaved or Cb and Cr apart; or packed codes alone */
    uint32_t    row_stride_bytes[3];
    uint32_t    width;             /* of the stored picture, before uv_x and uv_y turn it upright */
    uint32_t    height;
    uint32_t    chroma_width;      /* 0 => packed codes */
    uint32_t    chroma_height;
    uint32_t    bytes_per_sample;  /* 1, or 2 for little-endian words */
    int32_t     chroma_centred_x;  /* 1 => between the pixels it covers, 0 => on the first of them */
    int32_t     chroma_centred_y;
    float       uv_x[3];           /* stored u = dot(uv_x, (u, v, 1)) of the scene's own u, v */
    float       uv_y[3];
    float       to_signal[12];     /* rows R', G', B' over (Y, Cb, Cr, 1), each sample normalised to 0..1 */
    const float* curve;            /* linear light at even steps of the signal; at most 4096 */
    uint32_t    curve_entries;
    float       curve_first;       /* the signal at the first and last entries */
    float       curve_last;
    float       to_linear[9];      /* row-major, on the curve's light */
    int32_t     clip;              /* 1 => clip to 0..1 between to_linear and to_scene */
    float       to_scene[9];       /* row-major, on to linear Rec.2020 */
    float       ootf_exponent;     /* scales the result by its luminance to this power; 0 => none */
} ff_movie_frame_t;

/* Reads `frame` into `scene`, an RGBA16F surface with storage use, at the scene's size. The planes are
 * free again when this returns. The GPU work is left running: a render submitted after it sees the frame.
 */
ff_status_t ff_surface_write_movie_frame(ff_context_t ctx, const ff_movie_frame_t* frame, ff_surface_t scene);

/* A movie's light as a display takes it: `matrix` (row-major), then each channel through its column
 * of `curve_rgb`, whose entries are even in the square root of the light and end at `peak`.
 * `target` is an RGBA8 or RGBA16F surface with storage use. Left running, as ff_surface_write_movie_frame.
 */
ff_status_t ff_surface_write_display(ff_context_t ctx, ff_surface_t light, const float matrix[9],
                                     const float* curve_rgb, uint32_t curve_entries, float peak,
                                     ff_surface_t target);

/* StillSession */
ff_status_t ff_session_still_create(ff_context_t ctx,
                                    uint32_t max_proxy_edge,
                                    ff_session_still_t* out_session);
void        ff_session_still_invalidate_cache(ff_session_still_t session);
void        ff_session_still_destroy(ff_session_still_t session);
ff_status_t ff_still_render(ff_session_still_t session,
                            ff_surface_t input_surface,
                            uint64_t input_content_hash,
                            const ff_graph_desc_t* graph,
                            const ff_roi_rect_t* optional_roi,
                            ff_surface_t output_surface,
                            ff_still_render_result_t* out_result);
ff_status_t ff_still_render_external(ff_session_still_t session,
                                     const ff_external_gpu_surface_t* input_ext,
                                     uint64_t input_content_hash,
                                     const ff_graph_desc_t* graph,
                                     const ff_roi_rect_t* optional_roi,
                                     const ff_external_gpu_surface_t* output_ext,
                                     ff_still_render_result_t* out_result);
ff_status_t ff_still_get_print_tone_state(ff_session_still_t session,
                                          ff_print_tone_state_t* out_state);
/* The Auto Levels shift the last render metered on a negative, as digital_auto_shift takes it with
 * digital_has_external_auto set; zero where it metered none. For printing part of a frame as its whole. */
ff_status_t ff_still_get_digital_auto_shift(ff_session_still_t session, float out_shift[3]);

/* Exact FP64 signed-lobe nonlinear broadband unmix of a single net scan density triplet for stock_id.
 * Writes canonical Vogel unit-peak analytical net dye densities into out_analytical_d[3]. */
ff_status_t ff_scanner_unmix_point(ff_context_t ctx,
                                   const char* stock_id,
                                   const float response_3x81[243],
                                   const float raw_net_d[3],
                                   float out_analytical_d[3]);

/* Exact batch FP64 signed-lobe nonlinear broadband unmix of `count` packed RGB net scan density
 * triplets for stock_id, writing canonical Vogel unit-peak analytical densities to out_analytical_d_xyz. */
ff_status_t ff_scanner_unmix_points(ff_context_t ctx,
                                    const char* stock_id,
                                    const float response_3x81[243],
                                    const float* raw_net_d_xyz,
                                    float* out_analytical_d_xyz,
                                    uint32_t count);

/* StreamSession (Zero-Alloc Real-Time Ring Buffers) */
ff_status_t ff_session_stream_create(ff_context_t ctx, ff_session_stream_t* out_session);
void        ff_session_stream_destroy(ff_session_stream_t session);
ff_status_t ff_stream_prepare(ff_session_stream_t session,
                              uint32_t width,
                              uint32_t height,
                              ff_pixel_format_t target_format,
                              const ff_stream_desc_t* desc);
ff_status_t ff_stream_render(ff_session_stream_t session,
                             ff_surface_t input_surface,
                             const ff_stream_desc_t* desc,
                             ff_surface_t output_surface,
                             ff_stream_frame_result_t* out_result);
ff_status_t ff_stream_render_external(ff_session_stream_t session,
                                      const ff_external_gpu_surface_t* input_ext,
                                      const ff_stream_desc_t* desc,
                                      const ff_external_gpu_surface_t* output_ext,
                                      ff_stream_frame_result_t* out_result);
ff_status_t ff_stream_get_print_tone_state(ff_session_stream_t session,
                                           ff_print_tone_state_t* out_state);

/* Zero-copy Resolve OFX Metal buffer render (single MTLCommandBuffer on Resolve's MTLCommandQueue).
 * transfer_mode: 0=Linear, 1=Gamma2.4, 2=sRGB, 3=DaVinciIntermediate, 4=ACEScct
 * mat3x3: optional 3x3 row-major matrix (NULL => identity).
 */
typedef struct ff_ofx_metal_buffer_io {
    void*        external_mtl_queue;
    void*        src_mtl_buffer;
    uint32_t     src_row_stride_bytes;
    void*        dst_mtl_buffer;
    uint32_t     dst_row_stride_bytes;
    int32_t      flip_y;
    uint32_t     input_transfer_mode;
    const float* input_mat3x3;
    uint32_t     output_transfer_mode;
    const float* output_mat3x3;
    int32_t      wait_for_completion;
} ff_ofx_metal_buffer_io_t;

ff_status_t ff_stream_render_metal_buffers(ff_session_stream_t session,
                                           const ff_ofx_metal_buffer_io_t* io,
                                           const ff_stream_desc_t* desc,
                                           ff_stream_frame_result_t* out_result);

/* The host's source buffer as linear Rec.2020 scene light, rows top down, halved until its long edge is at
 * most `max_edge`: what a host meters before it renders the frame. Reads the input half of `io` and waits for
 * the GPU. `out_rgba` takes `capacity_px` RGBA float pixels; `out_width` and `out_height` say how many it got. */
ff_status_t ff_stream_read_metal_scene(ff_session_stream_t session,
                                       const ff_ofx_metal_buffer_io_t* io,
                                       const ff_stream_desc_t* desc,
                                       uint32_t max_edge,
                                       float* out_rgba,
                                       uint32_t capacity_px,
                                       uint32_t* out_width,
                                       uint32_t* out_height);

/* Direct bi-planar YCbCr camera plane descriptor for zero-intermediate-scene 4K60 streaming.
 * mode: 0 = 10-bit x420 (BT.2020 video range + HLG/AppleLog), 1 = 8-bit NV12 (BT.709 + sRGB)
 * source_a: for x420: 0=HLG, 1=AppleLog; for NV12: 0=video range, 1=full range
 * mat_to_rec2020: row-major 3x3 matrix mapping decoded source primaries into linear Rec.2020.
 */
typedef struct ff_ycbcr_input_desc {
    ff_external_gpu_surface_t luma;
    ff_external_gpu_surface_t chroma;
    uint32_t                  mode;
    uint32_t                  source_a;
    float                     scene_scale;
    float                     chroma_offset_x;
    float                     chroma_offset_y;
    float                     input_gain;
    float                     mat_to_rec2020[9];
} ff_ycbcr_input_desc_t;

/* Encode one stream frame directly into a caller-owned, not-yet-committed MTLCommandBuffer
 * without committing or waiting (eliminates CPU-GPU stalls and extra command buffers at 4K60!).
 * Caller must ensure ring_depth > max in-flight command buffers (e.g. ring_depth=3, maxInFlight=2).
 */
ff_status_t ff_stream_encode_metal_command_buffer(ff_session_stream_t session,
                                                  void* external_mtl_cmd_buf,
                                                  const ff_external_gpu_surface_t* input_ext,
                                                  const ff_stream_desc_t* desc,
                                                  const ff_external_gpu_surface_t* output_ext,
                                                  ff_stream_frame_result_t* out_result);

/* Same as ff_stream_encode_metal_command_buffer, reading bi-planar YCbCr camera planes directly
 * inside UpstreamExpose (eliminates the intermediate full-res RGBA16F scene texture and 133 MB DRAM pass!).
 */
ff_status_t ff_stream_encode_metal_ycbcr_command_buffer(ff_session_stream_t session,
                                                        void* external_mtl_cmd_buf,
                                                        const ff_ycbcr_input_desc_t* ycbcr_in,
                                                        const ff_stream_desc_t* desc,
                                                        const ff_external_gpu_surface_t* output_ext,
                                                        ff_stream_frame_result_t* out_result);

/* LiveScanSession (Zero-Alloc Real-Time Negative/Scan Live Preview) */
ff_status_t ff_session_live_scan_create(ff_context_t ctx, ff_session_live_scan_t* out_session);
void        ff_session_live_scan_destroy(ff_session_live_scan_t session);
void        ff_session_live_scan_reset_tone(ff_session_live_scan_t session);
ff_status_t ff_live_scan_prepare(ff_session_live_scan_t session,
                                 uint32_t width,
                                 uint32_t height,
                                 ff_pixel_format_t input_format,
                                 ff_pixel_format_t output_format,
                                 const ff_graph_desc_t* graph);
ff_status_t ff_live_scan_render_host(ff_session_live_scan_t session,
                                     const ff_host_buffer_view_t* src,
                                     const ff_graph_desc_t* graph,
                                     float ema_alpha,
                                     ff_host_buffer_view_t* dst,
                                     ff_live_scan_result_t* out_result);
ff_status_t ff_live_scan_get_print_tone_state(ff_session_live_scan_t session,
                                              ff_print_tone_state_t* out_state);

/* GPU Lightroom-style SDR+HDR 384-bin Histogram (256 SDR + 128 HDR across +0..+4 EV) + Clipping Counters */
typedef struct ff_hdr_histogram {
    uint32_t red[384];
    uint32_t green[384];
    uint32_t blue[384];
    uint32_t luma[384];
    uint32_t chroma_cb[256];
    uint32_t chroma_cr[256];
    uint32_t oklab_l[256];
    uint32_t oklab_a[256];
    uint32_t oklab_b[256];
    uint32_t valid_pixel_count;
    uint32_t shadow_clip_rgb[3];
    uint32_t sdr_clip_rgb[3];
    uint32_t hdr_target_clip_rgb[3];
    uint32_t display_clip_rgb[3];
    uint32_t hdr_pixel_count;
    float    max_peak_linear;
    double   gpu_ms;
} ff_hdr_histogram_t;

ff_status_t ff_hdr_compute_histogram(ff_context_t ctx,
                                     ff_surface_t linear_surface,
                                     ff_display_gamut_t gamut,
                                     float target_headroom_stops,
                                     float display_headroom_stops,
                                     int32_t is_hdr,
                                     uint32_t max_sample_edge,
                                     ff_hdr_histogram_t* out_histogram);

/* GPU ISO 21496-1 Adaptive Preview Composite + Synchronized HDR Zone & Clipping Overlays */
typedef enum ff_hdr_overlay_flags {
    FF_HDR_OVERLAY_NONE           = 0u,
    FF_HDR_OVERLAY_HDR_ZONES      = 1u << 0u,
    FF_HDR_OVERLAY_SHADOW_CLIP    = 1u << 1u,
    FF_HDR_OVERLAY_HIGHLIGHT_CLIP = 1u << 2u
} ff_hdr_overlay_flags_t;

typedef struct ff_hdr_composite_desc {
    uint32_t overlay_flags;          /* Bitmask of ff_hdr_overlay_flags_t */
    int32_t  preview_sdr;            /* Non-zero => exact SDR companion soft-proof */
    int32_t  encode_srgb;            /* Non-zero => encode output with sRGB transfer */
    int32_t  is_hdr_mode;            /* Non-zero => HDR active; 0 => SDR-only */
    float    target_headroom_stops;  /* Photo target headroom in EV */
    float    display_headroom_stops; /* Live display EDR headroom in EV */
    float    sdr_trim_ev;            /* [-1..+1 EV] SDR companion exposure trim */
    float    sdr_rolloff;            /* [0..1] SDR companion highlight roll-off */
} ff_hdr_composite_desc_t;

ff_status_t ff_hdr_composite_preview(ff_context_t ctx,
                                     ff_surface_t hdr_linear_surface,
                                     ff_surface_t sdr_linear_surface,
                                     const ff_hdr_composite_desc_t* desc,
                                     ff_surface_t out_rgba16f_surface,
                                     double* out_gpu_ms);

#ifdef __cplusplus
}
#endif

#endif /* FILM_CAPI_H */
