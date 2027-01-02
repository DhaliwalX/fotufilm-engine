#ifndef FILM_PORTRAIT_H
#define FILM_PORTRAIT_H

/*
 * Portrait mode: a photograph with its depth, taken again through another lens before the film sees it.
 *
 *   ff_portrait_create     one GPU renderer; calls on it must not overlap
 *   ff_taking_lens_create  a lens from its JSON prescription (film-engine/lenses)
 *   ff_portrait_depth_input, ff_portrait_inverse_depth  what a depth model is shown, and what it answers
 *   ff_portrait_set_photo  works the photograph and depth into layers, kept for any number of renders
 *   ff_portrait_render     a lens, an f-number and a focus distance into scene-linear RGBA, whole or a part
 *
 * Light goes in and comes out in linear Rec. 2020. No depth model lives here: the host runs
 * one of its own, and any will do that answers distance for a focal length of one picture width.
 */

#include "film_capi.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ff_portrait_s*    ff_portrait_t;
typedef struct ff_taking_lens_s* ff_taking_lens_t;

typedef struct ff_taking_lens_info {
    char  name[128];
    float focal_length;  /* mm, worked out from the glass */
    float max_aperture;
    float frame_width, frame_height; /* mm, the format it was made for */
    float reflectance;
} ff_taking_lens_info_t;

typedef struct ff_portrait_photo {
    const float* rgba;          /* the photograph at the size to render from; may be outline_rgba */
    uint32_t width, height;
    const float* outline_rgba;  /* the same picture at the size outlines are worked out on, about 2400 px */
    uint32_t outline_width, outline_height;
    const float* inverse_depth; /* 1/m, 0 at infinity, any size over the same frame */
    uint32_t depth_width, depth_height;
    const float* matte;         /* optional 0..1 cutout of the subjects at the outline size, or NULL */
    float focal_over_width;     /* the photograph's focal length over its width */
    float pupil_radius;         /* metres: the widest opening it will be rendered with */
    float edge_refinement;      /* -1: outlines cut along the depth; 0: the usual; 1: looser hair, from twice as far around */
} ff_portrait_photo_t;

typedef struct ff_portrait_settings {
    float    f_number;      /* 0: wide open */
    float    focus_metres;
    float    flare;         /* reflectance of one glass surface; negative: the lens's own, 0: none */
    uint32_t rays;          /* per pixel; 1040 for a finished picture */
    uint32_t width, height; /* 0: the photograph's own size */
    uint32_t part_x, part_y, part_width, part_height; /* of width x height, the part to render; 0 wide: all of it */
} ff_portrait_settings_t;

typedef struct ff_portrait_result {
    float   gap;       /* mm from the rear glass to the film at this focus */
    float   coverage;  /* below 1: the photograph is wider than the lens, whose field was stretched to it */
    float   seconds;
    int32_t cancelled;
} ff_portrait_result_t;

/* Hears 0..1 between pieces of work; answer 0 to stop. */
typedef int32_t (*ff_portrait_progress_t)(double part, void* user);

const char* ff_portrait_last_error(void);
ff_status_t ff_taking_lens_create(const char* json, size_t length, ff_taking_lens_t* out_lens);
void        ff_taking_lens_destroy(ff_taking_lens_t lens);
ff_status_t ff_taking_lens_info(ff_taking_lens_t lens, ff_taking_lens_info_t* out_info);
ff_status_t ff_portrait_create(ff_gpu_backend_t backend, const char* compiled_shader_dir, ff_portrait_t* out_portrait);
void        ff_portrait_destroy(ff_portrait_t portrait);
ff_status_t ff_portrait_set_photo(ff_portrait_t portrait, const ff_portrait_photo_t* photo);
ff_status_t ff_portrait_render(ff_portrait_t portrait, ff_taking_lens_t lens, const ff_portrait_settings_t* settings,
                               float* out_rgba, ff_portrait_progress_t progress, void* user, ff_portrait_result_t* out_result);


/* The photograph as a depth model sees it, in 0..1 sRGB, 3 planes of out_width x out_height. `turns` are the
 * quarter turns to the left that stand the stored photograph upright. */
ff_status_t ff_portrait_depth_input(const float* rgba, uint32_t width, uint32_t height, uint32_t turns,
                                    uint32_t out_width, uint32_t out_height, float* out_planes);
/* The same of one of four overlapping corners, for outlines twice as fine: give a model the whole and then
 * each corner, and merge its answers, the corners' one after another, into 2 width x 2 height floats. */
#define FF_PORTRAIT_DEPTH_CROPS 4
ff_status_t ff_portrait_depth_crop_input(const float* rgba, uint32_t width, uint32_t height, uint32_t turns, uint32_t crop,
                                         uint32_t out_width, uint32_t out_height, float* out_planes);
ff_status_t ff_portrait_merge_depth(const float* whole, const float* crops, uint32_t width, uint32_t height, float* out);
/* The model's answer as 1/m over the stored photograph: width x height floats, the two swapped where it was
 * turned by one or three quarters. focal_over_width is the stored photograph's. */
ff_status_t ff_portrait_inverse_depth(const float* canonical_depth, uint32_t width, uint32_t height, uint32_t turns,
                                      float focal_over_width, float* out_inverse_depth);
/* Metres to what stands at a unit point of the photograph that was set. */
ff_status_t ff_portrait_distance(ff_portrait_t portrait, float u, float v, float* out_metres);
typedef enum ff_depth_colors {
    FF_DEPTH_GREY    = 0, /* near light, far dark, what is sharp in a warm colour */
    FF_DEPTH_RAINBOW = 1, /* red near, blue far; here and below what is sharp is pale */
    FF_DEPTH_HEAT    = 2, /* yellow near, black far */
    FF_DEPTH_OCEAN   = 3, /* yellow near, green, violet far */
    FF_DEPTH_FOCUS   = 4  /* orange in front of the focus, blue behind it, stronger with more blur */
} ff_depth_colors_t;

/* The distances as a picture at the outline size, marking what an opening of `pupil_metres` across holds sharp. */
ff_status_t ff_portrait_depth_picture(ff_portrait_t portrait, float focus_metres, float pupil_metres, ff_depth_colors_t colors,
                                      float* out_rgba);

#ifdef __cplusplus
}
#endif

#endif /* FILM_PORTRAIT_H */
