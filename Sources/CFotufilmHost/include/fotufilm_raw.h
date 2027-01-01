/* A RAW decoder of an app's own, as a library beside the app (docs/building.md).
 *
 * The app asks the library for the function below, and lets the decoder it finds develop camera RAW
 * files. Android loads libfotufilm_raw.so from the app's own libraries. A build without one works as it
 * always did.
 *
 * Calls come from several threads at once. The bytes of a file stay where they are for the length
 * of a call, and whatever a call is given belongs to the app.
 */
#ifndef FOTUFILM_RAW_H
#define FOTUFILM_RAW_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* From XYZ to the camera's channels, by rows, for light of a temperature. */
typedef struct fotufilm_raw_colours {
    double kelvin;
    double camera_from_xyz[9];
} fotufilm_raw_colours;

/* What a file says of its picture and colours. It is asked for where the system's decoder doesn't
 * open the file, or doesn't say what it does with one. */
typedef struct fotufilm_raw_reading {
    /* On the sensor, before the picture's turn upright. The turn is EXIF's, from 1 to 8. */
    uint32_t width, height, orientation;
    /* UTF-8, ending in 0. */
    char make[64], model[64];
    /* Gains for the camera's red, green and blue, green's at 1, that make the shot's white neutral. */
    float balance[3];
    /* At one to three temperatures. */
    uint32_t colour_count;
    fotufilm_raw_colours colours[3];
    /* The samples without light, and at the sensor's white. */
    float black, white;
    float baseline_exposure;
    /* Whether the file knows how to straighten lines, and how to brighten the lens's corners. */
    uint8_t straightens, brightens_corners;
    /* Whether the camera made the picture of several readings, as an iPhone's ProRAW. */
    uint8_t is_processed;
} fotufilm_raw_reading;

/* How to develop a file. Followed, the picture has the system decoder's colours, brightness and
 * framing, and either can stand in for the other. */
typedef struct fotufilm_raw_request {
    uint32_t width, height, orientation;
    /* Where the picture's first pixel is on a sensor of this size, masked edges included. A size of 0,
     * or another than the decoder reads, leaves the picture in the middle of the camera's own frame. */
    uint32_t x, y, sensor_width, sensor_height;
    float balance[3];
    /* Balanced camera colours to linear Rec. 2020, by rows. */
    float matrix[9];
    /* The samples without light, and at the light that becomes `gain`, out of 65535. Black is 0 as well
     * where the app can't tell before the samples are read, as with many of Canon's files. */
    float black, white, gain;
    /* From 0, none, to 1, all that can be taken out. 0.7 is the usual amount. */
    float noise_removal;
    /* The size wanted. A larger picture will do. 0 for all of it. */
    uint32_t long_edge;
    uint8_t corrects_lens, brightens_corners;
    uint8_t recovers_highlights, rebuilds_highlights;
    /* Whether the picture will be brightened so far that noise shows which otherwise wouldn't. */
    uint8_t is_brightened;
    uint8_t is_processed;
    /* Whether it goes into a finished print, and is worth the decoder's best work. */
    uint8_t is_final;
} fotufilm_raw_request;

/* The developed picture, not turned upright yet. */
typedef struct fotufilm_raw_picture {
    /* Extended linear Rec. 2020 as 16-bit floats: red, green, blue and 1, by rows from the top. */
    const uint16_t *pixels;
    size_t width, height;
    /* Whether noise was taken out. */
    uint8_t is_clean;
    /* Called once with `owner` when the app is done with the pixels. */
    void (*release)(void *owner);
    void *owner;
} fotufilm_raw_picture;

typedef struct fotufilm_raw_decoder {
    /* What a choice is kept under, and what Settings shows. */
    const char *id, *name;
    /* Both say 1 if they did it. 0 leaves the file to the system's decoder. */
    int32_t (*read)(const uint8_t *bytes, size_t size, fotufilm_raw_reading *reading);
    int32_t (*develop)(const uint8_t *bytes, size_t size, const fotufilm_raw_request *request,
                       fotufilm_raw_picture *picture);
} fotufilm_raw_decoder;

/* What the library exports, by the name of FOTUFILM_RAW_DECODER_ENTRY. The result is never freed. A
 * change to anything here gets a new name, so a library made for another version isn't loaded. */
typedef const fotufilm_raw_decoder *(*fotufilm_raw_decoder_entry)(void);
#define FOTUFILM_RAW_DECODER_ENTRY "fotufilm_raw_decoder_v1"

#ifdef __cplusplus
}
#endif

#endif
