/* Pure C99 smoke test verifying film_capi.h compiles cleanly under strict C99 (-std=c99 -Wall -Wextra -Werror)
 * and exercises full C ABI lifecycle: context, mmap pack mount, host upload/readback, StillSession, StreamSession! */

#include "test_gpu.h"
#include "film/capi/film_capi.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int run_pure_c99_capi_test(const char* ffpack_path, const char* shader_dir) {
    if (ff_capi_version() != FF_CAPI_VERSION) {
        fprintf(stderr, "[C99 FAIL] ABI version mismatch\n");
        return 1;
    }

    /* Read .ffpack into memory to exercise ff_pack_mount_mmap() */
    FILE* f = fopen(ffpack_path, "rb");
    if (!f) {
        fprintf(stderr, "[C99 FAIL] cannot open pack: %s\n", ffpack_path);
        return 2;
    }
    fseek(f, 0, SEEK_END);
    long fsize = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (fsize <= 0) { fclose(f); return 3; }
    void* pack_buf = malloc((size_t)fsize);
    if (!pack_buf || fread(pack_buf, 1, (size_t)fsize, f) != (size_t)fsize) {
        free(pack_buf);
        fclose(f);
        return 4;
    }
    fclose(f);

    ff_context_desc_t cdesc;
    memset(&cdesc, 0, sizeof(cdesc));
    cdesc.backend             = test_gpu_backend(shader_dir);
    cdesc.compiled_shader_dir = shader_dir;
    cdesc.initial_pack_path   = NULL;

    ff_context_t ctx = NULL;
    if (ff_context_create(&cdesc, &ctx) != FF_OK || !ctx) {
        fprintf(stderr, "[C99 FAIL] ff_context_create: %s\n", ff_last_error_message());
        free(pack_buf);
        return 5;
    }

    /* Verify corrupt mmap rejection */
    uint8_t bad_bytes[32];
    memset(bad_bytes, 0xAB, sizeof(bad_bytes));
    if (ff_pack_mount_mmap(ctx, bad_bytes, sizeof(bad_bytes)) == FF_OK) {
        fprintf(stderr, "[C99 FAIL] corrupt mmap pack was not rejected\n");
        ff_context_destroy(ctx);
        free(pack_buf);
        return 6;
    }

    if (ff_pack_mount_mmap(ctx, pack_buf, (size_t)fsize) != FF_OK) {
        fprintf(stderr, "[C99 FAIL] ff_pack_mount_mmap: %s\n", ff_last_error_message());
        ff_context_destroy(ctx);
        free(pack_buf);
        return 7;
    }
    free(pack_buf);

    if (ff_context_prewarm_pipelines(ctx, NULL, 0) != FF_OK) {
        fprintf(stderr, "[C99 FAIL] ff_context_prewarm_pipelines: %s\n", ff_last_error_message());
        ff_context_destroy(ctx);
        return 8;
    }

    /* Upload 64x64 linear 18% grey scene via ff_surface_upload_host */
    const uint32_t W = 64, H = 64;
    float* scene_rgba = (float*)malloc((size_t)W * H * 4 * sizeof(float));
    for (uint32_t i = 0; i < W * H; ++i) {
        scene_rgba[i * 4 + 0] = 0.18f;
        scene_rgba[i * 4 + 1] = 0.18f;
        scene_rgba[i * 4 + 2] = 0.18f;
        scene_rgba[i * 4 + 3] = 1.0f;
    }
    ff_host_buffer_view_t src_view;
    memset(&src_view, 0, sizeof(src_view));
    src_view.data         = scene_rgba;
    src_view.width        = W;
    src_view.height       = H;
    src_view.pixel_format = FF_FMT_RGBA32_FLOAT;

    ff_surface_t in_surf = NULL, out_surf = NULL;
    if (ff_surface_upload_host(ctx, &src_view, &in_surf) != FF_OK) {
        fprintf(stderr, "[C99 FAIL] ff_surface_upload_host: %s\n", ff_last_error_message());
        free(scene_rgba);
        ff_context_destroy(ctx);
        return 9;
    }
    free(scene_rgba);

    if (ff_surface_create(ctx, W, H, FF_FMT_RGBA8_UNORM,
                          FF_USAGE_RENDER_TARGET | FF_USAGE_COPY_SRC, &out_surf) != FF_OK) {
        fprintf(stderr, "[C99 FAIL] ff_surface_create: %s\n", ff_last_error_message());
        ff_surface_destroy(ctx, in_surf);
        ff_context_destroy(ctx);
        return 10;
    }

    /* StillSession via C ABI: FilmLens 85B -> Vision3 500T -> Vision 2383 -> FilmFinishing Easel Border */
    ff_session_still_t still = NULL;
    if (ff_session_still_create(ctx, 512, &still) != FF_OK) {
        fprintf(stderr, "[C99 FAIL] ff_session_still_create\n");
        ff_surface_destroy(ctx, out_surf);
        ff_surface_destroy(ctx, in_surf);
        ff_context_destroy(ctx);
        return 11;
    }

    ff_graph_desc_t g;
    ff_graph_desc_init_default(&g);
    if (g.base_thickness_um_override != 0.0f || g.base_refractive_index_override != 0.0f ||
        g.base_support_mode != FF_BASE_SUPPORT_STOCK_NATIVE) {
        fprintf(stderr, "[C99 FAIL] graph format support override defaults not zero\n");
        ff_session_still_destroy(still);
        ff_surface_destroy(ctx, out_surf);
        ff_surface_destroy(ctx, in_surf);
        ff_context_destroy(ctx);
        return 11;
    }
    g.stock_id                  = "vision500t";
    g.medium                    = FF_MEDIUM_TRANSMISSION_PRINT;
    g.print_or_paper_id         = "vision2383";
    g.lens_filter               = FF_FILTER_WRATTEN_85B;
    g.finishing_surface         = FF_FINISH_LUSTRE;
    g.finishing_border_fraction = 0.10f;
    g.enable_grain              = 0;

    ff_still_render_result_t sr1, sr2;
    if (ff_still_render(still, in_surf, 0xC990001ull, &g, NULL, out_surf, &sr1) != FF_OK) {
        fprintf(stderr, "[C99 FAIL] ff_still_render #1: %s\n", ff_last_error_message());
        ff_session_still_destroy(still);
        ff_surface_destroy(ctx, out_surf);
        ff_surface_destroy(ctx, in_surf);
        ff_context_destroy(ctx);
        return 12;
    }
    /* Tweak downstream printer lights -> MUST hit both proxy & developed cache! */
    g.printer_lights_rgb[0] = 28.0f;
    if (ff_still_render(still, in_surf, 0xC990001ull, &g, NULL, out_surf, &sr2) != FF_OK ||
        sr2.proxy_cache_hit != 1 || sr2.developed_cache_hit != 1) {
        fprintf(stderr, "[C99 FAIL] ff_still_render #2 cache hit failed\n");
        ff_session_still_destroy(still);
        ff_surface_destroy(ctx, out_surf);
        ff_surface_destroy(ctx, in_surf);
        ff_context_destroy(ctx);
        return 13;
    }

    uint8_t* out_rgba = (uint8_t*)malloc((size_t)W * H * 4);
    ff_host_buffer_view_t dst_view;
    memset(&dst_view, 0, sizeof(dst_view));
    dst_view.data         = out_rgba;
    dst_view.width        = W;
    dst_view.height       = H;
    dst_view.pixel_format = FF_FMT_RGBA8_UNORM;
    if (ff_surface_readback_host(ctx, out_surf, &dst_view) != FF_OK) {
        fprintf(stderr, "[C99 FAIL] ff_surface_readback_host\n");
        free(out_rgba);
        ff_session_still_destroy(still);
        ff_surface_destroy(ctx, out_surf);
        ff_surface_destroy(ctx, in_surf);
        ff_context_destroy(ctx);
        return 14;
    }

    /* Security/Robustness C ABI checks (Blockers B8, B9, B10, B11, M15): */
    /* B9: mismatched dst->pixel_format MUST return FF_ERR_INVALID_ARG (never buffer overflow!) */
    ff_host_buffer_view_t bad_fmt_view = dst_view;
    bad_fmt_view.pixel_format = FF_FMT_RGBA32_FLOAT;
    if (ff_surface_readback_host(ctx, out_surf, &bad_fmt_view) != FF_ERR_INVALID_ARG) {
        fprintf(stderr, "[C99 FAIL] readback_host did not reject format mismatch\n");
        free(out_rgba); ff_session_still_destroy(still); ff_surface_destroy(ctx, out_surf); ff_surface_destroy(ctx, in_surf); ff_context_destroy(ctx);
        return 21;
    }
    /* B10: dimension > 16384 MUST return FF_ERR_INVALID_ARG (never Metal abort!) */
    ff_surface_t huge_surf = NULL;
    if (ff_surface_create(ctx, 20000, 64, FF_FMT_RGBA8_UNORM, FF_USAGE_SAMPLED, &huge_surf) != FF_ERR_INVALID_ARG) {
        fprintf(stderr, "[C99 FAIL] >16384 surface create not rejected\n");
        free(out_rgba); ff_session_still_destroy(still); ff_surface_destroy(ctx, out_surf); ff_surface_destroy(ctx, in_surf); ff_context_destroy(ctx);
        return 22;
    }
    /* B11 & M15: invalid struct_size & out-of-range enum MUST return FF_ERR_INVALID_ARG */
    ff_graph_desc_t bad_g = g;
    bad_g.struct_size = 0;
    if (ff_still_render(still, in_surf, 0xC990001ull, &bad_g, NULL, out_surf, NULL) != FF_ERR_INVALID_ARG) {
        fprintf(stderr, "[C99 FAIL] struct_size=0 not rejected\n");
        free(out_rgba); ff_session_still_destroy(still); ff_surface_destroy(ctx, out_surf); ff_surface_destroy(ctx, in_surf); ff_context_destroy(ctx);
        return 23;
    }
    bad_g = g;
    {
        uint32_t bogus_med = 99u;
        memcpy(&bad_g.medium, &bogus_med, sizeof(bad_g.medium));
    }
    if (ff_still_render(still, in_surf, 0xC990001ull, &bad_g, NULL, out_surf, NULL) != FF_ERR_INVALID_ARG) {
        fprintf(stderr, "[C99 FAIL] out-of-range medium enum not rejected\n");
        free(out_rgba); ff_session_still_destroy(still); ff_surface_destroy(ctx, out_surf); ff_surface_destroy(ctx, in_surf); ff_context_destroy(ctx);
        return 24;
    }
    bad_g = g;
    bad_g.base_support_mode = 99u;
    if (ff_still_render(still, in_surf, 0xC990001ull, &bad_g, NULL, out_surf, NULL) != FF_ERR_INVALID_ARG) {
        fprintf(stderr, "[C99 FAIL] out-of-range base_support_mode not rejected\n");
        free(out_rgba); ff_session_still_destroy(still); ff_surface_destroy(ctx, out_surf); ff_surface_destroy(ctx, in_surf); ff_context_destroy(ctx);
        return 24;
    }
    {
        ff_graph_desc_t fmt_g = g;
        fmt_g.base_thickness_um_override     = 100.0f;
        fmt_g.base_refractive_index_override = 1.48f;
        fmt_g.base_support_mode              = FF_BASE_SUPPORT_CLEAR_REAR_AH;
        if (ff_still_render(still, in_surf, 0xC990002ull, &fmt_g, NULL, out_surf, &sr2) != FF_OK) {
            fprintf(stderr, "[C99 FAIL] format support override render failed: %s\n", ff_last_error_message());
            free(out_rgba); ff_session_still_destroy(still); ff_surface_destroy(ctx, out_surf); ff_surface_destroy(ctx, in_surf); ff_context_destroy(ctx);
            return 24;
        }
    }
    /* B8: Corrupt mmap mount AND valid file remount while `still` session is STILL ALIVE must NOT corrupt or UAF! */
    if (ff_pack_mount_mmap(ctx, bad_bytes, sizeof(bad_bytes)) == FF_OK) {
        fprintf(stderr, "[C99 FAIL] corrupt remount not rejected\n");
        free(out_rgba); ff_session_still_destroy(still); ff_surface_destroy(ctx, out_surf); ff_surface_destroy(ctx, in_surf); ff_context_destroy(ctx);
        return 25;
    }
    if (ff_pack_mount_file(ctx, ffpack_path) != FF_OK) {
        fprintf(stderr, "[C99 FAIL] valid remount failed\n");
        free(out_rgba); ff_session_still_destroy(still); ff_surface_destroy(ctx, out_surf); ff_surface_destroy(ctx, in_surf); ff_context_destroy(ctx);
        return 26;
    }
    if (ff_still_render(still, in_surf, 0xC990001ull, &g, NULL, out_surf, &sr2) != FF_OK) {
        fprintf(stderr, "[C99 FAIL] live still session failed after pack remount\n");
        free(out_rgba); ff_session_still_destroy(still); ff_surface_destroy(ctx, out_surf); ff_surface_destroy(ctx, in_surf); ff_context_destroy(ctx);
        return 27;
    }

    /* Corner (0,0) must be warm fiber easel border (~245, 242, 235), center must be midtone print! */
    int border_ok = (out_rgba[0] > 230 && out_rgba[1] > 225 && out_rgba[2] > 215);
    size_t mid = ((size_t)(H / 2) * W + (W / 2)) * 4;
    int center_ok = (out_rgba[mid + 0] > 30 && out_rgba[mid + 0] < 210);
    free(out_rgba);

    if (!border_ok || !center_ok) {
        fprintf(stderr, "[C99 FAIL] border_ok=%d center_ok=%d\n", border_ok, center_ok);
        ff_session_still_destroy(still);
        ff_surface_destroy(ctx, out_surf);
        ff_surface_destroy(ctx, in_surf);
        ff_context_destroy(ctx);
        return 15;
    }

    /* StreamSession via C ABI */
    ff_session_stream_t stream = NULL;
    ff_stream_desc_t sd;
    ff_stream_desc_init_default(&sd);
    if (sd.base_thickness_um_override != 0.0f || sd.base_refractive_index_override != 0.0f ||
        sd.base_support_mode != FF_BASE_SUPPORT_STOCK_NATIVE) {
        fprintf(stderr, "[C99 FAIL] stream format support override defaults not zero\n");
        ff_session_still_destroy(still);
        ff_surface_destroy(ctx, out_surf);
        ff_surface_destroy(ctx, in_surf);
        ff_context_destroy(ctx);
        return 16;
    }
    sd.ring_depth = 2;
    if (ff_session_stream_create(ctx, &stream) != FF_OK ||
        ff_stream_prepare(stream, W, H, FF_FMT_RGBA8_UNORM, &sd) != FF_OK) {
        fprintf(stderr, "[C99 FAIL] stream create/prepare: %s\n", ff_last_error_message());
        ff_session_stream_destroy(stream);
        ff_session_still_destroy(still);
        ff_surface_destroy(ctx, out_surf);
        ff_surface_destroy(ctx, in_surf);
        ff_context_destroy(ctx);
        return 16;
    }

    for (uint32_t fidx = 0; fidx < 8; ++fidx) {
        ff_stream_frame_result_t fr;
        if (ff_stream_render(stream, in_surf, &sd, out_surf, &fr) != FF_OK ||
            fr.frame_index != fidx || fr.ring_slot != (fidx % 2u) ||
            fr.effective_seed != sd.base_frame_seed + fidx) {
            fprintf(stderr, "[C99 FAIL] stream frame %u failed\n", fidx);
            ff_session_stream_destroy(stream);
            ff_session_still_destroy(still);
            ff_surface_destroy(ctx, out_surf);
            ff_surface_destroy(ctx, in_surf);
            ff_context_destroy(ctx);
            return 17;
        }
    }

    /* B-E: Render entry points MUST reject missing FF_USAGE_RENDER_TARGET and invalid input format (RGBA16_UINT)! */
    {
        ff_surface_t no_rt_out = NULL, u16_in = NULL;
        if (ff_surface_create(ctx, W, H, FF_FMT_RGBA8_UNORM, FF_USAGE_SAMPLED | FF_USAGE_COPY_SRC, &no_rt_out) != FF_OK ||
            ff_surface_create(ctx, W, H, FF_FMT_RGBA16_UINT, FF_USAGE_SAMPLED, &u16_in) != FF_OK) {
            fprintf(stderr, "[C99 FAIL] B-E setup surfaces failed\n");
            ff_surface_destroy(ctx, no_rt_out); ff_surface_destroy(ctx, u16_in);
            ff_session_stream_destroy(stream); ff_session_still_destroy(still);
            ff_surface_destroy(ctx, out_surf); ff_surface_destroy(ctx, in_surf); ff_context_destroy(ctx);
            return 28;
        }
        if (ff_still_render(still, in_surf, 0xBE0001ull, &g, NULL, no_rt_out, NULL) != FF_ERR_INVALID_ARG ||
            ff_still_render(still, u16_in,  0xBE0002ull, &g, NULL, out_surf,  NULL) != FF_ERR_INVALID_ARG ||
            ff_stream_render(stream, in_surf, &sd, no_rt_out, NULL) != FF_ERR_INVALID_ARG ||
            ff_stream_render(stream, u16_in,  &sd, out_surf,  NULL) != FF_ERR_INVALID_ARG) {
            fprintf(stderr, "[C99 FAIL] B-E surface usage/format validation failed\n");
            ff_surface_destroy(ctx, no_rt_out); ff_surface_destroy(ctx, u16_in);
            ff_session_stream_destroy(stream); ff_session_still_destroy(still);
            ff_surface_destroy(ctx, out_surf); ff_surface_destroy(ctx, in_surf); ff_context_destroy(ctx);
            return 29;
        }
        ff_surface_destroy(ctx, no_rt_out);
        ff_surface_destroy(ctx, u16_in);

        /* Non-renderable target in ff_stream_prepare MUST return FF_ERR_INVALID_ARG; unprepared stream MUST return FF_ERR_NOT_READY */
        ff_session_stream_t tmp_str = NULL;
        if (ff_session_stream_create(ctx, &tmp_str) == FF_OK) {
            if (ff_stream_render(tmp_str, in_surf, &sd, out_surf, NULL) != FF_ERR_NOT_READY ||
                ff_stream_prepare(tmp_str, W, H, FF_FMT_R32_FLOAT, &sd) != FF_ERR_INVALID_ARG) {
                fprintf(stderr, "[C99 FAIL] unprepared stream or R32_FLOAT target error code wrong\n");
                ff_session_stream_destroy(tmp_str);
                ff_session_stream_destroy(stream); ff_session_still_destroy(still);
                ff_surface_destroy(ctx, out_surf); ff_surface_destroy(ctx, in_surf); ff_context_destroy(ctx);
                return 30;
            }
            ff_session_stream_destroy(tmp_str);
        }

        /* Unaligned row_stride_bytes (not a multiple of pixel size) MUST return FF_ERR_INVALID_ARG (never Metal abort!) */
        {
            uint8_t pad_in[64 * 16 + 32];
            uint8_t pad_out[64 * 64 * 4 + 256];
            memset(pad_in, 0, sizeof(pad_in));
            memset(pad_out, 0, sizeof(pad_out));
            ff_host_buffer_view_t bad_up, bad_rb;
            memset(&bad_up, 0, sizeof(bad_up));
            memset(&bad_rb, 0, sizeof(bad_rb));
            bad_up.data             = pad_in;
            bad_up.width            = W;
            bad_up.height           = 1;
            bad_up.row_stride_bytes = W * 16 + 3;
            bad_up.pixel_format     = FF_FMT_RGBA32_FLOAT;
            bad_rb.data             = pad_out;
            bad_rb.width            = W;
            bad_rb.height           = H;
            bad_rb.row_stride_bytes = W * 4 + 3;
            bad_rb.pixel_format     = FF_FMT_RGBA8_UNORM;
            ff_surface_t bad_s = NULL;
            if (ff_surface_upload_host(ctx, &bad_up, &bad_s) != FF_ERR_INVALID_ARG ||
                ff_surface_readback_host(ctx, out_surf, &bad_rb) != FF_ERR_INVALID_ARG) {
                fprintf(stderr, "[C99 FAIL] unaligned row_stride_bytes was not rejected with FF_ERR_INVALID_ARG\n");
                ff_surface_destroy(ctx, bad_s);
                ff_session_stream_destroy(stream); ff_session_still_destroy(still);
                ff_surface_destroy(ctx, out_surf); ff_surface_destroy(ctx, in_surf); ff_context_destroy(ctx);
                return 35;
            }
            /* Oversized pixel-aligned stride (> 16384 * bpp) MUST also return FF_ERR_INVALID_ARG (never Metal abort!) */
            bad_up.row_stride_bytes = 16384u * 16u + 16u;
            bad_rb.row_stride_bytes = 16384u * 4u + 4u;
            if (ff_surface_upload_host(ctx, &bad_up, &bad_s) != FF_ERR_INVALID_ARG ||
                ff_surface_readback_host(ctx, out_surf, &bad_rb) != FF_ERR_INVALID_ARG) {
                fprintf(stderr, "[C99 FAIL] oversized aligned row_stride_bytes was not rejected with FF_ERR_INVALID_ARG\n");
                ff_surface_destroy(ctx, bad_s);
                ff_session_stream_destroy(stream); ff_session_still_destroy(still);
                ff_surface_destroy(ctx, out_surf); ff_surface_destroy(ctx, in_surf); ff_context_destroy(ctx);
                return 36;
            }
        }
    }

    /* B-F: Non-finite lens_bloom_sigma_px (Inf) MUST be rejected with FF_ERR_INVALID_ARG, and 1e9f must run UBSan-clean! */
    {
        ff_graph_desc_t inf_g = g;
        inf_g.lens_bloom_strength = 0.5f;
        inf_g.lens_bloom_sigma_px = INFINITY;
        if (ff_still_render(still, in_surf, 0xBF0001ull, &inf_g, NULL, out_surf, NULL) != FF_ERR_INVALID_ARG) {
            fprintf(stderr, "[C99 FAIL] B-F Inf lens_bloom_sigma_px not rejected\n");
            ff_session_stream_destroy(stream); ff_session_still_destroy(still);
            ff_surface_destroy(ctx, out_surf); ff_surface_destroy(ctx, in_surf); ff_context_destroy(ctx);
            return 31;
        }
        ff_graph_desc_t huge_g = g;
        huge_g.lens_bloom_strength = 0.5f;
        huge_g.lens_bloom_sigma_px = 1e9f;
        if (ff_still_render(still, in_surf, 0xBF0002ull, &huge_g, NULL, out_surf, NULL) != FF_OK) {
            fprintf(stderr, "[C99 FAIL] B-F 1e9f lens_bloom_sigma_px failed\n");
            ff_session_stream_destroy(stream); ff_session_still_destroy(still);
            ff_surface_destroy(ctx, out_surf); ff_surface_destroy(ctx, in_surf); ff_context_destroy(ctx);
            return 32;
        }
    }

    /* LiveScanSession via pure C99 ABI */
    {
        ff_session_live_scan_t live = NULL;
        ff_graph_desc_t lg;
        ff_graph_desc_init_default(&lg);
        lg.producer                  = FF_PRODUCER_SCAN;
        lg.stock_id                  = "vision500t";
        lg.scanner_tier              = 2u;
        lg.scanner_clear_base_rgb[0] = 0.65f;
        lg.scanner_clear_base_rgb[1] = 0.35f;
        lg.scanner_clear_base_rgb[2] = 0.20f;
        lg.medium                    = FF_MEDIUM_DIGITAL_OUTPUT;
        lg.digital_reference_style   = FF_DIGITAL_STYLE_AUTO_LEVELS;
        lg.print_tone_mode           = FF_PRINT_TONE_GLOBAL;
        lg.delivery_intent           = FF_DELIVERY_SDR_BOUNDED;

        if (ff_session_live_scan_create(ctx, &live) != FF_OK || !live) {
            fprintf(stderr, "[C99 FAIL] ff_session_live_scan_create: %s\n", ff_last_error_message());
            ff_session_stream_destroy(stream); ff_session_still_destroy(still);
            ff_surface_destroy(ctx, out_surf); ff_surface_destroy(ctx, in_surf); ff_context_destroy(ctx);
            return 37;
        }
        /* Non-scan producer must be rejected */
        ff_graph_desc_t bad_lg = lg;
        bad_lg.producer = FF_PRODUCER_SIMULATE;
        if (ff_live_scan_prepare(live, W, H, FF_FMT_RGBA8_UNORM, FF_FMT_RGBA8_UNORM, &bad_lg) != FF_ERR_INVALID_ARG) {
            fprintf(stderr, "[C99 FAIL] ff_live_scan_prepare did not reject non-scan producer\n");
            ff_session_live_scan_destroy(live);
            ff_session_stream_destroy(stream); ff_session_still_destroy(still);
            ff_surface_destroy(ctx, out_surf); ff_surface_destroy(ctx, in_surf); ff_context_destroy(ctx);
            return 38;
        }
        if (ff_live_scan_prepare(live, W, H, FF_FMT_RGBA8_UNORM, FF_FMT_RGBA8_UNORM, &lg) != FF_OK) {
            fprintf(stderr, "[C99 FAIL] ff_live_scan_prepare: %s\n", ff_last_error_message());
            ff_session_live_scan_destroy(live);
            ff_session_stream_destroy(stream); ff_session_still_destroy(still);
            ff_surface_destroy(ctx, out_surf); ff_surface_destroy(ctx, in_surf); ff_context_destroy(ctx);
            return 39;
        }
        uint8_t* live_in  = (uint8_t*)malloc((size_t)W * H * 4);
        uint8_t* live_out = (uint8_t*)malloc((size_t)W * H * 4);
        for (uint32_t i = 0; i < W * H; ++i) {
            live_in[i * 4 + 0] = 140;
            live_in[i * 4 + 1] = 95;
            live_in[i * 4 + 2] = 65;
            live_in[i * 4 + 3] = 255;
        }
        ff_host_buffer_view_t lsrc, ldst;
        memset(&lsrc, 0, sizeof(lsrc));
        memset(&ldst, 0, sizeof(ldst));
        lsrc.data = live_in;  lsrc.width = W; lsrc.height = H; lsrc.pixel_format = FF_FMT_RGBA8_UNORM;
        ldst.data = live_out; ldst.width = W; ldst.height = H; ldst.pixel_format = FF_FMT_RGBA8_UNORM;
        ff_live_scan_result_t lr;
        ff_print_tone_state_t ts;
        if (ff_live_scan_render_host(live, &lsrc, &lg, 0.12f, &ldst, &lr) != FF_OK ||
            lr.frame_index != 0u ||
            ff_live_scan_get_print_tone_state(live, &ts) != FF_OK ||
            ts.valid == 0u) {
            fprintf(stderr, "[C99 FAIL] ff_live_scan_render_host: %s\n", ff_last_error_message());
            free(live_in); free(live_out);
            ff_session_live_scan_destroy(live);
            ff_session_stream_destroy(stream); ff_session_still_destroy(still);
            ff_surface_destroy(ctx, out_surf); ff_surface_destroy(ctx, in_surf); ff_context_destroy(ctx);
            return 40;
        }
        ff_session_live_scan_reset_tone(live);
        free(live_in);
        free(live_out);
        ff_session_live_scan_destroy(live);
    }

    /* B-D: Destroy ctx BEFORE sessions/surfaces, then verify still/stream & ff_still_render_external have ZERO UAF! */
    ff_context_destroy(ctx);
    ctx = NULL;

    if (ff_still_render(still, in_surf, 0xBD0001ull, &g, NULL, out_surf, NULL) != FF_OK) {
        fprintf(stderr, "[C99 FAIL] B-D ff_still_render failed after ff_context_destroy\n");
        ff_session_stream_destroy(stream); ff_session_still_destroy(still);
        ff_surface_destroy(NULL, out_surf); ff_surface_destroy(NULL, in_surf);
        return 33;
    }
    {
        /* Exercise ff_still_render_external after ff_context_destroy (must validate backend without touching freed ctx!) */
        ff_external_gpu_surface_t bad_ext;
        memset(&bad_ext, 0, sizeof(bad_ext));
        bad_ext.backend        = FF_GPU_VULKAN; /* Deliberate backend mismatch -> exercises session->backend safely */
        bad_ext.native_texture = (void*)(uintptr_t)0x1;
        bad_ext.width          = W;
        bad_ext.height         = H;
        bad_ext.pixel_format   = FF_FMT_RGBA8_UNORM;
        if (ff_still_render_external(still, &bad_ext, 0xBD0002ull, &g, NULL, &bad_ext, NULL) != FF_ERR_INVALID_ARG) {
            fprintf(stderr, "[C99 FAIL] B-D ff_still_render_external after ctx destroy failed validation\n");
            ff_session_stream_destroy(stream); ff_session_still_destroy(still);
            ff_surface_destroy(NULL, out_surf); ff_surface_destroy(NULL, in_surf);
            return 34;
        }
    }

    ff_session_stream_destroy(stream);
    ff_session_still_destroy(still);
    ff_surface_destroy(NULL, out_surf);
    ff_surface_destroy(NULL, in_surf);
    return 0;
}
